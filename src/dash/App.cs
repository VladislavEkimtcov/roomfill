// Roomfill's window, part 5: the window itself, the icon in the notification area with its menu, and the start-up.
// Closing the window leaves the icon (and the phone page) running; Exit in the menu ends it. One copy runs per sign-in:
// starting it again brings the window up. Settings are a few values under HKCU, nothing is elevated.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("Roomfill")]
[assembly: AssemblyProduct("Roomfill")]
[assembly: AssemblyDescription("Surround for HDMI soundbars and receivers")]

namespace RoomfillDash
{
    // ======================================================================== settings, start with Windows, one copy
    public static class Prefs
    {
        const string Key = @"Software\Roomfill", RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run", RunName = "Roomfill";
        public static string Get(string name) { try { using (var k = Registry.CurrentUser.OpenSubKey(Key)) return k == null ? "" : k.GetValue(name) as string ?? ""; } catch { return ""; } }
        public static void Set(string name, string v) { try { using (var k = Registry.CurrentUser.CreateSubKey(Key)) k.SetValue(name, v); } catch { } }
        static string Command { get { return "\"" + Assembly.GetExecutingAssembly().Location + "\" --tray"; } }
        /// <summary>A Run entry, not a task: it needs no administrator and starts in the session where an icon can appear.</summary>
        public static bool AutoStart
        {
            get { try { using (var k = Registry.CurrentUser.OpenSubKey(RunKey)) return k != null && string.Equals(k.GetValue(RunName) as string, Command, StringComparison.OrdinalIgnoreCase); } catch { return false; } }
            set { using (var k = Registry.CurrentUser.CreateSubKey(RunKey)) if (value) k.SetValue(RunName, Command); else k.DeleteValue(RunName, false); }
        }
    }

    public sealed class SingleInstance : IDisposable
    {
        const string MutexName = @"Local\Roomfill.SingleInstance", SignalName = @"Local\Roomfill.Show";
        Mutex one; EventWaitHandle show; readonly EventWaitHandle stop = new ManualResetEvent(false); Thread th;
        public event Action Asked;
        /// <summary>False: another copy runs already (it was asked to show itself).</summary>
        public bool Take()
        {
            bool first; one = new Mutex(true, MutexName, out first);
            if (!first)
            {
                // a copy that is just being replaced by an update goes away within moments
                try { first = one.WaitOne(0); } catch (AbandonedMutexException) { first = true; }
                if (!first) { one.Close(); one = null; EventWaitHandle s; AllowSetForegroundWindow(-1); if (EventWaitHandle.TryOpenExisting(SignalName, out s)) using (s) s.Set(); return false; }
            }
            show = new EventWaitHandle(false, EventResetMode.AutoReset, SignalName);
            th = new Thread(delegate() { while (WaitHandle.WaitAny(new WaitHandle[] { show, stop }) == 0) { var a = Asked; if (a != null) a(); } }) { IsBackground = true, Name = "single instance" }; th.Start();
            return true;
        }
        public void Dispose() { stop.Set(); if (th != null) th.Join(1000); if (show != null) show.Close(); if (one != null) { one.ReleaseMutex(); one.Close(); one = null; } }
        [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int pid);
    }

    // ======================================================================== the menu
    public static class Menus
    {
        class DarkColors : ProfessionalColorTable
        {
            public override Color ToolStripDropDownBackground { get { return Ui.T.Card; } }
            public override Color ImageMarginGradientBegin { get { return Ui.T.Card; } }
            public override Color ImageMarginGradientMiddle { get { return Ui.T.Card; } }
            public override Color ImageMarginGradientEnd { get { return Ui.T.Card; } }
            public override Color MenuBorder { get { return Ui.T.Line; } }
            public override Color MenuItemBorder { get { return Ui.T.Hover; } }
            public override Color MenuItemSelected { get { return Ui.T.Hover; } }
            public override Color MenuItemSelectedGradientBegin { get { return Ui.T.Hover; } }
            public override Color MenuItemSelectedGradientEnd { get { return Ui.T.Hover; } }
            public override Color SeparatorDark { get { return Ui.T.Line; } }
            public override Color SeparatorLight { get { return Ui.T.Card; } }
        }
        class DarkRenderer : ToolStripProfessionalRenderer
        {
            public DarkRenderer() : base(new DarkColors()) { RoundedEdges = false; }
            protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) { e.TextColor = e.Item.Enabled ? Ui.T.Text : Ui.T.Faint; base.OnRenderItemText(e); }
            protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e) { e.ArrowColor = Ui.T.Dim; base.OnRenderArrow(e); }
            protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) { Ui.Text(e.Graphics, "\u2713", Ui.Bold, e.ImageRectangle, Ui.T.Text, Ui.Center, true); }
        }
        /// <summary>Light menus are Windows' own; there is no dark one to ask for, so that is drawn here.</summary>
        public static void Dress(ToolStripDropDown m) { if (Theme.WindowsIsDark()) m.Renderer = new DarkRenderer(); else m.RenderMode = ToolStripRenderMode.ManagerRenderMode; }

        public static ToolStripMenuItem Item(string text, Action click, bool tick = false, bool on = true, string tip = "")
        {
            var i = new ToolStripMenuItem(text.Replace("&", "&&")) { Checked = tick, Enabled = on, ToolTipText = tip }; if (click != null) i.Click += delegate { click(); }; return i;
        }
        public static void Seats(ToolStripItemCollection to, State s, Action<string> run)
        {
            bool can = !s.Blind && !s.Room.Active; to.Add(Item("No correction", delegate { run("seat 0"); }, s.Room.ActiveSeat == 0, can)); if (s.Room.ActiveSeat < 0) to.Add(Item("Your own room.txt", null, true, false));
            foreach (var x in s.Room.Seats) { int id = x.Id; to.Add(Item(x.Name, delegate { run("seat " + id); }, id == s.Room.ActiveSeat, can && x.Fix.Ok)); }
            if (s.Room.Seats.Count == 0) to.Add(Item("no seat is measured yet", null, false, false));
        }

        /// <summary>The menu of the icon, made anew from the latest state each time it opens.</summary>
        public static void Fill(ToolStripItemCollection m, State s, Action<string> run, Action<string> go, Action exit, bool overlayOn = false, Action toggleOverlay = null)
        {
            char k; string l, head = Ui.Split(s.D.Head, out k, out l); if (head.Length > 70) head = head.Substring(0, 67).TrimEnd() + "...";
            var open = Item("Open Roomfill", delegate { go(""); }); open.Font = new Font(open.Font, FontStyle.Bold); m.Add(open); m.Add(Item(head.Length > 0 ? head : "starting ...", null, false, false)); m.Add(new ToolStripSeparator());
            if (s.Blind) { m.Add(Item("Blind test ...", delegate { go("ab"); })); m.Add(new ToolStripSeparator()); m.Add(Item("Exit", exit)); return; }
            var c = s.C; bool can = !c.Suspended && s.Busy.Length == 0;
            if (c.AiInstalled) m.Add(Item("Surround + AI", delegate { run("ai"); }, c.Mode == "ai", can, "Stereo becomes surround, and the AI keeps dialogue in the centre."));
            m.Add(Item("Surround", delegate { run("dsp"); }, c.Mode == "dsp", can, "Stereo becomes surround, without the AI.")); m.Add(Item("Original stereo", delegate { run("off"); }, c.Mode == "off", can, "Stereo stays on the front speakers. Real 5.1/7.1 still passes through."));
            m.Add(new ToolStripSeparator());
            m.Add(Item("Night mode", delegate { run("night"); }, c.Night > 0, can, "Holds back whatever is much louder than the dialogue."));
            int b = c.Boost < .25 ? 0 : c.Boost < .75 ? 3 : 6; var v = Item("Voices: " + (b == 0 ? "normal" : "+" + b + " dB"), null, false, can);
            foreach (int x in new[] { 0, 3, 6 }) { int n = x; v.DropDownItems.Add(Item(n == 0 ? "Normal" : "+" + n + " dB", delegate { run("boost " + n); }, b == n)); } m.Add(v);
            var seat = Item("Seat: " + (s.Room.InUse != null ? s.Room.InUse.Name : s.Room.ActiveSeat < 0 ? "your own" : "off"), null); Seats(seat.DropDownItems, s, run); m.Add(seat);
            m.Add(Item("Stereo only", delegate { run("layout"); }, c.Layout == "stereo", can, "Sets the TV output to two channels, for example for a headphone game."));
            if (toggleOverlay != null) m.Add(Item("Channel overlay", toggleOverlay, overlayOn, true, "A small meter over everything else: how loud each speaker plays."));
            if (c.Au != null && c.Au.Target != null && c.Au.Target.Active && c.Au.Default != null && c.Au.Default.Id != c.Au.Target.Id) m.Add(Item("Play on the TV", delegate { run("output_tv"); }, false, true, "Makes the TV the Windows output."));
            m.Add(new ToolStripSeparator());
            foreach (var p in new[] { new[] { "speakers", "Speaker test ..." }, new[] { "room", "Seats and room check ..." }, new[] { "dialogue", "Dialogue view ..." }, new[] { "ab", "Blind test ..." }, new[] { "phone", "Phone ..." } }) { string to = p[0]; m.Add(Item(p[1], delegate { go(to); })); }
            m.Add(new ToolStripSeparator());
            if (c.Update.Ready) m.Add(Item("Update to " + c.Update.Version + " now", delegate { run("update"); }));
            m.Add(Item("Repair", delegate { run("repair"); }, false, !c.Suspended, "Puts back whatever is missing. Windows asks for an administrator.")); m.Add(c.Suspended ? Item("Resume", delegate { run("resume"); }) : Item("Suspend", delegate { run("suspend"); }, false, true, "Switches everything off until you resume. Windows asks for an administrator."));
            m.Add(Item("Start with Windows", delegate { try { Prefs.AutoStart = !Prefs.AutoStart; } catch (Exception e) { MessageBox.Show("Could not change it: " + e.Message, "Roomfill"); } }, Prefs.AutoStart)); m.Add(Item("Exit", exit));
        }
    }

    // ======================================================================== the window
    public class MainForm : Form
    {
        class Header : Control
        {
            public State S = new State(); public readonly Btn Act; public Action<char> Press = delegate { }; char key;
            public Header() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); Act = new Btn("", delegate { Press(key); }); Act.Visible = false; Controls.Add(Act); }
            string word = "", text = "", seen = "";
            // every headline starts with its state in capitals ("PAUSED   Windows plays to ...")
            static readonly System.Text.RegularExpressions.Regex state = new System.Text.RegularExpressions.Regex(@"^(REAL SURROUND|TV OFF|BLIND TEST|[A-Z]{4,})\s+(.*)$");
            public string Word { get { return word; } }
            public static Col Ink(string sev) { return sev == "ok" ? Col.Green : sev == "info" ? Col.Cyan : sev == "warn" || sev == "pause" ? Col.Yellow : sev == "halt" || sev == "stop" ? Col.Red : Col.Gray; }
            public void Put(State s)
            {
                S = s; string label; text = Ui.Split(s.D.Head, out key, out label); var m = state.Match(text);
                word = m.Success ? Ui.Cap(m.Groups[1].Value.ToLowerInvariant()).Replace("Tv off", "TV off") : text.Length > 0 ? "" : "Starting ..."; if (m.Success) text = Ui.Cap(m.Groups[2].Value);
                bool on = label.Length > 0 && !s.Blind; if (on && Act.Text != label) { Act.Text = label; Act.Fit(); PerformLayout(); } if (Act.Visible != on) Act.Visible = on; string now = word + "|" + text + "|" + s.D.Sev; if (now != seen) { seen = now; Invalidate(); }
            }
            protected override void OnLayout(LayoutEventArgs e) { base.OnLayout(e); Act.Location = new Point(Width - Act.Width - Ui.S(12), (Height - Act.Height) / 2); }
            protected override void OnPaint(PaintEventArgs e)
            {
                var g = e.Graphics; g.Clear(Ui.T.Bg); int p = Ui.S(12), w = Width - 2 * p - (Act.Visible ? Act.Width + p : 0); Col c = Ink(S.D.Sev);
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias; using (var b = new SolidBrush(Ui.T.Of(c))) g.FillEllipse(b, p, (Height - Ui.S(11)) / 2, Ui.S(11), Ui.S(11));
                int x = p + Ui.S(18), tw = Ui.Width(word, Ui.Title), rest = p + w - x - tw - p, th = Ui.Height(text, Ui.Body, rest);
                Ui.Text(g, word, Ui.Title, new Rectangle(x, 0, tw + 2, Height), Ui.T.Text); if (th > Height) Ui.Cut.Add(text); Ui.Wrapped(g, text, Ui.Body, new Rectangle(x + tw + p, Math.Max(0, (Height - th) / 2), rest, Math.Min(Height, th + 2)), Ui.T.Dim);
            }
        }
        class Bar : Control
        {
            string left = "", right = ""; public Bar() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); }
            public void Put(string l, string r) { l = Ui.Cap(Ui.Clean(l)); if (l == left && r == right) return; left = l; right = r; AccessibleName = l; Invalidate(); }
            protected override void OnPaint(PaintEventArgs e)
            {
                var g = e.Graphics; g.Clear(Ui.T.Rail); int p = Ui.S(16), rw = Math.Min(Width / 2, Ui.Width(right, Ui.Small) + 4);
                Ui.Text(g, left, Ui.Small, new Rectangle(p, 0, Width - 3 * p - rw, Height), Ui.T.Text, Ui.Left, true); Ui.Text(g, right, Ui.Small, new Rectangle(Width - p - rw, 0, rw, Height), Ui.T.Faint, Ui.Right, true);
            }
        }
        class Rail : Panel { public Rail() { BackColor = Ui.T.Rail; } }

        public static readonly string[] Names = { "status", "speakers", "room", "dialogue", "ab", "phone" };
        static readonly string[] titles = { "Status", "Speaker test", "Seats and room", "Dialogue", "Blind test", "Phone" }, glyphs = { "\uE9D9", "\uE7F5", "\uE80F", "\uE8BD", "\uE8AB", "\uE8EA" };
        static readonly Keys[] keys = { Keys.H, Keys.T, Keys.M, Keys.D, Keys.B, Keys.P };
        public readonly Hands Hands = new Hands(); int dpi; bool dark; readonly bool test; State last = new State();
        Header head; public string Headline { get { return head.Word; } }
        Bar bar; Rail rail; Btn[] nav; Page[] pages; Btn repair, suspend, update, tuning, logs, tv, overlay; ToolTip tips; int cur; bool hadBlind;
        public Action ToggleOverlay; public bool OverlayOn;
        public Page Current { get { return pages[cur]; } }
        public string PageName { get { return Names[cur]; } }

        /// <param name="testDpi">the self-test's scale; 0 = the screen's</param>
        public MainForm(Engine e, int testDpi = 0, bool testDark = false)
        {
            test = testDpi > 0; Hands.E = e; Hands.Go = Go; Hands.Ask = Ask; Hands.Copy = delegate(string t) { try { Clipboard.SetText(t); if (e != null) e.Say("link copied"); } catch (ExternalException) { } };
            Text = "Roomfill"; AutoScaleMode = AutoScaleMode.None; StartPosition = FormStartPosition.Manual; KeyPreview = true; Icon = RoomIcon.App();
            dpi = test ? testDpi : 96; dark = test ? testDark : Theme.WindowsIsDark();
            if (test) { ShowInTaskbar = false; FormBorderStyle = FormBorderStyle.None; Location = new Point(-20000, -20000); }
            else { Place(); IntPtr h = Handle; dpi = Math.Max(96, GetDpiForWindow(h)); }
            Build();
        }

        void Build()
        {
            SuspendLayout(); foreach (Control c in Controls.Cast<Control>().ToList()) { Controls.Remove(c); c.Dispose(); } if (tips != null) tips.Dispose();
            fit = Fitting; Ui.Setup(fit, dark); BackColor = Ui.T.Bg; ForeColor = Ui.T.Text; if (!test) Ui.DarkFrame(Handle, dark); MinimumSize = test ? Size.Empty : new Size(760 * dpi / 96, 460 * dpi / 96);
            tips = new ToolTip { ShowAlways = true }; head = new Header { Press = Press }; bar = new Bar(); rail = new Rail();
            pages = new Page[] { new StatusPage(Hands), new SpeakerPage(Hands), new RoomPage(Hands), new DialoguePage(Hands), new AbPage(Hands), new PhonePage(Hands) };
            nav = new Btn[pages.Length]; for (int i = 0; i < nav.Length; i++) { int n = i; nav[i] = new Btn(titles[i], delegate { Go(Names[n]); }, keys[i].ToString()) { Nav = true, Icon = glyphs[i] }; }
            repair = new Btn("Repair", delegate { Hands.Do("repair"); }, "Puts back whatever is missing. Windows asks for an administrator.  (R)"); suspend = new Btn("Suspend", delegate { Hands.Do(last.C.Suspended ? "resume" : "suspend"); }, "Switches everything off until you resume. Windows asks for an administrator.  (S)"); update = new Btn("Update now", delegate { Hands.Do("update"); }, "Installs the new version at once instead of when nothing plays  (U)"); update.Visible = false;
            tuning = new Btn("Tuning", delegate { Hands.Do("tuning"); }, "Opens tuning.txt  (E)"); logs = new Btn("Logs", delegate { Hands.Do("logs"); }, "Opens the log folder  (G)"); tv = new Btn("Play on the TV", delegate { Hands.Do("output_tv"); }, "Makes the TV the Windows output  (O)"); tv.Visible = false;
            overlay = new Btn("Overlay", delegate { if (ToggleOverlay != null) ToggleOverlay(); }, "A small meter over everything else: how loud each speaker plays  (Y)");
            rail.Controls.AddRange(nav); rail.Controls.AddRange(new Control[] { tv, update, overlay, tuning, logs, repair, suspend }); Controls.AddRange(new Control[] { rail, head, bar }); Controls.AddRange(pages);
            foreach (Btn b in All(this).OfType<Btn>()) if (b.Hint.Length > 0) tips.SetToolTip(b, b.Hint);
            for (int i = 0; i < pages.Length; i++) { pages[i].Visible = i == cur; nav[i].Put(titles[i], i == cur, true); } ResumeLayout(false); Place2(); Put(last); if (Visible) pages[cur].Front(true);
        }
        public static IEnumerable<Control> All(Control c) { foreach (Control x in c.Controls) { yield return x; foreach (var y in All(x)) yield return y; } }

        void Place2()
        {
            if (rail == null) return; int rw = Ui.S(160), hh = Ui.S(44), bh = Ui.S(24), w = ClientSize.Width, h = ClientSize.Height;
            rail.Bounds = new Rectangle(0, 0, rw, h - bh); bar.Bounds = new Rectangle(0, h - bh, w, bh); head.Bounds = new Rectangle(rw, 0, w - rw, hh);
            for (int i = 0; i < nav.Length; i++) nav[i].Bounds = new Rectangle(0, Ui.S(6) + i * Ui.S(36), rw, Ui.S(36));
            int m = Ui.S(10), g = Ui.S(6), bt = Ui.S(Btn.High), half = (rw - 2 * m - g) / 2, y = h - bh - m - bt;
            repair.Bounds = new Rectangle(m, y, half, bt); suspend.Bounds = new Rectangle(rw - m - half, y, half, bt); y -= bt + g; tuning.Bounds = new Rectangle(m, y, half, bt); logs.Bounds = new Rectangle(rw - m - half, y, half, bt);
            y -= bt + g; overlay.Bounds = new Rectangle(m, y, rw - 2 * m, bt); y -= bt + g; update.Bounds = new Rectangle(m, y, rw - 2 * m, bt); y -= bt + g; tv.Bounds = new Rectangle(m, y, rw - 2 * m, bt);
            foreach (var p in pages) p.Bounds = new Rectangle(rw, hh, w - rw, h - hh - bh);
        }
        /// <summary>The least room everything needs, at 96 dpi. A smaller window gets a smaller scale instead of scroll bars.</summary>
        const int NeedW = 1120, NeedH = 620; int fit; bool dragging;
        int Fitting { get { return Math.Max(48, Math.Min(dpi, Math.Min(ClientSize.Width * 96 / NeedW, ClientSize.Height * 96 / NeedH))); } }
        public void Refit() { if (pages != null && WindowState != FormWindowState.Minimized && Fitting != fit) Build(); }
        protected override void OnResizeBegin(EventArgs e) { dragging = true; base.OnResizeBegin(e); }
        protected override void OnResizeEnd(EventArgs e) { dragging = false; base.OnResizeEnd(e); Refit(); }
        protected override void OnResize(EventArgs e) { base.OnResize(e); if (WindowState == FormWindowState.Minimized) return; Place2(); if (!dragging) Refit(); }

        public void Put(State s)
        {
            last = s; if (pages == null) return;
            if (s.Blind && !hadBlind) Go("ab"); hadBlind = s.Blind;      // started from the phone, perhaps
            head.Put(s); var c = s.C; pages[cur].Put(s);
            repair.Put("Repair", false, !c.Suspended && !s.Blind); suspend.Put(c.Suspended ? "Resume" : "Suspend", c.Suspended, !s.Blind); update.Visible = c.Update.Ready && !s.Blind;
            overlay.Put("Overlay", OverlayOn, true);
            tv.Visible = !s.Blind && c.Au != null && c.Au.Target != null && c.Au.Target.Active && (c.Au.Default == null || c.Au.Default.Id != c.Au.Target.Id);
            string up = c.Update.Text(c.Installed).T, ver = c.Version.Length > 0 ? "Roomfill " + c.Version : "";
            if (c.Installed.Length > 0 && c.Version.Length > 0 && c.Installed != c.Version) up = "installed is " + c.Installed + ": repair updates it";
            string run = s.Spk.Active && PageName != "speakers" ? "speaker test running" : s.Room.Active && PageName != "room" ? "room check running" : "";
            bar.Put(s.Msg.Length > 0 ? s.Msg : run, ver + (up.Length > 0 ? "   " + up : ""));
        }

        public void Go(string page)
        {
            int i = Array.IndexOf(Names, page); if (i < 0) return;
            if (i != cur) { pages[cur].Front(false); int old = cur; cur = i; pages[i].Visible = true; pages[old].Visible = false; if (Visible) pages[i].Front(true); }
            for (int n = 0; n < nav.Length; n++) nav[n].Put(titles[n], n == cur, true); pages[cur].Put(last);
            if (page == "phone" && Hands.E != null && !Hands.E.WebRunning) Hands.Do("web_on");
        }

        /// <summary>What a letter does anywhere in the window; also the button beside the headline.</summary>
        void Press(char k)
        {
            if (k == 'r') Hands.Do(last.C.Suspended ? "resume" : "repair"); else if (k == 's') Hands.Do("suspend"); else if (k == 'u') Hands.Do("update");
            else { Keys q = (Keys)char.ToUpperInvariant(k); if (!pages[0].Key(q)) Key(q); }
        }
        public bool Key(Keys k)
        {
            if (pages[cur].Key(k)) return true;
            int i = Array.IndexOf(keys, k); if (i >= 0) { Go(Names[i]); return true; }
            if (k == Keys.Escape && cur != 0) { Go("status"); return true; }
            if (k == Keys.Space) { Hands.Do("toggle"); return true; }
            if (k == Keys.Y && ToggleOverlay != null) { ToggleOverlay(); return true; }
            if (k == Keys.R || k == Keys.S || k == Keys.U) { Press(char.ToLowerInvariant((char)k)); return true; }
            return false;
        }
        public void SetOverlayOn(bool on) { OverlayOn = on; if (overlay != null) overlay.Put("Overlay", on, true); }
        protected override bool ProcessCmdKey(ref Message m, Keys k)
        {
            if ((k & Keys.Modifiers) == 0)
            {
                bool button = ActiveControl is Btn || pages[cur].ActiveControlDeep() is Btn;      // Enter, Space and the arrows belong to a button that has the focus
                if (!(button && ShowFocusCues && (k == Keys.Enter || k == Keys.Space || k == Keys.Left || k == Keys.Right)) && Key(k)) return true;
            }
            return base.ProcessCmdKey(ref m, k);
        }

        string Ask(string what, string now)
        {
            using (var f = new Form { Text = "Roomfill", FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false, ShowInTaskbar = false, StartPosition = FormStartPosition.CenterParent, AutoScaleMode = AutoScaleMode.None, BackColor = Ui.T.Bg, ForeColor = Ui.T.Text, Font = Ui.Body, ClientSize = new Size(Ui.S(340), Ui.S(130)) })
            {
                var t = new TextBox { Text = now, MaxLength = 16, Bounds = new Rectangle(Ui.S(16), Ui.S(42), Ui.S(308), Ui.S(24)), BackColor = Ui.T.Card, ForeColor = Ui.T.Text, BorderStyle = BorderStyle.FixedSingle, AccessibleName = what };
                var l = new Label { Text = what, Bounds = new Rectangle(Ui.S(14), Ui.S(14), Ui.S(310), Ui.S(22)) };
                var ok = new Btn("Save", null) { DialogResult = DialogResult.OK, Location = new Point(Ui.S(154), Ui.S(84)) }; ok.Size = new Size(Ui.S(82), Ui.S(32)); var no = new Btn("Cancel", null) { DialogResult = DialogResult.Cancel, Bounds = new Rectangle(Ui.S(242), Ui.S(84), Ui.S(82), Ui.S(32)) };
                f.Controls.AddRange(new Control[] { l, t, ok, no }); f.AcceptButton = ok; f.CancelButton = no; f.HandleCreated += delegate { Ui.DarkFrame(f.Handle, dark); }; t.SelectAll();
                return f.ShowDialog(this) == DialogResult.OK ? t.Text.Trim() : null;
            }
        }

        // ---------------------------------------------------------------- where it was, other screens, other colours
        void Place()
        {
            var n = Prefs.Get("Window").Split(','); int[] v = n.Select(delegate(string x) { int i; return int.TryParse(x, NumberStyles.Integer, CultureInfo.InvariantCulture, out i) ? i : 0; }).ToArray();
            var r = v.Length == 5 ? new Rectangle(v[0], v[1], v[2], v[3]) : Rectangle.Empty;
            if (r.Width > 300 && r.Height > 200 && Screen.AllScreens.Any(s => { var x = Rectangle.Intersect(s.WorkingArea, r); return x.Width > 200 && x.Height > 100; })) { Bounds = r; if (v[4] == 1) WindowState = FormWindowState.Maximized; return; }
            var a = Screen.PrimaryScreen.WorkingArea; Location = new Point(a.X + 40, a.Y + 40); float k = Math.Max(96, GetDpiForWindow(Handle)) / 96f;
            int w = Math.Min(a.Width * 95 / 100, (int)(1140 * k)), h = Math.Min(a.Height * 95 / 100, (int)(655 * k)); Bounds = new Rectangle(a.X + (a.Width - w) / 2, a.Y + (a.Height - h) / 2, w, h);
        }
        public void Remember()
        {
            var r = WindowState == FormWindowState.Normal ? Bounds : RestoreBounds; if (r.Width < 300) return;
            Prefs.Set("Window", string.Join(",", new[] { r.X, r.Y, r.Width, r.Height, WindowState == FormWindowState.Maximized ? 1 : 0 }.Select(x => x.ToString(CultureInfo.InvariantCulture)).ToArray()));
        }
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
        [DllImport("user32.dll")] static extern int GetDpiForWindow(IntPtr h);
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x02E0 && !test && pages != null)      // WM_DPICHANGED: another screen, or another scale
            {
                int d = (int)(m.WParam.ToInt64() & 0xFFFF); var r = (RECT)Marshal.PtrToStructure(m.LParam, typeof(RECT));
                if (d >= 96 && d != dpi) { dpi = d; MinimumSize = Size.Empty; Bounds = new Rectangle(r.L, r.T, r.R - r.L, r.B - r.T); Build(); } return;
            }
            base.WndProc(ref m);
            if (m.Msg == 0x0024 && test) { Marshal.WriteInt32(m.LParam, 32, 20000); Marshal.WriteInt32(m.LParam, 36, 20000); }      // WM_GETMINMAXINFO: pictures may be larger than the screen
            if (m.Msg == 0x001A && !test && pages != null && Theme.WindowsIsDark() != dark) { dark = !dark; BeginInvoke(new Action(Build)); }      // WM_SETTINGCHANGE
        }
        protected override void OnVisibleChanged(EventArgs e) { base.OnVisibleChanged(e); if (pages != null) pages[cur].Front(Visible); }
    }

    public static class ControlHelp
    {
        public static Control ActiveControlDeep(this Control c) { return MainForm.All(c).FirstOrDefault(x => x.Focused); }
    }

    // ======================================================================== the icon in the notification area
    public sealed class TrayApp : ApplicationContext
    {
        readonly Engine engine; readonly SingleInstance one; readonly NotifyIcon icon = new NotifyIcon(); readonly ContextMenuStrip menu = new ContextMenuStrip(); readonly MainForm form; readonly OverlayForm overlay; readonly SynchronizationContext ui;
        State last = new State(); State next; string shown = ""; bool leaving;
        /// <summary>A newer program is in this one's place: start it when this one has ended.</summary>
        public bool Restart; public bool WindowOpen, WebOn;

        public TrayApp(Engine e, SingleInstance s, bool hidden, bool startOverlay = false)
        {
            engine = e; one = s; ui = SynchronizationContext.Current; form = new MainForm(e); engine.Window = form.Handle;
            overlay = new OverlayForm { OpenMain = delegate { Open(""); }, HideSelf = delegate { SetOverlay(false); } };
            form.ToggleOverlay = delegate { SetOverlay(!overlay.Visible); };
            Menus.Fill(menu.Items, last, engine.Do, Open, Exit, overlay.Visible, delegate { SetOverlay(!overlay.Visible); }); menu.ShowItemToolTips = true;
            menu.Opening += delegate(object o, CancelEventArgs a) { Menus.Dress(menu); foreach (var i in menu.Items.Cast<ToolStripItem>().ToList()) { menu.Items.Remove(i); i.Dispose(); } Menus.Fill(menu.Items, last, engine.Do, Open, Exit, overlay.Visible, delegate { SetOverlay(!overlay.Visible); }); a.Cancel = false; };
            icon.ContextMenuStrip = menu; icon.MouseClick += delegate(object o, MouseEventArgs a) { if (a.Button == MouseButtons.Left) Open(""); }; icon.BalloonTipClicked += delegate { Open(""); };
            Show(last); icon.Visible = true;
            form.FormClosing += Closing; form.VisibleChanged += delegate { Watch(); }; form.Resize += delegate { Watch(); };
            overlay.VisibleChanged += delegate { Watch(); };
            engine.Updated += delegate(State x) { if (Interlocked.Exchange(ref next, x) == null) ui.Post(delegate { var n = Interlocked.Exchange(ref next, null); if (n != null && !leaving) Show(n); }, null); };
            engine.Replaced += delegate { ui.Post(delegate { if (!leaving) { Restart = true; Exit(); } }, null); };
            one.Asked += delegate { ui.Post(delegate { if (!leaving) Open(""); }, null); };
            SystemEvents.SessionEnding += Ending; engine.Start();
            if (startOverlay || Prefs.Get("Overlay") == "1") SetOverlay(true);
            if (!hidden) Open("");
        }
        void Watch() { if (!leaving) engine.Watching = (form.Visible && form.WindowState != FormWindowState.Minimized) || overlay.Visible; }
        void SetOverlay(bool on)
        {
            Prefs.Set("Overlay", on ? "1" : "0");
            form.SetOverlayOn(on);
            if (on) { overlay.Put(last); if (!overlay.Visible) overlay.Show(); }
            else if (overlay.Visible) overlay.Hide();
            Watch();
        }

        void Show(State s)
        {
            last = s; if (form.Visible) form.Put(s); if (overlay.Visible) overlay.Put(s);
            var k = s.D.Stages.Count == 0 && !s.Blind && !s.C.Suspended ? new Look { Lit = "", C = Col.Gray, Middle = Col.Gray } : RoomIcon.For(s); int size = SystemInformation.SmallIconSize.Width; string key = k.Key + "@" + size;
            if (key != shown) { shown = key; var old = icon.Icon; icon.Icon = RoomIcon.Tray(size, k); if (old != null) old.Dispose(); }
            char c; string l, t = "Roomfill: " + Ui.Split(s.D.Head.Length > 0 ? s.D.Head : "starting", out c, out l); if (t.Length > 63) t = t.Substring(0, 60).TrimEnd() + "..."; if (icon.Text != t) icon.Text = t;
        }

        /// <summary>The window, at a page ("" = where it was).</summary>
        void Open(string page)
        {
            if (page.Length > 0) form.Go(page); form.Put(last);
            if (!form.Visible) form.Show(); if (form.WindowState == FormWindowState.Minimized) form.WindowState = FormWindowState.Normal; form.Activate(); SetForegroundWindow(form.Handle);
        }
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);

        void Closing(object o, FormClosingEventArgs a)
        {
            form.Remember(); if (leaving || a.CloseReason == CloseReason.WindowsShutDown || a.CloseReason == CloseReason.ApplicationExitCall) return;      // any other way of closing keeps the icon
            a.Cancel = true; form.Hide();
            if (Prefs.Get("TrayHint") != "1") { Prefs.Set("TrayHint", "1"); icon.ShowBalloonTip(8000, "Roomfill keeps running here", "Click the icon for the window, right-click it for the menu. Exit is in the menu.", ToolTipIcon.None); }
        }
        void Ending(object o, SessionEndingEventArgs a) { ui.Send(delegate { Exit(); }, null); }

        void Exit()
        {
            if (leaving) return; WindowOpen = form.Visible; WebOn = engine.WebRunning; leaving = true; form.Remember(); form.Hide(); overlay.Hide();
            engine.Dispose();      // waits until a running test has put the mode back
            SystemEvents.SessionEnding -= Ending; icon.Visible = false; icon.Dispose(); menu.Dispose(); overlay.Dispose(); form.Dispose(); ExitThread();
        }
    }

    // ======================================================================== start-up
    public static class Program
    {
        [DllImport("kernel32.dll")] static extern bool AttachConsole(int pid);
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] static extern int GetFileType(IntPtr h);

        /// <summary>A window program has no console of its own: write to the caller's, or into its pipe or file.</summary>
        static void Console_()
        {
            int kind = GetFileType(GetStdHandle(-11)); bool pipe = kind == 1 || kind == 3;
            if (!pipe) { AttachConsole(-1); try { Console.OutputEncoding = new UTF8Encoding(false); } catch { } }
            Console.SetOut(new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true });
        }

        [STAThread]
        public static int Main(string[] args)
        {
            string script = Path.Combine(Install.Root, "Roomfill.ps1"), version = "", room = null, shots = null, ico = null; int port = 47621; var on = new HashSet<string>();
            for (int i = 0; i < args.Length; i++)
            {
                string v = i + 1 < args.Length ? args[i + 1] : null; int p;
                if (args[i] == "--script" && v != null) { script = v; i++; } else if (args[i] == "--version" && v != null) { version = v; i++; }
                else if (args[i] == "--analyze-room" && v != null) { room = v; i++; } else if (args[i] == "--shots" && v != null) { shots = v; i++; } else if (args[i] == "--write-icon" && v != null) { ico = v; i++; }
                else if (args[i] == "--port" && v != null) { if (int.TryParse(v, out p)) port = p; i++; } else on.Add(args[i]);
            }
            if (ico != null) { using (var f = File.Create(ico)) RoomIcon.Write(f); return 0; }
            Application.EnableVisualStyles(); Application.SetCompatibleTextRenderingDefault(false);
            if (on.Contains("--once") || on.Contains("--selftest") || on.Contains("--check-net") || room != null || shots != null)
            {
                Console_();
                return on.Contains("--selftest") ? SelfTest.Run(on) : room != null ? AnalyzeSaved(room) : shots != null ? SelfTest.Shots(shots) : on.Contains("--check-net") ? CheckNet(port) : Once(version);
            }
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException); Application.ThreadException += delegate(object o, ThreadExceptionEventArgs e) { Install.Log("window: " + e.Exception); };
            AppDomain.CurrentDomain.UnhandledException += delegate(object o, UnhandledExceptionEventArgs e) { Install.Log("crash: " + e.ExceptionObject); };
            bool restart, open, web;
            using (var one = new SingleInstance())
            {
                if (!one.Take()) return 0;
                SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
                using (var app = new TrayApp(new Engine(script, version, on.Contains("--companion"), port), one, on.Contains("--tray"), on.Contains("--overlay"))) { Application.Run(app); restart = app.Restart; open = app.WindowOpen; web = app.WebOn; }
            }
            if (restart) try { using (System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(Assembly.GetExecutingAssembly().Location, "--script \"" + script + "\"" + (web ? " --companion" : "") + (open ? "" : " --tray")) { UseShellExecute = false })) { } } catch (Exception e) { Install.Log("restart: " + e.Message); }
            return 0;
        }

        static int Once(string version)
        {
            var keeper = new KeeperInfo { Exe = Path.Combine(Install.Root, "RoomfillKeeper.exe") }; string device = Install.Conf("device", ""), eq = Install.EqDir();
            var t0 = DateTime.Now; while ((DateTime.Now - t0).TotalSeconds < 5 && (!keeper.HookKnown || keeper.Looks < 2)) { keeper.Poll(); Thread.Sleep(100); }
            Install.Gather(keeper, device, eq, version); Thread.Sleep(1100);      // the audio engine's CPU share needs two looks
            foreach (var l in new Dashboard().Build(Install.Gather(keeper, device, eq, version), 104, 0)) Console.WriteLine(Fb.Text(l));
            return 0;
        }

        static int CheckNet(int port)
        {
            var n = WebNetSetup.Check(port);
            Console.WriteLine("port: " + n.Port); Console.WriteLine("network: " + n.NetworkProfile + (n.PublicNetwork ? " (Public)" : "")); Console.WriteLine("urlacl: " + (n.UrlAclOk ? "OK (" + n.UrlAclUser + ")" : "MISSING"));
            Console.WriteLine("firewall: " + (n.FirewallExists ? (n.FirewallEnabled ? "ENABLED" : "DISABLED") + " portOk=" + n.FirewallPortOk + " profiles=" + n.FirewallProfiles + " remote=" + n.FirewallRemote : "MISSING"));
            Console.WriteLine("okForLan: " + n.OkForLan); Console.WriteLine("summary: " + n.Summary);
            return n.OkForLan ? 0 : 1;
        }

        /// <summary>--analyze-room folder: what the room check makes of full 5.1 recordings it saved (seat-1.wav, ...).</summary>
        static int AnalyzeSaved(string dir)
        {
            foreach (string p in Directory.GetFiles(dir, "seat-*.wav").OrderBy(x => x))
            {
                int sr; var r = RoomProbeAnalyzer.AnalyzeSeat(ProbeSignal.BuildPlan(6, false, true, -18), RoomDsp.ReadWavMono(p, out sr), sr, 1, p);
                Console.WriteLine(Ui.N("{0}: {1}/{2} chirps, drift {3:0.0} ppm, rms {4:0.000} ms  {5}", Path.GetFileName(p), r.RefsMatched, r.RefsTotal, r.ClockDriftPpm, r.ClockRmsMs, r.Error));
                var fx = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { r });
                File.WriteAllText(Path.ChangeExtension(Path.GetFileName(p), ".room.txt"), fx.ProposedRoomTxt);
                Console.WriteLine("  " + fx.Summary + " " + string.Join(" ", fx.Notes.ToArray()));
                foreach (var c in fx.Channels) Console.WriteLine(Ui.N("  {0,-4} {1,6:0.0} dB {2,5:0.0} ms   direct/echo {3:0.0} dB", c.Name, c.TrimDb, c.DelayMs, c.DirectDb));
                foreach (var m in r.Channels) Console.WriteLine(Ui.N("  {0,-6} {1,7:0.00} ms {2,7:0.0} dB  snr {3,5:0.0}  {4} {5}", m.Name, m.ArrivalMs, m.LevelDb, m.SnrDb, m.Valid ? "ok" : "-", m.Note));
            }
            return 0;
        }
    }
}
