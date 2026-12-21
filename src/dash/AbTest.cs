// RoomfillDash, blind A/B test ([B] and the phone's A/B tab): original stereo vs DSP upmix vs AI upmix,
// loudness-matched, on whatever the owner is playing. Neither screen shows which mode is on until the test ends.
//
// Roomfill.ps1 writes each mode's roomfill.txt once at the start; after that a switch is one file write of the same
// text plus a cut-only "Preamp:" line. The original text goes back when the test ends, however it ends: ab-restore.txt
// holds it, so the next dashboard start repairs a crash. One worker thread does all the switching.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class AbTrial { public string A, B; public AbTrial(string a, string b) { A = a; B = b; } }

    /// <summary>One vote. Pick is "A", "B" or "none".</summary>
    public class AbVote
    {
        public string A = "", B = "", Pick = "none", By = "", App = "", Scene = "", At = "", Session = "";
        public double TrimA, TrimB, SecA, SecB, DiffDb;
        public bool Valid = true;
        public string Winner { get { return Pick == "A" ? A : Pick == "B" ? B : ""; } }
    }

    public class AbPairResult
    {
        public string X = "", Y = ""; public int XWins, YWins, Same;
        public double P { get { return AbMath.SignTest(XWins, YWins); } }
    }

    /// <summary>What both screens may know. Nothing here says which mode is on while the test runs.</summary>
    public class AbSnapshot
    {
        public string Phase = "idle", Side = "", Error = "", Note = "", Summary = "", LastBy = "", CsvPath = "", App = "";
        public int Index, Total, Seq, Votes;
        public bool Active, HeardA, HeardB, PreflightOk, Restored;
        public double MatchPct;
        public List<string> PreflightIssues = new List<string>();
        // only filled once the test is over
        public List<AbPairResult> Results = new List<AbPairResult>(), AllTime = new List<AbPairResult>();
        public List<AbVote> Reveal = new List<AbVote>();
    }

    public static class AbMath
    {
        public static readonly string[] Order = { "off", "dsp", "ai" };
        public static string Name(string m) { return m == "off" ? "original stereo" : m == "dsp" ? "upmix (DSP)" : m == "ai" ? "upmix + AI" : m; }

        /// <summary>Two-sided sign test: how often pure guessing gives a split at least this lopsided.</summary>
        public static double SignTest(int a, int b)
        {
            int n = a + b, k = Math.Min(a, b); if (n == 0) return 1;
            double term = Math.Pow(0.5, n), sum = 0;
            for (int i = 0; i <= k; i++) { sum += term; term = term * (n - i) / (i + 1); }
            return Math.Min(1, 2 * sum);
        }

        /// <summary>Every pair equally often, each mode on side A as often as the count allows, in random order.</summary>
        public static List<AbTrial> Plan(IList<string> modes, Random rng)
        {
            var o = new List<AbTrial>(); int per = modes.Count >= 3 ? 3 : 8;
            for (int i = 0; i < modes.Count; i++) for (int j = i + 1; j < modes.Count; j++)
            {
                bool flip = rng.Next(2) == 0;
                for (int k = 0; k < per; k++, flip = !flip) o.Add(flip ? new AbTrial(modes[j], modes[i]) : new AbTrial(modes[i], modes[j]));
            }
            Shuffle(o, rng);
            return o;
        }
        public static void Shuffle<T>(IList<T> l, Random rng) { for (int i = l.Count - 1; i > 0; i--) { int j = rng.Next(i + 1); T t = l[i]; l[i] = l[j]; l[j] = t; } }

        /// <summary>Cut-only trims (dB) that bring every mode down to the quietest one.</summary>
        public static Dictionary<string, double> Trims(Dictionary<string, double> gainDb)
        {
            double min = gainDb.Values.Min();
            return gainDb.ToDictionary(k => k.Key, k => Math.Round(Math.Max(-12, min - k.Value), 2));
        }

        public static List<AbPairResult> Tally(IEnumerable<AbVote> votes)
        {
            var o = new List<AbPairResult>();
            for (int i = 0; i < 3; i++) for (int j = i + 1; j < 3; j++)
            {
                var r = new AbPairResult { X = Order[j], Y = Order[i] };
                foreach (var v in votes)
                {
                    if (!v.Valid || !((v.A == r.X && v.B == r.Y) || (v.A == r.Y && v.B == r.X))) continue;
                    if (v.Winner == r.X) r.XWins++; else if (v.Winner == r.Y) r.YWins++; else r.Same++;
                }
                if (r.XWins + r.YWins + r.Same > 0) o.Add(r);
            }
            return o;
        }

        public static string Describe(AbPairResult r)
        {
            string s = Name(r.X) + " " + r.XWins + " : " + r.YWins + " " + Name(r.Y) + (r.Same > 0 ? ", no difference " + r.Same : "");
            return s;
        }
        public static string Verdict(AbPairResult r)
        {
            string p = r.P.ToString(r.P < 0.01 ? "0.000" : "0.00", CultureInfo.InvariantCulture);
            if (r.XWins + r.YWins == 0) return "no preference";
            if (r.P < 0.05) return "real preference for " + Name(r.XWins > r.YWins ? r.X : r.Y) + " (p=" + p + ")";
            return "could be chance (p=" + p + ")";
        }
    }

    public static class AbCsv
    {
        public const string Header = "time,session,mode_a,mode_b,pick,winner,trim_a_db,trim_b_db,level_diff_db,listen_a_s,listen_b_s,counted,by,scene,app";
        static string N(double v) { return v.ToString("0.00", CultureInfo.InvariantCulture); }
        static string T(string s) { return Regex.Replace(s ?? "", "[,\"\\r\\n]", " ").Trim(); }
        public static string Row(AbVote v)
        {
            return string.Join(",", new[] { T(v.At), T(v.Session), v.A, v.B, v.Pick, v.Winner, N(v.TrimA), N(v.TrimB), N(v.DiffDb), N(v.SecA), N(v.SecB), v.Valid ? "yes" : "no", T(v.By), T(v.Scene), T(v.App) });
        }
        public static List<AbVote> Parse(IEnumerable<string> lines)
        {
            var o = new List<AbVote>();
            foreach (string l in lines)
            {
                var p = l.Split(',');
                if (p.Length != 15 || !AbMath.Order.Contains(p[2]) || !AbMath.Order.Contains(p[3]) || p[2] == p[3]) continue;
                if (p[4] != "A" && p[4] != "B" && p[4] != "none") continue;
                o.Add(new AbVote { At = p[0], Session = p[1], A = p[2], B = p[3], Pick = p[4], Valid = p[11] == "yes" });
            }
            return o;
        }
    }

    /// <summary>roomfill.txt during a test, and the way back.</summary>
    public class AbFiles
    {
        public const string Marker = "# ab-session";
        public readonly string Target, Backup;
        public AbFiles(string target, string dataDir) { Target = target; Backup = Path.Combine(dataDir, "ab-restore.txt"); }
        public string Read() { string s = null; Retry(delegate { s = File.ReadAllText(Target); }); return s; }
        public void Write(string s) { Retry(delegate { File.WriteAllText(Target, s, Encoding.ASCII); }); }       // Equalizer APO reloads it live
        /// <summary>Equalizer APO (or an editor) may have the file open at that moment: wait up to a second.</summary>
        static void Retry(Action a) { for (int i = 0; ; i++) try { a(); return; } catch (IOException) { if (i >= 50) throw; Thread.Sleep(20); } }
        public void Save(string original, bool preparing) { File.WriteAllText(Backup, "pid=" + Process.GetCurrentProcess().Id + " preparing=" + (preparing ? 1 : 0) + "\n" + original, new UTF8Encoding(false)); }

        /// <summary>Puts the original back, unless someone switched modes since (then theirs stands).</summary>
        public bool Restore()
        {
            if (!File.Exists(Backup)) return true;
            string t = File.ReadAllText(Backup); int nl = t.IndexOf('\n');
            if (nl > 0 && (t.Substring(0, nl).Contains("preparing=1") || Read().Contains(Marker))) Write(t.Substring(nl + 1));
            File.Delete(Backup);
            return true;
        }

        /// <summary>At dashboard start: repairs what a crashed or killed test left. Returns true if it did.</summary>
        public static bool Recover(string target, string dataDir)
        {
            try
            {
                var f = new AbFiles(target, dataDir);
                if (!File.Exists(f.Backup)) return false;
                var m = Regex.Match(File.ReadAllText(f.Backup), @"^pid=(\d+)");
                if (m.Success)
                {
                    int pid = int.Parse(m.Groups[1].Value), me = Process.GetCurrentProcess().Id;
                    if (pid != me) try { using (var p = Process.GetProcessById(pid)) if (p.ProcessName == Process.GetCurrentProcess().ProcessName) return false; } catch (ArgumentException) { }
                }
                return f.Restore();
            }
            catch { return false; }
        }
    }

    public sealed class AbTestController
    {
        readonly object gate = new object();
        readonly Func<Ctx> getCtx; readonly Func<ShmView> readShm; readonly Func<string, bool> setMode;
        readonly Action<string, Col> logEvent; readonly Func<AbFiles> files; readonly string csvPath;
        readonly AutoResetEvent wake = new AutoResetEvent(false);
        readonly Random rng;
        // times, shortened by the self-test
        public int TickMs = 100, SettleMs = 1500, MatchMs = 8000, MatchTimeoutMs = 45000, HeardMs = 1500;
        public Func<string> OtherBusy;

        volatile bool running, cancel;
        Thread worker;
        string phase = "idle", side = "", error = "", note = "", lastBy = "", session = "", app = "";
        int index, seq; double matchPct; bool heardA, heardB, restored;
        List<string> modes = new List<string>();
        List<AbTrial> trials = new List<AbTrial>();
        List<AbVote> votes = new List<AbVote>(), allTime = new List<AbVote>();
        readonly Dictionary<string, string> bodies = new Dictionary<string, string>();
        readonly Dictionary<string, double> sumIn = new Dictionary<string, double>(), sumOut = new Dictionary<string, double>();
        Dictionary<string, double> trims = new Dictionary<string, double>();
        Arm armA = new Arm(), armB = new Arm();
        class Arm { public double Sec, In, Out; public int Good, Bad; }
        bool switchWanted;

        public AbTestController(Func<Ctx> getCtx, Func<ShmView> readShm, Func<string, bool> setMode, Action<string, Col> logEvent, Func<AbFiles> files, string dataDir, int? seed = null)
        {
            this.getCtx = getCtx; this.readShm = readShm; this.setMode = setMode; this.logEvent = logEvent; this.files = files;
            csvPath = Path.Combine(dataDir, "ab.csv");
            if (seed == null) { var b = new byte[4]; using (var r = new RNGCryptoServiceProvider()) r.GetBytes(b); seed = BitConverter.ToInt32(b, 0); }
            rng = new Random(seed.Value);
        }

        /// <summary>True from start until the previous mode is back.</summary>
        public bool Locked { get { return running; } }

        public static List<string> Preflight(Ctx c, out string playing)
        {
            var issues = new List<string>(); playing = "";
            if (c == null) { issues.Add("dashboard state unavailable"); return issues; }
            var pf = TestSignal.EvaluatePreflight(c);
            issues.AddRange(pf.Issues.Where(i => !i.StartsWith("another app is playing")));
            var s = c.Au == null ? null : c.Au.Sessions.Where(x => x.OnTarget && x.Active && x.Process != "system sounds").OrderByDescending(x => x.Peak).FirstOrDefault();
            if (s != null) playing = s.Process; else issues.Add("nothing is playing on the TV: start a film or music first (in stereo)");
            var shm = c.Shm;
            if (shm != null && shm.PluginFresh && shm.Mode == 2) issues.Add("this is real surround: Roomfill passes it through, so all modes sound the same. Play something in stereo");
            if (c.Night > 0 || c.Boost > 0) issues.Add("night mode or voices are on: turn them off first, they would change what you compare");
            if (c.K != null && c.K.HookKnown && !c.K.Hooked) issues.Add("the TV output is not hooked into the audio engine: [R] repair");
            return issues;
        }

        Ctx Now() { try { return getCtx == null ? null : getCtx(); } catch { return null; } }

        public AbSnapshot Snapshot()
        {
            string play; var issues = Preflight(Now(), out play);
            lock (gate)
            {
                var s = new AbSnapshot { Phase = phase, Side = side, Error = error, Note = note, LastBy = lastBy, Index = index, Total = trials.Count, Seq = seq, Votes = votes.Count(v => v.Valid),
                    Active = running, HeardA = heardA, HeardB = heardB, MatchPct = matchPct, PreflightOk = issues.Count == 0, PreflightIssues = issues, Restored = restored, App = running ? app : play };
                if (!running && phase != "idle")
                {
                    s.CsvPath = csvPath; s.Reveal = votes.ToList(); s.Results = AbMath.Tally(votes); s.AllTime = AbMath.Tally(allTime);
                    var ok = votes.Where(v => v.Valid).ToList();
                    s.Summary = ok.Count == 0 ? "no votes recorded" : ok.Count + " vote" + (ok.Count == 1 ? "" : "s") + ", levels matched within " + ok.Max(v => Math.Abs(v.DiffDb)).ToString("0.0", CultureInfo.InvariantCulture) + " dB";
                }
                return s;
            }
        }

        public bool Start(string by, out string err, out int code)
        {
            err = ""; code = 200;
            var c = Now(); string play; var issues = Preflight(c, out play);
            string other = ""; try { if (OtherBusy != null) other = OtherBusy() ?? ""; } catch { }
            lock (gate)
            {
                if (running) err = "the blind test is already running";
                else if (other.Length > 0) err = other;
                else if (issues.Count > 0) err = string.Join("; ", issues.ToArray());
                if (err.Length > 0) { code = 409; return false; }
                running = true; cancel = false; phase = "preparing"; side = ""; error = ""; note = ""; index = 0; matchPct = 0; heardA = heardB = false; restored = false;
                modes = c.AiInstalled ? new List<string> { "off", "dsp", "ai" } : new List<string> { "off", "dsp" };
                trials = AbMath.Plan(modes, rng); votes = new List<AbVote>(); allTime = new List<AbVote>(); bodies.Clear(); sumIn.Clear(); sumOut.Clear();
                app = play; lastBy = by; session = DateTime.Now.ToString("yyyyMMdd-HHmmss"); seq++;
            }
            Emit("blind A/B started (" + by + ")", Col.Cyan);
            worker = new Thread(Run) { IsBackground = true, Name = "RoomfillAB" };
            worker.Start();
            return true;
        }

        public bool Listen(string s, string by, out string err, out int code)
        {
            err = ""; code = 200;
            lock (gate)
            {
                if (!running || phase != "trial") { err = "no trial to listen to"; code = 409; return false; }
                if (s != "A" && s != "B") { err = "side must be A or B"; code = 400; return false; }
                lastBy = by;
                if (side != s) { side = s; switchWanted = true; note = ""; seq++; }
            }
            wake.Set();
            return true;
        }

        public bool Vote(string pick, int? trial, string by, out string err, out int code)
        {
            err = ""; code = 200;
            var c = Now(); AbVote v; bool last = false;
            lock (gate)
            {
                if (!running || cancel || phase != "trial") { err = "no trial to vote on"; code = 409; return false; }
                if (pick != "A" && pick != "B" && pick != "none") { err = "vote A, B or none"; code = 400; return false; }
                if (trial.HasValue && trial.Value != index) { err = "that trial is over already"; code = 409; return false; }
                if (!heardA || !heardB) { err = "listen to " + (heardA ? "B" : heardB ? "A" : "both") + " first"; code = 409; return false; }
                var t = trials[index]; var shm = c != null ? c.Shm : null;
                v = new AbVote { A = t.A, B = t.B, Pick = pick, By = by, App = app, At = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"), Session = session, TrimA = trims[t.A], TrimB = trims[t.B], SecA = armA.Sec, SecB = armB.Sec,
                    Scene = shm != null && shm.SideFresh && shm.SceneId >= 1 && shm.SceneId <= 4 ? Dashboard.SceneNames[shm.SceneId - 1] : "",
                    DiffDb = (GainDb(armA) + trims[t.A]) - (GainDb(armB) + trims[t.B]), Valid = !Spoiled(armA) && !Spoiled(armB) };
                votes.Add(v); lastBy = by; seq++;
                if (v.Valid) { note = ""; index++; last = index >= trials.Count; }
                else
                {
                    note = "that one didn't count: for part of it Roomfill or the AI wasn't working on this sound (real surround, or the PC was busy). Again:";
                    if (rng.Next(2) == 0) trials[index] = new AbTrial(t.B, t.A);
                }
                if (last) cancel = true;
                else { side = "A"; switchWanted = true; heardA = heardB = false; armA = new Arm(); armB = new Arm(); }
            }
            Append(v);
            wake.Set();
            return true;
        }

        public void Stop(string by) { lock (gate) { if (!running) return; cancel = true; lastBy = by; seq++; } wake.Set(); }
        public void AbortAndWait() { Stop("quit"); var w = worker; if (w != null) try { w.Join(20000); } catch { } }

        static bool Spoiled(Arm a) { return a.Bad > 3 && a.Bad > 0.3 * (a.Good + a.Bad); }
        static double GainDb(Arm a) { return a.In > 0 && a.Out > 0 ? 10 * Math.Log10(a.Out / a.In) : 0; }    // the original adds nothing: 0 dB
        static double Pow(float[] x) { double s = 0; foreach (float v in x) s += (double)v * v; return s; }

        void Append(AbVote v)
        {
            try
            {
                bool fresh = !File.Exists(csvPath);
                File.AppendAllText(csvPath, (fresh ? AbCsv.Header + "\r\n" : "") + AbCsv.Row(v) + "\r\n", new UTF8Encoding(false));
            }
            catch (Exception e) { Emit("ab.csv not written: " + e.Message, Col.Yellow); }
        }
        void Emit(string t, Col c) { if (logEvent != null) try { logEvent(t, c); } catch { } }

        // ---------------------------------------------------------------- the worker: the only place that switches
        class StopTest : Exception { public StopTest(string m) : base(m) { } }
        string written;
        void Apply(AbFiles f, string mode, double trim)
        {
            string t = bodies[mode] + AbFiles.Marker + "\r\n" + (trim < -0.005 ? "Preamp: " + trim.ToString("0.00", CultureInfo.InvariantCulture) + " dB\r\n" : "");
            f.Write(t); written = t;
        }
        void CheckOutside(AbFiles f)
        {
            string now; try { now = f.Read(); } catch (IOException) { return; }
            if (written != null && now != written) throw new StopTest("the mode was changed outside the test, so it stopped");
        }

        void Run()
        {
            AbFiles f = null; string fail = ""; bool saved = false;
            try
            {
                f = files();
                string original = f.Read();
                f.Save(original, true); saved = true; written = null;
                foreach (string m in modes)
                {
                    if (cancel) return;
                    if (!setMode(m)) throw new StopTest("could not switch Roomfill to prepare the test");
                    string b = f.Read(); var hit = Regex.Match(b, @"^# mode=(\w+)", RegexOptions.Multiline);
                    if (!hit.Success || hit.Groups[1].Value != m) throw new StopTest("Roomfill can't switch to every mode here ([R] repair)");
                    bodies[m] = b.TrimEnd() + "\r\n";
                }
                var g = new Dictionary<string, double> { { "off", 0 } };
                var todo = modes.Where(m => m != "off").ToList(); AbMath.Shuffle(todo, rng);
                lock (gate) { phase = "matching"; seq++; }
                for (int i = 0; i < todo.Count; i++)
                {
                    Apply(f, todo[i], 0);
                    if (i == 0) f.Save(original, false);
                    if (!Match(f, todo[i], i, todo.Count)) return;
                    g[todo[i]] = 10 * Math.Log10(sumOut[todo[i]] / sumIn[todo[i]]);
                }
                lock (gate) { trims = AbMath.Trims(g); phase = "trial"; side = "A"; switchWanted = true; matchPct = 100; armA = new Arm(); armB = new Arm(); seq++; }
                Trials(f);
            }
            catch (StopTest e) { fail = e.Message; }
            catch (Exception e) { fail = "the blind test failed: " + e.Message; }
            finally
            {
                bool ok = true;
                if (saved) { ok = false; for (int i = 0; i < 5 && !ok; i++) { try { ok = f.Restore(); } catch { Thread.Sleep(100); } } }
                List<AbVote> all = new List<AbVote>(); try { if (File.Exists(csvPath)) all = AbCsv.Parse(File.ReadAllLines(csvPath)); } catch { }
                lock (gate)
                {
                    phase = fail.Length > 0 ? "error" : index >= trials.Count ? "done" : "stopped"; error = fail; if (!ok) error = (error + " Your mode was not restored: press [1] or [2].").Trim();
                    side = ""; note = ""; restored = ok; allTime = all; running = false; seq++;
                }
                Emit(fail.Length > 0 ? "blind A/B: " + fail : "blind A/B " + phase + ", mode restored", fail.Length > 0 || !ok ? Col.Yellow : Col.Green);
            }
        }

        /// <summary>Measures one upmix's gain on the sound that is playing. The plugin meters its input and output together.</summary>
        bool Match(AbFiles f, string m, int i, int n)
        {
            var sw = Stopwatch.StartNew(); double good = 0, last = 0; sumIn[m] = sumOut[m] = 0; string why = "";
            while (good < MatchMs)
            {
                wake.WaitOne(TickMs); if (cancel) return false;
                double t = sw.ElapsedMilliseconds, dt = Math.Min(t - last, 4 * TickMs); last = t;
                if (t < SettleMs) continue;
                if (t > MatchTimeoutMs) throw new StopTest("could not match loudness: " + why);
                CheckOutside(f);
                var s = readShm();
                if (!Works(s, m, out why)) continue;
                if (Pow(s.InRms) < 1e-6) { why = "the sound is too quiet"; continue; }        // below -60 dBFS
                sumIn[m] += Pow(s.InRms); sumOut[m] += Pow(s.OutRms); good += dt;
                lock (gate) matchPct = 100.0 * (i + Math.Min(1, good / MatchMs)) / n;
            }
            return true;
        }

        static bool Works(ShmView s, string m, out string why)
        {
            why = "";
            if (s == null || !s.PluginFresh || s.Mode == 3 || s.Mode == 0) why = "nothing is playing";
            else if (s.Mode == 2) why = "this is real surround, play something in stereo";
            else if (s.Mode != 1) why = "the output is not 5.1 or 7.1";
            else if (m == "ai" && (!s.SideFresh || s.SideState != 1)) why = s.SideFresh && s.SideState == 2 ? "the AI is paused, the PC is busy (" + s.Reason + ")" : "the AI is not running";
            else if (m == "ai" && s.NnWeight < 0.8f) why = "the AI is still starting";
            return why.Length == 0;
        }

        void Trials(AbFiles f)
        {
            var since = Stopwatch.StartNew(); double last = 0, check = 0;
            while (!cancel)
            {
                string mode = null; double trim = 0; Arm arm; string s;
                lock (gate)
                {
                    if (cancel) return;
                    var t = trials[index]; s = side; arm = s == "A" ? armA : armB;
                    if (switchWanted)
                    {
                        switchWanted = false; mode = s == "A" ? t.A : t.B;
                        if (armA.Sec + armB.Sec == 0) Refine();
                        trim = trims[mode];
                    }
                }
                if (mode != null) { CheckOutside(f); Apply(f, mode, trim); since = Stopwatch.StartNew(); last = 0; check = 0; }
                wake.WaitOne(TickMs);
                double now = since.ElapsedMilliseconds, dt = now - last; last = now;
                if (now - check > 1000) { check = now; CheckOutside(f); }
                var c = Now(); var shm = readShm();
                bool sound = c != null && c.Au != null && c.Au.Sessions.Any(x => x.OnTarget && x.Active && x.Process != "system sounds");
                lock (gate)
                {
                    if (switchWanted || cancel || side != s) continue;
                    string cur = s == "A" ? trials[index].A : trials[index].B, why;
                    if (sound) { arm.Sec += dt / 1000; if (arm.Sec * 1000 >= HeardMs) { if (s == "A") { if (!heardA) seq++; heardA = true; } else { if (!heardB) seq++; heardB = true; } } }
                    if (cur == "off" || !sound || now < SettleMs) continue;
                    if (!Works(shm, cur, out why)) { if (why != "nothing is playing") arm.Bad++; continue; }
                    arm.Good++;
                    double pi = Pow(shm.InRms), po = Pow(shm.OutRms);
                    if (pi < 1e-6) continue;
                    arm.In += pi; arm.Out += po; sumIn[cur] += pi; sumOut[cur] += po;
                }
            }
        }

        /// <summary>Between trials: trims from everything measured so far. Never during one, that would be audible.</summary>
        void Refine()
        {
            var g = new Dictionary<string, double> { { "off", 0 } };
            foreach (string m in modes) if (m != "off") g[m] = 10 * Math.Log10(sumOut[m] / sumIn[m]);
            trims = AbMath.Trims(g);
        }
    }

    public static class AbJson
    {
        static void Pairs(StringBuilder b, string key, List<AbPairResult> l)
        {
            b.Append(",\"" + key + "\":[").Append(string.Join(",", l.Select(r => "{\"text\":" + Json.Esc(AbMath.Describe(r)) + ",\"verdict\":" + Json.Esc(AbMath.Verdict(r)) + "}").ToArray())).Append(']');
        }
        static string B(bool x) { return x ? "true" : "false"; }
        public static string ToJson(AbSnapshot s)
        {
            var b = new StringBuilder(1024);
            b.Append("{\"ok\":true,\"phase\":").Append(Json.Esc(s.Phase)).Append(",\"active\":" + B(s.Active)).Append(",\"seq\":" + s.Seq).Append(",\"index\":" + s.Index).Append(",\"total\":" + s.Total)
             .Append(",\"votes\":" + s.Votes).Append(",\"side\":").Append(Json.Esc(s.Side)).Append(",\"heardA\":" + B(s.HeardA)).Append(",\"heardB\":" + B(s.HeardB)).Append(",\"matchPct\":").Append(Json.Num(s.MatchPct))
             .Append(",\"app\":").Append(Json.Esc(s.App)).Append(",\"note\":").Append(Json.Esc(s.Note)).Append(",\"error\":").Append(Json.Esc(s.Error)).Append(",\"summary\":").Append(Json.Esc(s.Summary))
             .Append(",\"restored\":" + B(s.Restored)).Append(",\"csvPath\":").Append(Json.Esc(s.CsvPath)).Append(",\"preflightOk\":" + B(s.PreflightOk))
             .Append(",\"preflightIssues\":[").Append(string.Join(",", s.PreflightIssues.Select(Json.Esc).ToArray())).Append(']');
            Pairs(b, "results", s.Results); Pairs(b, "allTime", s.AllTime);
            b.Append(",\"reveal\":[").Append(string.Join(",", s.Reveal.Select(v => "{\"a\":" + Json.Esc(AbMath.Name(v.A)) + ",\"b\":" + Json.Esc(AbMath.Name(v.B)) + ",\"pick\":" + Json.Esc(v.Pick) + ",\"counted\":" + B(v.Valid) + "}").ToArray())).Append("]}");
            return b.ToString();
        }

        /// <summary>The status page during a test: no mode, meters, signal path or CPU load, all of which would give the mode away.</summary>
        public static Ctx Hide(Ctx c)
        {
            var o = new Ctx { Mode = "hidden", Layout = c.Layout, Version = c.Version, Installed = c.Installed, AiInstalled = c.AiInstalled, K = c.K, Web = c.Web, Shm = null, Audiodg = "-" };
            if (c.Au != null) o.Au = new Snap { Default = c.Au.Default, Target = c.Au.Target, TargetCount = c.Au.TargetCount };
            return o;
        }
        public static Diag HiddenDiag() { return new Diag { Sev = "info", Head = "BLIND TEST running: which mode is playing stays hidden until it ends." }; }
    }

    public static class AbView
    {
        static void Keys(Fb f, params string[] kv) { f.W(" "); for (int i = 0; i < kv.Length; i += 2) { f.W("[" + kv[i] + "]", Col.Cyan); f.W(" " + kv[i + 1] + "   "); } f.NL(); }
        static void Para(Fb f, string t, Col c, int W) { foreach (string l in Dashboard.Wrap(t, W - 6, 0)) { f.W("  " + l.TrimStart(), c); f.NL(); } }

        public static List<List<Seg>> Build(AbSnapshot s, string msg, int W)
        {
            var f = new Fb(); string title = " BLIND A/B TEST ";
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan); f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length)), Col.DarkGray); f.W(Glyph.TR, Col.DarkGray); f.NL(); f.NL();
            if (s.Phase == "trial" && s.Active)
            {
                f.W("  Trial " + (s.Index + 1) + " of " + s.Total, Col.White); f.W("   on " + (s.App.Length > 0 ? s.App : "the current sound"), Col.DarkGray); f.NL();
                f.W("  "); f.W(Glyph.Rep(Glyph.Full, 3 * s.Index), Col.Green); f.W(Glyph.Rep(Glyph.Light, 3 * (s.Total - s.Index)), Col.DarkGray); f.NL(); f.NL();
                if (s.Note.Length > 0) { Para(f, s.Note, Col.Yellow, W); f.NL(); }
                for (int row = 0; row < 3; row++)
                {
                    foreach (string x in new[] { "A", "B" })
                    {
                        bool on = s.Side == x, heard = x == "A" ? s.HeardA : s.HeardB;
                        string t = row == 1 ? (on ? Glyph.Arrow + "  " + x + "  playing" : "   " + x + (heard ? "  heard" : "")) : "";
                        f.W("    "); f.W("   " + t.PadRight(21), on ? Col.UpOn : heard ? Col.Gray : Col.DarkGray);
                    }
                    f.NL();
                }
                f.NL();
                Para(f, s.HeardA && s.HeardB ? "Which sounds better to you? Switch as often as you like before you decide." : "Listen to both, then vote.", Col.White, W);
                f.NL(); f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                Keys(f, "A", "play A", "B", "play B"); Keys(f, "1", "prefer A", "2", "prefer B", "0", "no difference", "P", "phone", "Esc", "stop the test");
            }
            else if (s.Active)
            {
                Para(f, s.Phase == "matching" ? "Matching loudness on what is playing. Keep it playing; this takes about 20 seconds." : "Preparing: the sound will switch a few times.", Col.White, W); f.NL();
                f.W("  "); Dashboard.Frac(f, s.MatchPct / 100, 40, Col.Cyan); f.NL(); f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL(); Keys(f, "P", "phone", "Esc", "stop");
            }
            else
            {
                if (s.Error.Length > 0) { Para(f, Glyph.Warn + " " + s.Error, Col.Yellow, W); f.NL(); }
                if (s.Phase == "idle" || s.Reveal.Count == 0)
                {
                    Para(f, "Which do you really prefer: the original stereo, the upmix, or the upmix with AI? You play something; Roomfill makes them equally loud and swaps them behind A and B. You vote without knowing which is which.", Col.Gray, W); f.NL();
                    Para(f, "9 short comparisons, about 5 minutes (8 without the AI). Vote here or on the phone.", Col.DarkGray, W); f.NL();
                }
                else
                {
                    f.W("  " + (s.Phase == "done" ? "Finished: " : "Stopped early: ") + s.Summary, Col.White); f.NL(); f.NL();
                    Table(f, "THIS TEST", s.Results, W); Table(f, "ALL TESTS SO FAR", s.AllTime, W);
                    f.W("  What A and B were:", Col.DarkGray); f.NL();
                    int k = 0;
                    foreach (var v in s.Reveal)
                    {
                        k++; f.W("  " + k.ToString().PadLeft(3) + "  ", Col.DarkGray);
                        f.W(("A " + AbMath.Name(v.A)).PadRight(20), v.Pick == "A" ? Col.Green : Col.Gray); f.W(("B " + AbMath.Name(v.B)).PadRight(20), v.Pick == "B" ? Col.Green : Col.Gray);
                        f.W(v.Valid ? v.Pick == "none" ? "no difference" : "you chose " + v.Pick : "not counted", Col.DarkGray); f.NL();
                    }
                    f.NL(); f.W("  votes: " + s.CsvPath, Col.DarkGray); f.NL(); f.NL();
                }
                if (s.PreflightOk) { f.W("  " + Glyph.On + " Ready: " + s.App + " is playing on the TV.", Col.Green); f.NL(); }
                else foreach (string i in s.PreflightIssues) Para(f, Glyph.Warn + " " + i, Col.Yellow, W);
                f.NL(); f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                Keys(f, "Enter", s.Phase == "idle" ? "start" : "start again", "P", "phone", "Esc", "back");
            }
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }
        static void Table(Fb f, string head, List<AbPairResult> l, int W)
        {
            if (l.Count == 0) return;
            f.W("  " + head, Col.Cyan); f.NL();
            foreach (var r in l) { f.W("    " + AbMath.Describe(r).PadRight(54), Col.White); f.W(AbMath.Verdict(r), r.P < 0.05 ? Col.Green : Col.DarkGray); f.NL(); }
            f.NL();
        }
    }

    // ======================================================================== self-test: a fake Roomfill with known gains
    public static class AbSelfTest
    {
        static int fail;
        static void Check(bool ok, string name, string got = "") { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "ab: " + name + (got.Length > 0 ? "  (" + got + ")" : "")); if (!ok) fail++; }
        static bool Until(Func<bool> p, int ms = 5000) { var s = Stopwatch.StartNew(); while (s.ElapsedMilliseconds < ms) { if (p()) return true; Thread.Sleep(5); } return p(); }

        /// <summary>roomfill.txt in a temp folder; the "plugin" answers according to what the file says.</summary>
        sealed class Rig : IDisposable
        {
            public readonly string Dir = Path.Combine(Path.GetTempPath(), "rf-ab-" + Guid.NewGuid().ToString("N"));
            public readonly AbFiles F; public readonly AbTestController T; public readonly Ctx C; public readonly List<string> Events = new List<string>();
            public const string Original = "# mode=ai  (Roomfill.ps1, original)\r\nVSTPlugin: mine\r\n";
            public volatile int PluginMode = 1, Side = 1; public volatile bool FailSwitch;
            public Rig(string busy = "", bool ai = true)
            {
                Directory.CreateDirectory(Dir); F = new AbFiles(Path.Combine(Dir, "roomfill.txt"), Dir); F.Write(Original);
                var tv = new Endpoint { Id = "tv", Name = "TV", Desc = "TV", FormFactor = 9, Active = true };
                var au = new Snap { Default = tv, Target = tv, TargetCount = 1, TargetPeaks = new float[] { .1f, .1f, .5f, 0, .2f, .2f } }; au.Sessions.Add(new Session { Process = "vlc", Active = true, OnTarget = true, Peak = .3f });
                C = new Ctx { Au = au, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai", AiInstalled = ai, Version = "test" };
                T = new AbTestController(delegate { return C; }, Shm, delegate(string m) { if (FailSwitch) return false; F.Write("# mode=" + m + "  (Roomfill.ps1, x)\r\n" + (m == "off" ? "" : "VSTPlugin: " + m + "\r\n")); return true; },
                    delegate(string t, Col k) { lock (Events) Events.Add(t); }, delegate { return F; }, Dir, 7) { TickMs = 3, SettleMs = 6, MatchMs = 30, MatchTimeoutMs = 400, HeardMs = 12 };
                T.OtherBusy = delegate { return busy; };
            }
            public string Text() { for (int i = 0; ; i++) try { return F.Read(); } catch (IOException) { if (i > 50) throw; Thread.Sleep(2); } }
            public string Mode() { return Regex.Match(Text(), @"mode=(\w+)").Groups[1].Value; }
            public double Trim() { var m = Regex.Match(Text(), @"Preamp: (\S+) dB"); return m.Success ? double.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture) : 0; }
            ShmView Shm()
            {
                string m = Mode(); if (m == "off") return null;
                float g = m == "ai" ? 1.4125f : 1.1220f;                                         // +3 dB, +1 dB
                return new ShmView { PluginFresh = true, SideFresh = true, SideState = Side, Mode = PluginMode, NnWeight = 1, SceneId = 1, Reason = "game", InRms = new float[] { .1f, 0 }, OutRms = new float[] { .1f * g, 0, 0, 0, 0, 0, 0, 0 } };
            }
            public bool Go() { string e; int c; return T.Start("tui", out e, out c) && Until(delegate { var p = T.Snapshot().Phase; return p == "trial" || p == "error"; }); }
            public bool Hear() { string e; int c; bool a = Until(delegate { return T.Snapshot().HeardA; }); T.Listen("B", "phone", out e, out c); return a && Until(delegate { return T.Snapshot().HeardB; }); }
            public void Dispose() { T.AbortAndWait(); try { Directory.Delete(Dir, true); } catch { } }
        }

        public static int Run()
        {
            fail = 0; string err; int code;
            // the arithmetic
            Check(Math.Abs(AbMath.SignTest(6, 0) - 0.03125) < 1e-9 && Math.Abs(AbMath.SignTest(6, 4) - 0.75390625) < 1e-9 && AbMath.SignTest(3, 3) == 1 && AbMath.SignTest(0, 0) == 1, "sign test matches known values");
            var tr = AbMath.Trims(new Dictionary<string, double> { { "off", 0 }, { "dsp", 1 }, { "ai", -2 } });
            Check(tr["ai"] == 0 && tr["off"] == -2 && tr["dsp"] == -3, "trims only ever cut, down to the quietest mode");
            bool balanced = true;
            for (int seed = 0; seed < 50; seed++)
            {
                var p = AbMath.Plan(AbMath.Order, new Random(seed));
                balanced &= p.Count == 9 && AbMath.Tally(p.Select(t => new AbVote { A = t.A, B = t.B })).All(r => r.Same == 3)
                    && p.GroupBy(t => string.CompareOrdinal(t.A, t.B) < 0 ? t.A + t.B : t.B + t.A).All(g => { int n = g.Count(t => string.CompareOrdinal(t.A, t.B) < 0); return n == 1 || n == 2; });
            }
            var p2 = AbMath.Plan(new[] { "off", "dsp" }, new Random(1));
            Check(balanced && p2.Count == 8 && p2.Count(t => t.A == "off") == 4, "every pair equally often, sides balanced (50 plans)");
            var row = AbCsv.Parse(new[] { AbCsv.Header, AbCsv.Row(new AbVote { A = "ai", B = "off", Pick = "B", App = "a,b\"\n", At = "t", Session = "s" }), "junk", "a,b,c" });
            Check(row.Count == 1 && row[0].Winner == "off" && row[0].Valid, "ab.csv survives odd app names and junk lines");

            using (var r = new Rig())
            {
                Check(r.Go() && r.T.Snapshot().Phase == "trial" && r.T.Locked, "starts, matches loudness, reaches trial 1", r.T.Snapshot().Phase + " " + r.T.Snapshot().Error);
                Check(!r.T.Vote("A", 0, "tui", out err, out code) && code == 409 && err.Contains("first"), "no vote before hearing both", err);
                bool level = true, blind = true, played = true; var seen = new HashSet<string>(); int votes = 0;
                while (votes < 9)
                {
                    foreach (string x in new[] { "A", "B" })
                    {
                        if (x == "B") r.T.Listen("B", "phone", out err, out code);
                        played &= Until(delegate { var q = r.T.Snapshot(); return x == "A" ? q.HeardA : q.HeardB; });
                        string m = r.Mode(); seen.Add(m); double net = (m == "ai" ? 3.0 : m == "dsp" ? 1.0 : 0) + r.Trim();
                        level &= Math.Abs(net) < 0.05 && r.Trim() <= 0;
                        var sn = r.T.Snapshot(); string js = AbJson.ToJson(sn), scr = string.Concat(AbView.Build(sn, "", 104).SelectMany(l => l).Select(s => s.T).ToArray());
                        blind &= sn.Reveal.Count == 0 && sn.Results.Count == 0 && !Regex.IsMatch(js + scr, "upmix|original stereo|\"dsp|\"ai\"|\"off\"|Preamp|trim", RegexOptions.IgnoreCase);
                    }
                    string other = r.Mode(); bool ai = false;
                    r.T.Listen("A", "phone", out err, out code); Until(delegate { return r.Mode() != other; }); ai = r.Mode() == "ai";
                    // this listener always prefers the AI, otherwise hears no difference
                    if (!r.T.Vote(ai ? "A" : other == "ai" ? "B" : "none", votes, votes % 2 == 0 ? "tui" : "phone", out err, out code)) { Check(false, "vote accepted", err); break; }
                    votes++;
                    if (votes < 9) { Check(votes != 1 || (!r.T.Vote("A", 0, "phone", out err, out code) && code == 409), "a late vote for a finished trial is refused"); }
                }
                Until(delegate { return !r.T.Locked; });
                var end = r.T.Snapshot();
                Check(played && seen.Count == 3, "A and B really switch, all three modes come up");
                Check(level, "every mode ends up equally loud (+3, +1, 0 dB in)");
                Check(blind, "neither screen gives a mode away during the test");
                Check(end.Phase == "done" && end.Votes == 9 && end.Results.Count == 3 && end.Results.Where(x => x.X == "ai").All(x => x.XWins == 3 && x.YWins == 0) && end.Results.Single(x => x.X == "dsp").Same == 3, "results name the right winner", string.Join("; ", end.Results.Select(AbMath.Describe).ToArray()));
                Check(r.Text() == Rig.Original && !File.Exists(r.F.Backup), "the original mode text is back, byte for byte");
                Check(File.ReadAllLines(Path.Combine(r.Dir, "ab.csv")).Length == 10 && end.AllTime.Sum(x => x.XWins + x.YWins + x.Same) == 9, "ab.csv has 9 votes and feeds the all-time tally");
                Check(end.Reveal.All(v => Math.Abs(v.DiffDb) < 0.1), "measured level difference is logged", end.Summary);
            }
            using (var r = new Rig())
            {
                r.Go(); r.T.Stop("phone"); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Phase == "stopped" && r.Text() == Rig.Original, "stop puts the mode back");
                r.Go(); r.T.AbortAndWait();
                Check(!r.T.Locked && r.Text() == Rig.Original, "so does quitting the dashboard");
            }
            using (var r = new Rig())
            {
                r.Go(); string was = r.Text();
                using (File.Open(r.F.Target, FileMode.Open, FileAccess.Read, FileShare.Read)) { r.T.Listen("B", "tui", out err, out code); Thread.Sleep(150); }
                Check(Until(delegate { return r.Text() != was; }) && r.T.Locked, "another program reading the mode file only delays a switch", r.T.Snapshot().Error);
            }
            using (var r = new Rig())
            {
                r.Go(); r.F.Write("# mode=dsp  (someone else)\r\n"); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Phase == "error" && r.Text().Contains("someone else"), "a mode change from outside ends the test and stands", r.T.Snapshot().Error);
            }
            using (var r = new Rig())
            {
                r.PluginMode = 2; r.Go(); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Error.Contains("real surround") && r.Text() == Rig.Original, "real surround can't be matched: says so and restores", r.T.Snapshot().Error);
                r.PluginMode = 1; r.Side = 2; r.Go(); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Error.Contains("AI is paused") && r.Text() == Rig.Original, "a paused AI is named too", r.T.Snapshot().Error);
                r.Side = 1; r.FailSwitch = true; r.Go(); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Phase == "error" && r.Text() == Rig.Original, "a failed switch restores as well", r.T.Snapshot().Error);
            }
            using (var r = new Rig())
            {
                r.Go(); r.PluginMode = 2; r.T.Listen("B", "tui", out err, out code); Until(delegate { return r.T.Snapshot().HeardB; });
                r.T.Listen("A", "tui", out err, out code); Until(delegate { return r.T.Snapshot().HeardA; }); Thread.Sleep(80);
                r.T.Listen("B", "tui", out err, out code); Thread.Sleep(80);
                r.T.Vote("A", 0, "tui", out err, out code); var s = r.T.Snapshot();
                Check(s.Index == 0 && s.Votes == 0 && s.Note.Length > 0 && !s.HeardA, "a vote on passed-through surround doesn't count and is repeated");
                r.PluginMode = 1; Check(r.Hear() && r.T.Vote("none", 0, "tui", out err, out code) && r.T.Snapshot().Index == 1, "the repeat counts", err);
            }
            using (var r = new Rig("speaker test is running")) Check(!r.T.Start("phone", out err, out code) && code == 409 && r.Text() == Rig.Original, "won't start over another test", err);
            using (var r = new Rig()) { r.C.Night = 1; Check(!r.T.Start("tui", out err, out code) && err.Contains("night mode or voices"), "won't start with night mode on", err); }
            using (var r = new Rig()) { r.C.Au.Sessions.Clear(); Check(!r.T.Start("tui", out err, out code) && err.Contains("nothing is playing"), "won't start in silence", err); }
            using (var r = new Rig("", false)) Check(r.Go() && r.T.Snapshot().Total == 8, "without the AI: 8 trials, original vs DSP");
            using (var r = new Rig())
            {
                // a crash: the marker file is left behind, and the process it names is gone
                r.F.Write("# mode=off\r\n" + AbFiles.Marker + "\r\nPreamp: -3 dB\r\n"); File.WriteAllText(r.F.Backup, "pid=999999 preparing=0\n" + Rig.Original);
                Check(AbFiles.Recover(r.F.Target, r.Dir) && r.Text() == Rig.Original && !File.Exists(r.F.Backup), "after a crash the next start restores the mode");
                r.F.Write("# mode=dsp\r\n"); File.WriteAllText(r.F.Backup, "pid=999999 preparing=0\n" + Rig.Original); AbFiles.Recover(r.F.Target, r.Dir);
                Check(r.Mode() == "dsp" && !File.Exists(r.F.Backup), "unless the mode was changed since");
            }
            // the phone
            using (var r = new Rig())
            {
                var w = new WebRouter("0123456789abcdef0123456789abcdef"); string ck = "rf_token=" + w.Token; var t0 = new DateTime(2026, 12, 21, 12, 0, 0); int n = 0;
                Func<string, string, string, WebResponse> call = delegate(string m, string p, string b) { return w.Handle(m, p, "", ck, null, b, "10.0.0.20", t0.AddSeconds(++n)); };
                Check(call("GET", "/api/ab/state", "").Status == 503, "web: 503 before it is attached");
                w.AttachAbTest(r.T);
                Check(w.Handle("GET", "/api/ab/state", "", null, null, "", "10.0.0.20", t0).Status == 403 && w.Handle("POST", "/api/ab/start", "", null, null, "{}", "10.0.0.20", t0).Status == 403, "web: no token, no test");
                Check(call("GET", "/api/ab/state", "").Body.Contains("\"preflightOk\":true") && call("POST", "/api/ab/start", "{}").Status == 200, "web: start");
                Until(delegate { return r.T.Snapshot().Phase == "trial"; });
                Check(call("POST", "/api/cmd", "{\"cmd\":\"dsp\"}").Status == 409, "web: mode buttons are refused during the test");
                Check(call("POST", "/api/ab/vote", "{\"pick\":\"A\",\"trial\":0}").Status == 409 && call("POST", "/api/ab/listen", "{\"side\":\"C\"}").Status == 400, "web: early vote 409, bad side 400");
                Until(delegate { return r.T.Snapshot().HeardA; }); var l = call("POST", "/api/ab/listen", "{\"side\":\"B\"}"); Until(delegate { return r.T.Snapshot().HeardB; });
                Check(l.Status == 200 && l.Body.Contains("\"side\":\"B\"") && call("POST", "/api/ab/vote", "{\"pick\":\"B\",\"trial\":0}").Body.Contains("\"index\":1"), "web: listen and vote");
                r.C.Shm = new ShmView { PluginFresh = true, Mode = 1, Channels = 6 };
                string hid = Json.BuildState(AbJson.Hide(r.C), AbJson.HiddenDiag(), null, null);
                Check(hid.Contains("\"mode\":\"hidden\"") && hid.Contains("\"stages\":[]") && hid.Contains("\"out\":[]") && hid.Contains("\"live\":false"), "web: the status page hides mode, meters and signal path");
                Check(call("POST", "/api/ab/stop", "{}").Status == 200 && Until(delegate { return !r.T.Locked; }) && r.Text() == Rig.Original, "web: stop restores the mode");
                Check(call("GET", "/api/ab/state", "").Body.Contains("\"reveal\":[{\"a\":"), "web: A and B are revealed afterwards");
            }
            return fail;
        }

        /// <summary>Every state of the view, for the width and font checks.</summary>
        public static List<AbSnapshot> Samples()
        {
            var v = new List<AbVote>(); for (int i = 0; i < 9; i++) v.Add(new AbVote { A = i % 2 == 0 ? "ai" : "off", B = "dsp", Pick = i % 3 == 0 ? "A" : i % 3 == 1 ? "B" : "none", Valid = i != 4 });
            return new List<AbSnapshot> { new AbSnapshot { PreflightIssues = new List<string> { "nothing is playing on the TV: start a film or music first (in stereo)" } }, new AbSnapshot { PreflightOk = true, App = "vlc" },
                new AbSnapshot { Phase = "matching", Active = true, MatchPct = 40, Total = 9 }, new AbSnapshot { Phase = "trial", Active = true, Side = "B", HeardA = true, Index = 3, Total = 9, App = "vlc", Note = "that one didn't count: something happened. Again:" },
                new AbSnapshot { Phase = "error", Error = "could not match loudness: this is real surround, play something in stereo" },
                new AbSnapshot { Phase = "done", Summary = "8 votes, levels matched within 0.3 dB", Reveal = v, Results = AbMath.Tally(v), AllTime = AbMath.Tally(v), CsvPath = @"C:\ProgramData\Roomfill\ab.csv", PreflightOk = true, App = "vlc" } };
        }
    }
}
