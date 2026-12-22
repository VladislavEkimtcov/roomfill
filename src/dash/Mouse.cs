// Roomfill dashboard, mouse: every "[X] label" on the screen is a button. They are found in the finished frame, so a screen
// gets them by naming its keys, which it does anyway. A click is turned into that key: there is one way to do each thing.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

namespace RoomfillDash
{
    public class Hit { public int Row, X0, X1; public ConsoleKeyInfo Key; public string Text; }      // X1: first column after it

    public static class Hits
    {
        // "4:SL" is how the speaker test numbers its choices
        static readonly Regex key = new Regex(@"\[(Space|Enter|Esc|[A-Z0-9])\]|(?<=\s)([1-9]):(?:FL|FR|C|LFE|SL|SR|BL|BR)(?=\s)");

        /// <summary>skip: letters that are not keys on this screen (the speaker test draws its speakers as [C]).</summary>
        public static List<Hit> Find(List<List<Seg>> frame, int W, string skip = "")
        {
            var l = new List<Hit>();
            for (int row = 0; row < frame.Count; row++)
            {
                var sb = new StringBuilder(); foreach (var s in frame[row]) sb.Append(s.T);
                string t = sb.Length > W ? sb.ToString(0, W) : sb.ToString();
                foreach (Match m in key.Matches(t))
                {
                    string k = m.Groups[1].Success ? m.Groups[1].Value : m.Groups[2].Value;
                    if (k.Length == 1 && skip.IndexOf(k[0]) >= 0) continue;
                    int end = m.Index + m.Length;
                    if (m.Groups[1].Success && end < t.Length && t[end] == ' ')
                    {
                        int e = end;
                        while (e < t.Length && "[],;:.()|\u2502".IndexOf(t[e]) < 0 && !(t[e] == ' ' && e + 1 < t.Length && t[e + 1] == ' ')) e++;
                        while (e > end && t[e - 1] == ' ') e--;
                        end = e;
                    }
                    l.Add(new Hit { Row = row, X0 = m.Index, X1 = end, Key = KeyFor(k), Text = t.Substring(m.Index, end - m.Index) });
                }
            }
            return l;
        }

        public static Hit At(List<Hit> hits, int x, int row) { return hits.FirstOrDefault(h => h.Row == row && x >= h.X0 && x < h.X1); }

        public static ConsoleKeyInfo KeyFor(string k)
        {
            if (k == "Space") return new ConsoleKeyInfo(' ', ConsoleKey.Spacebar, false, false, false);
            if (k == "Enter") return new ConsoleKeyInfo('\r', ConsoleKey.Enter, false, false, false);
            if (k == "Esc") return new ConsoleKeyInfo((char)27, ConsoleKey.Escape, false, false, false);
            return new ConsoleKeyInfo(char.ToLowerInvariant(k[0]), (ConsoleKey)k[0], false, false, false);      // A-Z and 0-9 have their own codes
        }

        /// <summary>The frame with one button lit. The other lines are shared with the original.</summary>
        public static List<List<Seg>> Light(List<List<Seg>> frame, Hit h)
        {
            if (h == null || h.Row >= frame.Count) return frame;
            var line = new List<Seg>(); int at = 0;
            foreach (var s in frame[h.Row])
            {
                int a = Math.Max(0, Math.Min(s.T.Length, h.X0 - at)), b = Math.Max(a, Math.Min(s.T.Length, h.X1 - at));
                if (a > 0) line.Add(Part(s, s.T.Substring(0, a), false));
                if (b > a) line.Add(Part(s, s.T.Substring(a, b - a), true));
                if (b < s.T.Length) line.Add(Part(s, s.T.Substring(b), false));
                at += s.T.Length;
            }
            var f = new List<List<Seg>>(frame); f[h.Row] = line; return f;
        }
        static Seg Part(Seg s, string t, bool lit) { s.T = t; if (lit) { s.C = Col.UpOn; s.Fg = 0x000001; s.Bg = 0x61D6D6 + 1; } return s; }
    }

    /// <summary>Keys and mouse from the console's one input queue. Console.ReadKey throws the mouse away.</summary>
    public class ConsoleInput
    {
        public ConsoleKeyInfo? Key; public bool Click, Moved; public int X = -1, Y = -1;
        int buttons;

        /// <summary>Takes one event. False: nothing waiting, or nothing for us.</summary>
        public bool Read()
        {
            Key = null; Click = Moved = false;
            IntPtr h = GetStdHandle(-10); int n;
            if (!GetNumberOfConsoleInputEvents(h, out n) || n == 0) return false;
            INPUT_RECORD r; if (!ReadConsoleInputW(h, out r, 1, out n) || n == 0) return false;
            return Take(r);
        }
        public bool Take(INPUT_RECORD r)
        {
            Key = null; Click = Moved = false;
            if (r.Type == 1)
            {
                if (r.Down == 0 || (r.Vk >= 16 && r.Vk <= 18) || r.Vk == 20 || r.Vk == 144 || r.Vk == 145 || r.Vk == 91 || r.Vk == 92) return false;
                Key = new ConsoleKeyInfo(r.Ch, (ConsoleKey)r.Vk, (r.KeyState & 0x10) != 0, (r.KeyState & 3) != 0, (r.KeyState & 0xC) != 0);
                return true;
            }
            if (r.Type != 2) return false;
            int was = buttons; if (r.Flags <= 2) buttons = r.Buttons;                 // 4 and 8 are the wheels
            if (r.Flags > 2) return false;
            Moved = r.MX != X || r.MY != Y; X = r.MX; Y = r.MY;
            Click = r.Flags == 0 && (r.Buttons & 1) != 0 && (was & 1) == 0;           // a double click is one click: most keys are toggles
            return Moved || Click;
        }

        [StructLayout(LayoutKind.Explicit, Size = 20)]
        public struct INPUT_RECORD
        {
            [FieldOffset(0)] public ushort Type;
            [FieldOffset(4)] public int Down; [FieldOffset(10)] public ushort Vk; [FieldOffset(14)] public char Ch; [FieldOffset(16)] public int KeyState;
            [FieldOffset(4)] public short MX; [FieldOffset(6)] public short MY; [FieldOffset(8)] public int Buttons; [FieldOffset(16)] public int Flags;
        }
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] static extern bool GetNumberOfConsoleInputEvents(IntPtr h, out int n);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool ReadConsoleInputW(IntPtr h, out INPUT_RECORD r, int len, out int read);
    }

    public static class MouseSelfTest
    {
        static List<List<Seg>> F(params string[] lines) { return lines.Select(l => new List<Seg> { new Seg(l.Substring(0, l.Length / 2), Col.Gray), new Seg(l.Substring(l.Length / 2), Col.Cyan) }).ToList(); }
        static string All(List<List<Seg>> f, string skip = "") { return string.Join("|", Hits.Find(f, 104, skip).Select(h => h.Text).ToArray()); }

        public static int Run(List<List<List<Seg>>> screens)
        {
            int fail = 0; Action<string, bool> check = delegate(string n, bool ok) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "mouse: " + n); if (!ok) fail++; };
            check("a key row", All(F(" MODES  [1] surround upmix  [2] original stereo  [Space] switch  [A] AI on/off")) == "[1] surround upmix|[2] original stereo|[Space] switch|[A] AI on/off");
            check("keys sharing a label", All(F(" [F] add/fix firewall + ACL   [Esc]/[P]/[Q] back")) == "[F] add/fix firewall + ACL|[Esc]|[P]|[Q] back");
            check("keys inside a sentence", All(F("not running: [R] repair, or [A] to stop asking", "firewall blocked ([F] fix)")) == "[R] repair|[A] to stop asking|[F] fix");
            check("not every bracket is a key", All(F("[hooked] x [LFE] [FL:ok] [Left/Right or 1-7] a[i]")) == "" && All(F(" [C] [R] repeat"), "C") == "[R] repeat");
            check("numbered speakers", All(F("   1:FL   2:C  09:46:50 ")) == "1:FL|2:C");
            var row = F(" TOOLS  [L] stereo  [O] TV"); var hs = Hits.Find(row, 104); Hit o = Hits.At(hs, 21, 0);
            check("where a click lands", Hits.At(hs, 7, 0) == null && Hits.At(hs, 8, 0).Key.KeyChar == 'l' && Hits.At(hs, 17, 0).Key.KeyChar == 'l' && Hits.At(hs, 18, 0) == null && o != null && o.Key.KeyChar == 'o' && Hits.At(hs, 21, 1) == null);
            var lit = Hits.Light(row, o);
            check("lighting a button changes no text", string.Concat(lit[0].Select(s => s.T).ToArray()) == string.Concat(row[0].Select(s => s.T).ToArray()) && string.Concat(lit[0].Where(s => s.Bg != 0).Select(s => s.T).ToArray()) == "[O] TV" && row[0].All(s => s.Bg == 0));
            check("keys as the keyboard sends them", Hits.KeyFor("Esc").Key == ConsoleKey.Escape && Hits.KeyFor("Enter").Key == ConsoleKey.Enter && Hits.KeyFor("Space").KeyChar == ' ' && Hits.KeyFor("1").Key == ConsoleKey.D1 && Hits.KeyFor("B").Key == ConsoleKey.B && Hits.KeyFor("B").KeyChar == 'b');
            var i = new ConsoleInput(); Func<int, int, int, int, bool> m = delegate(int x, int y, int b, int fl) { var r = new ConsoleInput.INPUT_RECORD { Type = 2 }; r.MX = (short)x; r.MY = (short)y; r.Buttons = b; r.Flags = fl; return i.Take(r); };
            bool down = m(5, 6, 1, 0) && i.Click && i.X == 5 && i.Y == 6, held = m(6, 6, 1, 1) && !i.Click, up = !(m(6, 6, 0, 0) && i.Click), twice = !(m(6, 6, 1, 2) && i.Click); m(6, 6, 0, 0);
            bool right = !(m(6, 6, 2, 0) && i.Click), wheel = !m(6, 6, 0x780000, 4); m(6, 6, 0, 0);
            check("one press is one click", down && held && up && twice && right && wheel && m(6, 6, 1, 0) && i.Click);
            var kr = new ConsoleInput.INPUT_RECORD { Type = 1 }; kr.Vk = 65; kr.Ch = 'a'; kr.KeyState = 0; bool rel = !i.Take(kr); kr.Down = 1; bool prs = i.Take(kr) && i.Key.Value.KeyChar == 'a' && i.Key.Value.Key == ConsoleKey.A; kr.Vk = 16; bool shift = !i.Take(kr);
            check("typed keys still arrive, once", rel && prs && shift);
            check("the mouse is on and marking off", Audio.NoSelect(0x1F7) == 0x1B7 && (Audio.NoSelect(0) & 0x10) != 0);
            int none = screens.Count(s => Hits.Find(s, 104).Count == 0);
            check("every screen has something to click (" + screens.Count + ")", none == 0 && screens.Count > 5);
            return fail;
        }
    }
}
