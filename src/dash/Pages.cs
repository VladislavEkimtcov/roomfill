// Roomfill's window, part 4: the pages. Each one gets a State four times a second (Put), places its controls for a width (Lay),
// and answers a few keys. Whatever changes something goes to the engine; a page never waits for it.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace RoomfillDash
{
    /// <summary>What the pages may ask for. The window answers with the engine; the self-test with nothing.</summary>
    public class Hands
    {
        public Engine E; public Action<string> Spy; public Action<string> Go = delegate { }; public Func<string, string, string> Ask = delegate { return null; }; public Action<string> Copy = delegate { };
        public void Do(string cmd) { if (Spy != null) Spy(cmd); if (E != null) E.Do(cmd); }
    }

    public abstract class Page : Panel
    {
        protected readonly Hands H; protected readonly Panel Body = new Panel(); protected const int Gap = 10; public State S = new State();
        protected Page(Hands h) { H = h; AutoScroll = true; BackColor = Body.BackColor = Ui.T.Bg; Controls.Add(Body); HandleCreated += delegate { Ui.DarkBars(Handle, Ui.T.Dark); }; }
        /// <summary>Places everything for this width and returns the height used.</summary>
        protected abstract int Lay(int w);
        protected abstract void Show(State s);
        public virtual bool Key(Keys k) { return false; }
        /// <summary>The page comes to the front or goes away.</summary>
        public virtual void Front(bool on) { }
        public void Put(State s) { S = s; Show(s); Arrange(); }
        public void Arrange()
        {
            if (Width < 50) return;
            int bar = SystemInformation.VerticalScrollBarWidth, w = Width, h = Lay(w); if (h > Height) { w -= bar; h = Lay(w); }
            var want = new Size(w, Math.Max(h, 1)); if (Body.Size != want) Body.Size = want;
        }
        protected override void OnResize(EventArgs e) { base.OnResize(e); Arrange(); }
        /// <summary>A click must not make the page jump.</summary>
        protected override Point ScrollToControl(Control c) { return c is Btn && !((Btn)c).Focused ? DisplayRectangle.Location : base.ScrollToControl(c); }
        protected static void At(Control c, int x, int y, int w, int h) { var r = new Rectangle(x, y, w, h); if (c.Bounds != r) c.Bounds = r; }
        /// <summary>Left to right, on to the next line when full. Returns the bottom.</summary>
        protected static int Flow(IEnumerable<Control> l, int x, int y, int w, int gap)
        {
            int cx = x, bottom = y, line = 0;
            foreach (var c in l) { if (cx > x && cx + c.Width > x + w) { cx = x; y += line + Ui.S(8); line = 0; } At(c, cx, y, c.Width, c.Height); cx += c.Width + gap; line = Math.Max(line, c.Height); bottom = y + line; }
            return bottom;
        }
        // Control.Visible answers no for everything on a page that isn't in front, so what was asked for is kept here.
        readonly Dictionary<Control, bool> seen = new Dictionary<Control, bool>();
        protected void See(Control c, bool on) { if (Seen(c) == on && seen.ContainsKey(c)) return; seen[c] = on; c.Visible = on; }
        protected bool Seen(Control c) { bool on; return !seen.TryGetValue(c, out on) || on; }
    }

    // ======================================================================== status
    public class StatusPage : Page
    {
        readonly Btn ai, dsp, off, night, v0, v3, v6, seat, stereo, tv, tuning, logs; readonly List<Control> groups = new List<Control>(); readonly Group seatGroup;
        readonly Card path, levels, sources, upmix, aiCard, res, events; readonly History hist = new History();

        public StatusPage(Hands h) : base(h)
        {
            ai = new Btn("Surround + AI", delegate { H.Do("ai"); }, "Stereo becomes surround, and the AI keeps dialogue in the centre  (1; A switches the AI)");
            dsp = new Btn("Surround", delegate { H.Do("dsp"); }, "Stereo becomes surround, without the AI");
            off = new Btn("Original stereo", delegate { H.Do("off"); }, "Stereo stays on the front speakers; real 5.1/7.1 still passes through  (2)");
            night = new Btn("Night mode", delegate { H.Do("night"); }, "Holds back whatever is much louder than the dialogue  (N)");
            v0 = new Btn("Normal", delegate { H.Do("boost 0"); }, "Voices as they are  (V goes round)"); v3 = new Btn("+3 dB", delegate { H.Do("boost 3"); }, "Voices 3 dB over the rest  (V goes round)"); v6 = new Btn("+6 dB", delegate { H.Do("boost 6"); }, "Voices 6 dB over the rest  (V goes round)");
            seat = new Btn("Off", SeatMenu, "The seat the PC's sound is corrected for  (C goes round)"); seat.Fit(130);
            stereo = new Btn("Stereo only", delegate { H.Do("layout"); }, "Sets the TV output to two channels, for example for a headphone game  (L)");
            tv = new Btn("Play on the TV", delegate { H.Do("output_tv"); }, "Makes the TV the Windows output  (O)");
            tuning = new Btn("Tuning", delegate { H.Do("tuning"); }, "Opens tuning.txt  (E)"); logs = new Btn("Logs", delegate { H.Do("logs"); }, "Opens the log folder  (G)");
            seatGroup = new Group("Seat", false, seat);
            groups.AddRange(new Control[] { new Group("Sound", true, ai, dsp, off), new Group("Voices", true, v0, v3, v6), new Group("Loud effects", false, night), seatGroup, new Group("Output", false, tv, stereo), new Group("Files", false, tuning, logs) });
            path = new Card("Signal path", DrawPath); levels = new Card("Levels", DrawLevels); sources = new Card("Sources", DrawSources); upmix = new Card("Upmix", DrawUpmix);
            aiCard = new Card("AI", DrawAi) { Note = "DeepFilterNet3 + YAMNet" }; res = new Card("Resources", DrawRes); events = new Card("Events", DrawEvents);
            Body.Controls.AddRange(groups.ToArray()); Body.Controls.AddRange(new Control[] { path, levels, sources, upmix, aiCard, res, events });
        }

        void SeatMenu()
        {
            var m = new ContextMenuStrip(); Menus.Dress(m); Menus.Seats(m.Items, S, H.Do); m.Closed += delegate { BeginInvoke(new Action(m.Dispose)); };
            m.Show(seat, new Point(0, seat.Height));
        }

        protected override void Show(State s)
        {
            var c = s.C; bool can = !s.Blind && !c.Suspended && s.Busy.Length == 0;
            ai.Put("Surround + AI", c.Mode == "ai", can && c.AiInstalled); dsp.Put("Surround", c.Mode == "dsp", can); off.Put("Original stereo", c.Mode == "off" && !s.Blind, can);
            night.Put("Night mode", c.Night > 0, can);
            v0.Put("Normal", c.Boost < .25 && !s.Blind, can); v3.Put("+3 dB", c.Boost >= .25 && c.Boost < .75, can); v6.Put("+6 dB", c.Boost >= .75, can);
            string name = s.Room.InUse != null ? s.Room.InUse.Name : s.Room.ActiveSeat < 0 ? "Your own" : "Off"; bool wide = seat.Text != name;
            seat.Put(name, s.Room.ActiveSeat != 0, !s.Blind); if (wide) { seat.Fit(130); seatGroup.Arrange(); }
            stereo.Put("Stereo only", c.Layout == "stereo", can); tv.Put("Play on the TV", false, !s.Blind && c.Au != null && c.Au.Target != null && c.Au.Target.Active && (c.Au.Default == null || c.Au.Default.Id != c.Au.Target.Id));
            var shm = c.Shm;
            if (shm != null && shm.PluginFresh) { hist.Push("corr", shm.Corr); hist.Push("centre", shm.CentreShare); hist.Push("rear", shm.RearShare); hist.Push("dlg", shm.Dialogue); hist.Push("infer", shm.InferMs); }
            if (shm != null && shm.TeleFresh) { hist.Push("cpu", shm.CpuOther); hist.Push("gpu", shm.Gpu); }
            bool live = Live;
            levels.Note = live ? "dBFS, from the plugin" : c.Au != null && c.Au.TargetPeaks.Length > 0 ? "peaks, from Windows" : "";
            upmix.Note = live ? Ui.N("limiter {0:0.0} dB", shm.LimiterDb) : "";
            path.Note = "layout " + c.Layout + (c.K.Format.Length > 0 ? " \u2192 " + c.K.Format.Replace(" 48000 Hz", "") : "");
            foreach (var x in new[] { path, levels, sources, upmix, aiCard, res, events }) x.Invalidate();
        }
        bool Live { get { return S.C.Shm != null && S.C.Shm.PluginFresh; } }

        /// <summary>The six stages in one row, or in two when the window is narrow.</summary>
        static int Across(int n, int w) { return w >= n * Ui.S(124) ? n : 3; }
        int NotesHeight(int w) { int h = 0; foreach (var n in S.D.Notes) h += Ui.Height(Ui.Clean(n.T), Ui.Body, w - Ui.S(18)) + Ui.S(4); return h; }

        protected override int Lay(int w)
        {
            int p = Ui.S(16), g = Ui.S(Gap), iw = w - 2 * p, y = Flow(groups, p, Ui.S(4), iw, Ui.S(18)) + Ui.S(12);
            int pw = iw - 2 * Ui.S(Card.Pad), h = Ui.S(Card.Head) + Ui.S(4) + (S.D.Stages.Count > Across(6, pw) ? 2 : 1) * Ui.S(44) + NotesHeight(pw) + Ui.S(4); At(path, p, y, iw, h); y += h + g;
            bool wide = w >= Ui.S(640); int cw = wide ? (iw - g) / 2 : iw, x2 = wide ? p + cw + g : p;
            int lv = Live && S.C.Shm.Channels == 8 ? 10 : 8, up = 8, total = Math.Max(lv + 5, up + 6);
            if (wide)
            {
                At(levels, p, y, cw, Card.For(lv)); At(sources, p, y + Card.For(lv) + g, cw, Card.For(total - lv));
                At(upmix, x2, y, cw, Card.For(up)); At(aiCard, x2, y + Card.For(up) + g, cw, Card.For(total - up)); y += Card.For(up) + g + Card.For(total - up) + g;
                At(res, p, y, cw, Card.For(6)); At(events, x2, y, cw, Card.For(6)); return y + Card.For(6) + p;
            }
            foreach (var t in new[] { Tuple.Create(levels, lv), Tuple.Create(sources, 5), Tuple.Create(upmix, up), Tuple.Create(aiCard, 6), Tuple.Create(res, 6), Tuple.Create(events, 6) }) { At(t.Item1, p, y, cw, Card.For(t.Item2)); y += Card.For(t.Item2) + g; }
            return y + p - g;
        }

        // ---------------------------------------------------------------- drawing
        void DrawPath(Cv v)
        {
            var g = v.G; int n = S.D.Stages.Count, y = v.Y;
            if (n == 0) { v.Text(S.Blind ? "hidden while the blind test runs" : "looking ...", 0, v.W, Col.DarkGray); return; }
            int across = Across(n, v.W), cell = v.W / across, top = y;
            for (int i = 0; i < n; i++)
            {
                var st = S.D.Stages[i]; int col = i % across, x = v.X + col * cell; y = top + i / across * Ui.S(44);
                Ui.Text(g, st.Label == "EQUALIZER APO" ? "Equalizer APO" : st.Label == "TV / BAR" ? "TV / soundbar" : st.Label == "AI ASSIST" ? "AI" : Ui.Cap(st.Label.ToLowerInvariant()), Ui.Small, new Rectangle(x, y, cell - Ui.S(18), Ui.S(18)), Ui.T.Dim);
                v.Y = y + Ui.S(19); v.Dot(col * cell, st.C); Ui.Text(g, Ui.Clean(st.Text), Ui.Bold, new Rectangle(x + Ui.S(13), v.Y, cell - Ui.S(29), Ui.S(20)), Ui.T.Of(st.C));
                if (i < n - 1 && col < across - 1) Ui.Text(g, "\u203A", Ui.Title, new Rectangle(x + cell - Ui.S(18), y + Ui.S(6), Ui.S(17), Ui.S(24)), Ui.T.Faint);
            }
            y += Ui.S(44);
            foreach (var note in S.D.Notes)
            {
                string t = Ui.Clean(note.T); int w = v.W - Ui.S(18), h = Ui.Height(t, Ui.Body, w);
                Ui.Text(g, "\u25B2", Ui.Small, new Rectangle(v.X, y, Ui.S(18), Ui.S(18)), Ui.T.Of(note.C)); Ui.Wrapped(g, t, Ui.Body, new Rectangle(v.X + Ui.S(18), y, w, h + 2), Ui.T.Of(note.C)); y += h + Ui.S(4);
            }
        }

        static void Level(Cv v, string side, string name, double rms, double peak)
        {
            v.Text(side, 0, Ui.S(30), Col.DarkGray); v.Text(name, Ui.S(31), Ui.S(32), name == "C" || name == "L" || name == "R" ? Col.White : Col.Gray);
            v.Meter(Ui.S(64), v.W - Ui.S(64) - Ui.S(50), rms, peak); v.Text(Ui.Db(rms), v.W - Ui.S(44), Ui.S(44), Col.White, Ui.Right); v.Next();
        }
        void DrawLevels(Cv v)
        {
            var shm = S.C.Shm; var au = S.C.Au;
            if (Live)
            {
                for (int i = 0; i < 2; i++) Level(v, i == 0 ? "in" : "", i == 0 ? "L" : "R", shm.InRms[i], shm.InPeak[i]);
                string[] n = shm.Channels == 8 ? new[] { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" } : new[] { "FL", "FR", "C", "LFE", "SL", "SR" };
                for (int i = 0; i < n.Length; i++) Level(v, i == 0 ? "out" : "", n[i], shm.OutRms[i], shm.OutPeak[i]);
            }
            else if (au != null && au.TargetPeaks.Length > 0)
            {
                string[] n = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
                for (int i = 0; i < Math.Min(n.Length, au.TargetPeaks.Length); i++) Level(v, i == 0 ? "out" : "", n[i], au.TargetPeaks[i], au.TargetPeaks[i]);
            }
            else v.Text(S.Blind ? "hidden while the blind test runs" : "no signal: nothing reaches the TV", 0, v.W, Col.DarkGray);
        }

        void DrawSources(Cv v)
        {
            var l = S.C.Au == null ? new List<Session>() : S.C.Au.Sessions.Where(s => s.Process != "system sounds" || s.Active).OrderBy(s => s.Active ? 0 : 1).ThenBy(s => -s.Peak).Take(5).ToList();
            if (l.Count == 0) { v.Text(S.Blind ? "hidden while the blind test runs" : "no app has audio open", 0, v.W, Col.DarkGray); return; }
            foreach (var s in l)
            {
                int nw = Ui.S(120), dw = s.OnTarget ? 0 : Ui.S(86), mw = v.W - nw - Ui.S(20) - dw - Ui.S(54);
                v.Dot(0, s.Active ? Col.Green : Col.DarkGray); v.Text(s.Process, Ui.S(14), nw - Ui.S(8), s.Active ? Col.White : Col.DarkGray, Ui.Left, true);
                if (s.Active) { v.Meter(nw + Ui.S(14), mw, s.Peak, s.Peak); v.Text(Ui.Db(s.Peak), nw + Ui.S(14) + mw + Ui.S(4), Ui.S(44), Col.White, Ui.Right); } else v.Text("paused", nw + Ui.S(14), Ui.S(80), Col.DarkGray);
                if (dw > 0) v.Text("other output", v.W - dw, dw, Col.Yellow, Ui.Right);
                v.Next();
            }
        }

        void Share(Cv v, string label, double x, string say, Col c, string key, double lo, double hi)
        {
            int l = Ui.S(96), b = Ui.S(80), n = Ui.S(74); v.Label(label); v.Bar(l, b, x, c); v.Text(say, l + b, n - Ui.S(8), Col.White, Ui.Right); v.Spark(l + b + n, v.W - l - b - n, hist[key], lo, hi, c); v.Next();
        }
        void DrawUpmix(Cv v)
        {
            var shm = S.C.Shm; var c = S.C;
            if (!Live) { v.Text(S.Blind ? "hidden while the blind test runs" : c.Mode == "off" ? "off: stereo stays stereo" : "waiting for sound", 0, v.W, Col.DarkGray); return; }
            Share(v, "Width", 1 - shm.Corr, Ui.N("corr {0:0.00}", shm.Corr), Col.Cyan, "corr", 1, -1);
            Share(v, "To centre", shm.CentreShare, Ui.N("{0:0}%", 100 * shm.CentreShare), Col.White, "centre", 0, 1);
            Share(v, "To rears", shm.RearShare, Ui.N("{0:0}%", 100 * shm.RearShare), Col.Cyan, "rear", 0, .6);
            float[] p = shm.Params, a = shm.Applied; int t = (v.W - Ui.S(96)) / 3;
            v.Label("Dials"); string[] dn = { "centre", "rears", "lock" }; for (int i = 0; i < 3; i++) v.Text(Ui.N("{0} {1:0.00}", dn[i], p[2 + i] + a[i]), Ui.S(96) + i * t, t); v.Next();
            if (c.Mode == "ai") { v.Label("By scene"); for (int i = 0; i < 3; i++) v.Text(Ui.N("{0:+0.00;-0.00;0.00}", a[i]), Ui.S(96) + i * t, t, Col.Magenta); v.Next(); }
            bool acts = shm.Mode == 1 || shm.Mode == 2;
            if (c.ExtrasReached && c.Mode != "off" && c.Night > 0) v.Row("Night mode", acts && shm.NightDb < -0.5 ? Ui.N("holding back {0:0.0} dB", -shm.NightDb) : "on, nothing too loud", acts && shm.NightDb < -0.5 ? Col.Yellow : Col.White);
            if (c.ExtrasReached && c.Mode != "off" && c.Boost > 0) v.Row("Voices", Ui.N("+{0:0.#} dB over the rest", 6 * c.Boost) + (shm.Mode == 1 && (c.Mode != "ai" || shm.NnWeight < 0.3) ? " (waits for the AI)" : ""));
            var up = TimeSpan.FromSeconds(shm.Hops / 100.0); v.Row("Upmixed", (up.TotalHours >= 1 ? Ui.N("{0} h {1:00} m", (int)up.TotalHours, up.Minutes) : Ui.N("{0} m {1:00} s", up.Minutes, up.Seconds)) + Ui.N(" so far, {0:0}% wet", 100 * shm.MixW), Col.Gray);
        }

        void DrawAi(Cv v)
        {
            var shm = S.C.Shm; var c = S.C;
            string no = S.Blind ? "hidden while the blind test runs" : !c.AiInstalled ? "not installed (reinstall without -NoAI)" : c.Mode != "ai" ? "off in this mode" : shm == null || !shm.SideFresh ? (Live ? "the AI is NOT running" : "waiting for sound") : "";
            if (no.Length > 0) { v.Text(no, 0, v.W, no.Contains("NOT") ? Col.Red : Col.DarkGray); return; }
            int ss = Math.Max(0, Math.Min(3, shm.SideState)); Col sc = ss == 1 ? Col.Green : ss == 2 ? Col.Yellow : Col.DarkGray;
            v.Label("State"); v.Dot(Ui.S(96), sc); v.Text(new[] { "starting", "active", "yielding", "idle" }[ss], Ui.S(110), Ui.S(66), sc); v.Text((shm.Flags & 8) != 0 ? "on GPU (DirectML)" : "on CPU", Ui.S(176), v.W - Ui.S(176), Col.Gray); v.Next();
            if (ss == 2) v.Row("Paused for", shm.Reason, Col.Yellow, true);
            if (ss == 1)
            {
                float d = Live ? shm.Dialogue : 0; Share(v, "Dialogue", d, Ui.N("{0:0}%", 100 * d), Col.Yellow, "dlg", 0, 1);
                int l = Ui.S(96); v.Label("Inference"); v.Text(Ui.N("{0:0.0} ms", shm.InferMs), l, Ui.S(60)); v.Text(Ui.N("w {0:0.00} age {1:0}", shm.NnWeight, shm.MaskAge), l + Ui.S(60), Ui.S(94), Col.DarkGray); v.Spark(l + Ui.S(154), v.W - l - Ui.S(154), hist["infer"], 0, 40, Col.Cyan); v.Next();
            }
            if ((shm.Flags & 32) == 0) { v.Row("Scene", "classifier not loaded", Col.DarkGray); return; }
            int half = (v.W - Ui.S(96)) / 2;
            for (int i = 0; i < 4; i++)
            {
                if (i % 2 == 0) v.Label(i == 0 ? "Scene" : ""); bool on = shm.SceneId == i + 1; int x = Ui.S(96) + (i % 2) * half;
                v.Text(Dashboard.SceneNames[i], x, Ui.S(54), on ? Col.Magenta : Col.DarkGray); v.Bar(x + Ui.S(55), half - Ui.S(103), shm.Score[i], on ? Col.Magenta : Col.DarkGray); v.Text(Ui.N("{0:0.00}", shm.Score[i]), x + half - Ui.S(44), Ui.S(36), on ? Col.White : Col.DarkGray);
                if (i % 2 == 1) v.Next();
            }
        }

        void DrawRes(Cv v)
        {
            var shm = S.C.Shm; var c = S.C; int l = Ui.S(96);
            if (shm != null && shm.TeleFresh)
            {
                v.Row("AI process", Ui.N("CPU {0:0.0}%   {1:0} MB   GPU time {2:0}%", shm.OwnCpu, shm.OwnMb, shm.Duty));
                int half = (v.W - l) / 2; v.Label("This PC"); v.Text(Ui.N("CPU {0:0}%", shm.CpuOther), l, Ui.S(66)); v.Spark(l + Ui.S(66), half - Ui.S(74), hist["cpu"], 0, 100, Col.Gray);
                v.Text(shm.Gpu < 0 ? "GPU -" : Ui.N("GPU {0:0}%", shm.Gpu), l + half, Ui.S(66)); v.Spark(l + half + Ui.S(66), half - Ui.S(66), hist["gpu"], 0, 100, Col.Gray); v.Next();
                v.Row("Graphics", (shm.VramTot > 0 ? Ui.N("memory {0:0.0} of {1:0.0} GB   ", shm.Vram / 1024, shm.VramTot / 1024) : "") + (shm.Temp > 0 ? Ui.N("{0:0} \u00B0C", shm.Temp) : ""), shm.Temp > 80 ? Col.Yellow : Col.White);
                string why = (shm.Flags & 1) != 0 ? "never yields while VLC plays" : (shm.Flags & 2) != 0 ? "armed; a Steam game runs" : (shm.Flags & 4) != 0 ? "armed; a fullscreen app runs" : "armed: yields to games, heavy load";
                v.Row("Yield guard", shm.SideState == 2 ? "yielding to " + shm.Reason : why, shm.SideState == 2 ? Col.Yellow : Col.Gray, shm.SideState == 2);
            }
            else v.Row("AI process", S.Blind ? "hidden during the test" : c.Mode == "ai" ? "reports once sound has played" : "not used in this mode", Col.DarkGray);
            v.Row("Audio engine", c.Audiodg == "-" ? "-" : c.Audiodg == "asleep" ? "asleep" : "CPU " + c.Audiodg, Col.Gray);
            var w = c.Web;
            if (w == null || !w.Running) v.Row("Phone page", "off", Col.DarkGray);
            else if (w.LocalhostOnly) v.Row("Phone page", "only this PC can reach it", Col.Yellow);
            else if (w.Net != null && w.Net.Checked && !w.Net.OkForLan) v.Row("Phone page", "blocked by the firewall", Col.Yellow);
            else v.Row("Phone page", w.ConnectedPhones > 0 ? w.ConnectedPhones + (w.ConnectedPhones == 1 ? " phone" : " phones") + " connected" : "on, no phone connected", w.ConnectedPhones > 0 ? Col.Green : Col.Gray);
        }

        void DrawEvents(Cv v)
        {
            if (S.Events.Count == 0) { v.Text("changes appear here as they happen", 0, v.W, Col.DarkGray); return; }
            foreach (var e in S.Events.Take(6)) { v.Text(e.Item1, 0, Ui.S(58), Col.DarkGray); v.Text(Ui.Clean(e.Item2), Ui.S(62), v.W - Ui.S(62), e.Item3, Ui.Left, true); v.Next(); }
        }

        public override bool Key(Keys k)
        {
            switch (k)
            {
                case Keys.D1: case Keys.NumPad1: H.Do("upmix"); return true;
                case Keys.D2: case Keys.NumPad2: H.Do("off"); return true;
                case Keys.A: H.Do("ai_toggle"); return true;
                case Keys.N: H.Do("night"); return true;
                case Keys.V: H.Do("voices"); return true;
                case Keys.C: H.Do("seat_next"); return true;
                case Keys.L: H.Do("layout"); return true;
                case Keys.O: H.Do("output_tv"); return true;
                case Keys.E: H.Do("tuning"); return true;
                case Keys.G: H.Do("logs"); return true;
                default: return false;
            }
        }
    }

    // ======================================================================== speaker test
    public class SpeakerPage : Page
    {
        readonly Btn start, ok, silent, repeat, stop; readonly TextBlock head = new TextBlock(false), side = new TextBlock(false); readonly RoomMap map;
        public SpeakerPage(Hands h) : base(h)
        {
            start = new Btn("Start the test", delegate { if (H.E != null) H.E.SpkStart(); }, "Enter");
            ok = new Btn("Heard it there", delegate { Answer("ok", ""); }, "Enter"); silent = new Btn("Silent", delegate { Answer("silent", ""); }, "S"); repeat = new Btn("Play again", delegate { if (H.E != null) H.E.SpkRepeat(); }, "R"); stop = new Btn("Stop", delegate { if (H.E != null) H.E.SpkStop(); }, "Esc");
            map = new RoomMap(delegate(string n) { if (Asking) Answer(n == S.Spk.Current ? "ok" : "wrong", n == S.Spk.Current ? "" : n); });
            Body.Controls.AddRange(new Control[] { head, start, ok, silent, repeat, stop, map, side });
        }
        bool Asking { get { return S.Spk.Phase == "playing" || S.Spk.Phase == "waiting"; } }
        void Answer(string what, string heard) { if (H.E != null && Asking) H.E.SpkAnswer(what, heard, S.Spk.Index); }

        protected override void Show(State s)
        {
            var t = s.Spk; bool ask = Asking, over = t.Phase == "done" || t.Phase == "aborted";
            head.Begin();
            if (ask)
            {
                head.Add(Ui.Cap(t.CurrentLabel.Length > 0 ? t.CurrentLabel : t.Current) + " (" + (t.Current == "LFE" ? "SUB" : t.Current) + ")", t.Playing ? Col.Green : Col.White, Ui.Big);
                head.Add("Speaker " + (t.Index + 1) + " of " + t.Total + ". " + (t.Playing ? "Playing pink noise ..." : "Did you hear it from the right place? If it came from somewhere else, click the speaker you heard."), Col.Gray);
            }
            else if (t.Phase == "starting") { head.Add("Getting ready", Col.White, Ui.Big); head.Add("Switching Roomfill off first, so that it can't spread the tones. It comes back afterwards (" + t.PrevMode + ")."); }
            else
            {
                head.Add(t.Phase == "aborted" ? "Test stopped" : over ? "Finished" : "Does every speaker play in its place?", Col.White, Ui.Title);
                if (over) head.Add(t.Summary, t.Results.Count > 0 && t.Results.All(r => r.Result == "ok") ? Col.Green : Col.Yellow);
                else head.Add("Quiet pink noise, 2 seconds from each speaker in turn; you say whether it came from there. Roomfill is off while it runs. The phone can answer too.");
            }
            head.End();
            side.Begin();
            if (t.Phase == "error") side.Warn(t.Error);
            if (!ask && t.Phase != "starting")
            {
                if (t.PreflightOk) side.Add("Ready: the TV is the output, in surround, and nothing else plays.", Col.Green, null, "\u25CF"); else if (t.Phase != "error") foreach (string i in t.PreflightIssues) side.Warn(i);
            }
            foreach (string f in t.Fixes) side.Add(f, over && t.Results.All(r => r.Result == "ok") ? Col.Green : Col.Yellow, null, "", 4);
            if (over && t.PrevMode != "off") side.Add("Your mode (" + t.PrevMode + "): " + (t.ModeRestored ? "restored." : "coming back ..."), Col.Gray, null, "", 4);
            if (over && t.ReportPath.Length > 0) side.Add("Saved: " + t.ReportPath, Col.DarkGray, Ui.Small, "", 4);
            side.End();
            map.Put(t.LayoutCh, "you", ask, delegate(string n)
            {
                var r = t.Results.FirstOrDefault(x => x.Expected == n); bool now = ask && t.Current == n; var b = new RoomMap.Box { Lit = now && t.Playing };
                if (now) { b.C = Col.Cyan; b.Lines = new[] { t.Playing ? "playing" : "this one?" }; b.Ink = new[] { Col.Cyan }; }
                else if (r != null) { b.C = r.Result == "ok" ? Col.Green : r.Result == "wrong" ? Col.Yellow : Col.Red; b.Lines = new[] { r.Result == "wrong" ? "heard at " + (r.HeardAt == "LFE" ? "SUB" : r.HeardAt) : r.Result }; b.Ink = new[] { b.C }; }
                return b;
            });
            See(start, !ask && t.Phase != "starting"); start.Put(over ? "Run it again" : "Start the test", false, true); start.Fit();
            See(ok, ask); See(silent, ask); See(repeat, ask); See(stop, ask || t.Phase == "starting");
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(16), iw = w - 2 * p, y = Ui.S(4), h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(6);
            y = Flow(new Control[] { start, ok, silent, repeat, stop }.Where(Seen), p, y, iw, Ui.S(8)) + Ui.S(14); if (y < Ui.S(60)) y = Ui.S(60);
            int mw = w >= Ui.S(720) ? iw * 6 / 10 : iw; At(map, p, y, mw, Ui.S(RoomMap.Need + 30));
            if (mw < iw) { int sw = iw - mw - p; At(side, p + mw + p, y, sw, side.HeightFor(sw) + 4); return Math.Max(map.Bottom, side.Bottom) + p; }
            At(side, p, map.Bottom + p, iw, side.HeightFor(iw) + 4); return side.Bottom + p;
        }
        public override bool Key(Keys k)
        {
            if (k == Keys.Enter) { if (Asking) Answer("ok", ""); else if (H.E != null && S.Spk.Phase != "starting") H.E.SpkStart(); return true; }
            if (k == Keys.Escape && S.Spk.Active) { if (H.E != null) H.E.SpkStop(); return true; }
            if (k == Keys.S && Asking) { Answer("silent", ""); return true; }
            if (k == Keys.R && Asking) { if (H.E != null) H.E.SpkRepeat(); return true; }
            return S.Spk.Active;
        }
    }

    // ======================================================================== room check and seats
    public class RoomPage : Page
    {
        readonly TextBlock head = new TextBlock(false), side = new TextBlock(false), result = new TextBlock(false); readonly RoomMap map = new RoomMap(null); readonly Btn off, phone, firewall, stop; readonly Card progress, mic;
        readonly List<Btn> use = new List<Btn>(), ren = new List<Btn>(); readonly List<TextBlock> info = new List<TextBlock>(); string seatSig = "-";
        public RoomPage(Hands h) : base(h)
        {
            off = new Btn("No correction", delegate { H.Do("seat 0"); }, "0"); phone = new Btn("Measure with the phone", delegate { H.Do("web_on"); H.Go("phone"); }, "Shows the code for the phone; the measuring starts there, in its Room check tab  (P)");
            firewall = new Btn("Fix the firewall", delegate { H.Do("firewall"); }, "Checks whether the phone can reach this PC, and repairs it  (F)"); stop = new Btn("Stop", delegate { if (H.E != null) H.E.RoomStop(); }, "Esc");
            progress = new Card("Measuring", DrawProgress); mic = new Card("Phone microphone", DrawMic);
            Body.Controls.AddRange(new Control[] { head, off, phone, firewall, stop, progress, mic, side, map, result });
        }
        void Seats(State s)
        {
            string sig = string.Join("|", s.Room.Seats.Select(x => x.Id.ToString()).ToArray()); if (sig == seatSig) return; seatSig = sig;
            foreach (Control c in use.Cast<Control>().Concat(ren.Cast<Control>()).Concat(info.Cast<Control>()).ToList()) { Body.Controls.Remove(c); c.Dispose(); }
            use.Clear(); ren.Clear(); info.Clear();
            foreach (var x in s.Room.Seats)
            {
                int id = x.Id; var u = new Btn(x.Name, delegate { H.Do("seat " + id); }, "Correct the PC's sound for this seat  (" + id + ")"); var t = new TextBlock(false);
                var r = new Btn("Rename", delegate { Rename(id); }); use.Add(u); ren.Add(r); info.Add(t); Body.Controls.Add(u); Body.Controls.Add(r); Body.Controls.Add(t);
            }
        }
        void Rename(int id) { var x = S.Room.Seats.FirstOrDefault(q => q.Id == id); if (x == null) return; string n = H.Ask("New name for this seat", x.Name); if (!string.IsNullOrEmpty(n) && H.E != null) H.E.RoomRename(id, n); }

        protected override void Show(State s)
        {
            var r = s.Room; Seats(s);
            head.Begin(); head.Add("Seats", Col.White, Ui.Title);
            head.Add(r.InUse != null ? "The PC's sound is corrected for " + r.InUse.Name + ". The TV's own apps are not affected." : r.ActiveSeat < 0 ? "Your own room.txt is in use." : r.Seats.Count == 0 ? "No seat is measured yet. The phone listens where your head goes, while the PC plays a sweep on each speaker." : "No correction is on. Choose the seat you are in.", r.InUse != null ? Col.Green : Col.Gray);
            if (r.Error.Length > 0) head.Warn(r.Error); if (r.Learning) head.Add("Learning from the recordings ..."); head.End();
            off.Put("No correction", r.ActiveSeat == 0, !r.Active && !s.Blind); phone.Put("Measure with the phone", false, true); See(stop, r.Active);
            for (int i = 0; i < use.Count && i < r.Seats.Count; i++)
            {
                var x = r.Seats[i]; use[i].Put(x.Name, x.Id == r.ActiveSeat, !r.Active && x.Fix.Ok && !s.Blind); ren[i].Put("Rename", false, !r.Active); var t = info[i]; t.Begin();
                if (!x.Fix.Ok) t.Add(x.Fix.Error, Col.Yellow, Ui.Small);
                else t.Add("measured " + x.Measured.ToString("yyyy-MM-dd HH:mm") + (x.Fix.Channels.Count == 0 ? "" : Ui.N("; at most {0:0.0} dB quieter and {1:0.0} ms later", -x.Fix.Channels.Min(q => q.TrimDb), x.Fix.MaxDelayMs)), Col.DarkGray, Ui.Small);
                t.End();
            }
            side.Begin(); if (r.PreflightOk) side.Add("The PC is ready to measure in " + (r.LayoutCh == 8 ? "7.1" : "5.1") + ".", Col.Green, null, "\u25CF"); else foreach (string i in r.PreflightIssues) side.Warn(i); side.End();
            bool fix = r.InUse != null && r.InUse.Fix.Ok; See(map, fix); See(result, fix);
            if (fix)
            {
                var a = r.InUse.Fix;
                map.Put(a.LayoutCh, r.InUse.Name, false, delegate(string n)
                {
                    var c = a.Channels.FirstOrDefault(q => q.Name == n); if (c == null) return new RoomMap.Box { C = Col.DarkGray };
                    bool q0 = c.TrimDb > -0.05, l0 = c.DelayMs < 0.05;
                    return new RoomMap.Box { Lines = new[] { q0 ? "0 dB" : Ui.N("{0:0.0} dB", c.TrimDb), l0 ? "0 ms" : Ui.N("+{0:0.0} ms", c.DelayMs) }, Ink = new[] { q0 ? Col.DarkGray : Col.Yellow, l0 ? Col.DarkGray : Col.Cyan } };
                });
                result.Begin(); result.Add(a.Summary, Col.White); foreach (string n in a.Notes) result.Warn(n); result.End();
            }
            bool busy = r.Phase == "playing" || r.Phase == "probing" || r.Phase == "uploading" || r.Phase == "analyzing"; See(progress, busy);
            progress.Title = r.Phase == "probing" ? "Checking the level" : r.Phase == "uploading" ? "Receiving the recording" : r.Phase == "analyzing" ? "Working it out" : "Measuring seat " + r.CurrentSeat; progress.Invalidate(); mic.Invalidate();
        }
        void DrawProgress(Cv v)
        {
            var r = S.Room; int l = Ui.S(130);
            if (r.Phase == "uploading") { v.Text(r.UploadedBytes / 1024 + " of " + r.UploadTotalBytes / 1024 + " KB", 0, l); v.Bar(l, v.W - l, r.UploadTotalBytes > 0 ? (double)r.UploadedBytes / r.UploadTotalBytes : 0, Col.Green); }
            else { v.Text((r.ActiveChannel.Length > 0 ? r.ActiveChannel + "  " : "") + r.ProgressPct + "%", 0, l, Col.White, Ui.Left, true); v.Bar(l, v.W - l, r.ProgressPct / 100.0, Col.Cyan); }
            v.Next(); v.Text("Keep the room quiet, and the phone flat where your head goes.", 0, v.W, Col.Gray, Ui.Left, true);
        }
        void DrawMic(Cv v)
        {
            var m = S.Room.Mic ?? new ProbeMicStatus(); var p = S.Room.ProbeResult;
            if (!m.MicOk) v.Text(S.WebOn ? "waiting: open Room check on the phone" : "the phone page is off", 0, v.W, Col.DarkGray);
            else if (!m.ProcessingOff) v.Text("refused, the phone processes the sound: " + m.BadFlags, 0, v.W, Col.Red, Ui.Left, true);
            else { double a = Math.Pow(10, Math.Max(-120, m.RmsDb) / 20); v.Text("raw, " + m.SampleRate + " Hz", 0, Ui.S(120), Col.Green); v.Meter(Ui.S(124), v.W - Ui.S(180), a, a); v.Text(Ui.Db(a), v.W - Ui.S(50), Ui.S(50), m.Clipping ? Col.Red : Col.White, Ui.Right); }
            v.Next();
            if (p != null) v.Text(Ui.N("level {0:0} dBFS: {1:0} dB above the noise, {2}", p.LevelDb, p.SnrDb, p.Ok ? "loud enough" : "too quiet"), 0, v.W, p.Ok ? Col.Green : Col.Yellow);
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(16), iw = w - 2 * p; bool two = w >= Ui.S(860); int lw = two ? (iw - p) * 55 / 100 : iw, y = Ui.S(4);
            int h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(8); int top = y;
            int nw = Ui.S(150), bw = Ui.S(80), bh = Ui.S(32);
            for (int i = 0; i < use.Count; i++)
            {
                int tw = lw - nw - bw - Ui.S(24), th = info[i].HeightFor(tw); At(use[i], p, y, nw, bh); At(info[i], p + nw + Ui.S(12), y + Math.Max(0, (bh - th) / 2 + Ui.S(2)), tw, Math.Max(bh, th)); At(ren[i], p + lw - bw, y, bw, bh); y += Math.Max(bh, th) + Ui.S(6);
            }
            if (use.Count > 0) { At(off, p, y, nw, bh); y += bh + Ui.S(16); } See(off, use.Count > 0 || S.Room.ActiveSeat != 0);
            if (use.Count == 0 && S.Room.ActiveSeat != 0) { At(off, p, y, nw, bh); y += bh + Ui.S(16); }
            var row = new List<Control> { phone, firewall }; if (S.Room.Active) row.Insert(0, stop); y = Flow(row, p, y, lw, Ui.S(8)) + Ui.S(12);
            if (S.Room.Active || S.Room.Phase == "uploading") { At(progress, p, y, lw, Card.For(2)); y += Card.For(2) + Ui.S(Gap); }
            At(mic, p, y, lw, Card.For(2)); y += Card.For(2) + Ui.S(Gap); h = side.HeightFor(lw); At(side, p, y, lw, h + 4); y += h + p;
            if (S.Room.InUse == null || !S.Room.InUse.Fix.Ok) return y;
            int mx = two ? p + lw + p : p, mw = two ? iw - lw - p : iw, my = two ? top : y; At(map, mx, my, mw, Ui.S(RoomMap.Need)); h = result.HeightFor(mw); At(result, mx, map.Bottom + Ui.S(10), mw, h + 4);
            return Math.Max(y, result.Bottom + p);
        }
        public override bool Key(Keys k)
        {
            if (k == Keys.Escape && S.Room.Active) { if (H.E != null) H.E.RoomStop(); return true; }
            if (S.Room.Active) return true;
            if (k == Keys.C) { H.Do("seat_next"); return true; }
            if (k == Keys.F) { H.Do("firewall"); return true; }
            if (k == Keys.N && S.Room.InUse != null) { Rename(S.Room.InUse.Id); return true; }
            if (k >= Keys.D0 && k <= Keys.D9) { H.Do("seat " + (k - Keys.D0)); return true; }
            return false;
        }
    }

    // ======================================================================== dialogue view
    /// <summary>The last 12 seconds of sound: grey is left alone, amber is what the AI takes as dialogue. Brighter is louder.</summary>
    public class Spectrogram : Control
    {
        DialogueSnapshot s = new DialogueSnapshot();
        public Spectrogram() { AccessibleName = "Spectrogram of the last 12 seconds"; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); }
        public void Put(DialogueSnapshot x) { s = x; Invalidate(); }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Ui.T.Bg); int l = Ui.S(52), b = Ui.S(22); var r = new Rectangle(l, 0, Width - l, Height - b); if (r.Width < 10 || r.Height < 10) return;
            using (var br = new SolidBrush(Color.FromArgb(0x10, 0x10, 0x14))) g.FillRectangle(br, r);
            if (s.Cols > 1 && s.Db.GetLength(0) >= s.Cols)
            {
                int rows = DialogueTap.Rows; var px = new int[s.Cols * rows];
                for (int y = 0; y < rows; y++) for (int x = 0; x < s.Cols; x++) px[y * s.Cols + x] = DialogueView.Rgb(s.Db[x, rows - 1 - y], s.Mask[x, rows - 1 - y], s.Top) | unchecked((int)0xFF000000);
                using (var bmp = new Bitmap(s.Cols, rows, PixelFormat.Format32bppArgb))
                {
                    var d = bmp.LockBits(new Rectangle(0, 0, s.Cols, rows), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb); Marshal.Copy(px, 0, d.Scan0, px.Length); bmp.UnlockBits(d);
                    g.InterpolationMode = InterpolationMode.HighQualityBilinear; g.PixelOffsetMode = PixelOffsetMode.Half;
                    using (var a = new ImageAttributes()) { a.SetWrapMode(WrapMode.TileFlipXY); g.DrawImage(bmp, r, 0, 0, s.Cols, rows, GraphicsUnit.Pixel, a); }
                }
            }
            double span = Math.Log(DialogueTap.HiHz / DialogueTap.LoHz);
            foreach (var m in new[] { Tuple.Create(100.0, "100 Hz"), Tuple.Create(300.0, "300"), Tuple.Create(1000.0, "1 k"), Tuple.Create(3000.0, "3 k"), Tuple.Create(7000.0, "7 k") })
            { int y = r.Bottom - (int)(Math.Log(m.Item1 / DialogueTap.LoHz) / span * r.Height); Ui.Text(g, m.Item2, Ui.Small, new Rectangle(0, y - Ui.S(9), l - Ui.S(6), Ui.S(18)), Ui.T.Dim, Ui.Right); }
            double sec = DialogueView.Columns * DialogueTap.PerCol / 100.0;
            Ui.Text(g, Ui.N("{0:0} s ago", sec), Ui.Small, new Rectangle(l, r.Bottom, Ui.S(80), b), Ui.T.Dim); Ui.Text(g, "now", Ui.Small, new Rectangle(r.Right - Ui.S(60), r.Bottom, Ui.S(60), b), Ui.T.Dim, Ui.Right);
        }
    }

    public class DialoguePage : Page
    {
        readonly TextBlock head = new TextBlock(false); readonly Spectrogram pic = new Spectrogram(); readonly Card nums; readonly Btn ai; readonly Timer timer = new Timer { Interval = 100 };
        DialogueTap tap; DialogueSnapshot last = new DialogueSnapshot();
        public DialoguePage(Hands h) : base(h)
        {
            ai = new Btn("AI on", delegate { H.Do("ai_toggle"); }, "Turns the AI on or off  (A)"); nums = new Card("Right now", DrawNums) { Note = "amber: dialogue    grey: other sound    brighter: louder" };
            Body.Controls.AddRange(new Control[] { head, ai, pic, nums }); timer.Tick += delegate { if (tap != null) Picture(tap.Snapshot(DialogueView.Columns)); };
        }
        public void Picture(DialogueSnapshot s) { last = s; pic.Put(s); }
        public override void Front(bool on)
        {
            if (on && tap == null && H.E != null) { tap = new DialogueTap(); tap.Start(); timer.Start(); }
            else if (!on && tap != null) { timer.Stop(); tap.Dispose(); tap = null; }
        }
        protected override void Dispose(bool d) { if (d) { Front(false); timer.Dispose(); } base.Dispose(d); }
        protected override void Show(State s)
        {
            head.Begin(); head.Add("What the AI hears as speech", Col.White, Ui.Title); if (s.Blind) head.Add(s.D.Head, Col.Cyan); else { var t = DialogueView.Status(s.C, last); head.Add(t.T, t.C); } head.End();
            ai.Put("AI on", s.C.Mode == "ai", !s.Blind && s.C.AiInstalled && !s.C.Suspended && s.Busy.Length == 0); nums.Invalidate();
        }
        void DrawNums(Cv v)
        {
            var shm = S.C.Shm; bool live = shm != null && shm.PluginFresh && shm.Mode == 1, on = live && S.C.Mode == "ai" && shm.SideFresh && shm.SideState == 1; int half = v.W / 2;
            Action<int, string, bool, double, Col> bar = delegate(int x, string n, bool ok, double q, Col c) { v.Text(n, x, Ui.S(92), Col.Gray); if (ok) { v.Bar(x + Ui.S(96), half - Ui.S(160), q, c); v.Text(Ui.N("{0:0}%", 100 * q), x + half - Ui.S(60), Ui.S(44), Col.White, Ui.Right); } else v.Text("-", x + Ui.S(96), Ui.S(20), Col.DarkGray); };
            bar(0, "Dialogue", on, live ? shm.Dialogue : 0, Col.Yellow); bar(half, "Centre share", live, live ? shm.CentreShare : 0, Col.Cyan); v.Next();
            bar(0, "AI in use", live, live ? shm.NnWeight : 0, Col.Green); v.Text("Scene", half, Ui.S(92), Col.Gray); v.Text(on && shm.SceneId >= 1 && shm.SceneId <= 4 ? Dashboard.SceneNames[shm.SceneId - 1] : "-", half + Ui.S(96), Ui.S(80), Col.Magenta);
            if (last.Dropped > 0) v.Text(last.Dropped + " missed", half + Ui.S(180), half - Ui.S(180), Col.Yellow, Ui.Right, true);
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(16), iw = w - 2 * p, tw = iw - ai.Width - p, h = head.HeightFor(tw), y = Ui.S(4); At(head, p, y, tw, h); At(ai, p + iw - ai.Width, y, ai.Width, ai.Height); y += Math.Max(h, ai.Height) + Ui.S(8);
            int ph = Math.Max(Ui.S(240), Height - y - Card.For(2) - Ui.S(Gap) - p); At(pic, p, y, iw, ph); y += ph + Ui.S(Gap); At(nums, p, y, iw, Card.For(2)); return y + Card.For(2) + p;
        }
        public override bool Key(Keys k) { if (k != Keys.A) return false; H.Do("ai_toggle"); return true; }
    }

    // ======================================================================== blind A/B test
    public class AbPage : Page
    {
        readonly TextBlock head = new TextBlock(false), body = new TextBlock(false); readonly Btn start, stop, a, b, pa, pb, none; readonly Card prog, reveal;
        public AbPage(Hands h) : base(h)
        {
            start = new Btn("Start the test", delegate { if (H.E != null) H.E.AbStart(); }, "Enter"); stop = new Btn("Stop the test", delegate { if (H.E != null) H.E.AbStop(); }, "Esc");
            a = new Btn("A", delegate { Listen("A"); }, "Play A  (A or Left)") { Tile = true, Lines = new[] { "" } }; b = new Btn("B", delegate { Listen("B"); }, "Play B  (B or Right)") { Tile = true, Lines = new[] { "" } };
            pa = new Btn("A is better", delegate { Vote("A"); }, "1"); none = new Btn("No difference", delegate { Vote("none"); }, "0"); pb = new Btn("B is better", delegate { Vote("B"); }, "2");
            prog = new Card("Matching loudness", delegate(Cv v) { v.Bar(0, v.W, S.Ab.MatchPct / 100, Col.Cyan); }); reveal = new Card("What A and B were", DrawReveal);
            Body.Controls.AddRange(new Control[] { head, start, stop, a, b, pa, none, pb, prog, body, reveal });
        }
        void Listen(string s) { if (H.E != null) H.E.AbListen(s); }
        void Vote(string p) { if (H.E != null) H.E.AbVote(p, S.Ab.Index); }
        bool Trial { get { return S.Ab.Active && S.Ab.Phase == "trial"; } }
        static string Ear(bool on, bool heard) { return on ? "playing" : heard ? "heard" : "not heard yet"; }
        protected override void Show(State st)
        {
            var s = st.Ab; bool t = Trial, end = !s.Active && s.Phase != "idle" && s.Reveal.Count > 0; head.Begin(); body.Begin();
            if (t)
            {
                head.Add("Comparison " + (s.Index + 1) + " of " + s.Total, Col.White, Ui.Title); if (s.Note.Length > 0) head.Warn(s.Note);
                head.Add(s.HeardA && s.HeardB ? "Which sounds better to you? Switch as often as you like before you decide." : "Listen to both, then vote.");
            }
            else if (s.Active) { head.Add(s.Phase == "matching" ? "Making them equally loud" : "Preparing", Col.White, Ui.Title); head.Add(s.Phase == "matching" ? "Keep it playing; this takes about 20 seconds." : "The sound will switch a few times."); }
            else
            {
                head.Add(end ? (s.Phase == "done" ? "Finished: " : "Stopped early: ") + s.Summary : "Which do you really prefer?", Col.White, Ui.Title);
                if (!end) head.Add("The original stereo, the upmix, or the upmix with AI: you play something, Roomfill makes them equally loud and hides two of them behind A and B. 9 short comparisons, about 5 minutes (8 without the AI). You can vote here or on the phone.");
                if (s.Error.Length > 0) head.Warn(s.Error);
                if (s.PreflightOk) head.Add("Ready: " + s.App + " is playing on the TV.", Col.Green, null, "\u25CF"); else foreach (string i in s.PreflightIssues) head.Warn(i);
                if (end)
                {
                    Table("This test", s.Results); Table("All tests so far", s.AllTime); body.Add("Votes are kept in " + s.CsvPath, Col.DarkGray, Ui.Small, "", 8);
                }
            }
            head.End(); body.End();
            See(start, !s.Active); start.Put(s.Phase == "idle" ? "Start the test" : "Start again", false, true); start.Fit(); See(stop, s.Active); foreach (var x in new[] { a, b, pa, pb, none }) See(x, t);
            See(prog, s.Active && !t); prog.Invalidate(); See(reveal, end); reveal.Invalidate(); See(body, end);
            string la = Ear(s.Side == "A", s.HeardA), lb = Ear(s.Side == "B", s.HeardB); if (a.Lines[0] != la) { a.Lines = new[] { la }; a.Invalidate(); } if (b.Lines[0] != lb) { b.Lines = new[] { lb }; b.Invalidate(); }
            bool can = s.HeardA && s.HeardB; a.Put("A", s.Side == "A", true); b.Put("B", s.Side == "B", true); pa.Put("A is better", false, can); pb.Put("B is better", false, can); none.Put("No difference", false, can);
        }
        void Table(string h, List<AbPairResult> l) { if (l.Count == 0) return; body.Add(h, Col.White, Ui.Bold, "", 8); foreach (var r in l) { body.Add(AbMath.Describe(r) + ": " + AbMath.Verdict(r), r.P < 0.05 ? Col.Green : Col.Gray); } }
        void DrawReveal(Cv v)
        {
            int i = 0, q = (v.W - Ui.S(30)) / 3;
            foreach (var x in S.Ab.Reveal)
            {
                v.Text((++i).ToString(), 0, Ui.S(26), Col.DarkGray); v.Text("A " + AbMath.Name(x.A), Ui.S(30), q, x.Pick == "A" ? Col.Green : Col.Gray); v.Text("B " + AbMath.Name(x.B), Ui.S(30) + q, q, x.Pick == "B" ? Col.Green : Col.Gray);
                v.Text(!x.Valid ? "not counted" : x.Pick == "none" ? "no difference" : "you chose " + x.Pick, Ui.S(30) + 2 * q, q, Col.Gray); v.Next();
            }
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(16), iw = w - 2 * p, y = Ui.S(4), h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(8);
            if (Trial)
            {
                int tw = Math.Min(Ui.S(300), (iw - p) / 2); At(a, p, y, tw, Ui.S(130)); At(b, p + tw + p, y, tw, Ui.S(130)); y += Ui.S(130) + p;
                y = Flow(new Control[] { pa, none, pb }, p, y, iw, Ui.S(8)) + Ui.S(24); At(stop, p, y, stop.Width, stop.Height); return y + stop.Height + p;
            }
            if (S.Ab.Active) { At(prog, p, y, Math.Min(iw, Ui.S(500)), Card.For(1)); y += Card.For(1) + p; At(stop, p, y, stop.Width, stop.Height); return y + stop.Height + p; }
            At(start, p, y, start.Width, start.Height); y += start.Height + Ui.S(12);
            if (S.Ab.Phase == "idle" || S.Ab.Reveal.Count == 0) return y;
            int rh = Card.For(S.Ab.Reveal.Count); h = body.HeightFor(iw); At(body, p, y, iw, h); y += h + Ui.S(12); At(reveal, p, y, iw, rh); return y + rh + p;
        }
        public override bool Key(Keys k)
        {
            if (k == Keys.Escape && S.Ab.Active) { if (H.E != null) H.E.AbStop(); return true; }
            if (!S.Ab.Active) { if (k != Keys.Enter) return false; if (H.E != null) H.E.AbStart(); return true; }
            if (Trial) switch (k)
            {
                case Keys.A: case Keys.Left: Listen("A"); break; case Keys.B: case Keys.Right: Listen("B"); break;
                case Keys.D1: case Keys.NumPad1: Vote("A"); break; case Keys.D2: case Keys.NumPad2: Vote("B"); break; case Keys.D0: case Keys.NumPad0: Vote("none"); break;
            }
            return true;      // no other key may do anything while the test runs
        }
    }

    // ======================================================================== phone
    public class PhonePage : Page
    {
        class Code : Control
        {
            QrCode q; string url = "";
            public Code() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); AccessibleName = "Code for the phone"; }
            public void Put(string u) { if (u == url) return; url = u; q = u.Length > 0 ? QrCode.Encode(u) : null; Invalidate(); }
            protected override void OnPaint(PaintEventArgs e)
            {
                e.Graphics.Clear(Color.White); if (q == null) return; int n = q.Size + 8, m = Math.Min(Width, Height) / n, o = (Width - m * n) / 2;      // whole pixels, or a phone may not read it
                for (int r = 0; r < q.Size; r++) for (int c = 0; c < q.Size; c++) if (q.Get(r, c)) e.Graphics.FillRectangle(Brushes.Black, o + (c + 4) * m, o + (r + 4) * m, m, m);
            }
        }
        readonly TextBlock head = new TextBlock(false), side = new TextBlock(false); readonly Code code = new Code(); readonly Btn onoff, fix, forget, copy;
        public PhonePage(Hands h) : base(h)
        {
            onoff = new Btn("Start the phone page", delegate { H.Do(S.WebOn ? "web_off" : "web_on"); }, "W"); fix = new Btn("Fix the firewall", delegate { H.Do("firewall"); }, "Checks whether the phone can reach this PC, and repairs it  (F)");
            copy = new Btn("Copy the link", delegate { if (S.WebOn) H.Copy(S.C.Web.Url); }); forget = new Btn("Forget phones", delegate { H.Do("forget"); }, "Paired phones have to scan the code again  (X)");
            Body.Controls.AddRange(new Control[] { head, onoff, fix, copy, forget, code, side });
        }
        protected override void Show(State s)
        {
            var w = s.C.Web; bool on = s.WebOn; head.Begin(); head.Add("Roomfill on the phone", Col.White, Ui.Title);
            head.Add(on ? "Scan the code, then tap \"Open in the Roomfill app\" once. A paired phone connects by itself from then on." : "Status, sound modes, speaker test, blind test and room check, from the sofa. The page is off."); head.End();
            onoff.Put(on ? "Stop the phone page" : "Start the phone page", false, true); onoff.Fit(); See(copy, on); See(code, on); See(side, on); See(forget, on && w.Paired); code.Put(on ? w.Url : "");
            side.Begin();
            if (on)
            {
                var n = w.Net;
                if (w.LocalhostOnly) side.Warn("Only this PC can reach the page. Fix the firewall to let the phone in.");
                else if (n == null) side.Add("Checking the firewall ...");
                else if (!n.Checked) side.Warn(n.Summary);
                else if (n.OkForLan) side.Add("Phones on this network can get in (" + n.NetworkProfile + (n.FirewallRemote == "LocalSubnet" ? "; nobody from outside" : "") + ").", Col.Green, null, "\u25CF");
                else foreach (string i in n.Issues) side.Warn(i);
                side.Add(w.ConnectedPhones > 0 ? w.ConnectedPhones + (w.ConnectedPhones == 1 ? " phone" : " phones") + " connected, last seen " + w.LastSeenSec + " s ago" : "No phone is connected.", w.ConnectedPhones > 0 ? Col.Green : Col.Gray);
                side.Add(w.Paired ? "Paired: the phone app has its own key and reconnects while Roomfill runs here, also with this window closed." : "Not paired yet.");
                side.Add("The link works until Roomfill exits.", Col.DarkGray); side.Add(w.Url, Col.DarkGray, Ui.Small);
            }
            side.End();
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(16), iw = w - 2 * p, y = Ui.S(4), h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(8);
            var row = new List<Control> { onoff, fix }; if (S.WebOn) { row.Add(copy); if (S.C.Web.Paired) row.Add(forget); } y = Flow(row, p, y, iw, Ui.S(8)) + p; if (!S.WebOn) return y;
            int c = Ui.S(290); At(code, p, y, c, c); int x = w >= Ui.S(620) ? p + c + Ui.S(24) : p, sy = x > p ? y : y + c + p, sw = w - x - p; h = side.HeightFor(sw); At(side, x, sy, sw, h + 4); return Math.Max(y + c, sy + h) + p;
        }
        public override bool Key(Keys k)
        {
            switch (k) { case Keys.F: H.Do("firewall"); return true; case Keys.W: H.Do(S.WebOn ? "web_off" : "web_on"); return true; case Keys.X: if (S.WebOn && S.C.Web.Paired) H.Do("forget"); return true; default: return false; }
        }
    }
}
