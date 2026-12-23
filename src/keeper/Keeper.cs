// Roomfill keeper: keeps the TV/soundbar output hooked and in the best surround layout.
// C# 5 so the .NET Framework csc.exe that ships with Windows can build it:
//   csc /nologo /optimize /target:exe /out:RoomfillKeeper.exe Keeper.cs
//
// Runs as SYSTEM (scheduled task at startup). Reconciles on audio device events, keeper.conf changes and every 10 s:
//  1. Equalizer APO is hooked (SFX pre-mix + EFX post-mix, like DeviceSelector's Windows 10 default)
//     into every render endpoint whose name matches `device=` in keeper.conf, present or not, so a
//     TV that moves to another HDMI pin is picked up. Originals are saved under
//     HKLM\SOFTWARE\EqualizerAPO\Child APOs\{guid} exactly as DeviceSelector does, so either tool
//     can undo the other. Audiosrv is restarted when a hook on an active endpoint changes.
//  2. Active matching endpoints get the best layout the sink accepts right now: 7.1 (0x63F), then
//     5.1 (side 0x60F or back 0x3F), honouring `layout=` (auto | 7.1 | 5.1 | stereo). If the sink only
//     offers stereo (soundbar off, TV asleep) nothing is changed; when it comes back, the layout is.
//
//   RoomfillKeeper.exe            run (service-like loop)
//   RoomfillKeeper.exe --once     reconcile once, print what happened
//   RoomfillKeeper.exe --unhook   remove the hook from matching endpoints, restore originals
//   RoomfillKeeper.exe --selftest check the logic, change nothing
//   RoomfillKeeper.exe --status   print endpoints, hook state and formats
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using Microsoft.Win32;

namespace Roomfill
{
    static class Keeper
    {
        const string PRE = "{EACD2258-FCAC-4FF4-B36D-419E924A6D79}";   // Equalizer APO pre-mix
        const string POST = "{EC1CC9CE-FAED-4822-828A-82A81A6F018F}";  // Equalizer APO post-mix
        const string FXK = "{d04e05a6-594b-4fb6-a80d-01af5eed7d1d}";
        static readonly string[] Slots = { FXK + ",1", FXK + ",2", FXK + ",5", FXK + ",6", FXK + ",7" }; // LFX GFX SFX MFX EFX
        const string ModesK = "{d3993a3f-99c2-4402-b5ec-a92a0367664b}";
        const string DefaultMode = "{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}";
        const string DisableEnh = "{1da5d803-d492-4edd-8c23-e0c0ffee7f0e},5";
        const string Title = "{b725f130-47ef-101a-a5f1-02608c9eebac},10";
        const string NameK = "{a45c254e-df1c-4efd-8020-67d146a850e0},2";      // PKEY_Device_DeviceDesc (connection name, e.g. the TV model)
        const string IfaceK = "{b3f8fa53-0004-438e-9003-51a46e139bfc},6";     // adapter name
        const string RenderRoot = @"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render";
        const string ChildRoot = @"SOFTWARE\EqualizerAPO\Child APOs";

        static string DataDir = @"C:\ProgramData\Roomfill";
        static string ConfPath { get { return Path.Combine(DataDir, "keeper.conf"); } }
        static string LogPath { get { return Path.Combine(DataDir, "keeper.log"); } }
        static readonly AutoResetEvent Wake = new AutoResetEvent(false);
        static DateTime lastRestart = DateTime.MinValue;
        static string restartDue = "", waitLogged = "";
        static bool verbose;

        static int Main(string[] args)
        {
            string mode = args.Length > 0 ? args[0] : "";
            verbose = mode != "";
            try
            {
                Directory.CreateDirectory(DataDir);
                if (mode == "--selftest") return SelfTest();
                if (mode == "--status") { Status(); return 0; }
                if (mode == "--unhook") { int n = Unhook(); RestartAudio("unhook"); Log("unhooked " + n + " endpoint(s)"); return 0; }
                if (mode == "--once") { Reconcile(true); return 0; }
                if (mode != "") { Console.Error.WriteLine("usage: RoomfillKeeper [--status | --once | --unhook | --selftest]; without an option it runs in the background"); return 2; }
                Run();
                return 0;
            }
            catch (Exception e) { Log("fatal: " + e); return 1; }
        }

        // ------------------------------------------------------------------ config
        static Dictionary<string, string> Conf()
        {
            var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            d["device"] = ""; d["layout"] = "auto"; d["sidemask"] = "0x60F"; d["hook"] = "1";
            try
            {
                foreach (string raw in File.ReadAllLines(ConfPath))
                {
                    string l = raw.Trim();
                    if (l.Length == 0 || l.StartsWith("#")) continue;
                    int i = l.IndexOf('=');
                    if (i > 0) d[l.Substring(0, i).Trim()] = l.Substring(i + 1).Trim();
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return d;
        }

        static void Log(string s)
        {
            string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + s;
            if (verbose) Console.WriteLine(line);
            try
            {
                var fi = new FileInfo(LogPath);
                if (fi.Exists && fi.Length > 512 * 1024) { File.Copy(LogPath, LogPath + ".1", true); File.WriteAllText(LogPath, ""); }
                File.AppendAllText(LogPath, line + "\r\n");
            }
            catch (Exception) { }
        }

        // ------------------------------------------------------------------ main loop
        // Windows takes no reference on the callback. As locals both were garbage-collected after a while, and the
        // next output that came or went (Bluetooth headphones, the TV) made Windows call freed memory: crash.
        static IMMDeviceEnumerator notifyEnum;
        static Notify notifyClient;

        static void Run()
        {
            Log("keeper starting (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ")");
            Subscribe();
            var fsw = new FileSystemWatcher(DataDir, "keeper.conf");
            fsw.Changed += delegate { Wake.Set(); };
            fsw.Created += delegate { Wake.Set(); };
            fsw.EnableRaisingEvents = true;
            while (true)
            {
                try { Reconcile(false); } catch (Exception e) { Log("reconcile: " + e.Message); }
                Wake.WaitOne(10000);            // safety poll: eARC links come back without a device event
                Thread.Sleep(1500);            // debounce bursts of device events
                Wake.Reset();
            }
        }

        static string WhyWait(bool now, bool tvInUse, double sinceRestart)
        {
            return !now && !tvInUse ? "another output is in use" : sinceRestart < 60 ? "restarted less than a minute ago" : "";
        }

        static void Subscribe()
        {
            notifyEnum = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            notifyClient = new Notify();
            notifyEnum.RegisterEndpointNotificationCallback(notifyClient);
        }

        static int SelfTest()
        {
            int fail = 0;
            Action<string, bool> check = delegate(string n, bool ok) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + n); if (!ok) fail++; };
            Subscribe();
            var wc = new WeakReference(notifyClient); var we = new WeakReference(notifyEnum);
            for (int i = 0; i < 3; i++) { GC.Collect(); GC.WaitForPendingFinalizers(); }
            check("device callback survives garbage collection", wc.IsAlive && we.IsAlive);
            check("headphones in use: the audio restart waits", WhyWait(false, false, 1e9) == "another output is in use");
            check("TV in use: restart", WhyWait(false, true, 1e9) == "");
            check("installer: restart whatever is in use", WhyWait(true, false, 1e9) == "");
            check("just restarted: wait, don't drop it", WhyWait(false, true, 5).Length > 0);
            Audio.DefaultId();
            check("asking for the default output is safe", true);
            Console.WriteLine(fail == 0 ? "ALL PASSED" : fail + " FAILED");
            return fail == 0 ? 0 : 1;
        }

        /// <summary>now: restart Windows Audio at once if needed (the installer). The background keeper waits until the
        /// TV is the output, so plugging it in never cuts off someone listening on headphones.</summary>
        static void Reconcile(bool now)
        {
            var conf = Conf();
            string want = conf["device"];
            if (want.Length == 0) { if (verbose) Log("keeper.conf has no device= yet"); return; }
            bool hookWanted = conf["hook"] != "0";
            bool tvInUse = false; string def = null;
            if (!now) def = Audio.DefaultId();
            foreach (Endpoint ep in Endpoints(want))
            {
                if (hookWanted && ApoInstalled())
                {
                    string what = Hook(ep.Guid);
                    if (what != null) { Log("hooked Equalizer APO into " + ep + ": " + what); if (ep.Active) restartDue = "new hook"; }
                }
                if (ep.Active) SetLayout(ep, conf);
                if (ep.Active && (def == null || def.EndsWith(ep.Guid, StringComparison.OrdinalIgnoreCase))) tvInUse = true;
            }
            if (restartDue.Length == 0) return;
            string wait = WhyWait(now, tvInUse, (DateTime.Now - lastRestart).TotalSeconds);
            if (wait.Length == 0) { string why = restartDue; restartDue = waitLogged = ""; RestartAudio(why); }
            else if (wait != waitLogged) { waitLogged = wait; Log("audio restart (" + restartDue + ") waits: " + wait); }
        }

        // ------------------------------------------------------------------ endpoints
        class Endpoint
        {
            public string Guid, Name, Adapter; public bool Active;
            public override string ToString() { return Name + " (" + Adapter + ") " + Guid + (Active ? " active" : " not present"); }
        }

        static List<Endpoint> Endpoints(string pattern)
        {
            var list = new List<Endpoint>();
            using (RegistryKey root = Registry.LocalMachine.OpenSubKey(RenderRoot))
            {
                foreach (string g in root.GetSubKeyNames())
                {
                    using (RegistryKey k = root.OpenSubKey(g))
                    using (RegistryKey p = root.OpenSubKey(g + @"\Properties"))
                    {
                        if (k == null || p == null) continue;
                        string name = p.GetValue(NameK) as string ?? "";
                        string adapter = p.GetValue(IfaceK) as string ?? "";
                        if (pattern != "*" && name.IndexOf(pattern, StringComparison.OrdinalIgnoreCase) < 0) continue;
                        object st = k.GetValue("DeviceState");
                        int state = st is int ? (int)st : 0;
                        var e = new Endpoint(); e.Guid = g; e.Name = name; e.Adapter = adapter; e.Active = (state & 0xF) == 1;
                        list.Add(e);
                    }
                }
            }
            return list;
        }

        static bool ApoInstalled()
        {
            using (RegistryKey k = Registry.ClassesRoot.OpenSubKey(@"CLSID\" + PRE + @"\InprocServer32"))
            {
                string dll = k == null ? null : k.GetValue("") as string;
                return dll != null && File.Exists(dll);
            }
        }

        // ------------------------------------------------------------------ Equalizer APO hook
        // Returns null when already hooked, else a description of what was written.
        static string Hook(string guid)
        {
            string fxPath = RenderRoot + @"\" + guid + @"\FxProperties";
            string childPath = ChildRoot + @"\" + guid;
            RegistryKey fx = Registry.LocalMachine.OpenSubKey(fxPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.SetValue | RegistryRights.QueryValues);
            bool created = false;
            if (fx == null)
            {
                fx = CreateFx(guid);
                created = true;
            }
            using (fx)
            {
                string s5 = fx.GetValue(Slots[2]) as string, s7 = fx.GetValue(Slots[4]) as string;
                bool hooked = Same(s5, PRE) && Same(s7, POST);
                using (RegistryKey child = Registry.LocalMachine.OpenSubKey(childPath))
                    if (hooked && child != null && "2".Equals(child.GetValue("Version"))) return null;

                // remember the originals (DeviceSelector layout, Version 2)
                string[] orig = new string[Slots.Length];
                for (int i = 0; i < Slots.Length; i++)
                {
                    string v = created ? "!KEY" : (fx.GetValue(Slots[i]) as string ?? "!VALUE");
                    if (Same(v, PRE) || Same(v, POST)) v = "!VALUE";
                    orig[i] = v;
                }
                using (RegistryKey child = Registry.LocalMachine.OpenSubKey(childPath) )
                {
                    if (child != null && "2".Equals(child.GetValue("Version")))
                        for (int i = 0; i < Slots.Length; i++) { string v = child.GetValue(Slots[i]) as string; if (v != null) orig[i] = v; }
                }
                bool noSfxEfx = orig[2].StartsWith("!") && orig[4].StartsWith("!");
                string preChild = noSfxEfx ? orig[0] : orig[2];
                string postChild = noSfxEfx ? orig[1] : orig[4];
                if (preChild.StartsWith("!")) preChild = "";
                if (postChild.StartsWith("!")) postChild = "";
                using (RegistryKey child = Registry.LocalMachine.CreateSubKey(childPath))
                {
                    for (int i = 0; i < Slots.Length; i++) child.SetValue(Slots[i], orig[i], RegistryValueKind.String);
                    child.SetValue("PreMixChild", preChild, RegistryValueKind.String);
                    child.SetValue("PostMixChild", postChild, RegistryValueKind.String);
                    child.SetValue("AllowSilentBufferModification", "false", RegistryValueKind.String);
                    child.SetValue("Version", "2", RegistryValueKind.String);
                }
                // SFX_EFX: pre-mix in the stream slot, post-mix in the endpoint slot
                fx.DeleteValue(Slots[0], false);
                fx.DeleteValue(Slots[1], false);
                fx.SetValue(Slots[2], PRE, RegistryValueKind.String);
                fx.SetValue(Slots[4], POST, RegistryValueKind.String);
                string added = "";
                if (fx.GetValue(ModesK + ",5") == null) { fx.SetValue(ModesK + ",5", new[] { DefaultMode }, RegistryValueKind.MultiString); added += "5"; }
                if (fx.GetValue(ModesK + ",7") == null) { fx.SetValue(ModesK + ",7", new[] { DefaultMode }, RegistryValueKind.MultiString); added += "7"; }
                using (RegistryKey child = Registry.LocalMachine.CreateSubKey(childPath))
                    if (added.Length > 0) child.SetValue("RoomfillAddedModes", added, RegistryValueKind.String);   // ours only, for a clean unhook
                fx.DeleteValue(DisableEnh, false);
                if (created) fx.SetValue(Title, "Equalizer APO", RegistryValueKind.String);
                return "SFX=" + PRE + " EFX=" + POST + " (pre-mix child " + (preChild == "" ? "none" : preChild) + ", post-mix child " + (postChild == "" ? "none" : postChild) + ")";
            }
        }

        static bool Same(string a, string b) { return a != null && string.Equals(a.Trim(), b, StringComparison.OrdinalIgnoreCase); }

        // FxProperties missing: the endpoint key only lets Audiosrv create subkeys. Do what DeviceSelector
        // does: take ownership for Administrators and grant them full control, then create it.
        static RegistryKey CreateFx(string guid)
        {
            string epPath = RenderRoot + @"\" + guid;
            Privilege.Enable("SeTakeOwnershipPrivilege");
            Privilege.Enable("SeRestorePrivilege");
            var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(epPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.TakeOwnership))
            {
                var sec = k.GetAccessControl(AccessControlSections.None);
                sec.SetOwner(admins);
                k.SetAccessControl(sec);
            }
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(epPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.ChangePermissions | RegistryRights.ReadKey))
            {
                var sec = k.GetAccessControl();
                sec.AddAccessRule(new RegistryAccessRule(admins, RegistryRights.FullControl, InheritanceFlags.ContainerInherit, PropagationFlags.None, AccessControlType.Allow));
                k.SetAccessControl(sec);
            }
            return Registry.LocalMachine.CreateSubKey(epPath + @"\FxProperties");
        }

        static int Unhook()
        {
            var conf = Conf();
            int n = 0;
            foreach (Endpoint ep in Endpoints(conf["device"].Length > 0 ? conf["device"] : "\u0001"))
            {
                string childPath = ChildRoot + @"\" + ep.Guid;
                string fxPath = RenderRoot + @"\" + ep.Guid + @"\FxProperties";
                using (RegistryKey child = Registry.LocalMachine.OpenSubKey(childPath))
                {
                    if (child == null) continue;
                    string[] orig = new string[Slots.Length];
                    for (int i = 0; i < Slots.Length; i++) orig[i] = child.GetValue(Slots[i]) as string ?? "";
                    if (orig[0] == "!KEY")
                    {
                        using (RegistryKey ep2 = Registry.LocalMachine.OpenSubKey(RenderRoot + @"\" + ep.Guid, true)) ep2.DeleteSubKeyTree("FxProperties", false);
                    }
                    else using (RegistryKey fx = Registry.LocalMachine.OpenSubKey(fxPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.SetValue | RegistryRights.QueryValues))
                    {
                        if (fx != null)
                        {
                            for (int i = 0; i < Slots.Length; i++)
                            {
                                if (orig[i] == "!VALUE") fx.DeleteValue(Slots[i], false);
                                else if (orig[i] != "") fx.SetValue(Slots[i], orig[i], RegistryValueKind.String);
                            }
                            string added = child.GetValue("RoomfillAddedModes") as string ?? "";
                            foreach (char c in added) fx.DeleteValue(ModesK + "," + c, false);
                        }
                    }
                }
                Registry.LocalMachine.DeleteSubKeyTree(childPath, false);
                Log("restored original APOs on " + ep);
                n++;
            }
            return n;
        }

        static void RestartAudio(string why)
        {
            lastRestart = DateTime.Now;
            try
            {
                using (var sc = new ServiceController("Audiosrv"))
                {
                    if (sc.Status == ServiceControllerStatus.Running) { sc.Stop(); sc.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(20)); }
                    sc.Start(); sc.WaitForStatus(ServiceControllerStatus.Running, TimeSpan.FromSeconds(20));
                }
                Log("restarted Windows Audio (" + why + ")");
            }
            catch (Exception e) { Log("audio restart failed: " + e.Message); }
        }

        // ------------------------------------------------------------------ layout
        static void SetLayout(Endpoint ep, Dictionary<string, string> conf)
        {
            string id = "{0.0.0.00000000}." + ep.Guid;
            string layout = conf["layout"].ToLowerInvariant();
            uint side = ParseMask(conf["sidemask"], 0x60F);
            WaveFormat cur = Audio.MixFormat(id);
            if (cur == null) return;
            var ladder = new List<KeyValuePair<int, uint>>();
            if (layout == "stereo") ladder.Add(new KeyValuePair<int, uint>(2, 0x3));
            else
            {
                if (layout == "auto" || layout == "7.1") ladder.Add(new KeyValuePair<int, uint>(8, 0x63F));
                if (layout == "auto" || layout == "5.1" || layout == "7.1") { ladder.Add(new KeyValuePair<int, uint>(6, side)); ladder.Add(new KeyValuePair<int, uint>(6, side == 0x60F ? 0x3Fu : 0x60Fu)); }
            }
            foreach (var c in ladder)
            {
                int hr = Audio.Supported(id, c.Key, c.Value);
                if (hr == unchecked((int)0x8889000A)) { if (verbose) Log(ep.Name + ": device in exclusive use, layout left alone"); return; }
                if (hr != 0) continue;
                if (cur.Channels == c.Key && cur.Mask == c.Value) { if (verbose) Log(ep.Name + ": already " + Describe(c.Key, c.Value)); return; }
                string res = Audio.SetFormat(id, c.Key, c.Value);
                Log(ep.Name + ": " + Describe(cur.Channels, cur.Mask) + " -> " + Describe(c.Key, c.Value) + " " + res);
                return;
            }
            if (verbose) Log(ep.Name + ": sink offers no " + layout + " layout right now (soundbar off?), left at " + Describe(cur.Channels, cur.Mask));
        }

        static uint ParseMask(string s, uint def)
        {
            try { return s.StartsWith("0x", StringComparison.OrdinalIgnoreCase) ? Convert.ToUInt32(s.Substring(2), 16) : uint.Parse(s); }
            catch (Exception) { return def; }
        }
        static string Describe(int ch, uint mask)
        {
            string n = ch == 8 ? "7.1" : ch == 6 ? "5.1" : ch == 2 ? "stereo" : ch + "ch";
            return n + " (0x" + mask.ToString("X") + ")";
        }

        static void Status()
        {
            var conf = Conf();
            Console.WriteLine("keeper.conf: device=" + conf["device"] + " layout=" + conf["layout"] + " sidemask=" + conf["sidemask"] + " hook=" + conf["hook"]);
            Console.WriteLine("Equalizer APO registered: " + ApoInstalled());
            foreach (Endpoint ep in Endpoints(conf["device"].Length > 0 ? conf["device"] : "*"))
            {
                string fxPath = RenderRoot + @"\" + ep.Guid + @"\FxProperties";
                bool hooked = false;
                using (RegistryKey fx = Registry.LocalMachine.OpenSubKey(fxPath))
                    if (fx != null) hooked = Same(fx.GetValue(Slots[2]) as string, PRE) && Same(fx.GetValue(Slots[4]) as string, POST);
                string fmt = "";
                if (ep.Active)
                {
                    WaveFormat w = Audio.MixFormat("{0.0.0.00000000}." + ep.Guid);
                    fmt = w == null ? "?" : Describe(w.Channels, w.Mask) + " " + w.Rate + " Hz";
                    var caps = new List<string>();
                    if (Audio.Supported("{0.0.0.00000000}." + ep.Guid, 8, 0x63F) == 0) caps.Add("7.1");
                    if (Audio.Supported("{0.0.0.00000000}." + ep.Guid, 6, 0x60F) == 0) caps.Add("5.1");
                    if (Audio.Bitstream("{0.0.0.00000000}." + ep.Guid)) caps.Add("Dolby/DTS bitstream");
                    fmt += "; sink accepts: " + (caps.Count == 0 ? "stereo only" : string.Join(", ", caps.ToArray()));
                }
                Console.WriteLine((hooked ? "[hooked] " : "[      ] ") + ep + (fmt.Length > 0 ? " | " + fmt : ""));
            }
        }

        // ------------------------------------------------------------------ device notifications
        [ComVisible(true)]
        class Notify : IMMNotificationClient
        {
            public void OnDeviceStateChanged(string id, int state) { Wake.Set(); }
            public void OnDeviceAdded(string id) { Wake.Set(); }
            public void OnDeviceRemoved(string id) { Wake.Set(); }
            public void OnDefaultDeviceChanged(int flow, int role, string id) { Wake.Set(); }
            public void OnPropertyValueChanged(string id, PROPERTYKEY key) { }
        }
    }

    // ---------------------------------------------------------------------- Core Audio interop
    class WaveFormat { public int Channels; public uint Mask; public int Rate; }

    static class Audio
    {
        static IMMDevice Device(string id)
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            IMMDevice d;
            return en.GetDevice(id, out d) == 0 ? d : null;
        }
        /// <summary>The output Windows plays to, or null when there is none.</summary>
        public static string DefaultId()
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            IMMDevice d; string id;
            return en.GetDefaultAudioEndpoint(0, 1, out d) == 0 && d != null && d.GetId(out id) == 0 ? id : null;
        }
        static IAudioClient Client(string id)
        {
            IMMDevice d = Device(id); if (d == null) return null;
            Guid iid = typeof(IAudioClient).GUID; object o;
            return d.Activate(ref iid, 23, IntPtr.Zero, out o) == 0 ? (IAudioClient)o : null;
        }
        public static WaveFormat MixFormat(string id)
        {
            IAudioClient c = Client(id); if (c == null) return null;
            IntPtr p; if (c.GetMixFormat(out p) != 0) return null;
            try
            {
                var w = (WFX)Marshal.PtrToStructure(p, typeof(WFX));
                var r = new WaveFormat(); r.Channels = w.ch; r.Mask = w.tag == 0xFFFE ? w.mask : (w.ch == 2 ? 3u : 0u); r.Rate = (int)w.rate; return r;
            }
            finally { Marshal.FreeCoTaskMem(p); }
        }
        static readonly Guid PCM = new Guid("00000001-0000-0010-8000-00AA00389B71");
        static WFX Make(int ch, uint mask, uint rate, Guid sub)
        {
            var w = new WFX(); w.tag = 0xFFFE; w.ch = (ushort)ch; w.rate = rate; w.bits = 16; w.valid = 16; w.align = (ushort)(ch * 2);
            w.avg = rate * (uint)ch * 2; w.cb = 22; w.mask = mask; w.sub = sub; return w;
        }
        public static int Supported(string id, int ch, uint mask)
        {
            IAudioClient c = Client(id); if (c == null) return -1;
            return Test(c, Make(ch, mask, 48000, PCM));
        }
        public static bool Bitstream(string id)
        {
            IAudioClient c = Client(id); if (c == null) return false;
            return Test(c, Make(2, 3, 48000, new Guid("00000092-0000-0010-8000-00aa00389b71"))) == 0;   // IEC 61937 AC-3
        }
        static int Test(IAudioClient c, WFX w)
        {
            IntPtr p = Marshal.AllocCoTaskMem(Marshal.SizeOf(w)); IntPtr closest;
            try { Marshal.StructureToPtr(w, p, false); return c.IsFormatSupported(1, p, out closest); }
            finally { Marshal.FreeCoTaskMem(p); }
        }
        public static string SetFormat(string id, int ch, uint mask)
        {
            var pc = (IPolicyConfig)new PolicyConfigClient();
            WFX w = Make(ch, mask, 48000, PCM);
            IntPtr p = Marshal.AllocCoTaskMem(Marshal.SizeOf(w));
            try
            {
                Marshal.StructureToPtr(w, p, false);
                int hr = pc.SetDeviceFormat(id, p, IntPtr.Zero);
                var key = new PROPERTYKEY(); key.fmtid = new Guid("1da5d803-d492-4edd-8c23-e0c0ffee7f0e"); key.pid = 3;   // PKEY_AudioEndpoint_PhysicalSpeakers
                var pv = new PROPVARIANT(); pv.vt = 19; pv.ulVal = mask;
                int hr2 = pc.SetPropertyValue(id, 0, ref key, ref pv);
                return "(SetDeviceFormat 0x" + hr.ToString("X8") + ", PhysicalSpeakers 0x" + hr2.ToString("X8") + ")";
            }
            finally { Marshal.FreeCoTaskMem(p); }
        }
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct WFX { public ushort tag, ch; public uint rate, avg; public ushort align, bits, cb, valid; public uint mask; public Guid sub; }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
    [StructLayout(LayoutKind.Explicit, Size = 24)]
    struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public uint ulVal; }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator { }
    [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")] class PolicyConfigClient { }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int flow, int mask, out IntPtr devs);
        [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice dev);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice dev);
        [PreserveSig] int RegisterEndpointNotificationCallback(IMMNotificationClient client);
        [PreserveSig] int UnregisterEndpointNotificationCallback(IMMNotificationClient client);
    }
    [Guid("7991EEC9-7E89-4D85-8390-6C703CEC60C0"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMNotificationClient
    {
        void OnDeviceStateChanged([MarshalAs(UnmanagedType.LPWStr)] string id, int state);
        void OnDeviceAdded([MarshalAs(UnmanagedType.LPWStr)] string id);
        void OnDeviceRemoved([MarshalAs(UnmanagedType.LPWStr)] string id);
        void OnDefaultDeviceChanged(int flow, int role, [MarshalAs(UnmanagedType.LPWStr)] string id);
        void OnPropertyValueChanged([MarshalAs(UnmanagedType.LPWStr)] string id, PROPERTYKEY key);
    }
    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o);
        [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    }
    [Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioClient
    {
        [PreserveSig] int Initialize(int a, int b, long c, long d, IntPtr e, IntPtr f);
        [PreserveSig] int GetBufferSize(out uint n);
        [PreserveSig] int GetStreamLatency(out long l);
        [PreserveSig] int GetCurrentPadding(out uint p);
        [PreserveSig] int IsFormatSupported(int mode, IntPtr fmt, out IntPtr closest);
        [PreserveSig] int GetMixFormat(out IntPtr fmt);
    }
    [Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr f);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int def, out IntPtr f);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr endpointFmt, IntPtr mixFmt);
        [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int def, IntPtr a, IntPtr b);
        [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a);
        [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, ref PROPERTYKEY key, out PROPVARIANT pv);
        [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, ref PROPERTYKEY key, ref PROPVARIANT pv);
    }

    static class Privilege
    {
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct LUID_AND_ATTR { public long Luid; public int Attr; }
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct TOKEN_PRIV { public int Count; public LUID_AND_ATTR P; }
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr h, int access, out IntPtr tok);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValue(string sys, string name, out long luid);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr tok, bool all, ref TOKEN_PRIV n, int len, IntPtr prev, IntPtr ret);
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        public static void Enable(string name)
        {
            IntPtr tok; if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return;   // ADJUST_PRIVILEGES | QUERY
            var tp = new TOKEN_PRIV(); tp.Count = 1; tp.P.Attr = 2;                          // SE_PRIVILEGE_ENABLED
            if (LookupPrivilegeValue(null, name, out tp.P.Luid)) AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
        }
    }
}
