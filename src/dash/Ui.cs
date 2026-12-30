// Roomfill's window, part 3: theme, scaling, controls and the icons. Plain WinForms, drawn here, so it looks the same on a
// bare Windows 10 IoT LTSC as anywhere else. Sizes are written for 96 dpi and go through Ui.S.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;
using Microsoft.Win32;

namespace RoomfillDash
{
    public sealed class Theme
    {
        public bool Dark; public Color Bg, Rail, Card, Line, Text, Dim, Faint, Track, Btn, Hover, Down, Accent, OnAccent, Good, Warn, Bad, Scene;
        static Color C(int rgb) { return Color.FromArgb(255, rgb >> 16, (rgb >> 8) & 255, rgb & 255); }
        public static Theme Make(bool dark)
        {
            return dark
                ? new Theme { Dark = true, Bg = C(0x1C1C1C), Rail = C(0x242424), Card = C(0x272727), Line = C(0x3A3A3A), Text = C(0xF3F3F3), Dim = C(0xB4B4B4), Faint = C(0x8C8C8C), Track = C(0x3C3C3C), Btn = C(0x353535), Hover = C(0x424242), Down = C(0x2E2E2E),
                    Accent = C(0x4CB8F0), OnAccent = C(0x00141F), Good = C(0x5FC86A), Warn = C(0xF0B93A), Bad = C(0xFF7A70), Scene = C(0xC79BF2) }
                : new Theme { Bg = C(0xF1F1F1), Rail = C(0xE6E6E6), Card = C(0xFFFFFF), Line = C(0xD6D6D6), Text = C(0x1A1A1A), Dim = C(0x505050), Faint = C(0x6E6E6E), Track = C(0xDEDEDE), Btn = C(0xFAFAFA), Hover = C(0xEDEDED), Down = C(0xDCDCDC),
                    Accent = C(0x0063B1), OnAccent = C(0xFFFFFF), Good = C(0x0F7B2E), Warn = C(0x8F5A00), Bad = C(0xC42B1C), Scene = C(0x7A3DB8) };
        }
        public Color Of(Col c)
        {
            switch (c)
            {
                case Col.White: return Text;
                case Col.Gray: return Dim;
                case Col.DarkGray: return Faint;
                case Col.Green: case Col.DarkGreen: case Col.UpOn: return Good;
                case Col.Yellow: case Col.DarkYellow: return Warn;
                case Col.Red: return Bad;
                case Col.Magenta: case Col.DarkMagenta: return Scene;
                default: return Accent;
            }
        }
        /// <summary>What Settings, Colours says for apps. Windows' own default is light.</summary>
        public static bool WindowsIsDark()
        {
            try { using (var k = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize")) return k != null && Convert.ToInt32(k.GetValue("AppsUseLightTheme", 1)) == 0; }
            catch { return false; }
        }
    }

    public static class Ui
    {
        public static float K = 1; public static Theme T = Theme.Make(false);
        public static Font Body, Small, Bold, Title, Big, Icons;
        /// <summary>Text that had to be cut although it wasn't expected to; the self-test wants none.</summary>
        public static readonly List<string> Cut = new List<string>();

        /// <summary>Drawing on no Graphics only adds up what would be drawn, to see whether it changed.</summary>
        public static int Dry; public static void Mark(int x) { unchecked { Dry = Dry * 31 + x; } } public static void Mark(string t) { Mark((t ?? "").GetHashCode()); }
        public static int S(double n) { return (int)Math.Round(n * K); }
        public static void Setup(int dpi, bool dark)
        {
            K = dpi / 96f; T = Theme.Make(dark); BufferedGraphicsManager.Current.MaximumBuffer = new Size(S(420), S(260));      // kept, so a card needs no new one each time
            Body = F("Segoe UI", 13); Small = F("Segoe UI", 12); Bold = F("Segoe UI Semibold", 13); Title = F("Segoe UI Semibold", 16); Big = F("Segoe UI Semibold", 26); Icons = F("Segoe MDL2 Assets", 16);
        }
        static Font F(string name, float px) { return new Font(name, px * K, FontStyle.Regular, GraphicsUnit.Pixel); }

        const TextFormatFlags Plain = TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
        public const TextFormatFlags Left = TextFormatFlags.Left, Right = TextFormatFlags.Right, Center = TextFormatFlags.HorizontalCenter;
        public static int Width(string t, Font f) { return string.IsNullOrEmpty(t) ? 0 : TextRenderer.MeasureText(t, f, new Size(int.MaxValue, int.MaxValue), Plain | TextFormatFlags.SingleLine).Width; }
        public static int Height(string t, Font f, int w) { return string.IsNullOrEmpty(t) ? 0 : TextRenderer.MeasureText(t, f, new Size(Math.Max(1, w), int.MaxValue), Plain | TextFormatFlags.WordBreak).Height; }
        /// <summary>One line, centred in height. mayCut: a name from outside, which may be of any length.</summary>
        public static void Text(Graphics g, string t, Font f, Rectangle r, Color c, TextFormatFlags side = Left, bool mayCut = false)
        {
            if (string.IsNullOrEmpty(t)) return; if (g == null) { Mark(t); Mark(r.X ^ r.Y << 14); Mark(c.ToArgb()); return; }
            if (!mayCut && Width(t, f) > r.Width + 1) Cut.Add(t + "  (" + Width(t, f) + " > " + r.Width + ")");
            TextRenderer.DrawText(g, t, f, r, c, Plain | side | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.VerticalCenter);
        }
        public static void Wrapped(Graphics g, string t, Font f, Rectangle r, Color c) { if (g == null) { Mark(t); Mark(r.Y); Mark(c.ToArgb()); } else if (!string.IsNullOrEmpty(t)) TextRenderer.DrawText(g, t, f, r, c, Plain | TextFormatFlags.WordBreak); }

        static readonly Regex keyHint = new Regex(@"\s*\[(\w+)\]\s*([^\[\]]*)$"), anyKey = new Regex(@"\[(\w)\] ?");
        /// <summary>Texts name the key for what they suggest ("... is not hooked.  [R] repair"). At the end of a headline that becomes a button.</summary>
        public static string Split(string t, out char key, out string label)
        {
            key = '\0'; label = ""; var m = keyHint.Match(t ?? "");
            if (!m.Success || m.Groups[1].Length != 1) return Clean(t);
            key = char.ToLowerInvariant(m.Groups[1].Value[0]); label = Cap(m.Groups[2].Value.Trim().TrimEnd('.'));
            return Clean(t.Substring(0, m.Index));
        }
        public static string Clean(string t) { return Regex.Replace(anyKey.Replace(t ?? "", ""), "  +", " ").Replace("->", "\u2192").Trim(); }
        public static string Cap(string t) { return string.IsNullOrEmpty(t) ? "" : char.ToUpperInvariant(t[0]) + t.Substring(1); }
        public static string N(string fmt, params object[] a) { return string.Format(CultureInfo.InvariantCulture, fmt, a); }
        public static string Db(double a) { return a <= 3.2e-5 ? "-inf" : N("{0:0.0}", 20 * Math.Log10(a)); }

        public static void DarkFrame(IntPtr h, bool dark) { int v = dark ? 1 : 0; try { if (DwmSetWindowAttribute(h, 20, ref v, 4) != 0) DwmSetWindowAttribute(h, 19, ref v, 4); } catch { } }
        public static void DarkBars(IntPtr h, bool dark) { try { SetWindowTheme(h, dark ? "DarkMode_Explorer" : "Explorer", null); } catch { } }
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int what, ref int v, int size);
        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] static extern int SetWindowTheme(IntPtr h, string app, string ids);
    }

    // ======================================================================== controls
    /// <summary>A button. On: the chosen one of a group, or a switch that is on. Lines: what stands under its text.</summary>
    public class Btn : Button
    {
        public bool On, Nav, Tile, Still; public string Icon = "", Hint = ""; public string[] Lines = new string[0]; public Col Ink = Col.White; public Col[] LineInk = new Col[0];
        public const int High = 28; bool over, down;
        public Btn(string text, Action click, string hint = "")
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            UseMnemonic = false; Text = text; Hint = hint; Font = Ui.Body; AccessibleName = text; TabStop = true;
            if (click != null) Click += delegate { click(); };
            Fit();
        }
        public Btn Fit(int min = 0) { Size = new Size(Math.Max(Ui.S(min), Ui.Width(Text, Font) + Ui.S(20) + (Icon.Length > 0 ? Ui.S(24) : 0)), Ui.S(High)); return this; }
        public void Put(string text, bool on, bool enabled)
        {
            if (Text != text) { Text = text; Invalidate(); }
            if (On != on) { On = on; Invalidate(); }
            string name = on ? text + ", on" : text; if (AccessibleName != name) AccessibleName = name;
            if (Enabled != enabled) Enabled = enabled;
        }
        protected override void OnMouseEnter(EventArgs e) { over = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { over = down = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { down = e.Button == MouseButtons.Left; Invalidate(); base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; var t = Ui.T; bool live = Enabled && !Still; bool fill = On && !Nav;
            Color bg = fill ? t.Accent : Nav ? (On ? t.Card : over && live ? t.Hover : t.Rail) : Still ? t.Card : !Enabled ? t.Card : down ? t.Down : over ? t.Hover : t.Btn;
            Color ink = fill ? t.OnAccent : !Enabled && !Still ? t.Faint : Nav && !On ? t.Dim : t.Of(Ink);
            if (fill && !Enabled) { bg = t.Track; ink = t.Dim; }
            g.Clear(bg);
            var r = ClientRectangle;
            if (Nav) { if (On) using (var b = new SolidBrush(t.Accent)) g.FillRectangle(b, 0, Ui.S(8), Ui.S(3), Height - Ui.S(16)); }
            else using (var p = new Pen(Still && Ink != Col.White ? t.Of(Ink) : fill ? bg : t.Line)) g.DrawRectangle(p, 0, 0, r.Width - 1, r.Height - 1);
            int x = Nav ? Ui.S(12) : Ui.S(4);
            if (Nav)
            {
                Ui.Text(g, Icon, Ui.Icons, new Rectangle(x, 0, Ui.S(24), r.Height), ink, Ui.Left, true);
                Ui.Text(g, Text, On ? Ui.Bold : Ui.Body, new Rectangle(x + Ui.S(26), 0, r.Width - x - Ui.S(28), r.Height), ink);
            }
            else if (Lines.Length > 0)
            {
                var f = Tile ? Ui.Big : Ui.Bold; int lh = Ui.S(17), top = Tile ? Ui.S(36) : Ui.S(20), y = (r.Height - top - lh * Lines.Length) / 2;
                Ui.Text(g, Text, f, new Rectangle(2, y, r.Width - 4, top), ink, Ui.Center, true);
                for (int i = 0; i < Lines.Length; i++) Ui.Text(g, Lines[i], Ui.Small, new Rectangle(2, y + top + i * lh, r.Width - 4, lh), fill ? ink : i < LineInk.Length ? t.Of(LineInk[i]) : t.Dim, Ui.Center);
            }
            else Ui.Text(g, Text, Font, new Rectangle(x, 0, r.Width - 2 * x, r.Height), ink, Ui.Center);
            if (Focused && ShowFocusCues) using (var p = new Pen(fill ? t.OnAccent : t.Accent) { DashStyle = DashStyle.Dot }) g.DrawRectangle(p, Ui.S(3), Ui.S(3), r.Width - 1 - 2 * Ui.S(3), r.Height - 1 - 2 * Ui.S(3));
        }
    }

    /// <summary>A few buttons side by side under one small heading.</summary>
    public class Group : Control
    {
        readonly string head;
        public Group(string head, bool joined, params Btn[] b)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            this.head = head; Controls.AddRange(b); Joined = joined; AccessibleName = head; Arrange();
        }
        readonly bool Joined;
        public void Arrange()
        {
            int x = 0; foreach (Control c in Controls) { c.Location = new Point(x, Ui.S(17)); x += c.Width + (Joined ? -1 : Ui.S(6)); }
            Size = new Size(Math.Max(x + (Joined ? 1 : -Ui.S(6)), Ui.Width(head, Ui.Small) + 2), Ui.S(17) + Controls[0].Height);
        }
        protected override void OnPaint(PaintEventArgs e) { e.Graphics.Clear(Ui.T.Bg); Ui.Text(e.Graphics, head, Ui.Small, new Rectangle(0, 0, Width, Ui.S(16)), Ui.T.Dim); }
    }

    /// <summary>Lines of text, wrapped to the width, each in its own colour.</summary>
    public class TextBlock : Control
    {
        public class Line { public string T, Mark = ""; public Col C; public Font F; public int Gap; }
        public readonly List<Line> Lines = new List<Line>(); Color back; bool onCard;
        string sig = "";
        public TextBlock(bool onCard) { this.onCard = onCard; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); SetStyle(ControlStyles.Selectable, false); back = onCard ? Ui.T.Card : Ui.T.Bg; TabStop = false; }
        public void Begin() { Lines.Clear(); }
        public void Add(string t, Col c = Col.Gray, Font f = null, string mark = "", int gap = 0) { if (!string.IsNullOrEmpty(t)) Lines.Add(new Line { T = Ui.Clean(t), C = c, F = f ?? Ui.Body, Mark = mark, Gap = gap }); }
        public void Warn(string t) { Add(t, Col.Yellow, null, "\u25B2"); }
        /// <summary>Done adding: redraws only if something is different.</summary>
        public void End() { string s = string.Join("\n", Lines.Select(l => l.T + (int)l.C).ToArray()); if (s == sig) return; sig = s; AccessibleName = string.Join(" ", Lines.Select(l => l.T).ToArray()); Invalidate(); }
        int Each(Graphics g, int w)
        {
            int y = 0;
            foreach (var l in Lines)
            {
                int x = l.Mark.Length > 0 ? Ui.S(18) : 0; y += Ui.S(l.Gap); int h = Ui.Height(l.T, l.F, w - x);
                if (g != null) { if (x > 0) Ui.Text(g, l.Mark, Ui.Small, new Rectangle(0, y, x, Ui.S(18)), Ui.T.Of(l.C)); Ui.Wrapped(g, l.T, l.F, new Rectangle(x, y, w - x, h + 2), Ui.T.Of(l.C)); }
                y += h + Ui.S(5);
            }
            return y;
        }
        public int HeightFor(int w) { return Each(null, w); }
        protected override void OnPaint(PaintEventArgs e) { e.Graphics.Clear(back); Each(e.Graphics, Width); }
    }

    /// <summary>A titled box that draws its own rows of numbers, bars and meters.</summary>
    public class Card : Control
    {
        public string Title, Note = ""; public Action<Cv> Draw;
        public const int Head = 24, Pad = 10, RowH = 17; int First { get { return Ui.S(Title.Length > 0 ? Head : 6); } } int sig;
        public Card(string title, Action<Cv> draw) { Title = title; Draw = draw; AccessibleName = title; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); SetStyle(ControlStyles.Selectable, false); TabStop = false; }
        public static int For(int rows) { return Ui.S(Head) + rows * Ui.S(RowH) + Ui.S(6); }
        /// <summary>Draws again only if it would look different: at 4K that is most of what an open window costs.</summary>
        public void Tick() { Ui.Dry = 17; Ui.Mark(Title); Ui.Mark(Note); if (Draw != null) Draw(new Cv(null, Ui.S(Pad), First, Width - 2 * Ui.S(Pad))); if (Ui.Dry != sig) { sig = Ui.Dry; Invalidate(); } }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Ui.T.Card); int p = Ui.S(Pad);
            using (var pen = new Pen(Ui.T.Line)) g.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
            int tw = Ui.Width(Title, Ui.Bold);
            Ui.Text(g, Title, Ui.Bold, new Rectangle(p, Ui.S(3), Width - 2 * p, Ui.S(20)), Ui.T.Text);
            Ui.Text(g, Note, Ui.Small, new Rectangle(p + tw + p, Ui.S(3), Width - 3 * p - tw, Ui.S(20)), Ui.T.Faint, Ui.Right, true);
            if (Draw != null) Draw(new Cv(g, p, First, Width - 2 * p));
        }
    }

    /// <summary>Draws one row after the other. Positions are fractions of the width behind the labels.</summary>
    public class Cv
    {
        public readonly Graphics G; public readonly int X, W; public int Y; readonly int h = Ui.S(Card.RowH);
        public Cv(Graphics g, int x, int y, int w) { G = g; X = x; Y = y; W = w; }
        public void Next() { Y += h; }
        public Rectangle R(int x, int w) { return new Rectangle(X + x, Y, w, h); }
        public void Text(string t, int x, int w, Col c = Col.White, TextFormatFlags side = Ui.Left, bool mayCut = false) { Ui.Text(G, t, Ui.Body, R(x, w), Ui.T.Of(c), side, mayCut); }
        public void Label(string t) { Text(t, 0, Ui.S(Side - 2), Col.Gray); }
        public const int Side = 90;      // where the values start
        /// <summary>A label and a line of text that takes the rest of the row.</summary>
        public void Row(string label, string t, Col c = Col.White, bool mayCut = false) { Label(label); Text(t, Ui.S(Side), W - Ui.S(Side), c, Ui.Left, mayCut); Next(); }
        Rectangle Slot(int x, int w, double part = .4) { int hh = Math.Max(3, (int)(h * part)); return new Rectangle(X + x, Y + (h - hh) / 2, w, hh); }
        public void Bar(int x, int w, double v, Col c)
        {
            var r = Slot(x, w); if (!(v > 0)) v = 0; if (v > 1) v = 1; if (G == null) { Ui.Mark((int)Math.Round(r.Width * v)); Ui.Mark((int)c ^ r.Y << 8); return; }
            using (var b = new SolidBrush(Ui.T.Track)) G.FillRectangle(b, r);
            using (var b = new SolidBrush(Ui.T.Of(c))) G.FillRectangle(b, r.X, r.Y, (int)Math.Round(r.Width * v), r.Height);
        }
        /// <summary>-60 to 0 dBFS; yellow from -18, red from -6; the tick is the peak.</summary>
        public void Meter(int x, int w, double rms, double peak)
        {
            var r = Slot(x, w, .5); Func<double, int> at = delegate(double a) { double d = a <= 1e-6 ? -120 : 20 * Math.Log10(a); return (int)Math.Round(Math.Max(0, Math.Min(1, (d + 60) / 60)) * r.Width); };
            int f = at(rms), pk = at(peak), y = r.Width * 42 / 60, z = r.Width * 54 / 60; if (G == null) { Ui.Mark(f); Ui.Mark(pk); return; }
            using (var b = new SolidBrush(Ui.T.Track)) G.FillRectangle(b, r);
            using (var b = new SolidBrush(Ui.T.Good)) G.FillRectangle(b, r.X, r.Y, Math.Min(f, y), r.Height);
            if (f > y) using (var b = new SolidBrush(Ui.T.Warn)) G.FillRectangle(b, r.X + y, r.Y, Math.Min(f, z) - y, r.Height);
            if (f > z) using (var b = new SolidBrush(Ui.T.Bad)) G.FillRectangle(b, r.X + z, r.Y, f - z, r.Height);
            if (pk > 0) using (var b = new SolidBrush(pk > z ? Ui.T.Bad : pk > y ? Ui.T.Warn : Ui.T.Text)) G.FillRectangle(b, r.X + Math.Min(pk, r.Width - Ui.S(2)), r.Y - 1, Ui.S(2), r.Height + 2);
        }
        /// <summary>The last minute or so, newest at the right.</summary>
        public void Spark(int x, int w, float[] v, double lo, double hi, Col c)
        {
            var r = Slot(x, w, .8); if (v == null || v.Length < 2 || w < 4) return; if (G == null) { foreach (float q in v) Ui.Mark((int)(q * 200)); return; }
            var p = new List<PointF>(); float dx = (float)r.Width / (History.Keep - 1), x0 = r.Right - dx * (v.Length - 1);
            for (int i = 0; i < v.Length; i++) { double q = (v[i] - lo) / (hi - lo); if (!(q > 0)) q = 0; if (q > 1) q = 1; p.Add(new PointF(x0 + i * dx, (float)(r.Bottom - 1 - q * (r.Height - 2)))); }
            var old = G.SmoothingMode; G.SmoothingMode = SmoothingMode.AntiAlias;
            using (var pen = new Pen(Ui.T.Of(c), Math.Max(1f, Ui.K * 1.2f))) G.DrawLines(pen, p.ToArray());
            G.SmoothingMode = old;
        }
        public void Dot(int x, Col c) { if (G == null) { Ui.Mark((int)c); return; } var old = G.SmoothingMode; G.SmoothingMode = SmoothingMode.AntiAlias; int d = Ui.S(8); using (var b = new SolidBrush(Ui.T.Of(c))) G.FillEllipse(b, X + x, Y + (h - d) / 2f, d, d); G.SmoothingMode = old; }
    }

    public class History
    {
        public const int Keep = 120;
        readonly Dictionary<string, List<float>> d = new Dictionary<string, List<float>>();
        public void Push(string k, float v) { List<float> l; if (!d.TryGetValue(k, out l)) d[k] = l = new List<float>(); l.Add(float.IsNaN(v) || float.IsInfinity(v) ? 0 : v); if (l.Count > Keep) l.RemoveAt(0); }
        public float[] this[string k] { get { List<float> l; return d.TryGetValue(k, out l) ? l.ToArray() : new float[0]; } }
    }

    /// <summary>The room from above. Each speaker is a button, which the speaker test uses to ask where the sound came from.</summary>
    public class RoomMap : Control
    {
        public class Box { public string[] Lines = new string[0]; public Col[] Ink = new Col[0]; public Col C = Col.White; public bool Lit; }
        static readonly string[] names = { "FL", "C", "FR", "LFE", "SL", "SR", "BL", "BR" };
        readonly Dictionary<string, Btn> b = new Dictionary<string, Btn>(); int ch; string you = "you";
        public RoomMap(Action<string> click)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); AccessibleName = "Room";
            foreach (string n in names) { string who = n; var x = new Btn(n == "LFE" ? "SUB" : n, delegate { if (click != null) click(who); }, SpeakerName(n)) { Still = true, TabStop = false }; b[n] = x; Controls.Add(x); }
        }
        public static string SpeakerName(string n)
        {
            switch (n) { case "FL": return "front left"; case "FR": return "front right"; case "C": return "centre"; case "LFE": return "subwoofer"; case "SL": return "side or rear left"; case "SR": return "side or rear right"; case "BL": return "back left"; default: return "back right"; }
        }
        public void Put(int channels, string who, bool ask, Func<string, Box> f)
        {
            bool moved = ch != channels; ch = channels; if (you != who) { you = who; Invalidate(); }
            foreach (string n in names)
            {
                var x = b[n]; bool show = ch == 8 || (n != "BL" && n != "BR"); if (moved) x.Visible = show; if (!show) continue;
                var y = f(n) ?? new Box(); string say = string.Join("|", y.Lines) + string.Join("", y.Ink.Select(q => (int)q + ",").ToArray()) + (int)y.C + y.Lit + ask; if (x.Tag as string == say) continue; x.Tag = say;
                x.Lines = y.Lines; x.LineInk = y.Ink; x.Ink = y.C; x.On = y.Lit; x.Still = !ask; x.TabStop = ask; x.Cursor = ask ? Cursors.Hand : Cursors.Default;
                x.AccessibleName = SpeakerName(n) + " " + string.Join(" ", y.Lines); x.Invalidate();
            }
            if (moved) { PerformLayout(); Invalidate(); }
        }
        public const int Need = 312;
        protected override void OnLayout(LayoutEventArgs e)
        {
            base.OnLayout(e); if (b.Count < names.Length) return; int w = Ui.S(88), h = Ui.S(60);
            Action<string, double, double> at = delegate(string n, double x, double y) { b[n].Bounds = new Rectangle(Ui.S(12) + (int)(x * (Width - w - Ui.S(24))), Ui.S(12) + (int)(y * (Height - h - Ui.S(24))), w, h); };
            at("FL", 0, .05); at("C", .5, 0); at("FR", 1, .05); at("LFE", .5, .33);
            if (ch == 8) { at("SL", 0, .56); at("SR", 1, .56); at("BL", .2, 1); at("BR", .8, 1); } else { at("SL", 0, .95); at("SR", 1, .95); }
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Ui.T.Bg); using (var p = new Pen(Ui.T.Line)) g.DrawRectangle(p, 0, 0, Width - 1, Height - 1);
            g.SmoothingMode = SmoothingMode.AntiAlias; int d = Ui.S(26), cx = Width / 2, cy = Ui.S(12) + (int)(.72 * (Height - Ui.S(24)));
            using (var br = new SolidBrush(Ui.T.Dim)) g.FillEllipse(br, cx - d / 2, cy - d / 2, d, d);
            int tw = Math.Min(Width / 2, Ui.Width(you, Ui.Small) + 4); Ui.Text(g, you, Ui.Small, new Rectangle(cx - tw / 2, cy + d / 2 + 2, tw, Ui.S(18)), Ui.T.Text, Ui.Center, true);
        }
    }

    // ======================================================================== icons
    /// <summary>What the icon in the notification area says: which speakers play, and whether all is well.</summary>
    public struct Look { public string Lit; public Col C, Middle; public string Key { get { return Lit + (int)C + "/" + (int)Middle; } } }

    /// <summary>The room from above: you in the middle, five speakers around you. The ones that play are lit.</summary>
    public static class RoomIcon
    {
        static readonly Dictionary<string, double> at = new Dictionary<string, double> { { "C", 0 }, { "FL", -52 }, { "FR", 52 }, { "SL", -128 }, { "SR", 128 } };
        const string All = "C FL FR SL SR";
        // fixed colours: the taskbar can be dark while the apps are light, and the other way round
        static Color Of(Col c)
        {
            switch (c) { case Col.Green: return Color.FromArgb(0x2F, 0xB3, 0x4A); case Col.Cyan: return Color.FromArgb(0x2B, 0x9A, 0xEB); case Col.Yellow: return Color.FromArgb(0xE8, 0xA2, 0x1A); case Col.Red: return Color.FromArgb(0xE8, 0x44, 0x38); default: return Color.FromArgb(0x92, 0x92, 0x92); }
        }
        public static Look For(State s)
        {
            string sev = s.D.Sev; var shm = s.C.Shm; bool live = shm != null && shm.PluginFresh;
            if (s.Blind) return new Look { Lit = "", C = Col.Gray, Middle = Col.Cyan };
            if (sev == "halt" || sev == "stop") return new Look { Lit = "", C = Col.Gray, Middle = Col.Red };
            if (sev == "pause" || sev == "tvoff" || s.C.Suspended) return new Look { Lit = "", C = Col.Gray, Middle = Col.Gray };
            if (s.C.Mode == "off") return new Look { Lit = "FL FR", C = Col.Cyan, Middle = Col.Cyan };
            Col c = sev == "warn" ? Col.Yellow : live && shm.Mode == 2 ? Col.Cyan : Col.Green;
            return sev == "idle" ? new Look { Lit = "", C = Col.Gray, Middle = Col.Green } : new Look { Lit = All, C = c, Middle = c };
        }
        public static void Draw(Graphics g, float size, Look k)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias; g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            float mid = size / 2, ring = size * .375f, dot = size * .235f, me = size * .27f;
            foreach (var p in at)
            {
                bool lit = k.Lit.Split(' ').Contains(p.Key); float d = lit ? dot : dot * .72f; double a = p.Value * Math.PI / 180;
                using (var b = new SolidBrush(Of(lit ? k.C : Col.Gray))) g.FillEllipse(b, mid + ring * (float)Math.Sin(a) - d / 2, mid - ring * (float)Math.Cos(a) - d / 2, d, d);
            }
            using (var b = new SolidBrush(Of(k.Middle))) g.FillEllipse(b, mid - me / 2, mid - me / 2, me, me);
        }
        public static Bitmap Picture(int size, Look k, bool tile)
        {
            var bmp = new Bitmap(size, size, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                if (tile)
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias; float r = size * .36f, w = size - .5f;
                    using (var p = new GraphicsPath()) { p.AddArc(0, 0, r, r, 180, 90); p.AddArc(w - r, 0, r, r, 270, 90); p.AddArc(w - r, w - r, r, r, 0, 90); p.AddArc(0, w - r, r, r, 90, 90); p.CloseFigure(); using (var b = new SolidBrush(Color.FromArgb(0x20, 0x28, 0x30))) g.FillPath(b, p); }
                    g.TranslateTransform(size * .1f, size * .1f); Draw(g, size * .8f, k);
                }
                else Draw(g, size, k);
            }
            return bmp;
        }
        public static Icon Tray(int size, Look k)
        {
            using (var b = Picture(size, k, false))
            {
                IntPtr h = b.GetHicon();
                try { using (var i = Icon.FromHandle(h)) return (Icon)i.Clone(); } finally { DestroyIcon(h); }
            }
        }
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
        /// <summary>The program's own icon as an .ico file. Roomfill.ps1 has it written, then builds it into the exe.</summary>
        public static void Write(Stream to)
        {
            int[] sizes = { 16, 20, 24, 32, 40, 48, 64, 256 }; var k = new Look { Lit = All, C = Col.Green, Middle = Col.Cyan };
            var png = sizes.Select(delegate(int n) { using (var b = Picture(n, k, true)) using (var m = new MemoryStream()) { b.Save(m, ImageFormat.Png); return m.ToArray(); } }).ToList();
            var w = new BinaryWriter(to); w.Write((short)0); w.Write((short)1); w.Write((short)sizes.Length); int at0 = 6 + 16 * sizes.Length;
            for (int i = 0; i < sizes.Length; i++) { w.Write((byte)(sizes[i] & 255)); w.Write((byte)(sizes[i] & 255)); w.Write((short)0); w.Write((short)1); w.Write((short)32); w.Write(png[i].Length); w.Write(at0); at0 += png[i].Length; }
            foreach (var p in png) w.Write(p); w.Flush();
        }
        public static Icon App() { using (var m = new MemoryStream()) { Write(m); m.Position = 0; return new Icon(m, SystemInformation.IconSize); } }
    }
}
