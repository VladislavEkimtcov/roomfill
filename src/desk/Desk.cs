// Roomfill desktop fix (opt-in: Roomfill.ps1 wakefix on): puts back what Windows loses when the TV reconnects.
// C# 5 so the .NET Framework csc.exe that ships with Windows can build it:
//   csc /nologo /optimize /target:winexe /out:RoomfillDesk.exe /r:System.Windows.Forms.dll /r:System.Drawing.dll Desk.cs
//
// Runs in the signed-in session (scheduled task "Roomfill Desktop"); the keeper runs as SYSTEM and cannot reach the desktop.
//  1. Wallpaper: Windows sometimes leaves the desktop in its plain background colour. If a picture is set and the desktop
//     is blank in the minute after a screen change, the picture is set again. The setting itself never changes.
//  2. Taskbar: a side taskbar comes back wider than it was, locked or not. Its thickness is remembered (at 100% scaling)
//     and restored. Unlock the taskbar and drag it, and the new thickness is remembered instead.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

namespace RoomfillDesk
{
    static class Program
    {
        const string Explorer = @"Software\Microsoft\Windows\CurrentVersion\Explorer\";
        static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Roomfill");
        static readonly string StatePath = Path.Combine(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Roomfill"), "taskbar.txt");
        static readonly Stopwatch clock = Stopwatch.StartNew();
        const double EventWindow = 60, Settle = 3;     // seconds: a screen change counts this long; let it settle first
        const int MaxTries = 3;

        static double lastEvent = -1e9, lastPaper = -1e9;
        static string screens = "";
        static Bar good;                                // the thickness to keep, at 96 dpi
        static bool wasLocked = true;
        static int barTries, paperTries;

        [STAThread]
        static int Main(string[] args)
        {
            string mode = args.Length > 0 ? args[0] : "";
            if (mode == "--selftest") return SelfTest(args.Length > 1 ? args[1] : null);
            try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
            if (mode == "--probe" && args.Length > 1)      // read-only: what it would see now
            {
                RECT r; IntPtr h = FindWindow("Shell_TrayWnd", null); GetWindowRect(h, out r); Bar b = Load();
                File.WriteAllText(args[1], "taskbar " + (r.R - r.L) + "x" + (r.B - r.T) + " at " + GetDpiForWindow(h) + " dpi, locked=" + Locked() + ", remembered=" + (b == null ? "nothing" : Write(b)) + "; desktop blank " + (Blankness() * 100).ToString("0", CultureInfo.InvariantCulture) + "%\r\n");
                return 0;
            }
            bool first;
            using (var one = new Mutex(true, @"Local\RoomfillDesk", out first))
            {
                if (!first || !Enabled()) return 0;
                Log("started (pid " + Process.GetCurrentProcess().Id + ")");
                good = Load(); screens = Screens();
                lastEvent = Now();                       // signing in counts as a screen change
                var w = new Watcher();
                var t = new System.Windows.Forms.Timer(); t.Interval = 2000;
                int n = 0;
                t.Tick += delegate
                {
                    try { if (++n % 15 == 0 && !Enabled()) { Log("switched off"); Application.Exit(); return; } Tick(); }
                    catch (Exception e) { Log("tick: " + e.Message); }
                };
                t.Start();
                Application.Run();
                GC.KeepAlive(w); GC.KeepAlive(t);
            }
            return 0;
        }

        static double Now() { return clock.Elapsed.TotalSeconds; }

        static bool Enabled()
        {
            try
            {
                foreach (string l in File.ReadAllLines(Path.Combine(Data, "keeper.conf")))
                    if (l.Trim().StartsWith("wakefix", StringComparison.OrdinalIgnoreCase) && l.IndexOf('=') > 0) return l.Substring(l.IndexOf('=') + 1).Trim() == "1";
                return false;
            }
            catch (IOException) { return true; }          // being rewritten: look again later
            catch (UnauthorizedAccessException) { return true; }
        }

        static void Log(string s)
        {
            try
            {
                string p = Path.Combine(Path.Combine(Data, "logs"), "desk.log"); var fi = new FileInfo(p);
                if (fi.Exists && fi.Length > 256 * 1024) { File.Copy(p, p + ".1", true); File.WriteAllText(p, ""); }
                File.AppendAllText(p, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + s + "\r\n");
            }
            catch (Exception) { }
        }

        // ------------------------------------------------------------------ screen changes
        class Watcher : NativeWindow
        {
            public Watcher() { CreateHandle(new CreateParams()); }    // top level and never shown: message-only windows get no broadcasts
            protected override void WndProc(ref Message m)
            {
                if (m.Msg == 0x7E) Changed("display change");
                else if (m.Msg == 0x219) Changed("device change");
                base.WndProc(ref m);
            }
        }
        static void Changed(string why)
        {
            if (Now() - lastEvent > 10) Log(why);
            lastEvent = Now(); barTries = 0; paperTries = 0;
        }
        static string Screens()
        {
            var sb = new StringBuilder();
            foreach (Screen s in Screen.AllScreens) sb.Append(s.DeviceName).Append(s.Bounds).Append(s.Primary);
            return sb.ToString();
        }

        static void Tick()
        {
            string s = Screens(); if (s != screens) { screens = s; Changed("screens changed"); }
            double since = Now() - lastEvent;
            if (since < Settle) return;
            Taskbar(since);
            if (since < EventWindow && paperTries < MaxTries && Now() - lastPaper >= 6) { lastPaper = Now(); Wallpaper(); }
        }

        // ------------------------------------------------------------------ taskbar
        public class Bar { public int Edge; public double Size; }       // edge: 0 left 1 top 2 right 3 bottom
        public enum Act { None, Learn, Fix }

        /// <summary>What to do about the bar as it is now. The user can only change it while it is unlocked.</summary>
        public static Act Decide(Bar good, Bar live, bool locked, bool wasLocked, double sinceEvent)
        {
            if (good == null) return Act.Learn;
            if (good.Edge == live.Edge && Math.Abs(good.Size - live.Size) <= 2) return Act.None;
            if (good.Edge != live.Edge) return sinceEvent < EventWindow ? Act.None : Act.Learn;
            if (sinceEvent < EventWindow) return Act.Fix;
            return locked && wasLocked ? Act.Fix : Act.Learn;
        }

        static void Taskbar(double since)
        {
            if (Environment.OSVersion.Version.Build >= 22000) return;     // Windows 11's taskbar has one size
            IntPtr h = FindWindow("Shell_TrayWnd", null); if (h == IntPtr.Zero) return;
            var d = new APPBARDATA(); d.cb = Marshal.SizeOf(typeof(APPBARDATA)); d.hwnd = h;
            if (((int)SHAppBarMessage(4, ref d) & 1) != 0) return;         // auto-hide: its place moves
            if (SHAppBarMessage(5, ref d) == IntPtr.Zero) return;
            RECT r; if (!GetWindowRect(h, out r)) return;
            uint dpi = GetDpiForWindow(h); if (dpi == 0) return;
            bool side = d.edge == 0 || d.edge == 2;
            int px = side ? r.R - r.L : r.B - r.T;
            bool locked = Locked();
            if (good == null && locked && (good = Saved(d.edge)) != null) { Store(good); Log("taskbar: remembering Windows' own " + Describe(good)); }
            var live = new Bar { Edge = d.edge, Size = px * 96.0 / dpi };
            Act a = Decide(good, live, locked, wasLocked, since);
            wasLocked = locked;
            if (a == Act.Learn) { good = live; barTries = 0; Store(good); Log("taskbar: remembering " + Describe(live)); return; }
            if (a == Act.None || barTries >= MaxTries) return;
            barTries++;
            int want = (int)Math.Round(good.Size * dpi / 96);
            Resize(h, d.edge, r, want, locked);
            RECT q; GetWindowRect(h, out q);
            Log("taskbar: " + px + " px -> " + (side ? q.R - q.L : q.B - q.T) + " px (wanted " + want + ")");
        }

        static string Describe(Bar b) { return new[] { "left", "top", "right", "bottom" }[b.Edge & 3] + " " + b.Size.ToString("0.#", CultureInfo.InvariantCulture) + " px at 100%"; }

        public static RECT Target(int edge, RECT r, int want)
        {
            if (edge == 0) r.R = r.L + want; else if (edge == 2) r.L = r.R - want; else if (edge == 1) r.B = r.T + want; else r.T = r.B - want;
            return r;
        }

        /// <summary>The messages that dragging its edge sends. A locked taskbar ignores them, so it is unlocked meanwhile.</summary>
        static void Resize(IntPtr h, int edge, RECT r, int want, bool locked)
        {
            if (locked) { Send(h, 0x111, 424, IntPtr.Zero); Thread.Sleep(400); }        // its menu's "Lock the taskbar"
            IntPtr p = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(RECT)));
            try
            {
                RECT t = Target(edge, r, want); Marshal.StructureToPtr(t, p, false);
                Send(h, 0x231, 0, IntPtr.Zero); Send(h, 0x214, new[] { 2, 6, 1, 3 }[edge & 3], p);   // WM_ENTERSIZEMOVE, WM_SIZING
                t = (RECT)Marshal.PtrToStructure(p, typeof(RECT));
                SetWindowPos(h, IntPtr.Zero, t.L, t.T, t.R - t.L, t.B - t.T, 0x14);
                Send(h, 0x232, 0, IntPtr.Zero); Thread.Sleep(400);
            }
            finally
            {
                Marshal.FreeHGlobal(p);
                if (locked && !Locked()) { Send(h, 0x111, 424, IntPtr.Zero); Thread.Sleep(200); }
            }
        }

        static bool Locked()
        {
            using (RegistryKey k = Registry.CurrentUser.OpenSubKey(Explorer + "Advanced"))
            { object v = k == null ? null : k.GetValue("TaskbarSizeMove"); return !(v is int) || (int)v == 0; }
        }
        /// <summary>What Windows itself last saved, which can still be right when the live bar no longer is.</summary>
        static Bar Saved(int edge)
        {
            using (RegistryKey k = Registry.CurrentUser.OpenSubKey(Explorer + "StuckRects3"))
                return k == null ? null : Parse(k.GetValue("Settings") as byte[], edge);
        }
        public static Bar Parse(byte[] b, int edge)
        {
            if (b == null || b.Length < 44 || b[12] != edge) return null;
            int size = BitConverter.ToInt32(b, edge == 0 || edge == 2 ? 16 : 20), dpi = BitConverter.ToInt32(b, 40);
            if (dpi < 96 || dpi > 960) return null;
            double s = size * 96.0 / dpi; return s < 20 || s > 600 ? null : new Bar { Edge = edge, Size = s };
        }
        static Bar Load() { try { return Read(File.ReadAllText(StatePath)); } catch (IOException) { return null; } catch (UnauthorizedAccessException) { return null; } }
        public static Bar Read(string s)
        {
            string[] p = s.Split(new[] { ' ', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries); int e; double z;
            return p.Length == 2 && int.TryParse(p[0], out e) && e >= 0 && e <= 3 && double.TryParse(p[1], NumberStyles.Float, CultureInfo.InvariantCulture, out z) && z >= 20 && z <= 600 ? new Bar { Edge = e, Size = z } : null;
        }
        public static string Write(Bar b) { return b.Edge + " " + b.Size.ToString("0.##", CultureInfo.InvariantCulture); }
        static void Store(Bar b)
        {
            try { Directory.CreateDirectory(Path.GetDirectoryName(StatePath)); File.WriteAllText(StatePath, Write(b)); }
            catch (Exception e) { Log("could not save the taskbar width: " + e.Message); }
        }

        // ------------------------------------------------------------------ wallpaper
        static void Wallpaper()
        {
            var sb = new StringBuilder(520); SystemParametersInfo(0x73, 520, sb, 0); string path = sb.ToString();
            if (path.Length == 0 || !File.Exists(path)) return;            // a plain colour is what the user chose
            double blank = Blankness(); if (blank < 0.9) return;
            paperTries++;
            bool ok = SystemParametersInfo(0x14, 0, new StringBuilder(path), 0);   // 0: not saved again, it is already the setting
            Thread.Sleep(700);
            Log("wallpaper: desktop was blank (" + (blank * 100).ToString("0") + "%), drawn again " + (ok ? "ok" : "failed") + ", now " + (Blankness() * 100).ToString("0") + "%");
        }

        /// <summary>How much of the desktop, under all windows, is exactly the plain background colour. -1: could not look.</summary>
        static double Blankness()
        {
            IntPtr h = FindWindow("Progman", null); RECT r;
            if (h == IntPtr.Zero || !GetWindowRect(h, out r) || r.R - r.L < 100 || r.B - r.T < 100) return -1;
            using (var b = new Bitmap(160, 90, PixelFormat.Format32bppRgb))
            {
                using (Graphics g = Graphics.FromImage(b))
                {
                    IntPtr to = g.GetHdc(), from = GetDC(h);
                    try { SetStretchBltMode(to, 3); if (!StretchBlt(to, 0, 0, 160, 90, from, 0, 0, r.R - r.L, r.B - r.T, 0x00CC0020)) return -1; }
                    finally { ReleaseDC(h, from); g.ReleaseHdc(to); }
                }
                return Share(b, ColorTranslator.FromWin32(GetSysColor(1)));
            }
        }
        public static double Share(Bitmap b, Color c)
        {
            int n = 0, want = c.ToArgb() & 0xFFFFFF;
            for (int y = 0; y < b.Height; y++) for (int x = 0; x < b.Width; x++) if ((b.GetPixel(x, y).ToArgb() & 0xFFFFFF) == want) n++;
            return n / (double)(b.Width * b.Height);
        }

        // ------------------------------------------------------------------ self-test (no desktop needed)
        static int SelfTest(string report)
        {
            int fail = 0; var log = new StringBuilder();
            Action<string, bool> check = delegate(string n, bool ok) { log.AppendLine((ok ? "PASS  " : "FAIL  ") + n); if (!ok) fail++; };
            var g = new Bar { Edge = 0, Size = 62.7 }; var wide = new Bar { Edge = 0, Size = 108 }; var bottom = new Bar { Edge = 3, Size = 40 };
            check("nothing remembered: remember", Decide(null, g, true, true, 1e9) == Act.Learn);
            check("same width: nothing", Decide(g, new Bar { Edge = 0, Size = 62 }, true, true, 5) == Act.None);
            check("wider after a screen change: fix", Decide(g, wide, true, true, 5) == Act.Fix);
            check("wider after a screen change, unlocked: fix", Decide(g, wide, false, false, 5) == Act.Fix);
            check("wider while locked, change missed: fix", Decide(g, wide, true, true, 1e9) == Act.Fix);
            check("user drags it while unlocked: remember", Decide(g, wide, false, false, 1e9) == Act.Learn);
            check("user dragged it and locked it: remember", Decide(g, wide, true, false, 1e9) == Act.Learn);
            check("moved to another edge: remember", Decide(g, bottom, false, false, 1e9) == Act.Learn);
            check("another edge during a screen change: wait", Decide(g, bottom, true, true, 5) == Act.None);
            var r = new RECT { L = 0, T = 0, R = 324, B = 2160 };
            RECT a = Target(0, r, 188), b = Target(2, new RECT { L = 3516, T = 0, R = 3840, B = 2160 }, 188), c = Target(3, new RECT { L = 0, T = 2000, R = 3840, B = 2160 }, 120), d = Target(1, new RECT { L = 0, T = 0, R = 3840, B = 200 }, 120);
            check("target on every edge", a.R == 188 && a.L == 0 && b.L == 3652 && b.R == 3840 && c.T == 2040 && c.B == 2160 && d.B == 120 && d.T == 0);
            var s = new byte[48]; s[12] = 0; BitConverter.GetBytes(188).CopyTo(s, 16); BitConverter.GetBytes(120).CopyTo(s, 20); BitConverter.GetBytes(288).CopyTo(s, 40);
            Bar p = Parse(s, 0);
            check("Windows' saved width at 300%", p != null && Math.Abs(p.Size - 62.67) < 0.01);
            check("Windows' saved width: other edge, short, empty", Parse(s, 3) == null && Parse(new byte[8], 0) == null && Parse(null, 0) == null);
            Bar q = Read(Write(g)); check("remembered width survives the file", q != null && q.Edge == 0 && Math.Abs(q.Size - 62.7) < 0.01);
            check("damaged file ignored", Read("") == null && Read("0 NaN") == null && Read("9 60") == null && Read("0 5000") == null && Read("x y z") == null);
            using (var bmp = new Bitmap(160, 90))
            {
                using (Graphics gr = Graphics.FromImage(bmp)) gr.Clear(Color.Black);
                check("blank desktop is seen", Share(bmp, Color.Black) == 1);
                using (Graphics gr = Graphics.FromImage(bmp)) gr.FillRectangle(Brushes.DarkOrange, 0, 0, 160, 45);
                check("a picture is not blank", Math.Abs(Share(bmp, Color.Black) - 0.5) < 0.01);
            }
            log.AppendLine(fail == 0 ? "ALL PASSED" : fail + " FAILED");
            if (report != null) File.WriteAllText(report, log.ToString()); else Console.Write(log.ToString());   // a windowed program has no console of its own
            return fail == 0 ? 0 : 1;
        }

        // ------------------------------------------------------------------ interop
        [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
        [StructLayout(LayoutKind.Sequential)] struct APPBARDATA { public int cb; public IntPtr hwnd; public int msg, edge; public RECT rc; public IntPtr lparam; }
        static void Send(IntPtr h, uint m, int w, IntPtr l) { IntPtr res; SendMessageTimeout(h, m, new IntPtr(w), l, 2, 3000, out res); }
        [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr c);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string name);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int ht, uint f);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint ms, out IntPtr res);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool SystemParametersInfo(uint a, uint n, StringBuilder s, uint f);
        [DllImport("user32.dll")] static extern int GetSysColor(int i);
        [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
        [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
        [DllImport("gdi32.dll")] static extern int SetStretchBltMode(IntPtr dc, int m);
        [DllImport("gdi32.dll")] static extern bool StretchBlt(IntPtr d, int x, int y, int w, int h, IntPtr s, int sx, int sy, int sw, int sh, uint rop);
        [DllImport("shell32.dll")] static extern IntPtr SHAppBarMessage(uint m, ref APPBARDATA d);
    }
}
