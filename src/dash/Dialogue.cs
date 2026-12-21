// RoomfillDash, dialogue view ([D]): what the AI hears as speech, right now.
// A scrolling spectrogram of the stereo input (mid = (L+R)/2) with the AI's dialogue mask as a tint.
// Read-only, and it only costs anything while the view is open: DialogueTap runs a reader thread between
// Start() and Stop(), pulling the plugin's shared-memory rings (shm_layout.h) into its own ~12 s history.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO.MemoryMappedFiles;
using System.Linq;
using System.Text;
using System.Threading;

namespace RoomfillDash
{
    /// <summary>One picture's worth of data. [column, row]; row 0 is the lowest frequency.</summary>
    public class DialogueSnapshot
    {
        public int Cols, Frames, Dropped;
        public float[,] Db = new float[0, 0];       // dBFS (full-scale sine = 0); NaN = no audio for that moment
        public float[,] Mask = new float[0, 0];     // 0..1, energy-weighted; NaN = the AI had no say
        public double IdleSec = 1e9;                // since the last new frame
        public float Top = -20;                     // level drawn as full brightness
        public bool AnyMask;
    }

    public sealed class DialogueTap : IDisposable
    {
        public const int Hop = 480, Fft = 960, Bins = 481, Ring = 64, Rows = 40, History = 1200, PerCol = 10;
        public const double LoHz = 80, HiHz = 8000;
        const int OffInIdx = 512, OffMaskIdx = OffInIdx + 8 * Ring, OffInData = OffMaskIdx + 8 * Ring, OffMaskData = OffInData + 4 * Ring * 2 * Hop;
        public const int Size = OffMaskData + 4 * Ring * Bins;
        const int N = 1024;                         // the 960-sample window zero-padded to a power of two
        const int Settle = 14;                      // masks trail the audio by up to ~12 frames: draw only settled ones

        readonly Func<MemoryMappedViewAccessor> open;
        readonly object gate = new object();
        MemoryMappedViewAccessor v;
        Thread th; volatile bool stop;

        // history ring, by frame number
        readonly long[] idx = new long[History];
        readonly bool[] has = new bool[History];
        readonly float[,] pow = new float[History, Rows], msk = new float[History, Rows];
        readonly float[][] spec = new float[Ring][];      // full spectra of the newest frames, waiting for their mask
        long last = -1; int frames, dropped; DateTime lastNew = DateTime.MinValue; float top = -20;

        readonly float[] prevMid = new float[Hop], hopBuf = new float[2 * Hop], maskBuf = new float[Bins], win = new float[Fft];
        readonly double[] re = new double[N], im = new double[N], cos = new double[N / 2], sin = new double[N / 2];
        long prevIdx = -1; double norm; int rate = 48000;

        public DialogueTap() : this(OpenShared) { }
        public DialogueTap(Func<MemoryMappedViewAccessor> opener)
        {
            open = opener;
            double sum = 0;
            for (int i = 0; i < Fft; i++)
            {
                double s = Math.Sin(0.5 * Math.PI * (i + 0.5) / (Fft / 2));      // the same window as the plugin and the AI
                win[i] = (float)Math.Sin(0.5 * Math.PI * s * s); sum += win[i];
            }
            norm = 4 / (sum * sum);
            for (int i = 0; i < N / 2; i++) { cos[i] = Math.Cos(2 * Math.PI * i / N); sin[i] = -Math.Sin(2 * Math.PI * i / N); }
            for (int i = 0; i < Ring; i++) spec[i] = new float[N / 2 + 1];
            Clear();
        }

        static MemoryMappedViewAccessor OpenShared()
        {
            using (var m = MemoryMappedFile.OpenExisting(@"Global\RoomfillUpmix-v3", MemoryMappedFileRights.Read))
                return m.CreateViewAccessor(0, Size, MemoryMappedFileAccess.Read);
        }

        public bool Running { get { return th != null; } }
        public void Start()
        {
            if (th != null) return;
            lock (gate) Clear();
            stop = false;
            th = new Thread(Loop) { IsBackground = true, Name = "dialogue view" };
            th.Start();
        }
        public void Stop()
        {
            var t = th; if (t == null) return;
            stop = true; t.Join(2000); th = null;
            lock (gate) Close();
        }
        public void Dispose() { Stop(); lock (gate) Close(); }
        void Close() { if (v != null) { v.Dispose(); v = null; } }

        void Loop()
        {
            // The rings hold 0.64 s; 60 ms between pulls leaves plenty of slack.
            var reopen = DateTime.MinValue;
            while (!stop)
            {
                // With nothing coming in, let go now and then: a kept view would pin a mapping the audio engine has replaced.
                if (DateTime.UtcNow - lastNew > TimeSpan.FromSeconds(2) && DateTime.UtcNow > reopen)
                {
                    lock (gate) Close();
                    reopen = DateTime.UtcNow.AddSeconds(1);
                }
                Pull();
                Thread.Sleep(60);
            }
        }

        void Clear()
        {
            for (int i = 0; i < History; i++) { idx[i] = -1; has[i] = false; }
            last = -1; prevIdx = -1; frames = 0; dropped = 0; top = -20;
        }

        /// <summary>Takes everything new from the rings. Returns the number of new frames.</summary>
        public int Pull()
        {
            lock (gate)
            {
                try
                {
                    if (v == null) v = open();
                    if (v.ReadUInt32(0) != 0x31464D52u || v.ReadUInt32(4) != 3 || v.ReadUInt32(12) != Hop || v.ReadUInt32(16) != Bins || v.ReadUInt32(20) != Ring) { Close(); return 0; }
                    int r = (int)v.ReadUInt32(8); if (r >= 8000 && r <= 384000) rate = r;
                    long w = v.ReadInt64(32);
                    if (w < 0) return 0;
                    if (w < last || w - last > History) Clear();          // the plugin restarted, or a long pause
                    long from = Math.Max(last + 1, w - (Ring - 4));
                    if (last >= 0 && from > last + 1) dropped += (int)(from - last - 1);
                    int got = 0;
                    for (long f = Math.Max(0, from); f <= w; f++) if (TakeAudio(f)) got++;
                    last = w;
                    for (long f = Math.Max(0, w - (Ring - 4)); f <= w; f++) TakeMask(f);
                    if (got > 0) { frames += got; lastNew = DateTime.UtcNow; }
                    return got;
                }
                catch { Close(); return 0; }                              // no audio engine yet
            }
        }

        bool TakeAudio(long f)
        {
            int slot = (int)(f % Ring);
            if (v.ReadInt64(OffInIdx + 8 * slot) != f) return false;
            v.ReadArray(OffInData + 4L * slot * 2 * Hop, hopBuf, 0, 2 * Hop);
            Thread.MemoryBarrier();
            // The plugin writes a slot's audio before its number, so an unchanged number doesn't prove the audio is
            // whole. It does as long as the writer hasn't come round to this slot again.
            if (v.ReadInt64(OffInIdx + 8 * slot) != f || v.ReadInt64(32) - f > Ring - 2) return false;

            // like the AI: frame f covers hops f-1 and f
            bool cont = prevIdx == f - 1;
            for (int i = 0; i < N; i++) im[i] = re[i] = 0;
            for (int i = 0; i < Hop; i++)
            {
                float m = 0.5f * (hopBuf[i] + hopBuf[Hop + i]);
                if (float.IsNaN(m) || float.IsInfinity(m)) m = 0;
                if (cont) re[i] = prevMid[i] * win[i];
                re[Hop + i] = m * win[Hop + i];
                prevMid[i] = m;
            }
            prevIdx = f;
            if (!cont) return false;                                      // half a window would smear a click over all rows
            Transform();
            var s = spec[slot];
            for (int k = 0; k <= N / 2; k++) s[k] = (float)((re[k] * re[k] + im[k] * im[k]) * norm);
            int h = (int)(f % History);
            idx[h] = f; has[h] = false;
            double hz = (double)rate / N;
            for (int row = 0; row < Rows; row++)
            {
                int a, b; Span(row, hz, N / 2, out a, out b);
                float p = 0; for (int k = a; k <= b; k++) p = Math.Max(p, s[k]);
                pow[h, row] = p; msk[h, row] = 0;
            }
            return true;
        }

        void TakeMask(long f)
        {
            int h = (int)(f % History), slot = (int)(f % Ring);
            if (idx[h] != f || has[h]) return;
            if (v.ReadInt64(OffMaskIdx + 8 * slot) != f) return;
            v.ReadArray(OffMaskData + 4L * slot * Bins, maskBuf, 0, Bins);
            Thread.MemoryBarrier();
            if (v.ReadInt64(OffMaskIdx + 8 * slot) != f) return;
            var s = spec[slot];
            double hz = (double)rate / N, mhz = (double)rate / Fft;
            for (int row = 0; row < Rows; row++)
            {
                int a, b; Span(row, hz, N / 2, out a, out b);
                double e = 1e-20, t = 0;
                for (int k = a; k <= b; k++)
                {
                    float m = maskBuf[Math.Min(Bins - 1, (int)Math.Round(k * hz / mhz))];
                    if (!(m >= 0)) m = 0; if (m > 1) m = 1;
                    double p = s[k] + 1e-14; e += p; t += p * m;
                }
                msk[h, row] = (float)(t / e);
            }
            has[h] = true;
        }

        public static double RowHz(double row) { return LoHz * Math.Pow(HiHz / LoHz, row / Rows); }
        /// <summary>The FFT bins a row covers: at least the one nearest its middle (low rows are narrower than a bin).</summary>
        static void Span(int row, double hz, int max, out int a, out int b)
        {
            a = (int)Math.Ceiling(RowHz(row) / hz); b = (int)Math.Ceiling(RowHz(row + 1) / hz) - 1;
            if (b < a) a = b = (int)Math.Round(RowHz(row + 0.5) / hz);
            a = Math.Max(1, Math.Min(max, a)); b = Math.Max(a, Math.Min(max, b));
        }

        void Transform()
        {
            for (int i = 1, j = 0; i < N; i++)
            {
                int bit = N >> 1;
                for (; (j & bit) != 0; bit >>= 1) j ^= bit;
                j ^= bit;
                if (i < j) { double t = re[i]; re[i] = re[j]; re[j] = t; }
            }
            for (int len = 2; len <= N; len <<= 1)
                for (int i = 0, half = len / 2, step = N / len; i < N; i += len)
                    for (int k = 0; k < half; k++)
                    {
                        int p = i + k, q = p + half; double c = cos[k * step], s = sin[k * step];
                        double xr = re[q] * c - im[q] * s, xi = re[q] * s + im[q] * c;
                        re[q] = re[p] - xr; im[q] = im[p] - xi; re[p] += xr; im[p] += xi;
                    }
        }

        /// <summary>The newest `cols` columns (0.1 s each at 48 kHz), newest on the right.</summary>
        public DialogueSnapshot Snapshot(int cols)
        {
            var o = new DialogueSnapshot { Cols = cols, Db = new float[cols, Rows], Mask = new float[cols, Rows] };
            lock (gate)
            {
                o.Frames = frames; o.Dropped = dropped;
                if (lastNew != DateTime.MinValue) o.IdleSec = (DateTime.UtcNow - lastNew).TotalSeconds;
                long end = (last - Settle + 1) / PerCol;                  // first column not complete yet
                float peak = 0;
                for (int c = 0; c < cols; c++)
                {
                    long col = end - cols + c;
                    for (int row = 0; row < Rows; row++)
                    {
                        double p = 0, mp = 0, m = 0; int n = 0;
                        for (long f = col * PerCol; col >= 0 && f < (col + 1) * PerCol; f++)
                        {
                            int h = (int)(f % History);
                            if (idx[h] != f) continue;
                            n++; p += pow[h, row];
                            if (has[h]) { mp += pow[h, row] + 1e-14; m += (pow[h, row] + 1e-14) * msk[h, row]; }
                        }
                        float avg = n > 0 ? (float)(p / n) : 0;
                        o.Db[c, row] = n > 0 ? (float)(10 * Math.Log10(avg + 1e-14)) : float.NaN;
                        o.Mask[c, row] = mp > 0 ? (float)(m / mp) : float.NaN;
                        if (mp > 0) o.AnyMask = true;
                        if (avg > peak) peak = avg;
                    }
                }
                // brightness follows the loudest thing on screen, slowly, and never amplifies near-silence
                float want = Math.Max(-55, Math.Min(0, (float)(10 * Math.Log10(peak + 1e-14))));
                if (peak > 0) top += (want - top) * (want > top ? 0.5f : 0.08f);
                o.Top = top;
            }
            return o;
        }
    }

    public static class DialogueView
    {
        public const float Range = 55;              // dB from full brightness to black
        const int Left = 8;
        public static int Columns(int W) { return Math.Max(20, Math.Min(DialogueTap.History / DialogueTap.PerCol - 3, W - Left - 2)); }

        /// <summary>Grey for sound the AI leaves alone, amber for what it takes as dialogue. Few steps, so runs stay long.</summary>
        public static int Rgb(float db, float mask, float top)
        {
            if (float.IsNaN(db)) return 0x101014;
            double l = Math.Round(Math.Max(0, Math.Min(1, (db - top + Range) / Range)) * 15) / 15;
            double m = float.IsNaN(mask) ? 0 : Math.Round(Math.Max(0, Math.Min(1, mask)) * 6) / 6;
            double g = 12 + 205 * l;
            int r = (int)(g + (12 + 243 * l - g) * m), gr = (int)(g + (12 + 158 * l - g) * m), b = (int)(g + (12 + 8 * l - g) * m);
            return (r << 16) | (gr << 8) | b;
        }

        /// <summary>One line: is the AI steering, and if not, why not and what to do about it.</summary>
        public static Seg Status(Ctx c, DialogueSnapshot s)
        {
            var shm = c.Shm; bool live = shm != null && shm.PluginFresh;
            if (live && shm.Mode == 2) return new Seg("REAL SURROUND is passing through untouched, so the AI isn't needed. To see it work, play something in stereo.", Col.Cyan);
            if (live && shm.Mode == 1)
            {
                if (c.Mode != "ai") return new Seg("The AI is off, and there is nothing to draw without it.  [A] turn it on", Col.Yellow);
                if (!shm.SideFresh) return new Seg("The AI isn't running, so nothing is tinted.  [Esc] then [R] repair", Col.Yellow);
                if (shm.SideState == 2) return new Seg("AI PAUSED: the PC is busy (" + shm.Reason + "). Nothing new is tinted until it resumes.", Col.Yellow);
                if (shm.SideState == 1 && s.AnyMask) return new Seg("AI ACTIVE: amber is what it hears as dialogue and steers to the centre.", Col.Green);
                return new Seg("The AI is starting...", Col.DarkGray);
            }
            return new Seg(Dashboard.Diagnose(c).Head, Col.Yellow);      // off, halted, silent, bypassed
        }

        static string F(string fmt, params object[] a) { return string.Format(CultureInfo.InvariantCulture, fmt, a); }

        public static List<List<Seg>> Build(Ctx c, DialogueSnapshot s, bool color, string msg, int W)
        {
            var f = new Fb();
            string title = " DIALOGUE VIEW ";
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length)), Col.DarkGray); f.W(Glyph.TR, Col.DarkGray); f.NL();
            var st = Status(c, s);
            foreach (string ln in Dashboard.Wrap(st.T, W - 3, 0)) { f.W("  " + ln.TrimStart(), st.C); f.NL(); }
            f.NL();

            // the picture: two rows per line
            int cols = s.Cols, lines = DialogueTap.Rows / 2;
            var marks = new Dictionary<int, string>();
            foreach (var m in new[] { new { Hz = 100.0, T = "100" }, new { Hz = 300.0, T = "300" }, new { Hz = 1000.0, T = "1k" }, new { Hz = 3000.0, T = "3k" }, new { Hz = 7200.0, T = "7k Hz" } })
                marks[(int)(Math.Log(m.Hz / DialogueTap.LoHz) / Math.Log(DialogueTap.HiHz / DialogueTap.LoHz) * DialogueTap.Rows) / 2] = m.T;
            for (int y = lines - 1; y >= 0; y--)
            {
                string t; if (!marks.TryGetValue(y, out t)) t = "";
                f.W(t.PadLeft(Left - 2) + " ", Col.DarkGray); f.W(t.Length > 0 ? "\u2524" : Glyph.V, Col.DarkGray);
                for (int x = 0; x < cols; )
                {
                    int x0 = x;
                    if (color)
                    {
                        int up = Rgb(s.Db[x, 2 * y + 1], s.Mask[x, 2 * y + 1], s.Top), lo = Rgb(s.Db[x, 2 * y], s.Mask[x, 2 * y], s.Top);
                        while (x < cols && Rgb(s.Db[x, 2 * y + 1], s.Mask[x, 2 * y + 1], s.Top) == up && Rgb(s.Db[x, 2 * y], s.Mask[x, 2 * y], s.Top) == lo) x++;
                        f.Px(new string('\u2580', x - x0), up, lo);
                    }
                    else
                    {
                        bool amber; char ch = Shade(s, x, y, out amber); bool a2 = amber;
                        while (x < cols && Shade(s, x, y, out a2) == ch && a2 == amber) x++;
                        f.W(new string(ch, x - x0), amber ? Col.Yellow : Col.Gray);
                    }
                }
                f.NL();
            }
            double sec = cols * DialogueTap.PerCol / 100.0;
            f.W(new string(' ', Left - 1) + "\u2514", Col.DarkGray);
            string l1 = F(" {0:0} s ago ", sec), mid = F(" {0:0} s ", sec / 2), r1 = " now ";
            int g1 = Math.Max(1, cols / 2 - l1.Length - mid.Length / 2), g2 = Math.Max(1, cols - l1.Length - g1 - mid.Length - r1.Length);
            f.W(l1 + Glyph.Rep(Glyph.H, g1) + mid + Glyph.Rep(Glyph.H, g2) + r1, Col.DarkGray); f.NL();
            f.Pad(Left);
            if (color)
            {
                f.W("other sound ", Col.DarkGray); foreach (float d in new[] { -44f, -30f, -15f, 0f }) f.Px("\u2588\u2588", Rgb(d, 0, 0), 0);
                f.W("    dialogue ", Col.DarkGray); foreach (float d in new[] { -44f, -30f, -15f, 0f }) f.Px("\u2588\u2588", Rgb(d, 1, 0), 0);
                f.W("    brighter = louder", Col.DarkGray);
            }
            else { f.W("other sound", Col.Gray); f.W("   dialogue", Col.Yellow); f.W("   denser = louder", Col.DarkGray); }
            f.NL(); f.NL();

            // numbers
            var shm = c.Shm; bool live = shm != null && shm.PluginFresh && shm.Mode == 1;
            bool ai = live && c.Mode == "ai" && shm.SideFresh && shm.SideState == 1;
            Bar(f, "dialogue now", ai, live ? shm.Dialogue : 0, Col.Yellow); f.W("    ");
            Bar(f, "centre share", live, live ? shm.CentreShare : 0, Col.Cyan); f.NL();
            Bar(f, "AI in use", live, live ? shm.NnWeight : 0, Col.Green); f.W("    ");
            f.W("scene        ", Col.DarkGray);
            f.W(ai && shm.SceneId >= 1 && shm.SceneId <= 4 ? Dashboard.SceneNames[shm.SceneId - 1] : "-", Col.Magenta);
            if (s.Dropped > 0) f.W("    " + s.Dropped + " frames missed", Col.DarkYellow);
            f.NL();

            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" "); f.W("[A]", Col.Cyan); f.W(" AI on/off   "); f.W("[Esc]/[D]/[Q]", Col.Cyan); f.W(" back"); f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }

        static void Bar(Fb f, string name, bool on, double x, Col col)
        {
            f.W("  " + name.PadRight(13), Col.DarkGray);
            if (on) { Dashboard.Frac(f, x, 16, col); f.W(F(" {0,3:0}%", 100 * Math.Max(0, Math.Min(1, x))), Col.White); }
            else f.W("-".PadRight(21), Col.DarkGray);
        }

        static char Shade(DialogueSnapshot s, int x, int y, out bool amber)
        {
            amber = false; float a = s.Db[x, 2 * y], b = s.Db[x, 2 * y + 1];
            if (float.IsNaN(a) || float.IsNaN(b)) return ' ';
            bool hi = b > a; float d = hi ? b : a, m = hi ? s.Mask[x, 2 * y + 1] : s.Mask[x, 2 * y];
            int i = (int)Math.Max(0, Math.Min(4, Math.Floor((d - s.Top + Range) / Range * 5)));
            amber = i > 0 && m >= 0.5f;
            return " \u2591\u2592\u2593\u2588"[i];
        }
    }

    // ======================================================================== self-test: synthetic rings with known tones and masks
    public static class DialogueSelfTest
    {
        /// <summary>Plays the plugin's and the sidecar's part in a private mapping.</summary>
        public sealed class FakeRings : IDisposable
        {
            readonly MemoryMappedFile m; public readonly MemoryMappedViewAccessor V; public long Frame = -1;
            const int InData = 512 + 16 * 64, MaskData = InData + 4 * 64 * 960;
            public FakeRings()
            {
                m = MemoryMappedFile.CreateNew(null, DialogueTap.Size); V = m.CreateViewAccessor();
                V.Write(4, 3u); V.Write(8, 48000u); V.Write(12, 480u); V.Write(16, 481u); V.Write(20, 64u); V.Write(32, -1L); V.Write(48, -1L);
                for (int i = 0; i < 128; i++) V.Write(512 + 8 * i, -1L);
                V.Write(0, 0x31464D52u);
            }
            public MemoryMappedViewAccessor Open() { return m.CreateViewAccessor(0, DialogueTap.Size, MemoryMappedFileAccess.Read); }
            public void Audio(float[] lr)
            {
                Frame++; int s = (int)(Frame % 64);
                V.WriteArray(InData + 4L * s * 960, lr, 0, 960); V.Write(512 + 8 * s, Frame); V.Write(32, Frame);
            }
            public void Mask(long f, float[] mask)
            {
                int s = (int)(f % 64); long at = 512 + 8 * 64 + 8 * s;
                V.Write(at, -1L); V.WriteArray(MaskData + 4L * s * 481, mask, 0, 481); V.Write(at, f); V.Write(48, f);
            }
            public void Dispose() { V.Dispose(); m.Dispose(); }
        }

        static float[] Tones(long frame, double hzA, double ampA, double hzB, double ampB, double right)
        {
            var o = new float[960];
            for (int i = 0; i < 480; i++)
            {
                double t = (frame * 480 + i) / 48000.0;
                double x = ampA * Math.Sin(2 * Math.PI * hzA * t) + ampB * Math.Sin(2 * Math.PI * hzB * t);
                o[i] = (float)x; o[480 + i] = (float)(x * right);
            }
            return o;
        }
        static float[] BandMask(double lo, double hi) { var m = new float[481]; for (int k = 0; k < 481; k++) m[k] = k * 50 >= lo && k * 50 <= hi ? 1 : 0; return m; }
        static int RowOf(double hz) { return (int)(Math.Log(hz / DialogueTap.LoHz) / Math.Log(DialogueTap.HiHz / DialogueTap.LoHz) * DialogueTap.Rows); }
        static int fail;
        static void Check(bool ok, string name, string got) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "dialogue: " + name + (got.Length > 0 ? "  (" + got + ")" : "")); if (!ok) fail++; }
        static string N(double x) { return x.ToString("0.00", CultureInfo.InvariantCulture); }

        /// <summary>`frames` frames of 1 kHz at 0.5 + 4 kHz at 0.05; masks trail by 8 frames like the real AI.</summary>
        static void Feed(FakeRings r, DialogueTap t, int frames, bool masks, double right, int pullEvery)
        {
            for (int i = 0; i < frames; i++)
            {
                r.Audio(Tones(r.Frame + 1, 1000, .5, 4000, .05, right));
                if (masks && r.Frame >= 8) r.Mask(r.Frame - 8, BandMask(800, 1250));
                if (i % pullEvery == pullEvery - 1) t.Pull();
            }
            t.Pull();
        }

        public static int Run()
        {
            fail = 0;
            int a = RowOf(1000), b = RowOf(4000);
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Check(t.Pull() == 0 && t.Snapshot(20).Frames == 0, "empty rings give an empty picture", "");
                Feed(r, t, 400, true, 1, 6);
                var s = t.Snapshot(30); int x = 25;
                int peak = Enumerable.Range(0, DialogueTap.Rows).OrderByDescending(k => s.Db[x, k]).First();
                Check(Math.Abs(peak - a) <= 1 && Math.Abs(s.Db[x, peak] + 6) < 1.5, "1 kHz tone lands on its row at -6 dB", "row " + peak + " want " + a + ", " + N(s.Db[x, peak]) + " dB");
                Check(Math.Abs(s.Db[x, b] + 26) < 1.5, "4 kHz tone reads -26 dB", N(s.Db[x, b]) + " dB");
                Check(s.Mask[x, peak] > .95 && s.Mask[x, b] < .05, "mask lands on the voice band only", N(s.Mask[x, peak]) + " / " + N(s.Mask[x, b]));
                Check(Enumerable.Range(0, 30).All(c => !float.IsNaN(s.Mask[c, a])), "late masks are all caught, newest column included", "");
                Check(s.Dropped == 0, "nothing missed at a normal pace", s.Dropped + " missed");

                Feed(r, t, 300, true, 1, 1000);                            // one pull after 3 s: the ring has wrapped
                Check(t.Snapshot(30).Dropped > 200, "frames lost to a stall are counted", t.Snapshot(30).Dropped + " missed");
                Check(float.IsNaN(t.Snapshot(30).Db[10, a]), "and drawn as a gap, not as stale sound", "");

                r.Frame = -1; r.V.Write(32, -1L); for (int i = 0; i < 128; i++) r.V.Write(512 + 8 * i, -1L);
                Feed(r, t, 50, false, 1, 6);
                var s2 = t.Snapshot(30);
                Check(s2.Frames < 60 && !s2.AnyMask && float.IsNaN(s2.Db[0, a]), "a restarted plugin starts a clean picture", s2.Frames + " frames");
            }
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Feed(r, t, 200, false, 1, 6);
                var s = t.Snapshot(10);
                Check(!s.AnyMask && !float.IsNaN(s.Db[5, a]), "without the AI: sound but no tint", "");
                Check(DialogueView.Rgb(-10, float.NaN, 0) == DialogueView.Rgb(-10, 0, 0), "no mask draws grey", "");
            }
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Feed(r, t, 200, false, -1, 6);
                Check(t.Snapshot(10).Db[5, a] < -100, "opposite-phase sound cancels in the mid, as it does for the AI", N(t.Snapshot(10).Db[5, a]) + " dB");
            }
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Feed(r, t, 10, false, 1, 100);
                // audio of a coming frame already half written over slot 11, whose number is still the old one
                for (int i = 0; i < 64; i++) r.Audio(Tones(r.Frame + 1, 1000, .5, 4000, .05, 1));
                r.V.Write(32, r.Frame);
                int before = t.Snapshot(5).Frames; t.Pull(); int n = t.Snapshot(5).Frames - before;
                Check(n <= 60, "slots about to be overwritten are never trusted", n + " of 64 taken");
            }
            // thread start/stop: closing the view must end the reading
            using (var r = new FakeRings())
            {
                int opens = 0;
                var t = new DialogueTap(delegate { Interlocked.Increment(ref opens); return r.Open(); });
                t.Start(); for (int i = 0; i < 30; i++) { r.Audio(Tones(i, 1000, .5, 4000, .05, 1)); Thread.Sleep(5); }
                Thread.Sleep(150); int got = t.Snapshot(5).Frames; t.Stop();
                for (int i = 0; i < 20; i++) r.Audio(Tones(r.Frame + 1, 1000, .5, 4000, .05, 1));
                Thread.Sleep(150);
                Check(got > 20 && !t.Running && t.Snapshot(5).Frames == got, "reads while open, stops when closed", got + " frames");
            }
            var gone = new DialogueTap(delegate { throw new System.IO.FileNotFoundException(); });
            Check(gone.Pull() == 0, "no audio engine: no crash", "");
            return fail;
        }
    }
}
