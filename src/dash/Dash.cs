// RoomfillDash: the live dashboard of Roomfill. Built at install by Roomfill.ps1 with the stock .NET Framework
// compiler (C# 5), next to RoomfillKeeper.exe. Reads the plugin/sidecar shared memory, Core Audio (default output,
// apps playing, endpoint peaks) and the keeper's status; mode and layout changes go through Roomfill.ps1.
//
//   RoomfillDash.exe [--version x] [--script Roomfill.ps1]   live, 4 frames a second
//   RoomfillDash.exe --once                                  one frame, plain text
//   RoomfillDash.exe --selftest                              diagnosis checks for mocked situations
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
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out int m);
        [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, int m);
        [DllImport("kernel32.dll")] public static extern ulong GetTickCount64();

        /// <summary>Turns on VT escape processing for stdout (Windows 10+). False: plain console only.</summary>
        public static bool EnableVt()
        {
            IntPtr h = GetStdHandle(-11);
            int m;
            if (!GetConsoleMode(h, out m)) return false;
            if ((m & 4) != 0) return true;
            return SetConsoleMode(h, m | 4);
        }

        /// <summary>Windows' quick edit off: a click in the window would start selecting text, and the program stands still
        /// until Esc. Marking still works from the window's menu (Edit, Mark). 0x10: mouse events, for the buttons.</summary>
        public static int NoSelect(int mode) { return (mode & ~0x40) | 0x90; }
        /// <summary>Applies it to this console. Returns the old mode for RestoreInput, or -1.</summary>
        public static int StopSelecting()
        {
            IntPtr h = GetStdHandle(-10);
            int m;
            return GetConsoleMode(h, out m) && SetConsoleMode(h, NoSelect(m)) ? m : -1;
        }
        public static void RestoreInput(int mode) { if (mode >= 0) SetConsoleMode(GetStdHandle(-10), mode | 0x80); }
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
            nextLook = DateTime.Now.AddSeconds(3);
            bool found = false; int own = -1; try { if (proc != null) own = proc.Id; } catch { }
            foreach (var p in Process.GetProcessesByName("RoomfillKeeper")) { try { if (p.SessionId == 0 && p.Id != own) found = true; } catch { found = true; } finally { p.Dispose(); } }
            Looks++; if (found || missed == 0) downSince = DateTime.Now;
            missed = found ? 0 : missed + 1; Down = missed >= 2; DownFor = (DateTime.Now - downSince).TotalSeconds;
        }
        Process proc; DateTime next = DateTime.MinValue;
        public string Exe;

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
                next = DateTime.Now.AddSeconds(3);
                return;
            }
            if (DateTime.Now < next) return;
            var psi = new ProcessStartInfo(Exe, "--status") { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
            try { proc = Process.Start(psi); } catch { next = DateTime.Now.AddSeconds(10); }
        }
        public void Soon() { if (proc == null) next = DateTime.Now.AddSeconds(1.5); }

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
    public enum Col { DarkGray, Gray, White, Red, Green, DarkGreen, Yellow, DarkYellow, Cyan, DarkCyan, Blue, DarkBlue, Magenta, DarkMagenta, UpOn, Qr }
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
            while (Events.Count > 5) Events.RemoveAt(5);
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

        public List<List<Seg>> Build(Ctx c, string msg, int W, int maxEvents)
        {
            var d = Diagnose(c);
            var shm = c.Shm; var au = c.Au; var k = c.K;
            bool live = shm != null && shm.PluginFresh;

            // events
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

            // keys
            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" MODES  ", Col.DarkGray);
            foreach (var kk in new[] { new[] { "1", "surround upmix" }, new[] { "2", "original stereo" }, new[] { "Space", "switch" }, new[] { "A", "AI on/off" }, new[] { "N", "night" }, new[] { "V", "voices" } }) { f.W("[" + kk[0] + "]", Col.Cyan); f.W(" " + kk[1] + "  "); }
            f.NL();
            f.W(" ROOM   ", Col.DarkGray);
            foreach (var kk in new[] { new[] { "M", "room check" }, new[] { "C", "seat: " + (c.Seat.Length > 0 ? c.Seat : "off") }, new[] { "T", "speakers" }, new[] { "D", "dialogue" }, new[] { "B", "blind A/B" }, new[] { "F", "firewall" } }) { f.W("[" + kk[0] + "]", Col.Cyan); f.W(" " + kk[1] + "  "); }
            f.NL();
            f.W(" TOOLS  ", Col.DarkGray);
            bool webOn = c.Web != null && c.Web.Running;
            foreach (var kk in new[] { new[] { "L", c.Layout == "stereo" ? "surround" : "stereo" }, new[] { "O", "TV" }, new[] { "E", "tuning" }, new[] { "G", "logs" }, new[] { "W", webOn ? "web off" : "web" }, new[] { "P", "phone" }, new[] { "Q", "quit" } }) { f.W("[" + kk[0] + "]", Col.Cyan); f.W(" " + kk[1] + "  "); }
            f.NL();
            f.W(" CARE   ", Col.DarkGray);
            f.W("[R]", Col.Cyan); f.W(c.Suspended ? " resume  " : " repair  ");
            if (!c.Suspended) { f.W("[S]", Col.Cyan); f.W(" suspend  "); }
            if (c.Update.Ready) { f.W("[U]", Col.Cyan); f.W(" update now  "); }
            var ut = c.Update.Text(c.Installed); f.W(ut.T, ut.C);
            f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }

        static string Cut(string s, int n) { return s.Length <= n ? s : s.Substring(0, Math.Max(0, n - 3)) + "..."; }

        static void SpkBox(Fb f, string name, SpeakerTestSnapshot st)
        {
            string res = "";
            if (st != null && st.Results != null)
            {
                var found = st.Results.FirstOrDefault(r => r.Expected == name);
                if (found != null) res = found.Result;
            }
            bool isCur = st != null && st.Active && st.Current == name;
            string tag = isCur ? (st.Playing ? " >" + name + "< " : " [" + name + "] ") : ("  " + name + "  ");
            Col col = isCur ? Col.UpOn : res == "ok" ? Col.Green : res == "wrong" ? Col.Yellow : res == "silent" ? Col.Red : Col.DarkGray;
            f.W(tag.PadRight(7), col);
        }

        static void DrawRoomDiagram(Fb f, SpeakerTestSnapshot st, int W)
        {
            bool is71 = st != null && st.LayoutCh == 8;
            int bw = 45;
            int pad = Math.Max(2, (W - bw) / 2);

            f.Pad(pad); f.W(Glyph.TL + Glyph.Rep(Glyph.H, bw - 2) + Glyph.TR, Col.DarkGray); f.NL();
            // front row: FL  C  FR
            f.Pad(pad); f.W(Glyph.V + "      ", Col.DarkGray);
            SpkBox(f, "FL", st); f.W("     "); SpkBox(f, "C", st); f.W("     "); SpkBox(f, "FR", st);
            f.W("      " + Glyph.V, Col.DarkGray); f.NL();
            // sub row: LFE
            f.Pad(pad); f.W(Glyph.V + "                  ", Col.DarkGray);
            SpkBox(f, "LFE", st);
            f.W("                  " + Glyph.V, Col.DarkGray); f.NL();
            // spacer
            f.Pad(pad); f.W(Glyph.V + new string(' ', bw - 2) + Glyph.V, Col.DarkGray); f.NL();
            if (is71)
            {
                // middle row: SL  (you)  SR
                f.Pad(pad); f.W(Glyph.V + "  ", Col.DarkGray);
                SpkBox(f, "SL", st); f.W("         ( you )         ", Col.White); SpkBox(f, "SR", st);
                f.W("  " + Glyph.V, Col.DarkGray); f.NL();
                f.Pad(pad); f.W(Glyph.V + new string(' ', bw - 2) + Glyph.V, Col.DarkGray); f.NL();
                // back row: BL  BR
                f.Pad(pad); f.W(Glyph.V + "        ", Col.DarkGray);
                SpkBox(f, "BL", st); f.W("             "); SpkBox(f, "BR", st);
                f.W("        " + Glyph.V, Col.DarkGray); f.NL();
            }
            else
            {
                // listener row
                f.Pad(pad); f.W(Glyph.V + "                  ( you )                  " + Glyph.V, Col.White); f.NL();
                f.Pad(pad); f.W(Glyph.V + new string(' ', bw - 2) + Glyph.V, Col.DarkGray); f.NL();
                // rear row: SL  SR
                f.Pad(pad); f.W(Glyph.V + "        ", Col.DarkGray);
                SpkBox(f, "SL", st); f.W("             "); SpkBox(f, "SR", st);
                f.W("        " + Glyph.V, Col.DarkGray); f.NL();
            }
            f.Pad(pad); f.W(Glyph.BL + Glyph.Rep(Glyph.H, bw - 2) + Glyph.BR, Col.DarkGray); f.NL();
        }

        public static List<SpeakerChannel> PickCandidates(SpeakerTestSnapshot st)
        {
            if (st == null || st.Channels == null) return new List<SpeakerChannel>();
            return st.Channels.Where(ch => ch.Name != st.Current).ToList();
        }

        public static List<List<Seg>> BuildSpeakerTest(SpeakerTestSnapshot st, bool picking, int pickIdx, bool webOn, string version, string msg, int W)
        {
            var f = new Fb();
            if (st == null) st = new SpeakerTestSnapshot();
            string phase = st.Phase ?? "idle";
            Col pcol = phase == "playing" || phase == "done" ? Col.Green : phase == "waiting" ? Col.Cyan : phase == "starting" ? Col.Yellow : phase == "aborted" ? Col.Yellow : phase == "error" ? Col.Red : Col.DarkGray;
            string title = " ROOMFILL " + (version ?? "") + "  SPEAKER TEST ";
            string now = DateTime.Now.ToString("HH:mm:ss");
            string ptxt = phase.ToUpperInvariant();
            int rightLen = 3 + ptxt.Length + 2 + now.Length + 1;
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length - rightLen)), Col.DarkGray);
            f.W(" " + Glyph.On + " ", pcol); f.W(ptxt + "  " + now + " ", Col.White); f.W(Glyph.TR, Col.DarkGray); f.NL();
            f.NL();

            if (phase == "idle" || phase == "error")
            {
                if (!string.IsNullOrEmpty(st.Error))
                {
                    foreach (string l in Wrap("ERROR: " + st.Error, W - 4, 7)) { f.W("  " + l, Col.Red); f.NL(); }
                    f.NL();
                }
                f.W("  Plays pink noise at -30 dBFS RMS (LFE: 30-120 Hz), 2.0 s per speaker + 0.5 s gap.", Col.White); f.NL();
                f.W("  Switches Roomfill to off first so upmixing won't redistribute tones, then restores it.", Col.DarkGray); f.NL();
                f.NL();
                Title(f, "PREFLIGHT CHECKS", W);
                if (st.PreflightOk)
                {
                    f.W("  " + Glyph.On + " Ready: TV is default output, 5.1/7.1 layout, no active app audio.", Col.Green); f.NL();
                }
                else
                {
                    foreach (string iss in st.PreflightIssues)
                    {
                        foreach (string l in Wrap(Glyph.Warn + " " + iss, W - 4, 2)) { f.W("  " + l, Col.Yellow); f.NL(); }
                    }
                }
                f.NL();
                DrawRoomDiagram(f, st, W);
                f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                f.W(" ", Col.DarkGray); f.W("[Enter]", Col.Cyan); f.W(" start test   ");
                if (webOn) { f.W("[P]", Col.Cyan); f.W(" phone QR   "); }
                f.W("[Esc]/[Q]", Col.Cyan); f.W(" back to dashboard"); f.NL();
                if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
                return f.Lines;
            }

            if (phase == "starting")
            {
                f.W("  Switching Roomfill to off before playing test tones...", Col.Yellow); f.NL();
                f.W("  (Previous mode: " + st.PrevMode + ", restored when finished or aborted.)", Col.DarkGray); f.NL();
                f.NL();
                DrawRoomDiagram(f, st, W);
                f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                f.W(" ", Col.DarkGray); f.W("[Esc]", Col.Cyan); f.W(" abort"); f.NL();
                if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
                return f.Lines;
            }

            if (phase == "playing" || phase == "waiting")
            {
                // progress strip
                f.W("  Step " + (st.Index + 1) + "/" + st.Total + "   ", Col.White);
                for (int i = 0; i < st.Channels.Count; i++)
                {
                    string nm = st.Channels[i].Name;
                    if (i == st.Index) f.W("[" + Glyph.Arrow + nm + "] ", Col.Cyan);
                    else if (i < st.Results.Count)
                    {
                        string res = st.Results[i].Result;
                        f.W("[" + nm + ":" + (res == "ok" ? "ok" : res == "wrong" ? "!" : "-") + "] ", res == "ok" ? Col.Green : res == "wrong" ? Col.Yellow : Col.Red);
                    }
                    else f.W("[" + nm + "] ", Col.DarkGray);
                }
                f.NL();
                f.NL();
                DrawRoomDiagram(f, st, W);
                f.NL();
                string big = (st.CurrentLabel ?? st.Current).ToUpperInvariant() + "  (" + st.Current + ")";
                int bpad = Math.Max(2, (W - big.Length) / 2);
                f.Pad(bpad); f.W(big, st.Playing ? Col.Green : Col.White); f.NL();
                string sub = st.Playing ? "Playing -30 dBFS pink noise (2.0 s)..." : "Did you hear it from the right place?";
                int spad = Math.Max(2, (W - sub.Length) / 2);
                f.Pad(spad); f.W(sub, st.Playing ? Col.Yellow : Col.Cyan); f.NL();
                f.NL();

                if (picking)
                {
                    var cands = PickCandidates(st);
                    f.W("  Where did you actually hear " + st.Current + "?  ", Col.Yellow);
                    f.NL(); f.W("  ");
                    for (int i = 0; i < cands.Count; i++)
                    {
                        bool sel = i == pickIdx;
                        string lbl = " " + (i + 1) + ":" + cands[i].Name + " ";
                        f.W(lbl, sel ? Col.UpOn : Col.White);
                        f.W(" ");
                    }
                    f.NL();
                }
                else if (webOn)
                {
                    f.W("  Phone companion can answer too (same step stays in sync).  [P] QR", Col.DarkGray); f.NL();
                }
                f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                if (picking)
                {
                    f.W(" ", Col.DarkGray); f.W("[Left/Right or 1-7]", Col.Cyan); f.W(" select   "); f.W("[Enter]", Col.Cyan); f.W(" confirm   "); f.W("[Esc]/[X]", Col.Cyan); f.W(" cancel"); f.NL();
                }
                else
                {
                    f.W(" ", Col.DarkGray); f.W("[Enter]", Col.Cyan); f.W(" heard it there   "); f.W("[X]", Col.Cyan); f.W(" wrong place   ");
                    f.W("[S]", Col.Cyan); f.W(" silent   "); f.W("[R]", Col.Cyan); f.W(" repeat   "); f.W("[Esc]", Col.Cyan); f.W(" abort"); f.NL();
                }
                if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
                return f.Lines;
            }

            // done or aborted
            DrawRoomDiagram(f, st, W);
            f.NL();
            string headline = phase == "aborted" ? "TEST ABORTED" : (st.Summary.Length > 0 ? st.Summary : "TEST COMPLETE");
            foreach (string l in Wrap(headline, W - 4, 2)) { f.W("  " + l, phase == "aborted" ? Col.Yellow : st.Results.All(r => r.Result == "ok") && st.Results.Count > 0 ? Col.Green : Col.Yellow); f.NL(); }
            if (st.PrevMode != "off")
                f.W("  Previous mode (" + st.PrevMode + "): " + (st.ModeRestored ? "restored." : "restoring..."), Col.DarkCyan); f.NL();
            f.NL();
            if (st.Results.Count > 0)
            {
                Title(f, "RESULTS", W);
                foreach (var r in st.Results)
                {
                    Col rc = r.Result == "ok" ? Col.Green : r.Result == "wrong" ? Col.Yellow : Col.Red;
                    string line = r.Expected.PadRight(4) + " " + r.Result + (r.Result == "wrong" ? " -> heard at " + r.HeardAt : "");
                    f.W("  " + line, rc); f.W("  (" + r.By + " " + r.At + ")", Col.DarkGray); f.NL();
                }
                f.NL();
            }
            if (st.Fixes.Count > 0)
            {
                Title(f, "SUGGESTED FIXES", W);
                foreach (string fx in st.Fixes)
                {
                    foreach (string l in Wrap("- " + fx, W - 4, 2)) { f.W("  " + l, Col.Yellow); f.NL(); }
                }
                f.NL();
            }
            if (!string.IsNullOrEmpty(st.ReportPath))
            {
                f.W("  Saved: " + st.ReportPath, Col.DarkGray); f.NL();
            }
            f.NL();
            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" ", Col.DarkGray); f.W("[R]/[Enter]", Col.Cyan); f.W(" run again   ");
            if (webOn) { f.W("[P]", Col.Cyan); f.W(" phone QR   "); }
            f.W("[Esc]/[Q]/[T]", Col.Cyan); f.W(" back to dashboard"); f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }

        /// <summary>The room with what the correction does to each speaker: how much quieter, how much later.</summary>
        public static void SeatMap(Fb f, RoomAnalysis a, string who, int W)
        {
            const int cw = 13, iw = 53; int pad = Math.Max(2, (W - iw - 2) / 2);
            Action<string[]> row = delegate(string[] names)
            {
                int gap = (iw - names.Length * cw) / (names.Length + 1);
                for (int k = 0; k < 3; k++)
                {
                    f.Pad(pad); f.W(Glyph.V, Col.DarkGray); int used = 0;
                    foreach (string n in names)
                    {
                        var c = a.Channels.FirstOrDefault(x => x.Name == n);
                        bool you = n == "you", still = c == null || (k == 1 ? c.TrimDb > -0.05 : c.DelayMs < 0.05);
                        string t = you ? (k == 0 ? who : "") : c == null ? "" : k == 0 ? (n == "LFE" ? "SUB" : n) : k == 1 ? (still ? "0 dB" : F("{0:0.0} dB", c.TrimDb)) : (still ? "0 ms" : F("+{0:0.0} ms", c.DelayMs));
                        int w = you ? cw + 4 : cw, l = Math.Max(0, (w - t.Length) / 2), g = you ? gap - 2 : gap;
                        if (used > 0 && names[Array.IndexOf(names, n) - 1] == "you") g = gap - 2;
                        f.Pad(g + l); f.W(t, you ? Col.White : k == 0 ? Col.Cyan : still ? Col.DarkGray : k == 1 ? Col.Yellow : Col.Green); f.Pad(Math.Max(0, w - l - t.Length));
                        used += g + w;
                    }
                    f.Pad(Math.Max(0, iw - used)); f.W(Glyph.V, Col.DarkGray); f.NL();
                    if (names.Length == 1 && names[0] == "you") break;
                }
            };
            f.Pad(pad); f.W(Glyph.TL + Glyph.Rep(Glyph.H, iw) + Glyph.TR, Col.DarkGray); f.NL();
            row(new[] { "FL", "C", "FR" }); row(new[] { "LFE" });
            if (a.LayoutCh == 8) { row(new[] { "SL", "you", "SR" }); row(new[] { "BL", "BR" }); }
            else { row(new[] { "you" }); row(new[] { "SL", "SR" }); }
            f.Pad(pad); f.W(Glyph.BL + Glyph.Rep(Glyph.H, iw) + Glyph.BR, Col.DarkGray); f.NL();
        }

        /// <param name="naming">the name being typed, or null</param>
        public static List<List<Seg>> BuildRoomProbe(RoomProbeSnapshot st, bool webOn, string version, string msg, int W, string naming = null)
        {
            var f = new Fb();
            if (st == null) st = new RoomProbeSnapshot();
            string phase = st.Phase ?? "idle";
            Col pcol = phase == "review" || phase == "applied" ? Col.Green : phase == "playing" || phase == "probing" || phase == "analyzing" ? Col.Cyan : phase == "aborted" ? Col.Yellow : phase == "error" ? Col.Red : Col.DarkGray;
            string title = " ROOMFILL " + (version ?? "") + "  ROOM CHECK (SOUND PROBE) ";
            string now = DateTime.Now.ToString("HH:mm:ss");
            string ptxt = phase.ToUpperInvariant();
            int rightLen = 3 + ptxt.Length + 2 + now.Length + 1;
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length - rightLen)), Col.DarkGray);
            f.W(" " + Glyph.On + " ", pcol); f.W(ptxt + "  " + now + " ", Col.White); f.W(Glyph.TR, Col.DarkGray); f.NL();
            f.NL();

            if (!string.IsNullOrEmpty(st.Error))
            {
                foreach (string l in Wrap("ERROR: " + st.Error, W - 4, 7)) { f.W("  " + l, Col.Red); f.NL(); }
                f.NL();
            }

            // Room.txt status strip
            f.W("  correction  ", Col.DarkGray);
            if (st.InUse != null) f.W(Glyph.On + " " + st.InUse.Name + "  (PC sound only)", Col.Green);
            else if (st.ActiveSeat < 0) f.W(Glyph.On + " your own room.txt", Col.Green);
            else f.W("off", Col.DarkGray);
            f.NL();

            // Preflight + Mic
            Title(f, "CHECKS & PHONE MIC", W);
            if (st.PreflightOk) { f.W("  " + Glyph.On + " PC ready: " + st.LayoutCh + " ch (" + st.MaskHex + "), TV default, no active app audio.", Col.Green); f.NL(); }
            else { foreach (string iss in st.PreflightIssues) { foreach (string l in Wrap(Glyph.Warn + " " + iss, W - 4, 2)) { f.W("  " + l, Col.Yellow); f.NL(); } } }

            var m = st.Mic ?? new ProbeMicStatus();
            f.W("  phone mic   ", Col.DarkGray);
            if (!m.MicOk) f.W(webOn ? "waiting (open Room check tab on phone, [P] QR)" : "companion web off ([P] starts QR)", Col.DarkGray);
            else if (!m.ProcessingOff) f.W(Glyph.Warn + " REFUSED: processing ON (" + m.BadFlags + ")", Col.Red);
            else
            {
                f.W(Glyph.On + " raw " + m.SampleRate + " Hz (EC/NS/AGC off)  ", Col.Green);
                double a = Math.Pow(10.0, Math.Max(-120.0, m.RmsDb) / 20.0);
                Meter(f, a, a, 16);
                f.W(" " + DbText(a) + " dB", m.Clipping ? Col.Red : Col.Gray);
            }
            f.NL();

            if (st.ProbeResult != null)
            {
                f.W("  level probe ", Col.DarkGray);
                f.W(F("{0:0} dBFS  noise {1:0.0} dB  probe {2:0.0} dB  SNR {3:0.0} dB ", st.ProbeResult.LevelDb, st.ProbeResult.NoiseDb, st.ProbeResult.ProbeDb, st.ProbeResult.SnrDb), st.ProbeResult.Ok ? Col.Green : Col.Yellow);
                f.W(st.ProbeResult.Ok ? "(loud enough)" : "(too quiet)", st.ProbeResult.Ok ? Col.Green : Col.Yellow);
                f.NL();
            }
            f.NL();

            // Active sweep / upload progress
            if (phase == "playing" || phase == "probing")
            {
                Title(f, phase == "probing" ? "LEVEL PROBE" : "MEASURING SEAT " + st.CurrentSeat, W);
                f.W("  channel     ", Col.DarkGray); f.W(Glyph.Arrow + " " + st.ActiveChannel, Col.Green);
                f.W("   progress " + st.ProgressPct + "%  ", Col.White);
                Frac(f, st.ProgressPct / 100.0, Math.Max(10, W - 46), Col.Cyan); f.NL();
                f.W("  Keep the room quiet and the phone flat where your head sits.", Col.DarkGray); f.NL();
                f.NL();
            }
            else if (phase == "uploading")
            {
                Title(f, "UPLOADING", W);
                double pct = st.UploadTotalBytes > 0 ? (double)st.UploadedBytes / st.UploadTotalBytes : 0.0;
                f.W("  receiving   ", Col.DarkGray); f.W((st.UploadedBytes / 1024) + " / " + (st.UploadTotalBytes / 1024) + " KB  ", Col.White);
                Frac(f, pct, Math.Max(10, W - 44), Col.Green); f.NL(); f.NL();
            }

            Title(f, "SEATS", W, st.Learning ? "learning from the recordings..." : "");
            if (st.Seats.Count == 0) { f.W("  none measured yet: open the Room check tab in the phone app", Col.DarkGray); f.NL(); }
            foreach (var s in st.Seats)
            {
                bool on = s.Id == st.ActiveSeat;
                f.W("  "); f.W("[" + s.Id + "]", Col.Cyan); f.W(" " + s.Name.PadRight(17), on ? Col.Green : Col.White);
                f.W(on ? Glyph.On + " in use   " : "           ", Col.Green);
                if (!s.Fix.Ok) f.W(Cut(s.Fix.Error, W - 36), Col.Yellow);
                else f.W("measured " + s.Measured.ToString("yyyy-MM-dd HH:mm") + F("   trims {0:0.0} dB, delays {1:0.0} ms at most", s.Fix.Channels.Min(x => x.TrimDb), s.Fix.MaxDelayMs), Col.DarkGray);
                f.NL();
            }
            f.NL();
            if (st.InUse != null && st.InUse.Fix.Ok)
            {
                var a = st.InUse.Fix;
                SeatMap(f, a, st.InUse.Name.Length > 13 ? st.InUse.Name : "( " + st.InUse.Name + " )", W);
                f.W("  " + a.Summary, Col.DarkCyan); f.NL();
                foreach (string n in a.Notes) foreach (string l in Wrap(Glyph.Warn + " " + n, W - 4, 2)) { f.W("  " + l, Col.Yellow); f.NL(); }
                f.NL();
            }
            if (naming != null) { f.W("  New name: ", Col.White); f.W(naming + "_", Col.Cyan); f.NL(); }

            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" ", Col.DarkGray);
            if (naming != null) { f.W("[Enter]", Col.Cyan); f.W(" save   "); f.W("[Esc]", Col.Cyan); f.W(" cancel"); f.NL(); return f.Lines; }
            if (phase == "playing" || phase == "probing") { f.W("[Esc]", Col.Cyan); f.W(" abort sound   "); }
            else if (st.Seats.Count > 0)
            {
                f.W("[C]", Col.Cyan); f.W(" next seat   "); f.W("[0]", Col.Cyan); f.W(" off   ");
                if (st.InUse != null) { f.W("[N]", Col.Cyan); f.W(" rename   "); }
            }
            if (webOn) { f.W("[P]", Col.Cyan); f.W(" phone QR   "); }
            f.W("[F]", Col.Cyan); f.W(" firewall   ");
            f.W("[Esc]/[Q]", Col.Cyan); f.W(" back"); f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }

        public static List<List<Seg>> BuildQrModal(WebInfo web, string msg, int W)
        {
            var f = new Fb();
            string title = " PHONE COMPANION ";
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length)), Col.DarkGray); f.W(Glyph.TR, Col.DarkGray); f.NL();
            f.NL();
            if (web == null || !web.Running || string.IsNullOrEmpty(web.Url))
            {
                f.W("  Web companion is not running.", Col.Yellow); f.NL();
            }
            else
            {
                var qr = QrCode.Encode(web.Url);
                string[] lines = qr.RenderHalfBlocks(2);
                int pad = Math.Max(2, (W - lines[0].Length) / 2);
                foreach (string ln in lines)
                {
                    f.Pad(pad);
                    f.W(ln, Col.Qr);
                    f.NL();
                }
                f.NL();
                f.W("  URL      ", Col.DarkGray); f.W(web.Url, Col.White); f.NL();
                f.W("  STATUS   ", Col.DarkGray);
                if (web.LocalhostOnly) f.W(Glyph.Warn + " localhost only (missing URL ACL: [F] fix firewall/ACL)", Col.Yellow);
                else { f.W(Glyph.On + " listening on LAN", Col.Green); f.W(web.ConnectedPhones > 0 ? "  (" + web.ConnectedPhones + " phone" + (web.ConnectedPhones == 1 ? "" : "s") + ", last " + web.LastSeenSec + " s ago)" : "  (waiting for phone to scan)", Col.Gray); }
                f.NL();
                if (web.Net != null && web.Net.Checked)
                {
                    f.W("  URL ACL  ", Col.DarkGray); f.W(web.Net.UrlAclOk ? (Glyph.On + " ok (" + web.Net.UrlAclUser + ")") : (Glyph.Warn + " missing"), web.Net.UrlAclOk ? Col.Green : Col.Yellow); f.NL();
                    f.W("  FIREWALL ", Col.DarkGray);
                    if (!web.Net.FirewallExists) f.W(Glyph.Warn + " missing rule '" + WebNetSetup.RuleName + "' (TCP " + web.Port + ")", Col.Yellow);
                    else if (!web.Net.FirewallEnabled) f.W(Glyph.Warn + " rule disabled", Col.Yellow);
                    else if (!web.Net.FirewallPortOk) f.W(Glyph.Warn + " rule port mismatch (needs TCP " + web.Port + ")", Col.Yellow);
                    else if (!web.Net.ProfileCovered) f.W(Glyph.Warn + " blocked on " + web.Net.NetworkProfile + " (rule allows " + web.Net.FirewallProfiles + " only)", Col.Yellow);
                    else f.W(Glyph.On + " ok (TCP " + web.Port + ", " + web.Net.FirewallProfiles + "/" + web.Net.FirewallRemote + ")", Col.Green);
                    f.NL();
                    f.W("  NETWORK  ", Col.DarkGray); f.W(web.Net.NetworkProfile + (web.Net.FirewallRemote == "LocalSubnet" ? "  (only devices on your own network get in)" : ""), Col.Gray); f.NL();
                }
                else if (!web.LocalhostOnly)
                {
                    f.W("  NOTE     ", Col.DarkGray); f.W(web.Net == null ? "checking the firewall..." : web.Net.Summary, web.Net == null ? Col.DarkGray : Col.Yellow); f.NL();
                }
                f.W("  SECURITY ", Col.DarkGray); f.W("the link works until this dashboard quits; the app keeps its own key", Col.DarkGray); f.NL();
                f.W("  APP      ", Col.DarkGray);
                if (web.Paired) { f.W("paired: reconnects by itself while the dashboard is open  ", Col.Gray); f.W("[X]", Col.Cyan); f.W(" forget phones"); }
                else f.W("scan, then tap 'Open in the Roomfill app' (once)", Col.DarkGray);
                f.NL();
            }
            f.NL();
            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" ", Col.DarkGray); f.W("[F]", Col.Cyan); f.W(" add/fix firewall + ACL   "); f.W("[Esc]/[P]/[Q]", Col.Cyan); f.W(" back   "); f.W("[W]", Col.Cyan); f.W(" stop web"); f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }
    }

    // ======================================================================== output
    public static class Screen
    {
        static readonly Dictionary<Col, string> sgr = new Dictionary<Col, string> {
            { Col.DarkGray, "90" }, { Col.Gray, "37" }, { Col.White, "97" }, { Col.Red, "91" }, { Col.Green, "92" }, { Col.DarkGreen, "32" }, { Col.Yellow, "93" },
            { Col.DarkYellow, "33" }, { Col.Cyan, "96" }, { Col.DarkCyan, "36" }, { Col.Blue, "94" }, { Col.DarkBlue, "34" }, { Col.Magenta, "95" }, { Col.DarkMagenta, "35" }, { Col.UpOn, "30;102" }, { Col.Qr, "30;107" } };

        public static void Vt(List<List<Seg>> frame, int W)
        {
            var b = new StringBuilder(16384);
            b.Append("\x1b[H");
            foreach (var ln in frame)
            {
                int len = 0; Col last = (Col)(-1);
                foreach (var s in ln)
                {
                    string t = s.T; if (len + t.Length > W) t = t.Substring(0, Math.Max(0, W - len)); if (t.Length == 0) continue;
                    if (s.Fg != 0)
                    {
                        int fg = s.Fg - 1, bk = s.Bg - 1;
                        b.Append("\x1b[38;2;").Append(fg >> 16).Append(';').Append((fg >> 8) & 255).Append(';').Append(fg & 255)
                         .Append(";48;2;").Append(bk >> 16).Append(';').Append((bk >> 8) & 255).Append(';').Append(bk & 255).Append('m');
                        last = (Col)(-1);
                    }
                    else if (s.C != last) { b.Append("\x1b[0;").Append(sgr[s.C]).Append('m'); last = s.C; }
                    b.Append(t); len += t.Length;
                }
                b.Append("\x1b[0m\x1b[K\n");
            }
            b.Append("\x1b[J");
            Console.Out.Write(b.ToString()); Console.Out.Flush();
        }

        public static void Plain(List<List<Seg>> frame, int W, bool color, bool home)
        {
            if (home) try { Console.SetCursorPosition(0, 0); } catch { }
            var fg = Console.ForegroundColor; var bg = Console.BackgroundColor;
            foreach (var ln in frame)
            {
                int len = 0;
                foreach (var s in ln)
                {
                    string t = s.T; if (len + t.Length > W) t = t.Substring(0, Math.Max(0, W - len)); if (t.Length == 0) continue;
                    if (color)
                    {
                        if (s.C == Col.UpOn) { Console.ForegroundColor = ConsoleColor.Black; Console.BackgroundColor = ConsoleColor.Green; }
                        else if (s.C == Col.Qr) { Console.ForegroundColor = ConsoleColor.Black; Console.BackgroundColor = ConsoleColor.White; }
                        else { Console.ForegroundColor = (ConsoleColor)Enum.Parse(typeof(ConsoleColor), s.C.ToString()); Console.BackgroundColor = bg; }
                    }
                    Console.Write(t); len += t.Length;
                }
                if (color) { Console.ForegroundColor = fg; Console.BackgroundColor = bg; }
                Console.WriteLine(home ? new string(' ', Math.Max(0, W - len)) : "");
            }
        }
    }

    // ======================================================================== the program
    public static class Program
    {
        static string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Roomfill");
        static string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Roomfill");
        static string Script, Version = "";
        static bool stats, forceWeb;
        static string roomDir;
        /// <summary>--analyze-room folder: what the room check makes of full 5.1 recordings it saved (seat-1.wav, ...).</summary>
        static int AnalyzeSaved(string dir)
        {
            foreach (string p in Directory.GetFiles(dir, "seat-*.wav").OrderBy(x => x))
            {
                int sr; var r = RoomProbeAnalyzer.AnalyzeSeat(ProbeSignal.BuildPlan(6, false, true, -18), RoomDsp.ReadWavMono(p, out sr), sr, 1, p);
                Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "{0}: {1}/{2} chirps, drift {3:0.0} ppm, rms {4:0.000} ms  {5}", Path.GetFileName(p), r.RefsMatched, r.RefsTotal, r.ClockDriftPpm, r.ClockRmsMs, r.Error));
                var fx = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { r });
                var map = new Fb(); if (fx.Ok) Dashboard.SeatMap(map, fx, "( you )", 80); foreach (var l in map.Lines) Console.WriteLine(Fb.Text(l));
                File.WriteAllText(Path.ChangeExtension(Path.GetFileName(p), ".room.txt"), fx.ProposedRoomTxt);
                Console.WriteLine("  " + fx.Summary + " " + string.Join(" ", fx.Notes.ToArray()));
                foreach (var c in fx.Channels) Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "  {0,-4} {1,6:0.0} dB {2,5:0.0} ms   direct/echo {3:0.0} dB", c.Name, c.TrimDb, c.DelayMs, c.DirectDb));
                foreach (var m in r.Channels) Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "  {0,-6} {1,7:0.00} ms {2,7:0.0} dB  snr {3,5:0.0}  {4} {5}", m.Name, m.ArrivalMs, m.LevelDb, m.SnrDb, m.Valid ? "ok" : "-", m.Note));
            }
            return 0;
        }
        static int webPort = 47621;
        static WebServer web;
        static volatile Ctx latestCtx;
        static SpeakerTestController speakerTest;
        static RoomProbeController roomProbe;
        static AbTestController abTest;
        static readonly List<Tuple<string, Col>> spkEvents = new List<Tuple<string, Col>>();
        static readonly object spkEvGate = new object();

        public static int Main(string[] args)
        {
            Script = Path.Combine(Root, "Roomfill.ps1");
            bool once = false, self = false, checkNet = false;
            for (int i = 0; i < args.Length; i++)
            {
                if (args[i] == "--once") once = true;
                else if (args[i] == "--selftest") self = true;
                else if (args[i] == "--check-net") checkNet = true;
                else if (args[i] == "--stats") stats = true;
                else if (args[i] == "--analyze-room" && i + 1 < args.Length) roomDir = args[++i];
                else if (args[i] == "--companion") forceWeb = true;
                else if (args[i] == "--port" && i + 1 < args.Length) { int p; if (int.TryParse(args[++i], out p)) webPort = p; }
                else if (args[i] == "--script" && i + 1 < args.Length) Script = args[++i];
                else if (args[i] == "--version" && i + 1 < args.Length) Version = args[++i];
            }
            if (self) return SelfTest.Run();
            if (roomDir != null) return AnalyzeSaved(roomDir);
            if (checkNet)
            {
                var ns = WebNetSetup.Check(webPort);
                Console.WriteLine("port: " + ns.Port);
                Console.WriteLine("network: " + ns.NetworkProfile + (ns.PublicNetwork ? " (Public)" : ""));
                Console.WriteLine("urlacl: " + (ns.UrlAclOk ? "OK (" + ns.UrlAclUser + ")" : "MISSING"));
                Console.WriteLine("firewall: " + (ns.FirewallExists ? (ns.FirewallEnabled ? "ENABLED" : "DISABLED") + " portOk=" + ns.FirewallPortOk + " profiles=" + ns.FirewallProfiles + " remote=" + ns.FirewallRemote : "MISSING"));
                Console.WriteLine("okForLan: " + ns.OkForLan);
                Console.WriteLine("summary: " + ns.Summary);
                return ns.OkForLan ? 0 : 1;
            }
            try { Console.OutputEncoding = new UTF8Encoding(false); } catch { }
            return once || Console.IsOutputRedirected ? Once() : Live();
        }

        static string EqDir()
        {
            try
            {
                using (var k = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64).OpenSubKey(@"SOFTWARE\EqualizerAPO"))
                {
                    string p = k == null ? null : k.GetValue("InstallPath") as string;
                    return p != null && File.Exists(Path.Combine(p, "EqualizerAPO.dll")) ? p : null;
                }
            }
            catch { return null; }
        }
        static string ModeNow(string eq)
        {
            try
            {
                if (eq == null) return "off";
                string inc = Path.Combine(eq, @"config\roomfill.txt");
                if (!File.Exists(inc)) return "off";
                var m = Regex.Match(File.ReadAllText(inc), @"^# mode=(\w+)", RegexOptions.Multiline);
                return m.Success ? m.Groups[1].Value : "off";
            }
            catch { return "off"; }
        }
        static string ConfFile(string path, string key, string def)
        {
            try
            {
                if (!File.Exists(path)) return def;
                foreach (string l in File.ReadAllLines(path))
                {
                    var m = Regex.Match(l, @"^\s*" + key + @"\s*=\s*(.*)$");
                    if (m.Success) return m.Groups[1].Value.Trim();
                }
            }
            catch { }
            return def;
        }
        static string Conf(string key, string def)
        {
            return ConfFile(Path.Combine(Data, "keeper.conf"), key, def);
        }
        static string Setting(string key, string def)
        {
            string v = ConfFile(Path.Combine(Data, "keeper.conf"), key, null);
            if (v != null) return v;
            return ConfFile(Path.Combine(Data, "tuning.txt"), key, def);
        }
        static double Tuning(string key)
        {
            try
            {
                string t; using (var fs = new FileStream(Path.Combine(Data, "tuning.txt"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) using (var sr = new StreamReader(fs)) t = sr.ReadToEnd();
                return TuningValue(t, key);
            }
            catch { return 0; }
        }
        internal static double TuningValue(string text, string key)
        {
            var m = Regex.Match(text, @"^\s*" + key + @"\s+([0-9.]+)\s*$", RegexOptions.Multiline | RegexOptions.IgnoreCase); double v;
            return m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v) ? Math.Max(0, Math.Min(1, v)) : 0;
        }
        /// <summary>[V]: off, +3 dB, +6 dB, off.</summary>
        internal static string NextBoost(double now) { return now < 0.25 ? "boost 3" : now < 0.75 ? "boost 6" : "boost 0"; }
        static string StartWeb()
        {
            if (web == null) web = new WebServer(webPort);
            if (speakerTest != null) web.Router.AttachSpeakerTest(speakerTest);
            if (roomProbe != null) web.Router.AttachRoomProbe(roomProbe);
            if (abTest != null) web.Router.AttachAbTest(abTest);
            web.Router.NewPhoneKey = delegate { return PhoneKey.LoadOrCreate(PhoneKey.File); };
            web.Router.SetPhoneKey(PhoneKey.Load(PhoneKey.File));
            if (web.Running) return "phone web already running: " + web.Url;
            string err;
            if (!web.Start(out err)) return "phone web failed: " + err;
            return web.LocalhostOnly ? "phone web started (localhost only: [F] fix firewall/ACL)" : "phone web started on " + web.Host + ":" + web.Port + "  [P] QR";
        }
        static string FixFirewallAndAcl()
        {
            var before = WebNetSetup.Check(webPort);
            if (before.OkForLan)
            {
                if (web != null) web.SetNetStatus(before);
                return "LAN access already OK: " + before.Summary;
            }
            WebNetStatus after;
            string summary;
            bool ok = WebNetSetup.AddAndVerify(webPort, Script, out after, out summary);
            if (web != null)
            {
                web.SetNetStatus(after);
                if (ok && web.LocalhostOnly)
                {
                    StopWeb();
                    StartWeb();
                }
            }
            return summary;
        }
        static void StopWeb()
        {
            if (web != null) { web.Stop(); web = null; }
        }
        static string TestLock()
        {
            if (roomProbe != null && roomProbe.Locked) return "room check is running: [M] then Esc stops it";
            if (speakerTest != null && speakerTest.Locked) return "speaker test is running: [T] then Esc stops it";
            if (abTest != null && abTest.Locked) return "blind A/B test is running: Esc stops it";
            return "";
        }
        static string TvId() { var c = latestCtx; return c != null && c.Au != null && c.Au.Target != null && c.Au.Target.Active ? c.Au.Target.Id : null; }
        static bool SetModeSync(string mode)
        {
            try
            {
                var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + Script + "\" " + mode + " -Quiet")
                { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
                using (var p = Process.Start(psi))
                {
                    if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } return false; }
                    keeper.Soon();
                    return p.ExitCode == 0;
                }
            }
            catch { return false; }
        }
        static void QueueSpkEvent(string text, Col c)
        {
            lock (spkEvGate) spkEvents.Add(Tuple.Create(text, c));
        }

        static double dgCpu = -1, dgAt; static string dgText = "-"; static DateTime dgNext = DateTime.MinValue;
        static string Audiodg()
        {
            if (DateTime.Now < dgNext) return dgText;
            dgNext = DateTime.Now.AddSeconds(1);
            var ps = Process.GetProcessesByName("audiodg");
            if (ps.Length == 0) { dgCpu = -1; return dgText = "asleep"; }
            try
            {
                double cpu = ps.Sum(p => p.TotalProcessorTime.TotalSeconds), t = Audio.GetTickCount64() / 1000.0;
                dgText = dgCpu >= 0 ? string.Format(CultureInfo.InvariantCulture, "{0:0.0}%", 100.0 * (cpu - dgCpu) / Math.Max(0.2, t - dgAt) / Environment.ProcessorCount) : "...";
                dgCpu = cpu; dgAt = t;
            }
            catch { dgText = "running"; }
            foreach (var p in ps) p.Dispose();
            return dgText;
        }

        static readonly KeeperInfo keeper = new KeeperInfo();
        static readonly string TvFile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"TvScenes\tv.txt");
        static string device, eq;
        static Ctx Gather()
        {
            var c = new Ctx { K = keeper, Version = Version, Audiodg = Audiodg(), Web = web != null ? web.Info() : null };
            keeper.Poll();
            c.Shm = ShmView.Read();
            try { c.Au = Audio.Take(device); } catch { c.Au = null; }
            c.Night = Tuning("Night"); c.Boost = Tuning("Boost");
            c.Mode = ModeNow(eq); c.Layout = Conf("layout", "auto");
            c.Suspended = Conf("suspended", "0") == "1";
            try { c.TvAsleep = File.ReadAllText(TvFile).StartsWith("asleep"); } catch { }
            try { c.Update = UpdateInfo.Parse(File.ReadAllText(Path.Combine(Root, @"update\state.txt"))); } catch { }
            c.AiInstalled = File.Exists(Path.Combine(Data, @"venv\Scripts\pythonw.exe"));
            try { c.Installed = File.ReadAllText(Path.Combine(Data, "version.txt")).Trim(); } catch { }
            if (c.Version.Length == 0) c.Version = c.Installed;      // started from the desktop shortcut
            return c;
        }

        static int Once()
        {
            keeper.Exe = Path.Combine(Root, "RoomfillKeeper.exe"); device = Conf("device", ""); eq = EqDir();
            var t0 = DateTime.Now;
            while ((DateTime.Now - t0).TotalSeconds < 5 && (!keeper.HookKnown || keeper.Looks < 2)) { keeper.Poll(); Audiodg(); Thread.Sleep(100); }
            Thread.Sleep(300);
            var dash = new Dashboard();
            Screen.Plain(dash.Build(Gather(), "", 104, 5), 104, !Console.IsOutputRedirected, false);
            return 0;
        }

        // ---- actions: mode and layout go through Roomfill.ps1 (one source of truth), the rest is done here
        static Process job; static string jobWhat;
        static void RunScript(string cmd, ref string msg)
        {
            if (job != null) { msg = "busy: " + jobWhat; return; }
            var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + Script + "\" " + cmd + " -Quiet")
            { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
            try { job = Process.Start(psi); jobWhat = cmd; msg = "working: " + cmd + " ..."; }
            catch (Exception e) { msg = "failed: " + e.Message; }
        }
        static string JobDone()
        {
            if (job == null || !job.HasExited) return null;
            string o = job.StandardOutput.ReadToEnd(), e = job.StandardError.ReadToEnd();
            int code = job.ExitCode; job.Dispose(); job = null;
            string last = (o + "\n" + e).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).LastOrDefault() ?? "";
            keeper.Soon();
            return code == 0 ? (last.Length > 0 ? last : jobWhat + ": done") : "failed: " + last;
        }

        delegate bool CtrlHandler(int ev);
        static CtrlHandler onClose;                     // kept here so it isn't collected
        [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(CtrlHandler h, bool add);

        /// <summary>Draws the frame with the button under the pointer lit. top: the buffer row of its first line.</summary>
        static Hit Draw(List<List<Seg>> frame, int W, bool vt, List<Hit> hits, ConsoleInput input, out int top)
        {
            top = 0; if (vt) try { top = drawnTop >= 0 ? drawnTop : Console.WindowTop; } catch { }
            Hit h = Hits.At(hits, input.X, input.Y - top); var f = Hits.Light(frame, h);
            if (vt) Screen.Vt(f, W); else Screen.Plain(f, W, true, true);
            if (vt) try { top = drawnTop = Console.CursorTop - frame.Count; } catch { }       // where it really went: a small window scrolls
            return h;
        }
        static int drawnTop = -1;

        static DateTime Built(string exe) { try { var i = new FileInfo(exe); return i.Exists && i.Length > 0 ? i.LastWriteTimeUtc : DateTime.MinValue; } catch { return DateTime.MinValue; } }

        /// <summary>repair, suspend, resume and update change scheduled tasks, so Windows asks for an administrator.</summary>
        static string Elevated(string cmd, string what)
        {
            try { Process.Start(new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + Script + "\" " + cmd) { UseShellExecute = true, Verb = "runas" }); return what + " started in an admin window"; }
            catch (Exception e) { return what + " not started: " + e.Message; }
        }

        static int Live()
        {
            keeper.Exe = Path.Combine(Root, "RoomfillKeeper.exe"); device = Conf("device", ""); eq = EqDir();
            bool vt = Audio.EnableVt();
            int oldInput = Audio.StopSelecting();
            try { Console.Title = "Roomfill"; } catch { }
            try
            {
                int ww = Math.Min(108, Console.LargestWindowWidth), wh = Math.Min(47, Console.LargestWindowHeight);
                if (Console.WindowWidth < ww || Console.WindowHeight < wh)
                {
                    Console.SetBufferSize(Math.Max(Console.BufferWidth, ww), Math.Max(Console.BufferHeight, wh));
                    Console.SetWindowSize(Math.Max(Console.WindowWidth, ww), Math.Max(Console.WindowHeight, wh));
                }
            }
            catch { }
            Console.CursorVisible = false; Console.Clear();
            var dash = new Dashboard();
            string msg = ""; DateTime msgUntil = DateTime.MinValue; int lastW = -1;
            string naming = null; int namingId = 0;
            bool qrView = false, testView = false, roomView = false, dlgView = false, abView = false, pickingWrong = false;
            var tap = new DialogueTap(); var input = new ConsoleInput(); bool restart = false; DateTime seen = DateTime.MinValue;
            string self = System.Reflection.Assembly.GetExecutingAssembly().Location; DateTime built = Built(self), look = DateTime.MinValue;
            int pickIdx = 0;
            string lastSpkKey = "";
            speakerTest = new SpeakerTestController(delegate { return latestCtx; }, SetModeSync, QueueSpkEvent, new WaveOutPlayer(TvId), Data);
            roomProbe = new RoomProbeController(delegate { return latestCtx; }, SetModeSync, QueueSpkEvent, new WaveOutPlayer(TvId), Data, delegate { return RoomTxtStore.PathFor(eq); });
            roomProbe.Load();
            speakerTest.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : roomProbe.Locked ? "room check is running" : abTest.Locked ? "blind A/B test is running" : ""; };
            roomProbe.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : speakerTest.Locked ? "speaker test is running" : abTest.Locked ? "blind A/B test is running" : ""; };
            string incPath = eq == null ? "" : Path.Combine(eq, @"config\roomfill.txt");
            if (eq != null && AbFiles.Recover(incPath, Data)) dash.AddEvent("blind A/B was cut off last time: your mode is restored", Col.Yellow);
            abTest = new AbTestController(delegate { return latestCtx; }, ShmView.Read, SetModeSync, QueueSpkEvent, delegate { if (eq == null) throw new InvalidOperationException("Equalizer APO is not installed"); return new AbFiles(incPath, Data); }, Data);
            abTest.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : speakerTest.Locked ? "speaker test is running" : roomProbe.Locked ? "room check is running" : ""; };
            onClose = delegate(int ev) { speakerTest.AbortAndWait(); roomProbe.AbortAndWait(); abTest.AbortAndWait(); return false; };      // the window's X button: put the mode back first
            SetConsoleCtrlHandler(onClose, true);
            var clock = Stopwatch.StartNew(); int frames = 0;
            if (webPort == 47621) { int cp; if (int.TryParse(Setting("webport", "47621"), out cp) && cp > 0 && cp < 65536) webPort = cp; }
            if (forceWeb || string.Equals(Setting("companion", PhoneKey.Load(PhoneKey.File) != null ? "on" : "off"), "on", StringComparison.OrdinalIgnoreCase))
            {
                msg = StartWeb();
                msgUntil = DateTime.Now.AddSeconds(6);
            }
            try
            {
                while (true)
                {
                    int W = 100; try { W = Math.Max(80, Math.Min(118, Console.WindowWidth - 1)); } catch { }
                    if (DateTime.Now > look)
                    {
                        // an update or repair put a new dashboard in this one's place: carry on as that one
                        look = DateTime.Now.AddSeconds(3); DateTime b = Built(self);
                        if (b != DateTime.MinValue && b == seen && b != built && job == null && TestLock().Length == 0) { restart = true; if (web != null && web.Running) forceWeb = true; return 0; }
                        seen = b;
                    }
                    if (W != lastW) { drawnTop = -1; Console.Clear(); lastW = W; }
                    int maxEv = 5; try { maxEv = Math.Max(0, Math.Min(5, Console.WindowHeight - (web != null && web.Running ? 45 : 44))); } catch { }
                    string done = JobDone(); if (done != null) { msg = done; msgUntil = DateTime.Now.AddSeconds(6); }
                    if (job == null && DateTime.Now > msgUntil) msg = "";
                    var c = Gather();
                    latestCtx = c;
                    maxEv = Math.Max(0, maxEv - (c.Night > 0 ? 1 : 0) - (c.Boost > 0 ? 1 : 0));
                    lock (spkEvGate)
                    {
                        foreach (var se in spkEvents) dash.AddEvent(se.Item1, se.Item2);
                        spkEvents.Clear();
                    }
                    var spkSnap = speakerTest.Snapshot();
                    var roomSnap = roomProbe.Snapshot();
                    c.Seat = roomSnap.InUse != null ? roomSnap.InUse.Name : roomSnap.ActiveSeat < 0 ? "own" : "";
                    var abSnap = abTest.Snapshot();
                    if (abSnap.Active && !abView) { abView = true; testView = roomView = dlgView = false; tap.Stop(); Console.Clear(); }   // the main screen would give the mode away
                    string spkKey = spkSnap.Phase + ":" + spkSnap.Index;
                    if (spkKey != lastSpkKey) { pickingWrong = false; pickIdx = 0; lastSpkKey = spkKey; }
                    if (web != null && web.Running)
                    {
                        Tuple<string, Col> ev;
                        while ((ev = web.Router.DequeueEvent()) != null) dash.AddEvent(ev.Item1, ev.Item2);
                        Tuple<string, string> cmd;
                        while ((cmd = web.Router.DequeueCommand()) != null)
                        {
                            msgUntil = DateTime.Now.AddSeconds(6);
                            string heldCmd = c.Suspended && cmd.Item1 != "output_tv" ? "phone: Roomfill is suspended" : TestLock();
                            if (heldCmd.Length > 0) { msg = heldCmd; continue; }
                            switch (cmd.Item1)
                            {
                                case "ai": if (c.AiInstalled) RunScript("ai", ref msg); else msg = "phone: AI not installed"; break;
                                case "dsp": RunScript("dsp", ref msg); break;
                                case "off": RunScript("off", ref msg); break;
                                case "toggle": RunScript(c.Mode == "off" ? (c.AiInstalled ? "ai" : "dsp") : "off", ref msg); break;
                                case "night_on": RunScript("night on", ref msg); break;
                                case "night_off": RunScript("night off", ref msg); break;
                                case "boost_off": RunScript("boost 0", ref msg); break;
                                case "boost_low": RunScript("boost 3", ref msg); break;
                                case "boost_high": RunScript("boost 6", ref msg); break;
                                case "surround": RunScript("surround", ref msg); break;
                                case "stereo": RunScript("stereo", ref msg); break;
                                case "output_tv":
                                    if (c.Au == null || c.Au.Target == null || !c.Au.Target.Active) msg = "phone: TV is off";
                                    else { int hr = Audio.SetDefault(c.Au.Target.Id); msg = hr == 0 ? "phone: Windows output -> " + c.Au.Target.Name : "could not switch (0x" + hr.ToString("X8") + ")"; }
                                    break;
                            }
                        }
                        bool tgtAct = c.Au != null && c.Au.Target != null && c.Au.Target.Active;
                        web.Router.UpdateState(abSnap.Active ? Json.BuildState(AbJson.Hide(c), AbJson.HiddenDiag(), dash.Events, c.Web, spkSnap, roomSnap, true)
                                                             : Json.BuildState(c, Dashboard.Diagnose(c), dash.Events, c.Web, spkSnap, roomSnap, false), c.Mode, c.AiInstalled, tgtAct);
                    }
                    string showMsg = (!testView && !roomView && !qrView && spkSnap.Active && string.IsNullOrEmpty(msg)) ? "speaker test running  [T] open"
                                   : (!testView && !roomView && !qrView && roomSnap.Active && string.IsNullOrEmpty(msg)) ? "room probe running  [M] open"
                                   : msg;
                    bool webRunning = web != null && web.Running;
                    var frame = qrView ? Dashboard.BuildQrModal(c.Web, showMsg, W)
                              : testView ? Dashboard.BuildSpeakerTest(spkSnap, pickingWrong, pickIdx, webRunning, c.Version, showMsg, W)
                              : roomView ? Dashboard.BuildRoomProbe(roomSnap, webRunning, c.Version, showMsg, W, naming)
                              : abView ? AbView.Build(abSnap, showMsg, W)
                              : dlgView ? DialogueView.Build(c, tap.Snapshot(DialogueView.Columns(W)), vt, showMsg, W)
                              : dash.Build(c, showMsg, W, maxEv);
                    frames++;
                    var hits = Hits.Find(frame, W, testView && !qrView ? "C" : "");
                    int top; Hit over = Draw(frame, W, vt, hits, input, out top);
                    var until = DateTime.Now.AddMilliseconds(dlgView && !qrView ? 100 : 250);
                    ConsoleKeyInfo? key = null;
                    while (DateTime.Now < until)
                    {
                        if (!input.Read()) { Thread.Sleep(20); continue; }
                        if (input.Key != null) { key = input.Key; break; }
                        Hit now = Hits.At(hits, input.X, input.Y - top);
                        if (input.Click && now != null) { key = now.Key; break; }
                        if (now != over) over = Draw(frame, W, vt, hits, input, out top);
                    }
                    if (key == null) continue;
                    char ch = char.ToLowerInvariant(key.Value.KeyChar);
                    if (qrView)
                    {
                        if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 'p') { qrView = false; Console.Clear(); continue; }
                        if (ch == 'f') { msg = FixFirewallAndAcl(); msgUntil = DateTime.Now.AddSeconds(8); continue; }
                        if (ch == 'x' && web != null && web.Router.Paired)
                        {
                            try { PhoneKey.Forget(PhoneKey.File); web.Router.SetPhoneKey(null); msg = "phones forgotten: scan the code to pair again"; } catch (Exception ex) { msg = "could not forget: " + ex.Message; }
                            msgUntil = DateTime.Now.AddSeconds(8); continue;
                        }
                        if (ch == 'w') { StopWeb(); qrView = false; msg = "phone web stopped"; msgUntil = DateTime.Now.AddSeconds(6); Console.Clear(); }
                        continue;
                    }
                    if (abView)
                    {
                        msgUntil = DateTime.Now.AddSeconds(6);
                        string err = ""; int code; bool ok = true;
                        if (ch == 'p')
                        {
                            if (web == null || !web.Running) msg = StartWeb();
                            if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            continue;
                        }
                        if (key.Value.Key == ConsoleKey.Escape) { if (abSnap.Active) { abTest.Stop("tui"); msg = "stopping..."; } else { abView = false; Console.Clear(); } continue; }
                        if (!abSnap.Active)
                        {
                            if (ch == 'q') { abView = false; Console.Clear(); continue; }
                            if (key.Value.Key == ConsoleKey.Enter) { ok = abTest.Start("tui", out err, out code); Console.Clear(); }
                        }
                        else if (ch == 'a' || key.Value.Key == ConsoleKey.LeftArrow) ok = abTest.Listen("A", "tui", out err, out code);
                        else if (ch == 'b' || key.Value.Key == ConsoleKey.RightArrow) ok = abTest.Listen("B", "tui", out err, out code);
                        else if (ch == '1' || ch == '2' || ch == '0') ok = abTest.Vote(ch == '1' ? "A" : ch == '2' ? "B" : "none", abSnap.Index, "tui", out err, out code);
                        msg = ok ? "" : err;
                        continue;
                    }
                    if (roomView)
                    {
                        msgUntil = DateTime.Now.AddSeconds(6);
                        if (naming != null)
                        {
                            string err;
                            if (key.Value.Key == ConsoleKey.Escape) naming = null;
                            else if (key.Value.Key == ConsoleKey.Enter) { msg = roomProbe.RenameSeat(namingId, naming, out err) ? "seat renamed" : err; naming = null; }
                            else if (key.Value.Key == ConsoleKey.Backspace) naming = naming.Substring(0, Math.Max(0, naming.Length - 1));
                            else if (key.Value.KeyChar >= ' ' && naming.Length < 16) naming += key.Value.KeyChar;
                            continue;
                        }
                        if (key.Value.Key == ConsoleKey.Escape)
                        {
                            if (roomSnap.Active) { roomProbe.Abort("tui"); msg = "room probe aborted"; }
                            else { roomView = false; Console.Clear(); }
                            continue;
                        }
                        if (ch == 'q' || ch == 'm') { if (!roomSnap.Active) { roomView = false; Console.Clear(); } continue; }
                        if (ch == 'p')
                        {
                            if (web == null || !web.Running) msg = StartWeb();
                            if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            continue;
                        }
                        if (ch == 'f') { msg = FixFirewallAndAcl(); msgUntil = DateTime.Now.AddSeconds(8); continue; }
                        if (roomSnap.Active) continue;
                        if (ch == 'c') msg = roomProbe.NextSeat("dashboard");
                        else if (ch >= '0' && ch <= '9')
                        {
                            string err; int code;
                            msg = !roomProbe.UseSeat(ch - '0', "dashboard", out err, out code) ? err : ch == '0' ? "seat correction off" : "";
                        }
                        else if (ch == 'n' && roomSnap.InUse != null) { naming = roomSnap.InUse.Name; namingId = roomSnap.InUse.Id; }
                        continue;
                    }
                    if (testView)
                    {
                        msgUntil = DateTime.Now.AddSeconds(6);
                        if (spkSnap.Phase == "idle" || spkSnap.Phase == "error")
                        {
                            if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 't') { testView = false; Console.Clear(); continue; }
                            if (key.Value.Key == ConsoleKey.Enter)
                            {
                                string err; int code;
                                if (!speakerTest.Start("tui", out err, out code)) msg = "cannot start: " + err;
                                else msg = "";
                            }
                            else if (ch == 'p')
                            {
                                if (web == null || !web.Running) msg = StartWeb();
                                if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            }
                            continue;
                        }
                        if (spkSnap.Phase == "starting")
                        {
                            if (key.Value.Key == ConsoleKey.Escape) { speakerTest.Abort("tui"); msg = "aborted"; }
                            continue;
                        }
                        if (spkSnap.Phase == "playing" || spkSnap.Phase == "waiting")
                        {
                            if (pickingWrong)
                            {
                                var cands = Dashboard.PickCandidates(spkSnap);
                                if (key.Value.Key == ConsoleKey.Escape || ch == 'x') { pickingWrong = false; continue; }
                                if (key.Value.Key == ConsoleKey.LeftArrow || key.Value.Key == ConsoleKey.UpArrow) { pickIdx = (pickIdx - 1 + cands.Count) % Math.Max(1, cands.Count); continue; }
                                if (key.Value.Key == ConsoleKey.RightArrow || key.Value.Key == ConsoleKey.DownArrow) { pickIdx = (pickIdx + 1) % Math.Max(1, cands.Count); continue; }
                                if (ch >= '1' && ch <= '9')
                                {
                                    int di = ch - '1';
                                    if (di >= 0 && di < cands.Count)
                                    {
                                        string err; int code;
                                        if (!speakerTest.Answer("wrong", cands[di].Name, spkSnap.Index, "tui", out err, out code)) msg = err;
                                        else { pickingWrong = false; msg = ""; }
                                    }
                                    continue;
                                }
                                if (key.Value.Key == ConsoleKey.Enter && cands.Count > 0)
                                {
                                    string err; int code;
                                    if (!speakerTest.Answer("wrong", cands[pickIdx].Name, spkSnap.Index, "tui", out err, out code)) msg = err;
                                    else { pickingWrong = false; msg = ""; }
                                }
                                continue;
                            }
                            if (key.Value.Key == ConsoleKey.Escape) { speakerTest.Abort("tui"); msg = "aborted"; continue; }
                            if (key.Value.Key == ConsoleKey.Enter)
                            {
                                string err; int code;
                                if (!speakerTest.Answer("ok", "", spkSnap.Index, "tui", out err, out code)) msg = err;
                                else msg = "";
                            }
                            else if (ch == 'x') { pickingWrong = true; pickIdx = 0; }
                            else if (ch == 's')
                            {
                                string err; int code;
                                if (!speakerTest.Answer("silent", "", spkSnap.Index, "tui", out err, out code)) msg = err;
                                else msg = "";
                            }
                            else if (ch == 'r')
                            {
                                string err; int code;
                                if (!speakerTest.Repeat("tui", out err, out code)) msg = err;
                                else msg = "repeating " + spkSnap.Current;
                            }
                            else if (ch == 'p')
                            {
                                if (web == null || !web.Running) msg = StartWeb();
                                if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            }
                            continue;
                        }
                        // done or aborted
                        if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 't') { testView = false; Console.Clear(); continue; }
                        if (ch == 'r' || key.Value.Key == ConsoleKey.Enter)
                        {
                            string err; int code;
                            if (!speakerTest.Start("tui", out err, out code)) msg = "cannot start: " + err;
                            else msg = "";
                        }
                        else if (ch == 'p')
                        {
                            if (web == null || !web.Running) msg = StartWeb();
                            if (web != null && web.Running) { qrView = true; Console.Clear(); }
                        }
                        continue;
                    }
                    if (dlgView)
                    {
                        if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 'd') { dlgView = false; tap.Stop(); Console.Clear(); continue; }
                        if (ch != 'a') continue;                          // [A] works as on the main screen, below
                    }
                    if (key.Value.Key == ConsoleKey.Escape || ch == 'q') return 0;
                    msgUntil = DateTime.Now.AddSeconds(6);
                    if ("12 alorcnvsu".IndexOf(ch) >= 0)
                    {
                        if (c.Suspended && "12 alnv".IndexOf(ch) >= 0) { msg = "Roomfill is suspended: [R] resume"; continue; }
                        string held = TestLock();
                        if (held.Length > 0) { msg = held; continue; }
                    }
                    switch (ch)
                    {
                        case '1': if (c.Mode == "off") RunScript(c.AiInstalled ? "ai" : "dsp", ref msg); else msg = "already upmixing"; break;
                        case '2': if (c.Mode != "off") RunScript("off", ref msg); else msg = "already original stereo"; break;
                        case ' ': RunScript(c.Mode == "off" ? (c.AiInstalled ? "ai" : "dsp") : "off", ref msg); break;
                        case 'a': if (!c.AiInstalled) msg = "the AI is not installed"; else RunScript(c.Mode == "ai" ? "dsp" : "ai", ref msg); break;
                        case 'n': RunScript(c.Night > 0 ? "night off" : "night on", ref msg); break;
                        case 'v': RunScript(NextBoost(c.Boost), ref msg); break;
                        case 't': testView = true; pickingWrong = false; pickIdx = 0; Console.Clear(); break;
                        case 'd': dlgView = true; tap.Start(); Console.Clear(); break;
                        case 'b': abView = true; Console.Clear(); break;
                        case 'm': roomView = true; Console.Clear(); break;
                        case 'c': msg = roomProbe.NextSeat("dashboard"); break;
                        case 'f': msg = FixFirewallAndAcl(); msgUntil = DateTime.Now.AddSeconds(8); break;
                        case 'l': RunScript(c.Layout == "stereo" ? "surround" : "stereo", ref msg); break;
                        case 'o':
                            if (c.Au == null || c.Au.Target == null || !c.Au.Target.Active) msg = "the TV is off: nothing to switch to";
                            else { int hr = Audio.SetDefault(c.Au.Target.Id); msg = hr == 0 ? "Windows output -> " + c.Au.Target.Name : "could not switch (0x" + hr.ToString("X8") + ")"; }
                            break;
                        case 'w':
                            if (web != null && web.Running) { StopWeb(); msg = "phone web stopped"; }
                            else msg = StartWeb();
                            break;
                        case 'p':
                            if (web == null || !web.Running) msg = StartWeb();
                            if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            break;
                        case 'e': try { Process.Start("notepad.exe", "\"" + Path.Combine(Data, "tuning.txt") + "\""); msg = "tuning.txt opened: changes apply on the next mode switch"; } catch (Exception e) { msg = "failed: " + e.Message; } break;
                        case 'g': try { Process.Start("explorer.exe", "\"" + Path.Combine(Data, "logs") + "\""); msg = "log folder opened"; } catch (Exception e) { msg = "failed: " + e.Message; } break;
                        case 'r':
                            msg = c.Suspended ? Elevated("resume", "resume") : Elevated("repair", "repair");
                            break;
                        case 's': msg = c.Suspended ? "already suspended: [R] resume" : Elevated("suspend", "suspend"); break;
                        case 'u': msg = c.Update.Ready ? Elevated("update -Now", "update") : "no update waiting"; break;
                    }
                }
            }
            finally
            {
                tap.Dispose();
                abTest.AbortAndWait();
                if (roomProbe != null) roomProbe.AbortAndWait();
                if (speakerTest != null) speakerTest.AbortAndWait();
                StopWeb();
                Console.CursorVisible = true; Audio.RestoreInput(oldInput);
                if (vt) Console.Out.Write("\x1b[0m");
                if (restart)
                {
                    Console.Clear();
                    try { Process.Start(new ProcessStartInfo(self, "--script \"" + Script + "\"" + (forceWeb ? " --companion" : "")) { UseShellExecute = false }); }
                    catch (Exception e) { Console.WriteLine("Roomfill was updated; please open it again (" + e.Message + ")"); }
                }
                Console.WriteLine();
                if (stats) Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "dashboard: {0} frames in {1:0.0} s, CPU {2:0.00} s ({3:0.0}% of one core)",
                    frames, clock.Elapsed.TotalSeconds, Process.GetCurrentProcess().TotalProcessorTime.TotalSeconds, 100 * Process.GetCurrentProcess().TotalProcessorTime.TotalSeconds / clock.Elapsed.TotalSeconds));
            }
        }
    }

    // ======================================================================== self-test: the diagnosis for situations that can't be staged on demand
    public static class SelfTest
    {
        static ShmView Shm(int mode = 1, int side = 1, string reason = "", int flags = 8 + 16 + 32)
        {
            var s = new ShmView { PluginFresh = true, SideFresh = true, TeleFresh = true, Rate = 48000, Mode = mode, Channels = 6, NnWeight = .97f, InferMs = 13.9f, LimiterDb = -0.2f,
                SidePid = 1, MaskAge = 3, Hops = 360000, SideState = side, SceneId = 1, CpuOther = 22, Gpu = 30, OwnCpu = 7.5f, OwnMb = 310, Flags = flags, Vram = 1100, VramTot = 2048,
                Temp = 41, Duty = 36, Reason = reason, Corr = .7f, CentreShare = .41f, RearShare = .16f, Dialogue = .62f, MixW = 1 };
            s.Params = new float[] { 1, 1, .9f, .8f, .9f, 0, .5f, .5f, 0, 1, 0, 0 }; s.Score = new float[] { .71f, .12f, 0, .05f }; s.Applied = new float[] { .07f, -.18f, .07f };
            s.InRms = new float[] { .1f, .09f }; s.InPeak = new float[] { .4f, .35f }; s.OutRms = new float[] { .05f, .05f, .1f, .01f, .03f, .03f, 0, 0 }; s.OutPeak = new float[] { .2f, .2f, .4f, .03f, .1f, .1f, 0, 0 };
            return s;
        }
        static ShmView Extras(int mode, int side, float boost, float night) { var s = Shm(mode, side); s.Params[10] = boost; s.Params[11] = night; s.NightDb = -11.5f * night; return s; }
        static Endpoint Ep(string id, string name, bool active = true) { return new Endpoint { Id = id, Name = name, Desc = name, FormFactor = 9, Active = active }; }
        static readonly Endpoint Tv = Ep("tv", "INSIGNIA-TV (NVIDIA High Definition Audio)");
        static Snap Au(Endpoint def, Endpoint tgt, params Session[] s) { var a = new Snap { Default = def, Target = tgt, TargetCount = 2, TargetPeaks = new float[] { .2f, .2f, .3f, 0, .1f, .1f } }; a.Sessions.AddRange(s); return a; }
        static Session S(string p, bool active = true, bool onTarget = true, string dev = "INSIGNIA-TV") { return new Session { Process = p, Pid = p.Length, Active = active, Peak = .3f, Device = dev, OnTarget = onTarget }; }
        static KeeperInfo K(string format = "5.1 (0x60F) 48000 Hz", bool present = true, bool hooked = true) { return new KeeperInfo { Format = format, Accepts = "5.1", Present = present, Hooked = hooked, HookKnown = true }; }

        class Case { public bool Suspended, TvAsleep; public double Night, Boost; public string Shows, N, Mode = "ai", Layout = "auto", Head, StageLabel, StageText, Note; public ShmView Shm; public Snap Au; public KeeperInfo K; }

        public static int Run()
        {
            var dead = Shm(); dead.SideFresh = false; dead.TeleFresh = false;
            var hot = Shm(); hot.LimiterDb = -6.5f;
            var cases = new List<Case> {
                new Case { N = "TV off", K = K("", false), Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = "^STOPPED", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "TV off, keeper dead", K = new KeeperInfo { HookKnown = true, Hooked = true, Down = true, DownFor = 200 }, Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = @"^STOPPED .*unplugged\. *$", Note = "keeper is not running", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "keeper just stopped", K = new KeeperInfo { HookKnown = true, Hooked = true, Present = true, Format = "5.1 (0x60F) 48000 Hz", Down = true, DownFor = 20 }, Shm = Shm(3, 3), Au = Au(Tv, Tv), Head = "^READY", Note = "restarts it within a minute", StageLabel = "TV / BAR", StageText = "on" },
                new Case { N = "suspended on purpose", Suspended = true, K = new KeeperInfo { HookKnown = true, Hooked = true, Down = true, DownFor = 9999 }, Mode = "off", Au = Au(Tv, Tv, S("vlc")), Head = @"^SUSPENDED .*\[R\] resume$", StageLabel = "TV / BAR", StageText = "on" },
                new Case { N = "Bluetooth headphones are the default", K = K(), Au = Au(Ep("bt", "Headphones (WH-1000XM4 Stereo)"), Tv, S("chrome", true, false, "Headphones (WH-1000XM4 Stereo)")), Head = @"^PAUSED .*Headphones \(WH-1000XM4.*\[O\]", StageLabel = "TV / BAR", StageText = "not in use", Shows = @"PAUSED  \d" },
                new Case { N = "headphones default, vlc still on the TV", K = K(), Shm = Shm(1, 1), Au = Au(Ep("bt", "Headphones"), Tv, S("vlc"), S("chrome", true, false, "Headphones")), Head = "^UPMIXING +stereo from vlc", Note = "chrome -> Headphones", StageLabel = "TV / BAR", StageText = "not default" },
                new Case { N = "layout set to stereo", Layout = "stereo", K = K("stereo (0x3) 48000 Hz"), Shm = Shm(4), Au = Au(Tv, Tv), Head = "^HALTED .*layout is set to stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV offers stereo only", K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = "^HALTED .*stereo only", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, link still there", TvAsleep = true, K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = @"^TV OFF .*wakes\.$", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, vlc playing", TvAsleep = true, K = K("stereo (0x3) 48000 Hz"), Shm = Shm(4), Au = Au(Tv, Tv, S("vlc")), Head = "^TV OFF .*vlc plays in stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, output gone", TvAsleep = true, K = K("", false), Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = "^TV OFF", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "TV asleep, surround still works", TvAsleep = true, K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "TV / BAR", StageText = "on" },
                new Case { N = "TV asleep, layout set to stereo", TvAsleep = true, Layout = "stereo", K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = "^HALTED .*layout is set to stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, headphones", TvAsleep = true, K = K("stereo (0x3) 48000 Hz"), Au = Au(Ep("bt", "Headphones"), Tv, S("chrome", true, false, "Headphones")), Head = "^PAUSED", StageLabel = "TV / BAR", StageText = "not in use" },
                new Case { N = "TV asleep and not hooked", TvAsleep = true, K = K("stereo (0x3) 48000 Hz", true, false), Au = Au(Tv, Tv), Head = "^HALTED .*not hooked", StageLabel = "EQUALIZER APO", StageText = "NOT hooked" },
                new Case { N = "output not hooked", K = K("5.1 (0x60F) 48000 Hz", true, false), Au = Au(Tv, Tv), Head = "^HALTED .*not hooked", StageLabel = "EQUALIZER APO", StageText = "NOT hooked" },
                new Case { N = "original stereo mode", Mode = "off", K = K(), Au = Au(Tv, Tv, S("vlc")), Head = "^ORIGINAL", StageLabel = "ROOMFILL", StageText = "bypass" },
                new Case { N = "exclusive / bitstream", K = K(), Au = Au(Tv, Tv, S("vlc")), Head = "^BYPASSED vlc", StageLabel = "ROOMFILL", StageText = "asleep" },
                new Case { N = "real 5.1 playing", K = K(), Shm = Shm(2, 3), Au = Au(Tv, Tv, S("vlc")), Head = "^REAL SURROUND +vlc sends", StageLabel = "ROOMFILL", StageText = "pass-thru" },
                new Case { N = "upmixing with AI", K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc"), S("chrome", false)), Head = "^UPMIXING +stereo from vlc -> 6 ch, AI steering", StageLabel = "AI ASSIST", StageText = "ACTIVE" },
                new Case { N = "AI yielding to a game", K = K(), Shm = Shm(1, 2, "steam app 440", 8 + 16 + 32 + 2), Au = Au(Tv, Tv, S("hl2")), Head = "^UPMIXING .*AI is paused", Note = @"AI paused: PC busy \(steam app 440\)", StageLabel = "AI ASSIST", StageText = "YIELDING" },
                new Case { N = "AI sidecar dead", K = K(), Shm = dead, Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING .*AI not running", Note = "sidecar is not running", StageLabel = "AI ASSIST", StageText = "down" },
                new Case { N = "DSP mode", Mode = "dsp", K = K(), Shm = Shm(1, 3), Au = Au(Tv, Tv, S("vlc")), Head = @"plain DSP\.$", StageLabel = "AI ASSIST", StageText = "off" },
                new Case { N = "idle", K = K(), Shm = Shm(3, 3), Au = Au(Tv, Tv), Head = "^READY", StageLabel = "ROOMFILL", StageText = "idle" },
                new Case { N = "other output playing too", K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc"), S("discord", true, false, "Headset")), Head = "^UPMIXING", Note = "also playing on other outputs: discord -> Headset", StageLabel = "APPS", StageText = "1 playing" },
                new Case { N = "limiter working hard", K = K(), Shm = hot, Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", Note = @"limiter working hard \(-6.5 dB\)", StageLabel = "ROOMFILL", StageText = "UPMIX" },
                new Case { N = "no Core Audio data", K = K(), Shm = Shm(1, 1), Au = null, Head = "^UPMIXING +stereo -> 6 ch", StageLabel = "ROOMFILL", StageText = "UPMIX" },
                new Case { N = "night mode and voices on", Night = 1, Boost = 1, K = K(), Shm = Extras(1, 1, 1, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "ROOMFILL", StageText = "UPMIX", Shows = @"night mode .*holding back 11.5 dB[\s\S]*voices +\+6 dB over the rest *$" },
                new Case { N = "night mode, real 5.1", Night = 1, Boost = .5, K = K(), Shm = Extras(2, 3, .5f, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^REAL SURROUND", StageLabel = "ROOMFILL", StageText = "pass-thru", Note = "night mode / voices are shaping it", Shows = @"voices +\+3 dB over the rest *$" },
                new Case { N = "voices without the AI", Mode = "dsp", Boost = 1, K = K(), Shm = Extras(1, 3, 1, 0), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "AI ASSIST", StageText = "off", Shows = @"voices .*waits for the AI" },
                new Case { N = "night mode, old plugin", Night = 1, K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "ROOMFILL", StageText = "UPMIX", Note = @"isn't using them.*\[R\]" },
                new Case { N = "7.1 output", K = K("7.1 (0x63F) 48000 Hz"), Shm = ((Func<ShmView>)(() => { var s = Shm(1, 1); s.Channels = 8; return s; }))(), Au = Au(Tv, Tv, S("vlc")), Head = "-> 8 ch", StageLabel = "WINDOWS MIX", StageText = "7.1 48 kHz" },
            };
            int fail = 0;
            foreach (var t in cases)
            {
                var c = new Ctx { Shm = t.Shm, Au = t.Au, K = t.K, Mode = t.Mode, Layout = t.Layout, Version = "test", Installed = "test", AiInstalled = true, Suspended = t.Suspended, TvAsleep = t.TvAsleep, Update = new UpdateInfo { State = "ready", Version = "10.20.30" }, Audiodg = "1.0%", Night = t.Night, Boost = t.Boost };
                var d = Dashboard.Diagnose(c);
                bool ok = Regex.IsMatch(d.Head, t.Head);
                var st = d.Stages.FirstOrDefault(s => s.Label == t.StageLabel);
                ok &= st != null && st.Text == t.StageText;
                if (t.Note != null) ok &= Regex.IsMatch(string.Join("\n", d.Notes.Select(n => n.T).ToArray()), t.Note);
                int wide = -1;
                try
                {
                    var fr = new Dashboard().Build(c, "", 104, 5); wide = fr.Count(l => Fb.Len(l) > 104);
                    if (t.Shows != null) ok &= Regex.IsMatch(string.Join("\n", fr.Select(l => string.Concat(l.Select(g => g.T).ToArray())).ToArray()), t.Shows, RegexOptions.Multiline);
                } catch (Exception e) { Console.WriteLine("      render error: " + e); }
                ok &= wide == 0;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + t.N.PadRight(38) + d.Head);
                if (!ok) { fail++; Console.WriteLine("      stage " + t.StageLabel + " = " + (st == null ? "?" : st.Text) + " (want " + t.StageText + "); notes: " + string.Join(" | ", d.Notes.Select(n => n.T).ToArray()) + "; lines over 104: " + wide); }
            }
            // every combination of states must give a headline and a frame that fits
            int combos = 0, broken = 0; string firstBroken = "";
            var bt = Ep("bt", "Headphones (a very long Bluetooth name that goes on and on Stereo)"); var off = Ep("tv", "INSIGNIA-TV", false);
            var snaps = new Snap[] { null, new Snap(), Au(null, null), Au(null, off), Au(bt, null), Au(bt, off, S("chrome", true, false, "Headphones")), Au(bt, Tv), Au(bt, Tv, S("vlc")), Au(Tv, Tv), Au(Tv, Tv, S("vlc"), S("a process with a really long name.exe"), S("discord", true, false, "Headset")) };
            var oddShm = Shm(1, 1); oddShm.Rate = 96000; oddShm.InferMs = float.NaN; oddShm.LimiterDb = float.NegativeInfinity; oddShm.Dialogue = float.NaN; oddShm.Corr = float.NaN; oddShm.CentreShare = float.PositiveInfinity; oddShm.SceneId = 99; oddShm.Channels = 0; oddShm.Reason = "";
            foreach (string mo in new[] { "off", "dsp", "ai", "matrix", "weird" }) foreach (string la in new[] { "auto", "stereo", "" })
                foreach (var ki in new[] { new KeeperInfo(), K(), K("", false), K("stereo (0x3) 48000 Hz"), K("5.1 (0x60F) 48000 Hz", true, false), K("?") })
                    foreach (var sn in snaps) foreach (var sh in new[] { null, Shm(0, 0), Shm(1, 1), Shm(1, 2), Shm(2, 3), Shm(3, 3), Shm(4, 0), Shm(77, 77), dead, oddShm })
                    {
                        combos++;
                        try
                        {
                            var x = new Ctx { Shm = sh, Au = sn, K = ki, Mode = mo, Layout = la, Version = "test", Installed = "", AiInstalled = combos % 2 == 0, Night = combos % 3 == 0 ? 1 : 0, Boost = combos % 5 == 0 ? .5 : 0, TvAsleep = combos % 11 < 4 };
                            var dg = Dashboard.Diagnose(x); var fr = new Dashboard().Build(x, "", combos % 7 == 0 ? 80 : 104, 5);
                            string js = Json.BuildState(x, dg, new List<Tuple<string, string, Col>>(), null, null, null, false);
                            int wmax = fr.Max(l => Fb.Len(l)), wlim = combos % 7 == 0 ? 80 : 104;
                            if (dg.Head.Length < 5 || (wmax > wlim && wlim == 104) || Regex.IsMatch(js, @"[:,\[]-?(NaN|Infinity)")) { broken++; if (firstBroken.Length == 0) firstBroken = "width " + wmax + "/" + wlim + ", json " + (Regex.IsMatch(js, @"[:,\[]-?(NaN|Infinity)")) + ", mode " + mo + ": " + dg.Head; }
                        }
                        catch (Exception e) { broken++; if (firstBroken.Length == 0) firstBroken = e.ToString(); }
                    }
            Console.WriteLine((broken == 0 ? "PASS  " : "FAIL  ") + combos + " state combinations draw and export cleanly" + (broken == 0 ? "" : ": " + broken + " don't, first: " + firstBroken)); if (broken > 0) fail++;
            var cc = new Ctx { Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), K = K(), Mode = "ai", Version = "test", AiInstalled = true };
            var dash = new Dashboard(); var sw = Stopwatch.StartNew();
            for (int i = 0; i < 200; i++) dash.Build(cc, "", 104, 5);
            Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "frame build: {0:0.00} ms", sw.Elapsed.TotalMilliseconds / 200));
            const string tun = "# Night 1\r\nBoost 0.5\r\ncompanion = on\r\nNight 1\r\n";
            bool tk = Program.TuningValue(tun, "Night") == 1 && Program.TuningValue(tun, "Boost") == .5 && Program.TuningValue("Center 0.9", "Night") == 0 && Program.TuningValue("Night 7", "Night") == 1
                && Program.NextBoost(0) == "boost 3" && Program.NextBoost(.5) == "boost 6" && Program.NextBoost(1) == "boost 0";
            Console.WriteLine((tk ? "PASS  " : "FAIL  ") + "night mode / voices are read from tuning.txt, [V] goes off, +3, +6"); if (!tk) fail++;
            // companion rendering width checks
            var wi = new WebInfo { Running = true, Host = "10.0.0.15", Port = 47621, Url = "http://10.0.0.15:47621/?t=0123456789abcdef0123456789abcdef", ConnectedPhones = 1, LastSeenSec = 2, PublicNetwork = true, Paired = true };
            cc.Web = wi;
            int wDash = new Dashboard().Build(cc, "", 104, 5).Count(l => Fb.Len(l) > 104);
            int wQr = Dashboard.BuildQrModal(wi, "", 104).Count(l => Fb.Len(l) > 104);
            bool qe = Audio.NoSelect(0x1F7) == 0x1B7 && Audio.NoSelect(0) == 0x90 && Audio.NoSelect(0x1B7) == 0x1B7;
            Console.WriteLine((qe ? "PASS  " : "FAIL  ") + "a click in the window can't freeze it (quick edit off)"); if (!qe) fail++;
            Console.WriteLine((wDash == 0 ? "PASS  " : "FAIL  ") + "companion line fits 104 cols");
            Console.WriteLine((wQr == 0 ? "PASS  " : "FAIL  ") + "QR modal fits 104 cols");
            if (wDash != 0) fail++;
            if (wQr != 0) fail++;
            // speaker test view width checks (idle, 5.1 playing, 7.1 picking, done)
            var spIdle = new SpeakerTestSnapshot { Phase = "idle", LayoutCh = 6, PreflightOk = true, Channels = TestSignal.OrderFor(6).ToList() };
            var spPlay = new SpeakerTestSnapshot { Phase = "playing", Playing = true, LayoutCh = 6, Index = 1, Total = 6, Current = "C", CurrentLabel = "Center", Channels = TestSignal.OrderFor(6).ToList(), Results = new List<SpeakerAnswer> { new SpeakerAnswer { Expected = "FL", Result = "ok", By = "tui", At = "12:00:00" } } };
            var sp71 = new SpeakerTestSnapshot { Phase = "waiting", LayoutCh = 8, Index = 4, Total = 8, Current = "BR", CurrentLabel = "Back Right", Channels = TestSignal.OrderFor(8).ToList() };
            var spDone = new SpeakerTestSnapshot { Phase = "done", LayoutCh = 6, PrevMode = "ai", ModeRestored = true, Summary = "speaker test: 4/6 ok, SL heard at SR, SR heard at SL", ReportPath = @"C:\ProgramData\Roomfill\speaker-test-20261221-120000.txt", Channels = TestSignal.OrderFor(6).ToList(), Results = new List<SpeakerAnswer> { new SpeakerAnswer { Expected = "SL", Result = "wrong", HeardAt = "SR", By = "phone", At = "12:00:05" } }, Fixes = new List<string> { "swap detected (SL/SR): check the soundbar's rear pairing / L-R placement and Windows speaker layout (0x60F vs 0x3F)." } };
            int wSpk = Dashboard.BuildSpeakerTest(spIdle, false, 0, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                     + Dashboard.BuildSpeakerTest(spPlay, false, 0, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                     + Dashboard.BuildSpeakerTest(sp71, true, 2, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                     + Dashboard.BuildSpeakerTest(spDone, false, 0, true, "test", "", 104).Count(l => Fb.Len(l) > 104);
            Console.WriteLine((wSpk == 0 ? "PASS  " : "FAIL  ") + "speaker test TUI views fit 104 cols");
            if (wSpk != 0) fail++;
            // room probe TUI view width checks
            var rpIdle = new RoomProbeSnapshot { Phase = "idle", LayoutCh = 6, MaskHex = "0x60F", PreflightOk = true };
            var rpPlay = new RoomProbeSnapshot { Phase = "playing", Playing = true, LayoutCh = 6, MaskHex = "0x60F", CurrentSeat = 1, ActiveChannel = "FR", ProgressPct = 42, PreflightOk = true };
            var rpFix = new RoomAnalysis { Ok = true, Summary = "Uncorrected, the rears are 5.5 ms late and 9.3 dB quieter here.", Notes = new List<string> { "the rears stay 4 dB too quiet here: raise the rear level on the bar, then measure again." } };
            foreach (var sp in TestSignal.OrderFor(8)) rpFix.Channels.Add(new RoomChannelSummary { Name = sp.Name, IsLfe = sp.Name == "LFE", DelayMs = 12.3, TrimDb = -10.4, SeatsValid = 1 });
            var rpFix71 = new RoomAnalysis { Ok = true, LayoutCh = 8, Summary = "x", Channels = rpFix.Channels };
            var rpRev = new RoomProbeSnapshot { Phase = "ready", LayoutCh = 6, MaskHex = "0x60F", PreflightOk = true, ActiveSeat = 1, Seats = new List<SavedSeat> { new SavedSeat { Id = 1, Name = "Sixteen letters!", Fix = rpFix }, new SavedSeat { Id = 2, Name = "Bed", Fix = new RoomAnalysis { Error = new string('x', 200) } } } };
            var rpMap = Dashboard.BuildRoomProbe(rpRev, true, "test", "", 104).Select(Fb.Text).ToList();
            int mapTop = rpMap.FindIndex(l => l.Contains(" FL ")), mapW = rpMap[mapTop].TrimEnd().Length;
            if (Enumerable.Range(mapTop, 10).All(k => rpMap[k].TrimEnd().Length == mapW) && rpMap.Count(l => l.Contains("-10.4 dB")) == 4 && rpMap.Count(l => l.Contains("+12.3 ms")) == 3 && rpMap.Any(l => l.Contains("Sixteen letters!") && l.Trim().Length == mapW - (rpMap[mapTop].Length - rpMap[mapTop].TrimStart().Length))) Console.WriteLine("PASS  room map: straight edges, every speaker's change shown"); else { Console.WriteLine("FAIL  room map: straight edges, every speaker's change shown"); fail++; }
            rpRev.Seats[0].Fix = rpFix71; var rp71 = Dashboard.BuildRoomProbe(rpRev, true, "test", "", 104).Select(Fb.Text).ToList(); rpRev.Seats[0].Fix = rpFix;
            if (rp71.Any(l => l.IndexOf(" SL ") >= 0 && l.IndexOf(" SL ") < l.IndexOf("Sixteen") && l.IndexOf("Sixteen") < l.IndexOf(" SR ")) && rp71.Any(l => l.Contains(" BL "))) Console.WriteLine("PASS  room map: 7.1 has the seat between the sides"); else { Console.WriteLine("FAIL  room map: 7.1 has the seat between the sides"); fail++; }
            int wRp = Dashboard.BuildRoomProbe(rpIdle, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                    + Dashboard.BuildRoomProbe(rpPlay, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                    + Dashboard.BuildRoomProbe(rpRev, true, "test", "", 104).Count(l => Fb.Len(l) > 104);
            Console.WriteLine((wRp == 0 ? "PASS  " : "FAIL  ") + "room probe TUI views fit 104 cols");
            if (wRp != 0) fail++;
            fail += QrSelfTest.Run();
            fail += SpeakerTestSelfTest.Run();
            fail += RoomProbeSelfTest.Run();
            fail += WebSelfTest.Run();
            fail += DialogueSelfTest.Run();
            fail += AbSelfTest.Run();
            // every screen, at three widths: nothing too wide, and only characters the default console font has
            var shown = new List<List<List<Seg>>>(); var glyphs = new HashSet<char>(); int abWide = 0;
            Action<List<List<Seg>>> look = delegate(List<List<Seg>> fr) { foreach (var l in fr) foreach (var g in l) foreach (char x in g.T) if (x > 126) glyphs.Add(x); if (shown != null) shown.Add(fr); };
            foreach (int w in new[] { 80, 104, 118 }) foreach (var s in AbSelfTest.Samples()) { var fr = AbView.Build(s, "", w); look(fr); if (w > 80) abWide += fr.Count(l => Fb.Len(l) > w); }
            Console.WriteLine((abWide == 0 ? "PASS  " : "FAIL  ") + "blind A/B views fit"); if (abWide != 0) fail++;
            foreach (var t in cases) for (int k = 0; k < 3; k++) look(dash.Build(new Ctx { Shm = t.Shm, Au = t.Au, K = t.K, Mode = t.Mode, Layout = t.Layout, AiInstalled = true, Web = wi, Night = t.Night, Boost = t.Boost }, "", 104, 5));
            look(Dashboard.BuildQrModal(wi, "", 104)); look(Dashboard.BuildSpeakerTest(spPlay, false, 0, true, "test", "", 104)); look(Dashboard.BuildSpeakerTest(sp71, true, 2, true, "test", "", 104)); look(Dashboard.BuildSpeakerTest(spDone, false, 0, true, "test", "", 104));
            look(Dashboard.BuildRoomProbe(rpIdle, true, "test", "", 104)); look(Dashboard.BuildRoomProbe(rpPlay, true, "test", "", 104)); look(Dashboard.BuildRoomProbe(rpRev, true, "test", "", 104));
            foreach (bool colour in new[] { true, false }) look(DialogueView.Build(cc, new DialogueSnapshot { Cols = 20, Db = new float[20, DialogueTap.Rows], Mask = new float[20, DialogueTap.Rows] }, colour, "", 104));
            string odd = new string(glyphs.Where(x => Glyph.InConsolas.IndexOf(x) < 0).ToArray());
            Console.WriteLine((odd.Length == 0 && glyphs.Count > 10 ? "PASS  " : "FAIL  ") + "all screens use characters Consolas has (" + glyphs.Count + " kinds)" + string.Concat(odd.Select(x => " U+" + ((int)x).ToString("X4")).ToArray()));
            if (odd.Length != 0 || glyphs.Count <= 10) fail++;
            fail += MouseSelfTest.Run(shown);
            var ui = UpdateInfo.Parse("state=ready\r\nversion=1.2.3\r\n"); bool uk = ui.Ready && ui.Version == "1.2.3" && !UpdateInfo.Parse("").Ready && UpdateInfo.Parse(null).State == "" && UpdateInfo.Parse("state=failed\nversion=2").Text("1").T.Contains("1 kept");
            Console.WriteLine((uk ? "PASS  " : "FAIL  ") + "update state is read"); if (!uk) fail++;
            // dialogue view: what it says in each situation, and that it fits
            var dlOff = Shm(1, 3); var dlDead = Shm(1, 1); dlDead.SideFresh = false;
            var dlMask = new DialogueSnapshot { AnyMask = true };
            foreach (var t in new[] {
                new { N = "AI steering", Mode = "ai", Shm = Shm(1, 1), Want = "^AI ACTIVE" }, new { N = "AI off", Mode = "dsp", Shm = dlOff, Want = @"AI is off.*\[A\]" },
                new { N = "AI yielding", Mode = "ai", Shm = Shm(1, 2, "steam app 440"), Want = @"^AI PAUSED.*steam app 440" }, new { N = "AI not running", Mode = "ai", Shm = dlDead, Want = "isn't running" },
                new { N = "real 5.1", Mode = "ai", Shm = Shm(2, 3), Want = "^REAL SURROUND" }, new { N = "nothing playing", Mode = "ai", Shm = Shm(3, 3), Want = "^READY" },
                new { N = "audio engine asleep", Mode = "ai", Shm = (ShmView)null, Want = "^READY" }, new { N = "original stereo", Mode = "off", Shm = Shm(0, 3), Want = "^ORIGINAL" } })
            {
                var dc = new Ctx { Shm = t.Shm, Au = Au(Tv, Tv), K = K(), Mode = t.Mode, Version = "test", AiInstalled = true };
                string said = DialogueView.Status(dc, dlMask).T; int bad = 0;
                foreach (int w in new[] { 80, 104, 118 }) foreach (bool colour in new[] { true, false })
                {
                    int n = DialogueView.Columns(w); var pic = new DialogueSnapshot { Cols = n, Db = new float[n, DialogueTap.Rows], Mask = new float[n, DialogueTap.Rows], AnyMask = true, Dropped = 12 };
                    bad += DialogueView.Build(dc, pic, colour, "", w).Count(l => Fb.Len(l) > w);
                }
                bool ok = Regex.IsMatch(said, t.Want) && bad == 0;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "dialogue view: " + t.N + "  " + said + (bad > 0 ? "  (" + bad + " lines too wide)" : ""));
                if (!ok) fail++;
            }
            Console.WriteLine();
            Console.WriteLine((fail > 0 ? "FAILED: " : "ALL PASSED: ") + fail + " failure(s)");
            return fail;
        }
    }
}
