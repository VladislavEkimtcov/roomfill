// Roomfill's window and tray icon (RoomfillDash.exe), part 1: what is measured and what it means. Built at install by
// Roomfill.ps1 with the stock .NET Framework compiler (C# 5), so it needs nothing that Windows doesn't bring (IoT LTSC included).
//   Dash.cs      Core Audio, the plugin/AI shared memory, the keeper's status, the diagnosis, the plain-text frame
//   Engine.cs    the thread that reads all that, runs the tests and the phone page, and carries out commands
//   Ui.cs        theme, scaling, controls, icons      Pages.cs  the pages      App.cs  window, tray icon, start-up
//
//   RoomfillDash.exe [--tray]        the window (--tray: only the icon in the notification area)
//   RoomfillDash.exe --once          one frame as plain text, for logs or ssh
//   RoomfillDash.exe --selftest      checks for made-up situations     --shots <folder>   the pages as pictures
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

namespace RoomfillDash
{
    public class Endpoint { public string Id, Name, Desc; public int FormFactor; public bool Active; }
    public class Session { public string Process; public int Pid; public bool Active; public float Peak; public string Device; public bool OnTarget; }
    public class Snap
    {
        public Endpoint Default;
        public Endpoint Target;              // the active endpoint named like the Roomfill device, else the first one found
        public int TargetCount;
        public float[] TargetPeaks = new float[0];
        public List<Session> Sessions = new List<Session>();
        public string Error = "";
    }

    public static class Audio
    {
        static IMMDeviceEnumerator en;
        static readonly Dictionary<int, string> names = new Dictionary<int, string>();
        static Guid IID_Meter = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
        static Guid IID_SM2 = new Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F");

        public static Snap Take(string target)
        {
            var s = new Snap();
            try
            {
                if (en == null) en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCo();
                IMMDevice d;
                string defId = null;
                if (en.GetDefaultAudioEndpoint(0, 1, out d) == 0 && d != null) { s.Default = Describe(d); defId = s.Default.Id; Release(d); }
                IMMDeviceCollection col;
                if (en.EnumAudioEndpoints(0, 0xF, out col) != 0) return s;
                int n; col.GetCount(out n);
                for (int i = 0; i < n; i++)
                {
                    IMMDevice dev; if (col.Item(i, out dev) != 0) continue;
                    try
                    {
                        Endpoint e = Describe(dev);
                        bool isTarget = target.Length > 0 && ((e.Desc ?? "").IndexOf(target, StringComparison.OrdinalIgnoreCase) >= 0 || (e.Name ?? "").IndexOf(target, StringComparison.OrdinalIgnoreCase) >= 0);
                        if (isTarget)
                        {
                            s.TargetCount++;
                            if (s.Target == null || (e.Active && (!s.Target.Active || e.Id == defId))) s.Target = e;      // two TV outputs: the one in use
                        }
                        if (!e.Active || !(isTarget || e.Id == defId)) continue;
                        if (isTarget) s.TargetPeaks = Peaks(dev);
                        Sessions(dev, e, isTarget, s.Sessions);
                    }
                    finally { Release(dev); }
                }
                Release(col);
            }
            catch (Exception ex) { s.Error = ex.Message; }
            return s;
        }

        static Endpoint Describe(IMMDevice d)
        {
            var e = new Endpoint();
            string id; d.GetId(out id); e.Id = id;
            int st; d.GetState(out st); e.Active = st == 1;
            IPropertyStore ps;
            if (d.OpenPropertyStore(0, out ps) == 0)
            {
                e.Name = Str(ps, "a45c254e-df1c-4efd-8020-67d146a850e0", 14);
                e.Desc = Str(ps, "a45c254e-df1c-4efd-8020-67d146a850e0", 2);
                e.FormFactor = Int(ps, "1da5d803-d492-4edd-8c23-e0c0ffee7f0e", 0);
                Release(ps);
            }
            return e;
        }

        static float[] Peaks(IMMDevice d)
        {
            object o;
            Guid iid = IID_Meter;
            if (d.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return new float[0];
            try
            {
                var m = (IAudioMeterInformation)o;
                int n; m.GetMeteringChannelCount(out n);
                var v = new float[Math.Max(0, Math.Min(n, 8))];
                if (v.Length > 0) m.GetChannelsPeakValues(v.Length, v);
                return v;
            }
            finally { Release(o); }
        }

        static void Sessions(IMMDevice d, Endpoint e, bool onTarget, List<Session> list)
        {
            object o;
            Guid iid = IID_SM2;
            if (d.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return;
            IAudioSessionEnumerator se = null;
            try
            {
                if (((IAudioSessionManager2)o).GetSessionEnumerator(out se) != 0) return;
                int n; se.GetCount(out n);
                for (int i = 0; i < n; i++)
                {
                    IAudioSessionControl2 c;
                    if (se.GetSession(i, out c) != 0) continue;
                    try
                    {
                        int state; c.GetState(out state);
                        if (state == 2) continue;                    // expired
                        var s = new Session { Device = e.Name, OnTarget = onTarget, Active = state == 1 };
                        int pid; c.GetProcessId(out pid); s.Pid = pid;
                        s.Process = c.IsSystemSoundsSession() == 0 ? "system sounds" : Name(pid);
                        float pk = 0; try { ((IAudioMeterInformation)c).GetPeakValue(out pk); } catch { }
                        s.Peak = pk;
                        list.Add(s);
                    }
                    finally { Release(c); }
                }
            }
            finally { Release(se); Release(o); }
        }

        static string Name(int pid)
        {
            string n;
            if (names.TryGetValue(pid, out n)) return n;
            try { n = Process.GetProcessById(pid).ProcessName; } catch { n = "pid " + pid; }
            if (names.Count > 256) names.Clear();
            names[pid] = n;
            return n;
        }

        static string Str(IPropertyStore ps, string fmt, int pid)
        {
            var k = new PKEY { fmt = new Guid(fmt), pid = pid };
            PV v;
            if (ps.GetValue(ref k, out v) != 0) return null;
            try { return v.vt == 31 ? Marshal.PtrToStringUni(v.p) : null; } finally { PropVariantClear(ref v); }
        }
        static int Int(IPropertyStore ps, string fmt, int pid)
        {
            var k = new PKEY { fmt = new Guid(fmt), pid = pid };
            PV v;
            if (ps.GetValue(ref k, out v) != 0) return -1;
            try { return (v.vt == 19 || v.vt == 3) ? v.i : -1; } finally { PropVariantClear(ref v); }
        }
        static void Release(object o) { try { if (o != null && Marshal.IsComObject(o)) Marshal.ReleaseComObject(o); } catch { } }

        /// <summary>Makes the endpoint the default for all three roles (console, multimedia, communications).</summary>
        public static int SetDefault(string id)
        {
            var pc = (IPolicyConfig)new PolicyConfigClient();
            int hr = 0;
            for (int role = 0; role < 3; role++) { int r = pc.SetDefaultEndpoint(id, role); if (r != 0) hr = r; }
            Release(pc);
            return hr;
        }

        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PV v);
        [DllImport("kernel32.dll")] public static extern ulong GetTickCount64();

    }

    [StructLayout(LayoutKind.Sequential)] struct PKEY { public Guid fmt; public int pid; }
    [StructLayout(LayoutKind.Explicit, Size = 24)] struct PV { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(8)] public int i; }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCo { }
    [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] class PolicyConfigClient { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int flow, int mask, out IMMDeviceCollection col);
        [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice dev);
    }
    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection { [PreserveSig] int GetCount(out int n); [PreserveSig] int Item(int i, out IMMDevice d); }
    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore ps);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int st);
    }
    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore
    {
        [PreserveSig] int GetCount(out int n);
        [PreserveSig] int GetAt(int i, out PKEY k);
        [PreserveSig] int GetValue(ref PKEY k, out PV v);
    }
    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioMeterInformation
    {
        [PreserveSig] int GetPeakValue(out float p);
        [PreserveSig] int GetMeteringChannelCount(out int n);
        [PreserveSig] int GetChannelsPeakValues(int n, [Out, MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 0)] float[] v);
    }
    [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionManager2
    {
        [PreserveSig] int GetAudioSessionControl(IntPtr guid, int flags, out IntPtr ctl);
        [PreserveSig] int GetSimpleAudioVolume(IntPtr guid, int flags, out IntPtr vol);
        [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator e);
    }
    [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionEnumerator { [PreserveSig] int GetCount(out int n); [PreserveSig] int GetSession(int i, out IAudioSessionControl2 s); }
    [ComImport, Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionControl2
    {
        [PreserveSig] int GetState(out int s);
        [PreserveSig] int GetDisplayName(out IntPtr p);
        [PreserveSig] int SetDisplayName(IntPtr a, IntPtr b);
        [PreserveSig] int GetIconPath(out IntPtr p);
        [PreserveSig] int SetIconPath(IntPtr a, IntPtr b);
        [PreserveSig] int GetGroupingParam(out Guid g);
        [PreserveSig] int SetGroupingParam(IntPtr a, IntPtr b);
        [PreserveSig] int RegisterAudioSessionNotification(IntPtr n);
        [PreserveSig] int UnregisterAudioSessionNotification(IntPtr n);
        [PreserveSig] int GetSessionIdentifier(out IntPtr p);
        [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr p);
        [PreserveSig] int GetProcessId(out int pid);
        [PreserveSig] int IsSystemSoundsSession();
    }
    [ComImport, Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr f);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int def, out IntPtr f);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a, IntPtr b);
        [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int def, IntPtr a, IntPtr b);
        [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a);
        [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, IntPtr key, IntPtr pv);
        [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, IntPtr key, IntPtr pv);
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
    }

    // ======================================================================== shared memory (Roomfill.dll + sidecar)
    public class ShmView
    {
        public bool PluginFresh, SideFresh, TeleFresh;
        public int Rate, Mode, Channels, SidePid, SideState, SceneId, Flags;
        public float NnWeight, InferMs, LimiterDb, MaskAge, CpuOther, Gpu, OwnCpu, OwnMb, Vram, VramTot, Temp, Duty, Corr, CentreShare, RearShare, Dialogue, MixW, VoiceDb, RestDb, NightDb;
        public ulong Hops;
        public float[] Params = new float[12], Score = new float[4], Applied = new float[3], InRms = new float[2], InPeak = new float[2], OutRms = new float[8], OutPeak = new float[8];
        public string Reason = "";

        public static ShmView Read()
        {
            try
            {
                using (var mmf = MemoryMappedFile.OpenExisting(@"Global\RoomfillUpmix-v3", MemoryMappedFileRights.Read))
                using (var v = mmf.CreateViewAccessor(0, 512, MemoryMappedFileAccess.Read))
                {
                    if (v.ReadUInt32(0) != 0x31464D52u || v.ReadUInt32(4) != 3) return null;
                    long now = (long)Audio.GetTickCount64();
                    var s = new ShmView();
                    s.PluginFresh = now - (long)v.ReadUInt64(40) < 1500;
                    s.SideFresh = now - (long)v.ReadUInt64(56) < 3000;
                    s.TeleFresh = now - (long)v.ReadUInt64(232) < 3000;
                    s.Rate = (int)v.ReadUInt32(8); s.Mode = (int)v.ReadUInt32(28); s.Channels = (int)v.ReadUInt32(96);
                    s.NnWeight = One(v, 68); s.InferMs = One(v, 72); s.LimiterDb = One(v, 76);
                    s.SidePid = (int)v.ReadUInt32(80); s.MaskAge = One(v, 84); s.Hops = v.ReadUInt64(88);
                    s.SideState = (int)v.ReadUInt32(64); s.SceneId = (int)v.ReadUInt32(164);
                    Floats(v, 104, s.Params); Floats(v, 168, s.Score); Floats(v, 184, s.Applied);
                    s.CpuOther = One(v, 196); s.Gpu = One(v, 200); s.OwnCpu = One(v, 204); s.OwnMb = One(v, 208);
                    s.Flags = (int)v.ReadUInt32(212); s.Vram = One(v, 216); s.VramTot = One(v, 220); s.Temp = One(v, 224); s.Duty = One(v, 228);
                    var b = new byte[16]; v.ReadArray(240, b, 0, 16); s.Reason = Encoding.ASCII.GetString(b).TrimEnd('\0');
                    Floats(v, 256, s.InRms); Floats(v, 264, s.InPeak); Floats(v, 272, s.OutRms); Floats(v, 304, s.OutPeak);
                    s.Corr = One(v, 336); s.CentreShare = One(v, 340); s.RearShare = One(v, 344); s.Dialogue = One(v, 348); s.MixW = One(v, 356);
                    s.VoiceDb = One(v, 368); s.RestDb = One(v, 372); s.NightDb = One(v, 376);      // 0 with an older plugin
                    return s;
                }
            }
            catch { return null; }
        }
        static float One(MemoryMappedViewAccessor v, int off) { float x = v.ReadSingle(off); return float.IsNaN(x) || float.IsInfinity(x) ? 0f : x; }
        static void Floats(MemoryMappedViewAccessor v, int off, float[] a) { for (int i = 0; i < a.Length; i++) a[i] = One(v, off + 4 * i); }
    }

    // ======================================================================== keeper status (async, every 3 s)
    public class KeeperInfo
    {
        public string Format = "", Accepts = "";
        public bool Hooked, HookKnown, Present, ApoOk = true;
        /// <summary>The background keeper is gone (it runs as SYSTEM in session 0; our own --status runs don't count).</summary>
        public bool Down; public double DownFor; DateTime downSince; DateTime nextLook = DateTime.MinValue; int missed; public int Looks;
        void Look()
        {
            if (DateTime.Now < nextLook) return;
            nextLook = DateTime.Now.AddSeconds(Every);
            bool found = false; int own = -1; try { if (proc != null) own = proc.Id; } catch { }
            foreach (var p in Process.GetProcessesByName("RoomfillKeeper")) { try { if (p.SessionId == 0 && p.Id != own) found = true; } catch { found = true; } finally { p.Dispose(); } }
            Looks++; if (found || missed == 0) downSince = DateTime.Now;
            missed = found ? 0 : missed + 1; Down = missed >= 2; DownFor = (DateTime.Now - downSince).TotalSeconds;
        }
        Process proc; DateTime next = DateTime.MinValue;
        public string Exe;
        /// <summary>Seconds between looks: 3 with the window open, more when only the tray icon is there.</summary>
        public double Every = 3;

        public void Poll()
        {
            if (Exe == null || !File.Exists(Exe)) return;
            Look();
            if (proc != null)
            {
                if (!proc.HasExited) return;
                string[] lines = proc.StandardOutput.ReadToEnd().Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
                proc.Dispose(); proc = null;
                Parse(lines);
                next = DateTime.Now.AddSeconds(Every);
                return;
            }
            if (DateTime.Now < next) return;
            var psi = new ProcessStartInfo(Exe, "--status") { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
            try { proc = Process.Start(psi); } catch { next = DateTime.Now.AddSeconds(10); }
        }
        public void Soon(double sec = 1.5) { if (proc == null) next = DateTime.Now.AddSeconds(sec); }

        public void Parse(string[] lines)
        {
            HookKnown = true;
            ApoOk = !lines.Any(l => l.Contains("Equalizer APO registered: False"));
            var act = lines.FirstOrDefault(l => Regex.IsMatch(l, @"^\[\w+\].* active \| "));
            Hooked = act != null ? act.StartsWith("[hooked]") : lines.Any(l => l.StartsWith("[hooked]"));
            Present = act != null;
            Format = ""; Accepts = "";
            if (act != null)
            {
                string tail = act.Substring(act.IndexOf(" | ") + 3);
                Format = tail.Split(';')[0].Trim();
                var m = Regex.Match(tail, "sink accepts: (.*)$");
                if (m.Success) Accepts = m.Groups[1].Value;
            }
        }
    }

    // ======================================================================== frame building
    public enum Col { DarkGray, Gray, White, Red, Green, DarkGreen, Yellow, DarkYellow, Cyan, DarkCyan, Blue, DarkBlue, Magenta, DarkMagenta, UpOn }
    public struct Seg
    {
        public string T; public Col C;
        public int Fg, Bg;      // 24-bit colours for pictures, stored + 1 (0 = use C)
        public Seg(string t, Col c) { T = t; C = c; Fg = Bg = 0; }
    }

    public class Fb
    {
        public List<List<Seg>> Lines = new List<List<Seg>>();
        List<Seg> cur = new List<Seg>();
        public void W(string t, Col c = Col.Gray) { if (!string.IsNullOrEmpty(t)) cur.Add(new Seg(t, c)); }
        public void Px(string t, int fg, int bg) { cur.Add(new Seg(t, Col.Gray) { Fg = fg + 1, Bg = bg + 1 }); }
        public void NL() { Lines.Add(cur); cur = new List<Seg>(); }
        public int CurLen { get { return Len(cur); } }
        public void Pad(int n) { if (n > 0) W(new string(' ', n)); }
        public static string Text(List<Seg> l) { return string.Concat(l.Select(x => x.T).ToArray()); }
        public static int Len(List<Seg> l) { int n = 0; foreach (var s in l) n += s.T.Length; return n; }
        public void Add(Fb other) { if (cur.Count > 0) NL(); Lines.AddRange(other.Lines); }
    }

    public static class Glyph
    {
        public const string Full = "\u2588", Light = "\u2591", H = "\u2500", V = "\u2502", TL = "\u256D", TR = "\u256E", BL = "\u2570", BR = "\u256F",
            Arrow = "\u25BA", On = "\u25CF", Off = "\u25CB", Warn = "\u25B2", Peak = "\u2503";
        // Only characters Consolas has (the default console font): it lacks the eighth blocks and U+25B6, which show as boxes.
        public static readonly char[] Spark = { '\u2591', '\u2592', '\u2593', '\u2588' };
        public const string InConsolas = "\u2500\u2502\u2503\u2514\u2524\u256D\u256E\u256F\u2570\u2580\u2584\u2588\u2591\u2592\u2593\u25B2\u25BA\u25CB\u25CF";
        public static string Rep(string s, int n) { if (n <= 0) return ""; var b = new StringBuilder(s.Length * n); for (int i = 0; i < n; i++) b.Append(s); return b.ToString(); }
    }

    public class Stage { public string Label, Text; public Col C; public Stage(string l, string t, Col c) { Label = l; Text = t; C = c; } }
    /// <summary>What the care task last wrote about updates (update\state.txt).</summary>
    public class UpdateInfo
    {
        public string State = "", Version = "";
        public bool Ready { get { return State == "ready"; } }
        public static UpdateInfo Parse(string text)
        {
            var u = new UpdateInfo();
            foreach (string l in (text ?? "").Split('\n')) { int i = l.IndexOf('='); if (i <= 0) continue; string k = l.Substring(0, i).Trim(), v = l.Substring(i + 1).Trim(); if (k == "state") u.State = v; else if (k == "version") u.Version = v; }
            return u;
        }
        public Seg Text(string installed)
        {
            switch (State)
            {
                case "ready": return new Seg(Version + " installs when nothing plays", Col.Green);
                case "applying": return new Seg("installing " + Version + "...", Col.Yellow);
                case "failed": return new Seg(Version + " didn't work here, " + installed + " kept", Col.Yellow);
                case "off": return new Seg("updates off", Col.DarkGray);
                case "current": return new Seg("up to date", Col.DarkGray);
                default: return new Seg("", Col.DarkGray);
            }
        }
    }
    public class Diag { public string Sev = "ok", Head = ""; public List<Seg> Notes = new List<Seg>(); public List<Stage> Stages = new List<Stage>(); }

    /// <summary>Everything one frame needs; filled from the machine (Gather) or by the self-test.</summary>
    public class Ctx
    {
        public ShmView Shm; public Snap Au; public KeeperInfo K = new KeeperInfo(); public WebInfo Web;
        public string Mode = "off", Layout = "auto", Version = "", Installed = "", Audiodg = "-";
        public bool AiInstalled;
        public string Seat = "";        // the seat the sound is corrected for
        public bool TvAsleep;           // the TV said so itself (TV Scenes, where installed)
        public bool Suspended;          // Roomfill.ps1 suspend: everything is off on purpose
        public UpdateInfo Update = new UpdateInfo();
        public double Night, Boost;     // tuning.txt, 0..1
        /// <summary>The running plugin was told about night mode / dialogue boost (an older one ignores them).</summary>
        public bool ExtrasReached { get { return Shm == null || !Shm.PluginFresh || (Math.Abs(Shm.Params[10] - Boost) < 0.02 && Math.Abs(Shm.Params[11] - Night) < 0.02); } }
    }

    public class Dashboard
    {
        readonly Dictionary<string, List<float>> hist = new Dictionary<string, List<float>>();
        readonly Dictionary<string, string> seen = new Dictionary<string, string>();
        public readonly List<Tuple<string, string, Col>> Events = new List<Tuple<string, string, Col>>();

        float[] Push(string k, float v, int n)
        {
            List<float> h;
            if (!hist.TryGetValue(k, out h)) hist[k] = h = new List<float>();
            h.Add(v); while (h.Count > n) h.RemoveAt(0);
            return h.ToArray();
        }
        public void AddEvent(string text, Col c)
        {
            if (string.IsNullOrEmpty(text)) return;
            Events.Insert(0, Tuple.Create(DateTime.Now.ToString("HH:mm:ss"), text, c));
            while (Events.Count > 50) Events.RemoveAt(50);
        }
        void Note(string key, string value, string text, Col c)
        {
            string old;
            if (!seen.TryGetValue(key, out old)) { seen[key] = value; return; }
            if (old == value) return;
            seen[key] = value;
            AddEvent(text, c);
        }

        static string Who(List<Session> s) { return string.Join(", ", s.Take(2).Select(x => x.Process).ToArray()); }

        public static Diag Diagnose(Ctx c)
        {
            var d = new Diag();
            var k = c.K; var shm = c.Shm; var au = c.Au;
            Endpoint tgt = au != null ? au.Target : null, def = au != null ? au.Default : null;
            bool tgtOn = (tgt != null && tgt.Active) || k.Present;
            bool defElsewhere = def != null && tgt != null && def.Id != tgt.Id;
            var onTgt = au == null ? new List<Session>() : au.Sessions.Where(s => s.OnTarget && s.Active && s.Process != "system sounds").ToList();
            var elsewhere = au == null ? new List<Session>() : au.Sessions.Where(s => !s.OnTarget && s.Active).ToList();
            bool live = shm != null && shm.PluginFresh;
            int pm = live ? shm.Mode : -1;
            bool aiOn = c.Mode == "ai", sideOk = shm != null && shm.SideFresh;
            string who = Who(onTgt);
            bool paused = defElsewhere && onTgt.Count == 0;      // an app that keeps playing to the TV is still upmixed
            string fmt = live && shm.Channels > 0 ? (shm.Channels == 8 ? "7.1 " : "5.1 ") + (shm.Rate / 1000) + " kHz"
                       : k.Format.Length > 0 ? Regex.Replace(k.Format, @" \(0x[0-9A-Fa-f]+\)", "").Replace(" 48000 Hz", " 48k") : "-";
            bool stereoOut = (live && pm == 4) || Regex.IsMatch(k.Format, @"^(2ch|stereo)");

            Stage apps = onTgt.Count > 0 ? new Stage("APPS", onTgt.Count + " playing", Col.Green) : elsewhere.Count > 0 ? new Stage("APPS", "elsewhere", Col.Yellow) : new Stage("APPS", "silent", Col.DarkGray);
            Stage mix = !tgtOn ? new Stage("WINDOWS MIX", "-", Col.DarkGray) : stereoOut ? new Stage("WINDOWS MIX", "stereo", Col.Yellow) : new Stage("WINDOWS MIX", fmt, Col.Green);
            Stage apo = !k.HookKnown ? new Stage("EQUALIZER APO", "...", Col.DarkGray) : !k.ApoOk ? new Stage("EQUALIZER APO", "missing", Col.Red) : k.Hooked ? new Stage("EQUALIZER APO", "hooked", Col.Green) : new Stage("EQUALIZER APO", "NOT hooked", Col.Red);
            Stage rf;
            switch (pm)
            {
                case 1: rf = new Stage("ROOMFILL", "UPMIX", Col.Green); break;
                case 2: rf = new Stage("ROOMFILL", "pass-thru", Col.Cyan); break;
                case 3: rf = new Stage("ROOMFILL", "idle", Col.DarkGray); break;
                case 4: rf = new Stage("ROOMFILL", "no room", Col.Yellow); break;
                case 0: rf = new Stage("ROOMFILL", "bypass", Col.DarkGray); break;
                default: rf = new Stage("ROOMFILL", c.Mode == "off" ? "bypass" : "asleep", Col.DarkGray); break;
            }
            Stage ai;
            if (c.Mode == "off") ai = new Stage("AI ASSIST", "-", Col.DarkGray);
            else if (!aiOn) ai = new Stage("AI ASSIST", "off", Col.DarkGray);
            else if (!sideOk) ai = new Stage("AI ASSIST", "down", live && pm == 1 ? Col.Red : Col.DarkGray);
            else if (shm.SideState == 1) ai = new Stage("AI ASSIST", "ACTIVE", Col.Green);
            else if (shm.SideState == 2) ai = new Stage("AI ASSIST", "YIELDING", Col.Yellow);
            else if (shm.SideState == 3) ai = new Stage("AI ASSIST", "idle", Col.DarkGray);
            else ai = new Stage("AI ASSIST", "starting", Col.DarkGray);
            Stage tv = tgtOn ? (paused ? new Stage("TV / BAR", "not in use", Col.DarkGray) : defElsewhere ? new Stage("TV / BAR", "not default", Col.Yellow) : new Stage("TV / BAR", "on", Col.Green)) : new Stage("TV / BAR", "off", Col.Red);
            d.Stages.AddRange(new[] { apps, mix, apo, rf, ai, tv });

            if (c.Suspended) { d.Sev = "info"; d.Head = "SUSPENDED  Roomfill is switched off on purpose: Windows plays everything as it is.  [R] resume"; return d; }
            // With the TV off the bar drops out too and Windows is offered stereo: that is no fault, and nothing to repair.
            bool noRoom = !tgtOn || (stereoOut && c.Layout != "stereo" && (!k.HookKnown || k.Hooked));
            if (c.TvAsleep && noRoom && !paused) { d.Sev = "tvoff"; d.Head = "TV OFF   surround comes back when the TV wakes." + (tgtOn && who.Length > 0 ? " " + who + " plays in stereo until then." : ""); }
            else if (!tgtOn) { d.Sev = "stop"; d.Head = "STOPPED  the TV / soundbar is off or unplugged. " + (k.Down ? "" : "The keeper waits and restores surround when it is back."); }
            else if (paused) { d.Sev = "pause"; d.Head = "PAUSED   Windows plays to \"" + def.Name + "\", which Roomfill leaves alone. It carries on when the TV is the output again.  [O] switch back"; }
            else if (k.HookKnown && !k.Hooked) { d.Sev = "halt"; d.Head = "HALTED   the TV output is not hooked into the audio engine.  [R] repair"; }
            else if (stereoOut) { d.Sev = "halt"; d.Head = c.Layout == "stereo" ? "HALTED   layout is set to stereo: nothing to upmix into.  [L] back to surround" : "HALTED   the TV offers stereo only right now (eARC renegotiating?). The keeper switches to surround as soon as it can."; }
            else if (c.Mode == "off") { d.Sev = "info"; d.Head = "ORIGINAL stereo plays on the front speakers only; real 5.1/7.1 still passes through.  [1] upmix"; }
            else if (onTgt.Count > 0 && !live) { d.Sev = "warn"; d.Head = "BYPASSED " + who + " plays but the audio engine is not running Roomfill (exclusive mode / bitstream passthrough? The bar decodes it)."; }
            else if (pm == 2) { d.Head = "REAL SURROUND  " + (who.Length > 0 ? who + " sends " : "") + "real multichannel audio: passed through untouched to " + shm.Channels + " ch.";
                if (c.ExtrasReached && (c.Night > 0 || c.Boost > 0)) { d.Head = d.Head.Replace(" untouched", ""); d.Notes.Add(new Seg("night mode / voices are shaping it: turn both off for the untouched original", Col.Gray)); }
            }
            else if (pm == 1)
            {
                string how = aiOn && sideOk && shm.SideState == 1 ? "AI steering dialogue to the centre"
                           : aiOn && sideOk && shm.SideState == 2 ? "plain DSP while the AI is paused"
                           : aiOn ? "plain DSP (AI not running)" : "plain DSP";
                d.Head = "UPMIXING  stereo" + (who.Length > 0 ? " from " + who : "") + " -> " + shm.Channels + " ch, " + how + ".";
                if (aiOn && !sideOk) { d.Sev = "warn"; d.Notes.Add(new Seg("the AI sidecar is not running: [R] repair, or [A] to stop asking for it", Col.Yellow)); }
                if (aiOn && sideOk && shm.SideState == 2) { d.Sev = "warn"; d.Notes.Add(new Seg("AI paused: PC busy (" + shm.Reason + ") and VLC idle. The DSP upmix carries on.", Col.Yellow)); }
            }
            else { d.Sev = "idle"; d.Head = "READY    nothing playing. " + (aiOn ? "Roomfill and the AI start" : "Roomfill starts") + " with the next sound."; }
            if ((c.Night > 0 || c.Boost > 0) && c.Mode != "off" && c.Mode != "hidden" && !c.ExtrasReached) d.Notes.Add(new Seg("night mode / voices are set but the plugin isn't using them: press the key again; if that doesn't help, [R] repair updates the plugin", Col.Yellow));
            if (live && pm == 1 && aiOn && (shm.Rate < 44000 || shm.Rate > 48100)) d.Notes.Add(new Seg("the TV output runs at " + shm.Rate + " Hz: the AI only works at 48000. Set 48000 Hz in Windows' sound settings", Col.Yellow));
            if (k.Down) d.Notes.Add(k.DownFor < 150 ? new Seg("the keeper stopped: Windows restarts it within a minute", Col.Yellow)
                                                    : new Seg("the keeper is not running and didn't restart: surround won't come back by itself.  [R] repair", Col.Yellow));
            if (elsewhere.Count > 0 && !paused) d.Notes.Add(new Seg("also playing on other outputs: " + string.Join(", ", elsewhere.Select(s => s.Process + " -> " + s.Device).ToArray()), Col.DarkYellow));
            if (live && shm.LimiterDb < -3) d.Notes.Add(new Seg(string.Format(CultureInfo.InvariantCulture, "limiter working hard ({0:0.0} dB): turn the source down a little", shm.LimiterDb), Col.Yellow));
            return d;
        }

        // ---- primitives
        static double Db(double a) { return a <= 1e-6 ? -120.0 : 20 * Math.Log10(a); }
        static string DbText(double a) { double d = Db(a); return d <= -90 ? "  -inf" : string.Format(CultureInfo.InvariantCulture, "{0,6:0.0}", d); }
        static void Meter(Fb f, double rms, double peak, int w)
        {
            int fill = (int)Math.Round(Math.Max(0.0, Math.Min(1.0, (Db(rms) + 60) / 60)) * w);
            double pdb = Db(peak);
            int pk = pdb > -60 ? (int)Math.Floor(Math.Max(0.0, Math.Min(0.999, (pdb + 60) / 60)) * w) : -1;
            int zg = (int)Math.Round(w * 42 / 60.0), zy = (int)Math.Round(w * 54 / 60.0);
            int g = Math.Min(fill, zg), y = Math.Max(0, Math.Min(fill, zy) - zg), r = Math.Max(0, fill - zy);
            f.W(Glyph.Rep(Glyph.Full, g), Col.Green); f.W(Glyph.Rep(Glyph.Full, y), Col.Yellow); f.W(Glyph.Rep(Glyph.Full, r), Col.Red);
            if (pk >= fill) { f.W(Glyph.Rep(Glyph.Light, pk - fill), Col.DarkGray); f.W(Glyph.Peak, pk >= zy ? Col.Red : pk >= zg ? Col.Yellow : Col.Green); f.W(Glyph.Rep(Glyph.Light, w - pk - 1), Col.DarkGray); }
            else f.W(Glyph.Rep(Glyph.Light, w - fill), Col.DarkGray);
        }
        internal static void Frac(Fb f, double v, int w, Col c)
        {
            int n = (int)Math.Round(Math.Max(0.0, Math.Min(1.0, v)) * w);
            f.W(Glyph.Rep(Glyph.Full, n), c); f.W(Glyph.Rep(Glyph.Light, w - n), Col.DarkGray);
        }
        static void Spark(Fb f, float[] h, double lo, double hi, Col c)
        {
            var b = new StringBuilder();
            foreach (float x in h) { int i = (int)Math.Floor((Math.Max(lo, Math.Min(hi, x)) - lo) / (hi - lo + 1e-9) * (Glyph.Spark.Length - 0.001)); b.Append(Glyph.Spark[Math.Max(0, Math.Min(Glyph.Spark.Length - 1, i))]); }
            f.W(b.ToString(), c);
        }
        static void Title(Fb f, string t, int w, string right = "")
        {
            f.W(Glyph.Rep(Glyph.H, 2), Col.DarkGray); f.W(" " + t + " ", Col.Cyan);
            int rest = w - 4 - t.Length - (right.Length > 0 ? right.Length + 2 : 0);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, rest)), Col.DarkGray);
            if (right.Length > 0) f.W(" " + right + " ", Col.DarkGray);
            f.NL();
        }
        internal static List<string> Wrap(string t, int w, int indent)
        {
            var o = new List<string>(); string line = "";
            foreach (string word in t.Split(' '))
            {
                if (line.Length > 0 && line.Length + 1 + word.Length > w) { o.Add(line); line = new string(' ', indent) + word; }
                else line = line.Length > 0 ? line + " " + word : word;
            }
            if (line.Trim().Length > 0) o.Add(line);
            return o;
        }
        static string F(string fmt, params object[] a) { return string.Format(CultureInfo.InvariantCulture, fmt, a); }
        static string Pct(double v) { return F("{0:0}%", 100 * v); }
        static string Dur(double s) { var t = TimeSpan.FromSeconds(s); return t.TotalHours >= 1 ? F("{0}h {1:00}m", (int)t.TotalHours, t.Minutes) : F("{0}m {1:00}s", t.Minutes, t.Seconds); }
        internal static readonly string[] SceneNames = { "speech", "music", "crowd", "nature" };

        /// <summary>Compares with the last look and notes what changed. Not while a blind test runs: it would tell.</summary>
        public void Track(Ctx c)
        {
            var shm = c.Shm; var au = c.Au; var k = c.K; bool live = shm != null && shm.PluginFresh;
            Note("mode", c.Mode, "mode -> " + c.Mode, Col.Cyan);
            string defName = au != null && au.Default != null ? au.Default.Name : "none";
            Note("default", defName, au != null && au.Default != null ? "Windows output -> " + defName : "no Windows output", Col.Yellow);
            Note("format", k.Format, k.Format.Length > 0 ? "TV format -> " + k.Format : "TV gone", Col.Cyan);
            int pmv = live ? shm.Mode : -1;
            Note("pm", pmv.ToString(), pmv == 1 ? "upmixing" : pmv == 2 ? "real surround: passing through" : pmv == 3 ? "plugin idle" : pmv == 4 ? "output is stereo" : pmv == 0 ? "plugin disabled" : "plugin asleep", Col.Gray);
            if (shm != null && shm.SideFresh)
            {
                Note("side", shm.SideState.ToString(), shm.SideState == 1 ? "AI active" : shm.SideState == 2 ? "AI yielding: " + shm.Reason : shm.SideState == 3 ? "AI idle" : "", shm.SideState == 2 ? Col.Yellow : Col.Gray);
                string sc = shm.SceneId >= 1 && shm.SceneId <= 4 ? SceneNames[shm.SceneId - 1] : "none";
                Note("scene", sc, "scene -> " + sc, Col.Magenta);
            }
            if (au != null) foreach (var s in au.Sessions) if (s.Process != "system sounds") Note("sess" + s.Pid, s.Active.ToString(), s.Active ? s.Process + " started playing" : s.Process + " stopped", Col.DarkCyan);
        }

        /// <summary>The state as text (--once).</summary>
        public List<List<Seg>> Build(Ctx c, int W, int maxEvents)
        {
            var d = Diagnose(c);
            var shm = c.Shm; var au = c.Au; var k = c.K;
            bool live = shm != null && shm.PluginFresh;

            var f = new Fb();
            // header
            var sev = new Dictionary<string, Tuple<string, Col>> {
                { "ok", Tuple.Create("LIVE", Col.Green) }, { "info", Tuple.Create("LIVE", Col.Cyan) }, { "warn", Tuple.Create("CHECK", Col.Yellow) },
                { "halt", Tuple.Create("HALTED", Col.Red) }, { "stop", Tuple.Create("STOPPED", Col.Red) }, { "pause", Tuple.Create("PAUSED", Col.Yellow) }, { "idle", Tuple.Create("READY", Col.DarkGray) }, { "tvoff", Tuple.Create("TV OFF", Col.DarkGray) } }[d.Sev];
            string title = " ROOMFILL " + c.Version + " ", now = DateTime.Now.ToString("HH:mm:ss");
            string upd = c.Installed.Length > 0 && c.Version.Length > 0 && c.Installed != c.Version ? " script " + c.Version + ", installed " + c.Installed + ": [R] updates " : "";
            int rightLen = 3 + sev.Item1.Length + 2 + now.Length + 1;
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan); if (upd.Length > 0) f.W(upd, Col.Yellow);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length - upd.Length - rightLen)), Col.DarkGray);
            f.W(" " + Glyph.On + " ", sev.Item2); f.W(sev.Item1 + "  " + now + " ", Col.White); f.W(Glyph.TR, Col.DarkGray); f.NL();
            bool up = c.Mode != "off";
            f.W(Glyph.V + " ", Col.DarkGray); f.W(" MODE ", Col.DarkGray);
            if (up) f.W(" " + Glyph.Arrow + " SURROUND UPMIX ", Col.UpOn); else f.W(" " + Glyph.Off + " surround upmix ", Col.DarkGray);
            f.W(up ? (c.Mode == "ai" ? " + AI " : c.Mode == "dsp" ? " no AI " : " " + c.Mode + " ") : "", Col.DarkGreen);
            f.W("   ");
            if (!up) f.W(" " + Glyph.Arrow + " ORIGINAL STEREO ", Col.UpOn); else f.W(" " + Glyph.Off + " original stereo ", Col.DarkGray);
            string lay = "layout " + c.Layout + (k.Format.Length > 0 ? " -> " + k.Format.Replace(" 48000 Hz", "") : "");
            f.Pad(W - 1 - f.CurLen - lay.Length - 2); f.W(lay, Col.DarkCyan); f.W(" " + Glyph.V, Col.DarkGray); f.NL();
            f.W(Glyph.BL + Glyph.Rep(Glyph.H, W - 2) + Glyph.BR, Col.DarkGray); f.NL();

            // signal path + diagnosis
            int cell = Math.Max(12, (W - 2) / 6);
            f.W(" ");
            for (int i = 0; i < d.Stages.Count; i++)
            {
                f.W(d.Stages[i].Label, Col.White);
                if (i < d.Stages.Count - 1) f.W(" " + Glyph.Rep(Glyph.H, Math.Max(1, cell - d.Stages[i].Label.Length - 3)) + Glyph.Arrow + " ", Col.DarkGray);
            }
            f.NL(); f.W(" ");
            foreach (var s in d.Stages) { string t = Glyph.On + " " + s.Text; if (t.Length > cell - 1) t = t.Substring(0, cell - 1); f.W(t, s.C); f.Pad(cell - t.Length); }
            f.NL();
            Col hc = d.Sev == "ok" ? Col.Green : d.Sev == "info" ? Col.Cyan : d.Sev == "warn" ? Col.Yellow : d.Sev == "idle" || d.Sev == "tvoff" ? Col.DarkGray : Col.Red;
            foreach (string l in Wrap(d.Head, W - 2, 10)) { f.W(" "); f.W(l, hc); f.NL(); }
            foreach (var n in d.Notes) { string pre = "   " + Glyph.Warn + " "; foreach (string l in Wrap(n.T, W - 6, 0)) { f.W(pre, n.C); f.W(l, n.C); f.NL(); pre = "     "; } }
            f.NL();

            // two columns
            int lw = Math.Min(54, (int)(W * 0.46)), rw = W - lw - 3, mw = Math.Max(10, lw - 23), fw = 10, sn = Math.Max(6, rw - 40);
            var L = new Fb();
            Title(L, "LEVELS", lw, live ? "dBFS, from the plugin" : au != null && au.TargetPeaks.Length > 0 ? "peaks, from Windows" : "");
            if (live)
            {
                for (int i = 0; i < 2; i++) { L.W(i == 0 ? "  in  " : "      ", Col.DarkGray); L.W(i == 0 ? "L   " : "R   "); Meter(L, shm.InRms[i], shm.InPeak[i], mw); L.W(" " + DbText(shm.InRms[i])); L.NL(); }
                string[] names = shm.Channels == 8 ? new[] { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" } : new[] { "FL", "FR", "C", "LFE", "SL", "SR" };
                for (int i = 0; i < names.Length; i++)
                {
                    L.W(i == 0 ? "  out " : "      ", Col.DarkGray); L.W(names[i].PadRight(4), i == 2 ? Col.White : i >= 4 ? Col.Cyan : Col.Gray);
                    Meter(L, shm.OutRms[i], shm.OutPeak[i], mw); L.W(" " + DbText(shm.OutRms[i])); L.NL();
                }
            }
            else if (au != null && au.TargetPeaks.Length > 0)
            {
                string[] names = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
                for (int i = 0; i < au.TargetPeaks.Length; i++) { L.W(i == 0 ? "  out " : "      ", Col.DarkGray); L.W(names[i].PadRight(4)); Meter(L, au.TargetPeaks[i], au.TargetPeaks[i], mw); L.W(" " + DbText(au.TargetPeaks[i])); L.NL(); }
            }
            else { L.W("  no signal: nothing reaches the TV", Col.DarkGray); L.NL(); }
            L.NL();
            Title(L, "SOURCES", lw);
            var srcs = au == null ? new List<Session>() : au.Sessions.Where(s => s.Process != "system sounds" || s.Active).OrderBy(s => s.Active ? 0 : 1).ThenBy(s => -s.Peak).Take(5).ToList();
            if (srcs.Count == 0) { L.W("  no app has audio open", Col.DarkGray); L.NL(); }
            foreach (var s in srcs)
            {
                string nm = s.Process.Length > 14 ? s.Process.Substring(0, 14) : s.Process;
                L.W(s.Active ? "  " + Glyph.Arrow + " " : "    ", s.Active ? Col.Green : Col.DarkGray);
                L.W(nm.PadRight(15), s.Active ? Col.White : Col.DarkGray);
                int sw = Math.Max(6, lw - 34 - (s.OnTarget ? 0 : 13));
                if (s.Active) { Meter(L, s.Peak, s.Peak, sw); L.W(" " + DbText(s.Peak)); } else L.W("paused", Col.DarkGray);
                if (!s.OnTarget) L.W(" other output", Col.Yellow);
                L.NL();
            }

            var R = new Fb();
            Title(R, "UPMIX", rw, live ? F("limiter {0:0.0} dB", shm.LimiterDb) : "");
            if (live)
            {
                var hw = Push("corr", shm.Corr, sn); var hcn = Push("centre", shm.CentreShare, sn); var hr = Push("rear", shm.RearShare, sn);
                R.W("  width       ", Col.DarkGray); Frac(R, Math.Max(0.0, Math.Min(1.0, 1 - shm.Corr)), fw, Col.Blue); R.W(F(" corr {0,5:0.00} ", shm.Corr)); Spark(R, hw, -1, 1, Col.DarkBlue); R.NL();
                R.W("  to centre   ", Col.DarkGray); Frac(R, shm.CentreShare, fw, Col.White); R.W(" " + Pct(shm.CentreShare).PadLeft(10) + " "); Spark(R, hcn, 0, 1, Col.Gray); R.NL();
                R.W("  to rears    ", Col.DarkGray); Frac(R, shm.RearShare, fw, Col.Cyan); R.W(" " + Pct(shm.RearShare).PadLeft(10) + " "); Spark(R, hr, 0, 0.6, Col.DarkCyan); R.NL();
                float[] p = shm.Params, a = shm.Applied;
                R.W("  dials       ", Col.DarkGray); R.W(F("centre {0:0.00}  rears {1:0.00}  lock {2:0.00}", p[2] + a[0], p[3] + a[1], p[4] + a[2]), Col.White); R.NL();
                if (c.Mode == "ai") { R.W("  by scene    ", Col.DarkGray); R.W(F("       {0,5:+0.00;-0.00; 0.00}        {1,5:+0.00;-0.00; 0.00}       {2,5:+0.00;-0.00; 0.00}", a[0], a[1], a[2]), Col.Magenta); R.NL(); }
                if (c.ExtrasReached && c.Mode != "off")
                {
                    bool acts = shm.Mode == 1 || shm.Mode == 2;
                    if (c.Night > 0) { R.W("  night mode  ", Col.DarkGray); Frac(R, acts ? -shm.NightDb / 24 : 0, fw, Col.Yellow); R.W(acts && shm.NightDb < -0.5 ? F(" holding back {0:0.0} dB", -shm.NightDb) : " on, nothing too loud"); R.NL(); }
                    if (c.Boost > 0)
                    {
                        bool noAi = shm.Mode == 1 && (c.Mode != "ai" || shm.NnWeight < 0.3);      // stereo needs the AI to find the voices
                        R.W("  voices      ", Col.DarkGray); R.W(F("+{0:0.#} dB over the rest", 6 * c.Boost), Col.White); if (noAi) R.W("  (waits for the AI)", Col.Yellow); R.NL();
                    }
                }
                R.W("  upmixed     ", Col.DarkGray); R.W(Dur(shm.Hops / 100.0) + " so far, " + Pct(shm.MixW) + " wet", Col.DarkGray); R.NL();
            }
            else { R.W(c.Mode == "off" ? "  off: stereo stays stereo" : "  waiting for sound", Col.DarkGray); R.NL(); }
            R.NL();
            Title(R, "AI", rw, "DeepFilterNet3 + YAMNet");
            if (!c.AiInstalled) { R.W("  not installed (reinstall without -NoAI)", Col.DarkGray); R.NL(); }
            else if (c.Mode != "ai") { R.W("  off in this mode  [A] turns it on", Col.DarkGray); R.NL(); }
            else if (shm == null || !shm.SideFresh) { R.W(live ? "  sidecar NOT running" : "  waiting for sound", live ? Col.Red : Col.DarkGray); R.NL(); }
            else
            {
                string[] st = { "starting", "ACTIVE", "YIELDING", "idle" };
                Col[] sc = { Col.DarkGray, Col.Green, Col.Yellow, Col.DarkGray };
                int ss = Math.Max(0, Math.Min(3, shm.SideState));
                R.W("  state       ", Col.DarkGray); R.W(Glyph.On + " " + st[ss], sc[ss]); R.W("  on " + ((shm.Flags & 8) != 0 ? "GPU (DirectML)" : "CPU")); R.NL();
                if (ss == 2) { R.W("  paused for  ", Col.DarkGray); R.W(shm.Reason, Col.Yellow); R.NL(); }
                if (ss == 1)
                {
                    float dv = live ? shm.Dialogue : 0f;
                    var hd = Push("dlg", dv, sn); var hi = Push("infer", shm.InferMs, sn);
                    R.W("  dialogue    ", Col.DarkGray); Frac(R, dv, fw, Col.Green); R.W(" " + Pct(dv).PadLeft(10) + " "); Spark(R, hd, 0, 1, Col.DarkGreen); R.NL();
                    R.W("  inference   ", Col.DarkGray); R.W(F("{0,5:0.0} ms", shm.InferMs), Col.White); R.W(F(" w {0:0.00} age {1,2:0} ", shm.NnWeight, shm.MaskAge), Col.DarkGray); Spark(R, hi, 0, 40, Col.DarkCyan); R.NL();
                }
                if ((shm.Flags & 32) != 0)
                {
                    for (int i = 0; i < 4; i += 2)
                    {
                        R.W(i == 0 ? "  scene       " : "              ", Col.DarkGray);
                        for (int j = i; j < i + 2; j++)
                        {
                            bool on = shm.SceneId == j + 1;
                            R.W(SceneNames[j].PadRight(7), on ? Col.Magenta : Col.DarkGray); Frac(R, shm.Score[j], 6, on ? Col.Magenta : Col.DarkMagenta); R.W(F(" {0:0.00} ", shm.Score[j]), on ? Col.White : Col.DarkGray);
                        }
                        R.NL();
                    }
                }
                else { R.W("  scene       classifier not loaded", Col.DarkGray); R.NL(); }
            }

            int rows = Math.Max(L.Lines.Count, R.Lines.Count);
            for (int i = 0; i < rows; i++)
            {
                var ln = new List<Seg>();
                if (i < L.Lines.Count) ln.AddRange(L.Lines[i]);
                int pad = lw - Fb.Len(ln); if (pad > 0) ln.Add(new Seg(new string(' ', pad), Col.Gray));
                ln.Add(new Seg("   ", Col.Gray));
                if (i < R.Lines.Count) ln.AddRange(R.Lines[i]);
                f.Lines.Add(ln);
            }
            f.NL();

            // resources
            Title(f, "RESOURCES", W);
            if (shm != null && shm.TeleFresh)
            {
                var hcpu = Push("cpu", shm.CpuOther, 16); var hg = Push("gpu", shm.Gpu, 16);
                f.W("  AI process  ", Col.DarkGray); f.W(F("CPU {0,4:0.0}%   RAM {1,4:0} MB   GPU time {2,4:0.0}%", shm.OwnCpu, shm.OwnMb, shm.Duty), Col.White);
                f.W("      audio engine CPU " + c.Audiodg, Col.DarkGray); f.NL();
                f.W("  this PC     ", Col.DarkGray); f.W(F("CPU {0,4:0}% ", shm.CpuOther)); Spark(f, hcpu, 0, 100, Col.DarkGray);
                f.W(F("   GPU {0} ", shm.Gpu < 0 ? "  -" : F("{0,3:0}%", shm.Gpu))); Spark(f, hg, 0, 100, Col.DarkGray);
                if (shm.VramTot > 0) f.W(F("   VRAM {0:0.0}/{1:0.0} GB", shm.Vram / 1024, shm.VramTot / 1024));
                if (shm.Temp > 0) f.W(F("   {0:0} C", shm.Temp), shm.Temp > 80 ? Col.Yellow : Col.Gray);
                f.NL();
                var fl = new List<string>();
                if ((shm.Flags & 1) != 0) fl.Add("VLC playing: the AI never yields");
                if ((shm.Flags & 2) != 0) fl.Add("Steam game running");
                if ((shm.Flags & 4) != 0) fl.Add("fullscreen app");
                f.W("  yield guard ", Col.DarkGray);
                if (shm.SideState == 2) f.W("YIELDING to " + shm.Reason, Col.Yellow); else f.W("armed: backs off above 85% CPU / 75% GPU, or for games, unless VLC plays", Col.DarkGray);
                if (fl.Count > 0) f.W("   " + string.Join(", ", fl.ToArray()), Col.DarkCyan);
                f.NL();
            }
            else
            {
                f.W("  AI process  ", Col.DarkGray); f.W(c.Mode == "ai" ? "not reporting (it reports once the plugin has run)" : "not used in this mode", Col.DarkGray);
                f.W("      audio engine CPU " + c.Audiodg, Col.DarkGray); f.NL();
            }
            if (c.Web != null && c.Web.Running)
            {
                f.W("  companion   ", Col.DarkGray);
                if (c.Web.LocalhostOnly)
                {
                    f.W(Glyph.Warn + " localhost:" + c.Web.Port + " only (missing URL ACL: [F] fix firewall/ACL)", Col.Yellow);
                }
                else
                {
                    f.W("web ", Col.DarkGray); f.W(Glyph.On + " on ", Col.Green); f.W(c.Web.Host + ":" + c.Web.Port, Col.White);
                    if (c.Web.Net != null && c.Web.Net.Checked && !c.Web.Net.OkForLan)
                        f.W("  " + Glyph.Warn + " firewall blocked ([F] fix)", Col.Yellow);
                    else if (c.Web.ConnectedPhones > 0)
                        f.W("  " + c.Web.ConnectedPhones + " phone" + (c.Web.ConnectedPhones == 1 ? "" : "s") + " connected (last " + c.Web.LastSeenSec + " s ago)", Col.Cyan);
                    else
                        f.W("  no phone connected  [P] QR", Col.DarkGray);
                }
                f.NL();
            }
            if (maxEvents > 0)
            {
                f.NL();
                Title(f, "EVENTS", W);
                if (Events.Count == 0) { f.W("  (changes appear here as they happen)", Col.DarkGray); f.NL(); }
                for (int i = 0; i < Math.Min(maxEvents, Events.Count); i++) { f.W("  " + Events[i].Item1 + "  ", Col.DarkGray); f.W(Events[i].Item2, Events[i].Item3); f.NL(); }
            }

            return f.Lines;
        }

    }
}
