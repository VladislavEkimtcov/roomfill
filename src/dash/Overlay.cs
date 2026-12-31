// Roomfill's channel overlay: a small window above everything else with one meter per speaker and how the sound is shared
// out between front, centre and surrounds. Off until asked for. Never takes the focus, so a player keeps its keys.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace RoomfillDash
{
    /// <summary>What each speaker gets, by name, whether the plugin or Windows says so (they order 7.1 differently).</summary>
    public sealed class ChannelDist
    {
        /// <summary>As they stand around you, left to right; the sub apart.</summary>
        public static readonly string[] Room51 = { "SL", "FL", "C", "FR", "SR", "LFE" }, Room71 = { "BL", "SL", "FL", "C", "FR", "SR", "BR", "LFE" };
        static readonly string[] Plugin51 = { "FL", "FR", "C", "LFE", "SL", "SR" }, Plugin71 = { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" }, Windows = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
        public const double Floor = -60;      // dBFS, as on the status page

        public bool HasData, FromPlugin, Hidden; public int Channels = 6; public string Title = "Waiting for sound"; public Col Ink = Col.DarkGray;
        public readonly Dictionary<string, float> Rms = new Dictionary<string, float>(), Peak = new Dictionary<string, float>();
        /// <summary>Percent of the energy, together 100, or all 0 in silence. Without the sub, like the plugin's own shares.</summary>
        public int Front, Centre, Surround;
        public string[] Room { get { return Channels == 8 ? Room71 : Room51; } }
        public bool Silent { get { return Front + Centre + Surround == 0; } }

        public ChannelDist() { foreach (string n in Room71) Rms[n] = Peak[n] = 0f; }

        public static ChannelDist From(State s)
        {
            var d = new ChannelDist(); if (s == null) return d;
            if (s.Blind) { d.Hidden = true; d.Title = "Blind test"; d.Ink = Col.Cyan; return d; }
            var c = s.C; var au = c.Au;
            if (c.Shm != null && c.Shm.PluginFresh)
            {
                var m = c.Shm; d.FromPlugin = true; d.Take(m); string lay = d.Channels == 8 ? "7.1" : "5.1";
                switch (m.Mode)
                {
                    case 1: d.Title = lay + " upmix" + (c.Mode == "ai" && m.SideFresh && m.SideState == 1 ? " with AI" : ""); d.Ink = Col.Green; break;
                    case 2: d.Title = "Real " + lay; d.Ink = Col.Cyan; break;
                    case 3: d.Title = "Nothing playing"; break;
                    default: d.Title = "Original stereo"; d.Ink = Col.Gray; break;
                }
            }
            else if (au != null && au.TargetPeaks != null && au.TargetPeaks.Length > 0)
            {
                d.Channels = au.TargetPeaks.Length >= 8 ? 8 : 6; d.Fill(Windows, au.TargetPeaks, au.TargetPeaks);
                d.Title = d.Silent ? "Nothing playing" : c.Mode == "off" ? "Original stereo" : "Peaks from Windows"; d.Ink = d.Silent ? Col.DarkGray : Col.Gray;
            }
            else if (c.Mode == "off") d.Title = "Original stereo";
            return d;
        }

        /// <summary>The plugin's levels as they are now.</summary>
        public void Take(ShmView m) { Channels = m.Channels == 8 ? 8 : 6; Fill(Channels == 8 ? Plugin71 : Plugin51, m.OutRms, m.OutPeak); }

        void Fill(string[] names, float[] rms, float[] peak)
        {
            for (int i = 0; i < Math.Min(names.Length, rms.Length); i++) { Rms[names[i]] = Clean(rms[i]); Peak[names[i]] = Clean(peak[i]); }
            HasData = true; double f = Pow("FL") + Pow("FR"), c = Pow("C"), r = Pow("SL") + Pow("SR") + (Channels == 8 ? Pow("BL") + Pow("BR") : 0), all = f + c + r;
            Front = Centre = Surround = 0; if (all < 1e-6) return;      // -60 dBFS: silence
            Centre = (int)Math.Round(100 * c / all); Surround = Math.Min(100 - Centre, (int)Math.Round(100 * r / all)); Front = 100 - Centre - Surround;
        }
        double Pow(string n) { return (double)Rms[n] * Rms[n]; }
        static float Clean(float v) { return float.IsNaN(v) || float.IsInfinity(v) || v < 0f ? 0f : v; }
        /// <summary>0 at the floor, 1 at full scale.</summary>
        public static double High(float a) { return a <= 1e-6f ? 0 : Math.Max(0, Math.Min(1, 1 - 20 * Math.Log10(a) / Floor)); }
        public static Color InkOf(string name, Theme t) { return name == "C" ? t.Text : name == "LFE" ? t.Dim : name[0] == 'F' ? t.Good : t.Accent; }
    }

    public sealed class OverlayForm : Form
    {
        const int W = 264, H = 190, Head = 28, Pad = 12, Bar = 78;      // at 96 dpi
        readonly bool test; readonly ContextMenuStrip menu = new ContextMenuStrip(); readonly System.Windows.Forms.Timer beat = new System.Windows.Forms.Timer { Interval = 66 };
        ChannelDist said = new ChannelDist(), now = new ChannelDist();      // four times a second for what is read, faster for the meters
        int dpi = 96, words, bars; bool dark, dragging, over, overX; Point grab; Theme t; Font bold, small, tiny, icons;
        public Action OpenMain = delegate { }, HideSelf = delegate { };

        /// <param name="testDpi">the self-test's scale; 0 = the screen's</param>
        public OverlayForm(int testDpi = 0, bool testDark = false)
        {
            test = testDpi > 0; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            AutoScaleMode = AutoScaleMode.None; FormBorderStyle = FormBorderStyle.None; StartPosition = FormStartPosition.Manual; ShowInTaskbar = false; TopMost = !test; Text = "Roomfill overlay";
            dark = test ? testDark : Theme.WindowsIsDark(); t = Theme.Make(dark);
            if (test) { dpi = testDpi; Fit(); Location = new Point(-20000, -20000); }
            else { Place(); dpi = Math.Max(96, GetDpiForWindow(Handle)); Fit(); Place(); }
            menu.Items.Add(Menus.Item("Open Roomfill", delegate { OpenMain(); })); menu.Items.Add(Menus.Item("Hide overlay", delegate { HideSelf(); }));
            menu.Opening += delegate { Menus.Dress(menu); SetForegroundWindow(Handle); };      // else a click elsewhere wouldn't close it
            ContextMenuStrip = menu; beat.Tick += delegate { Beat(); };
        }
        [DllImport("user32.dll")] static extern int GetDpiForWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);

        protected override bool ShowWithoutActivation { get { return true; } }
        /// <summary>No activation by a click, no place in Alt+Tab.</summary>
        protected override CreateParams CreateParams { get { var p = base.CreateParams; p.ExStyle |= 0x08000000 | 0x80; return p; } }

        int S(double n) { return (int)Math.Round(n * dpi / 96.0); }
        void Fit()
        {
            Drop(); float k = dpi / 96f; Func<string, float, Font> f = delegate(string n, float px) { return new Font(n, px * k, FontStyle.Regular, GraphicsUnit.Pixel); };
            bold = f("Segoe UI Semibold", 13); small = f("Segoe UI", 11); tiny = f("Segoe UI Semibold", 11); icons = f("Segoe MDL2 Assets", 10); ClientSize = new Size(S(W), S(H)); Invalidate();
        }
        void Drop() { foreach (var f in new[] { bold, small, tiny, icons }) if (f != null) f.Dispose(); }

        /// <summary>Where it was dragged to, moved in if the screen got smaller; at first the top right corner.</summary>
        void Place()
        {
            string[] p = Prefs.Get("OverlayPos").Split(','); int x, y; Rectangle a; var inv = CultureInfo.InvariantCulture;
            if (p.Length == 2 && int.TryParse(p[0], NumberStyles.Integer, inv, out x) && int.TryParse(p[1], NumberStyles.Integer, inv, out y)) a = Screen.FromRectangle(new Rectangle(x, y, Width, Height)).WorkingArea;
            else { a = Screen.PrimaryScreen.WorkingArea; x = a.Right - Width - S(16); y = a.Top + S(16); }
            Location = Inside(new Rectangle(x, y, Width, Height), a);
        }
        public static Point Inside(Rectangle r, Rectangle a) { return new Point(Math.Max(a.Left, Math.Min(r.X, a.Right - r.Width)), Math.Max(a.Top, Math.Min(r.Y, a.Bottom - r.Height))); }

        // ---------------------------------------------------------------- what it shows
        public void Put(State s)
        {
            said = ChannelDist.From(s); now = ChannelDist.From(s); beat.Enabled = !test && Visible && said.FromPlugin; Changed();
        }
        void Beat()
        {
            if (!Visible || !said.FromPlugin) { beat.Stop(); return; }
            var m = ShmView.Read(); if (m == null || !m.PluginFresh || (m.Channels == 8 ? 8 : 6) != said.Channels) return;      // the next look says what is wrong
            now.Take(m); Changed();
        }
        Rectangle Meters { get { return new Rectangle(S(Pad), S(Head) + S(6), ClientSize.Width - 2 * S(Pad), S(Bar)); } }
        /// <summary>Draws again only what would look different: mostly just the meters, without any text.</summary>
        void Changed()
        {
            int k = 17; Action<int> mark = delegate(int x) { unchecked { k = k * 31 + x; } }; mark(said.Title.GetHashCode()); mark((int)said.Ink); mark(said.Centre * 1000 + said.Surround); mark(said.Front); mark(said.HasData ? 1 : 0);
            foreach (string n in said.Room) mark(Say(said.Rms[n]).GetHashCode());
            int w = k; k = 17; foreach (string n in said.Room) { mark((int)(ChannelDist.High(now.Rms[n]) * S(Bar))); mark((int)(ChannelDist.High(now.Peak[n]) * S(Bar))); }
            if (w != words) Invalidate(); else if (k != bars) Invalidate(Meters);
            words = w; bars = k;
        }
        static string Say(float a) { return ChannelDist.High(a) <= 0 ? "\u2013" : Math.Round(20 * Math.Log10(a)).ToString("0", CultureInfo.InvariantCulture).Replace("-", "\u2212"); }
        protected override void OnVisibleChanged(EventArgs e) { if (!Visible) { beat.Stop(); over = overX = dragging = false; } base.OnVisibleChanged(e); }

        // ---------------------------------------------------------------- mouse and Windows
        Rectangle Cross { get { return new Rectangle(ClientSize.Width - S(Head), 1, S(Head) - 1, S(Head) - 1); } }
        void Hover(bool on, bool x) { if (on == over && x == overX) return; over = on; overX = x; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left && !Cross.Contains(e.Location)) { dragging = true; grab = e.Location; } base.OnMouseDown(e); }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            if (dragging) Location = new Point(Location.X + e.X - grab.X, Location.Y + e.Y - grab.Y); else Hover(true, Cross.Contains(e.Location)); base.OnMouseMove(e);
        }
        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (dragging)
            {
                dragging = false; Location = Inside(Bounds, Screen.FromControl(this).WorkingArea);
                Prefs.Set("OverlayPos", Location.X.ToString(CultureInfo.InvariantCulture) + "," + Location.Y.ToString(CultureInfo.InvariantCulture));
            }
            else if (e.Button == MouseButtons.Left && Cross.Contains(e.Location)) HideSelf();
            base.OnMouseUp(e);
        }
        protected override void OnMouseLeave(EventArgs e) { Hover(false, false); base.OnMouseLeave(e); }
        protected override void OnMouseDoubleClick(MouseEventArgs e) { if (e.Button == MouseButtons.Left && !Cross.Contains(e.Location)) { dragging = false; OpenMain(); } base.OnMouseDoubleClick(e); }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x02E0 && !test)      // WM_DPICHANGED
            {
                int d = (int)(m.WParam.ToInt64() & 0xFFFF); if (d >= 96 && d != dpi) { dpi = d; Fit(); if (!dragging) Place(); } return;
            }
            base.WndProc(ref m); if (test) return;
            if (m.Msg == 0x007E && IsHandleCreated) BeginInvoke((Action)delegate { if (!dragging) Place(); });      // WM_DISPLAYCHANGE: a game's 1080p and back
            if (m.Msg == 0x001A && Theme.WindowsIsDark() != dark) { dark = !dark; t = Theme.Make(dark); Invalidate(); }
        }
        protected override void Dispose(bool all) { if (all) { beat.Dispose(); menu.Dispose(); } base.Dispose(all); if (all) Drop(); }

        // ---------------------------------------------------------------- drawing
        static void Box(Graphics g, Color c, int x, int y, int w, int h) { if (w > 0 && h > 0) using (var b = new SolidBrush(c)) g.FillRectangle(b, x, y, w, h); }

        void Header(Graphics g, int w, int p, int iw, int dot)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias; using (var b = new SolidBrush(t.Of(said.Ink))) g.FillEllipse(b, p, (S(Head) - dot) / 2 + S(2), dot, dot); g.SmoothingMode = SmoothingMode.None;
            Ui.Text(g, said.Title, bold, new Rectangle(p + dot + S(7), S(2), iw - dot - S(7) - S(18), S(Head)), t.Text);
            if (over) { if (overX) Box(g, t.Hover, Cross.X, Cross.Y, Cross.Width, Cross.Height); Ui.Text(g, "\uE8BB", icons, Cross, overX ? t.Text : t.Dim, Ui.Center, true); }
            using (var pen = new Pen(t.Line)) g.DrawRectangle(pen, 0, 0, w - 1, ClientSize.Height - 1);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; int w = ClientSize.Width, p = S(Pad), iw = w - 2 * p, dot = S(8), x, y; bool all = !Meters.Contains(e.ClipRectangle); g.Clear(t.Card);
            if (all) Header(g, w, p, iw, dot);
            if (said.Hidden) { Ui.Text(g, "Levels are hidden until it ends", small, new Rectangle(p, S(Head), iw, ClientSize.Height - 2 * S(Head)), t.Dim, Ui.Center); return; }

            // one column per speaker, as they stand in the room; the sub a little apart
            var room = said.Room; int n = room.Length, gap = S(10), cell = (iw - gap) / n, left = p + (iw - gap - n * cell) / 2, bw = S(n == 8 ? 16 : 20), bh = S(Bar), top = S(Head) + S(6);
            for (int i = 0; i < n; i++)
            {
                string name = room[i]; int cx = left + i * cell + (name == "LFE" ? gap : 0); x = cx + (cell - bw) / 2; Color ink = ChannelDist.InkOf(name, t);
                int f = (int)(ChannelDist.High(now.Rms[name]) * bh), pk = (int)(ChannelDist.High(now.Peak[name]) * bh);
                Box(g, t.Track, x, top, bw, bh); Box(g, ink, x, top + bh - f, bw, f); if (pk > f) Box(g, ink, x, top + bh - pk, bw, S(2));
                if (!all) continue; bool on = ChannelDist.High(said.Rms[name]) > 0;
                Ui.Text(g, name == "LFE" ? "Sub" : name, tiny, new Rectangle(cx, top + bh + S(3), cell, S(15)), on ? t.Text : t.Faint, Ui.Center);
                Ui.Text(g, Say(said.Rms[name]), small, new Rectangle(cx, top + bh + S(17), cell, S(14)), on ? t.Dim : t.Faint, Ui.Center);
            }

            if (!all) return;

            // how it is shared out; the words under the bar are its key
            y = top + bh + S(38); int sh = S(6), c = iw * said.Centre / 100, r = iw * said.Surround / 100, slit = S(2);
            Box(g, t.Track, p, y, iw, sh);
            if (!said.Silent) { Box(g, t.Card, p, y, iw, sh); x = p; foreach (var part in new[] { Tuple.Create(iw - c - r, "FL"), Tuple.Create(c, "C"), Tuple.Create(r, "SL") }) { Box(g, ChannelDist.InkOf(part.Item2, t), x, y, x + part.Item1 >= p + iw ? part.Item1 : Math.Max(1, part.Item1 - slit), part.Item1 > 0 ? sh : 0); x += part.Item1; } }
            y += sh + S(4); string[] words = { "Front", "Centre", "Surround" }; int[] v = { said.Front, said.Centre, said.Surround }; string[] of = { "FL", "C", "SL" };
            if (!said.Silent) for (int i = 0; i < 3; i++) words[i] += Ui.N(" {0}%", v[i]);
            int q = S(7), free = iw - words.Sum(o => Ui.Width(o, small) + q + S(4)); x = p;
            for (int i = 0; i < 3; i++)
            {
                string word = words[i]; int tw = Ui.Width(word, small);
                Box(g, said.Silent ? t.Track : ChannelDist.InkOf(of[i], t), x, y + S(5), q, q); Ui.Text(g, word, small, new Rectangle(x + q + S(4), y, tw + 1, S(16)), said.Silent ? t.Faint : t.Dim); x += q + S(4) + tw + free / 2;
            }
        }
    }
}
