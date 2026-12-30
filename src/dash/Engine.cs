// Roomfill's window, part 2: the engine. One background thread reads the machine, keeps the speaker test, room check,
// blind A/B test and phone page going, and carries out commands. It never touches a window: it hands out State objects.
// Mode and layout changes go through Roomfill.ps1 (one source of truth); the rest is done here.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

namespace RoomfillDash
{
    /// <summary>One consistent picture of everything a window or the tray icon shows. Not changed once handed out.</summary>
    public class State
    {
        public Ctx C = new Ctx(); public Diag D = new Diag();
        public SpeakerTestSnapshot Spk = new SpeakerTestSnapshot(); public RoomProbeSnapshot Room = new RoomProbeSnapshot(); public AbSnapshot Ab = new AbSnapshot();
        public List<Tuple<string, string, Col>> Events = new List<Tuple<string, string, Col>>();
        public string Msg = "", Busy = "";
        /// <summary>A blind test runs: C and D say nothing about the mode, and nothing on the screen may.</summary>
        public bool Blind { get { return Ab.Active; } }
        public bool WebOn { get { return C.Web != null && C.Web.Running; } }
    }

    /// <summary>Where Roomfill lives and what its files say.</summary>
    public static class Install
    {
        public static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Roomfill");
        public static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Roomfill");
        static readonly string TvFile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"TvScenes\tv.txt");

        public static string EqDir()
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
        public static string ModeNow(string eq)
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
        public static string Conf(string key, string def) { return ConfFile(Path.Combine(Data, "keeper.conf"), key, def); }
        public static string Setting(string key, string def) { return Conf(key, null) ?? ConfFile(Path.Combine(Data, "tuning.txt"), key, def); }
        public static string TuningText()
        {
            try { using (var fs = new FileStream(Path.Combine(Data, "tuning.txt"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) using (var sr = new StreamReader(fs)) return sr.ReadToEnd(); }
            catch { return ""; }
        }
        public static double TuningValue(string text, string key)
        {
            var m = Regex.Match(text, @"^\s*" + key + @"\s+([0-9.]+)\s*$", RegexOptions.Multiline | RegexOptions.IgnoreCase); double v;
            return m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v) ? Math.Max(0, Math.Min(1, v)) : 0;
        }

        /// <summary>Everything one look at the machine finds, except the phone page and the seat.</summary>
        public static Ctx Gather(KeeperInfo keeper, string device, string eq, string version)
        {
            var c = new Ctx { K = keeper, Version = version, Audiodg = Audiodg() };
            keeper.Poll();
            c.Shm = ShmView.Read();
            try { c.Au = Audio.Take(device); } catch { c.Au = null; }
            string t = TuningText(); c.Night = TuningValue(t, "Night"); c.Boost = TuningValue(t, "Boost");
            c.Mode = ModeNow(eq); c.Layout = Conf("layout", "auto");
            c.Suspended = Conf("suspended", "0") == "1";
            try { c.TvAsleep = File.ReadAllText(TvFile).StartsWith("asleep"); } catch { }
            try { c.Update = UpdateInfo.Parse(File.ReadAllText(Path.Combine(Root, @"update\state.txt"))); } catch { }
            c.AiInstalled = File.Exists(Path.Combine(Data, @"venv\Scripts\pythonw.exe"));
            try { c.Installed = File.ReadAllText(Path.Combine(Data, "version.txt")).Trim(); } catch { }
            if (c.Version.Length == 0) c.Version = c.Installed;      // started from the desktop shortcut
            return c;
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

        public static void Log(string text)
        {
            try
            {
                string f = Path.Combine(Data, @"logs\window.log");
                if (File.Exists(f) && new FileInfo(f).Length > 200000) File.Delete(f);
                File.AppendAllText(f, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + text + "\r\n");
            }
            catch { }
        }
    }

    public sealed class Engine : IDisposable
    {
        /// <summary>A new picture, on the engine's thread.</summary>
        public event Action<State> Updated;
        /// <summary>An update or repair put a new program in this one's place (engine thread, once).</summary>
        public event Action Replaced;
        /// <summary>For the administrator prompt, so that it comes to the front.</summary>
        public IntPtr Window;

        readonly string script, version, device, eq; readonly bool forceWeb; int webPort;
        readonly KeeperInfo keeper = new KeeperInfo();
        readonly Dashboard dash = new Dashboard();
        readonly Queue<Action> todo = new Queue<Action>(); readonly AutoResetEvent wake = new AutoResetEvent(false);
        readonly object gate = new object();
        readonly List<Tuple<string, Col>> lateEvents = new List<Tuple<string, Col>>();
        SpeakerTestController spk; RoomProbeController room; AbTestController ab; WebServer web;
        volatile Ctx latest; volatile bool stop, watching; bool elevating;
        Thread th; Process job; string jobWhat = "", msg = ""; DateTime msgUntil = DateTime.MinValue;

        public Engine(string script, string version, bool forceWeb, int port)
        {
            this.script = script; this.version = version; this.forceWeb = forceWeb; webPort = port;
            keeper.Exe = Path.Combine(Install.Root, "RoomfillKeeper.exe"); device = Install.Conf("device", ""); eq = Install.EqDir();
        }

        public void Start() { th = new Thread(Loop) { IsBackground = true, Name = "Roomfill engine" }; th.Start(); }

        /// <summary>The window is open: four looks a second. Otherwise one every two seconds, for the tray icon.</summary>
        public bool Watching
        {
            get { return watching; }
            set { if (watching == value) return; watching = value; Post(delegate { keeper.Every = value ? 3 : 20; if (value) keeper.Soon(0); }); }
        }
        public bool WebRunning { get { var w = web; return w != null && w.Running; } }

        public void Post(Action a) { lock (todo) todo.Enqueue(a); wake.Set(); }

        // ---------------------------------------------------------------- the loop
        void Loop()
        {
            try { Setup(); } catch (Exception e) { Install.Log("setup: " + e); }
            string self = System.Reflection.Assembly.GetExecutingAssembly().Location;
            DateTime built = Built(self), seen = DateTime.MinValue, look = DateTime.MinValue; bool told = false; string lastError = "";
            while (!stop)
            {
                bool quick = watching;
                try
                {
                    while (true) { Action a; lock (todo) { if (todo.Count == 0) break; a = todo.Dequeue(); } a(); }
                    if (stop) break;
                    quick |= Step();
                    if (!told && DateTime.Now > look)
                    {
                        look = DateTime.Now.AddSeconds(3); DateTime b = Built(self);
                        if (b != DateTime.MinValue && b == seen && b != built && job == null && Held().Length == 0) { told = true; if (Replaced != null) Replaced(); }
                        seen = b;
                    }
                }
                catch (Exception e) { if (e.Message != lastError) { lastError = e.Message; Install.Log("engine: " + e); } }
                wake.WaitOne(quick ? 250 : 2000);
            }
        }

        static DateTime Built(string exe) { try { var i = new FileInfo(exe); return i.Exists && i.Length > 0 ? i.LastWriteTimeUtc : DateTime.MinValue; } catch { return DateTime.MinValue; } }

        void Setup()
        {
            Func<Ctx> ctx = delegate { return latest; };
            spk = new SpeakerTestController(ctx, SetModeSync, Late, new WaveOutPlayer(TvId), Install.Data);
            room = new RoomProbeController(ctx, SetModeSync, Late, new WaveOutPlayer(TvId), Install.Data, delegate { return RoomTxtStore.PathFor(eq); });
            string inc = eq == null ? "" : Path.Combine(eq, @"config\roomfill.txt");
            if (eq != null && AbFiles.Recover(inc, Install.Data)) dash.AddEvent("blind A/B was cut off last time: your mode is restored", Col.Yellow);
            ab = new AbTestController(ctx, ShmView.Read, SetModeSync, Late, delegate { if (eq == null) throw new InvalidOperationException("Equalizer APO is not installed"); return new AbFiles(inc, Install.Data); }, Install.Data);
            spk.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : room.Locked ? "room check is running" : ab.Locked ? "blind A/B test is running" : ""; };
            room.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : spk.Locked ? "speaker test is running" : ab.Locked ? "blind A/B test is running" : ""; };
            ab.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : spk.Locked ? "speaker test is running" : room.Locked ? "room check is running" : ""; };
            room.Load();
            if (webPort == 47621) { int cp; if (int.TryParse(Install.Setting("webport", "47621"), out cp) && cp > 0 && cp < 65536) webPort = cp; }
            if (forceWeb || string.Equals(Install.Setting("companion", PhoneKey.Load(PhoneKey.File) != null ? "on" : "off"), "on", StringComparison.OrdinalIgnoreCase)) Say(StartWeb());
        }

        /// <summary>One look at everything. True: keep looking quickly, something is going on.</summary>
        bool Step()
        {
            string done = JobDone(); if (done != null) Say(done);
            var c = Install.Gather(keeper, device, eq, version);
            c.Web = web != null ? web.Info() : null;
            latest = c;
            lock (gate) { foreach (var e in lateEvents) dash.AddEvent(e.Item1, e.Item2); lateEvents.Clear(); }
            var s = new State { Spk = spk.Snapshot(), Room = room.Snapshot(), Ab = ab.Snapshot() };
            c.Seat = s.Room.InUse != null ? s.Room.InUse.Name : s.Room.ActiveSeat < 0 ? "own" : "";
            if (!s.Blind) dash.Track(c);
            s.C = s.Blind ? AbJson.Hide(c) : c;
            s.D = s.Blind ? AbJson.HiddenDiag() : Dashboard.Diagnose(c);
            if (WebRunning) Phone(c, s);
            s.Events = dash.Events.ToList();
            lock (gate) { if (job == null && !elevating && DateTime.Now > msgUntil) msg = ""; s.Msg = msg; }
            s.Busy = job != null && !s.Blind ? jobWhat : "";
            var u = Updated; if (u != null && !stop) u(s);
            return job != null || s.Spk.Active || s.Room.Active || s.Blind || (c.Web != null && c.Web.ConnectedPhones > 0);
        }

        static string PhoneWord(string w)
        {
            switch (w)
            {
                case "night_on": return "night on"; case "night_off": return "night off";
                case "boost_off": return "boost 0"; case "boost_low": return "boost 3"; case "boost_high": return "boost 6";
                default: return w;
            }
        }
        void Phone(Ctx c, State s)
        {
            Tuple<string, Col> ev; while ((ev = web.Router.DequeueEvent()) != null) dash.AddEvent(ev.Item1, ev.Item2);
            Tuple<string, string> cmd; while ((cmd = web.Router.DequeueCommand()) != null) Command(PhoneWord(cmd.Item1), "phone: ");
            web.Router.UpdateState(Json.BuildState(s.C, s.D, dash.Events, c.Web, s.Spk, s.Room, s.Blind), c.Mode, c.AiInstalled, c.Au != null && c.Au.Target != null && c.Au.Target.Active);
        }

        // ---------------------------------------------------------------- what the user hears back
        /// <summary>One line at the bottom of the window, for a few seconds.</summary>
        public void Say(string text, double sec = 6) { lock (gate) { msg = text ?? ""; msgUntil = DateTime.Now.AddSeconds(sec); } }
        void Late(string text, Col c) { lock (gate) lateEvents.Add(Tuple.Create(text, c)); }

        // ---------------------------------------------------------------- commands
        /// <summary>For buttons, keys and the tray menu; from any thread.</summary>
        public void Do(string cmd) { Post(delegate { Command(cmd, ""); }); }

        /// <summary>What a mode switch would have to wait for ("" = nothing).</summary>
        string Held()
        {
            if (room != null && room.Locked) return "the room check is running: stop it first";
            if (spk != null && spk.Locked) return "the speaker test is running: stop it first";
            if (ab != null && ab.Locked) return "the blind A/B test is running: stop it first";
            return "";
        }

        /// <summary>voices: off, +3 dB, +6 dB, off.</summary>
        public static string NextBoost(double now) { return now < 0.25 ? "boost 3" : now < 0.75 ? "boost 6" : "boost 0"; }

        void Command(string cmd, string who)
        {
            var c = latest; if (c == null || ab == null) return;
            string verb = cmd.Split(' ')[0], up = c.AiInstalled ? "ai" : "dsp";
            bool sound = Array.IndexOf(new[] { "ai", "dsp", "off", "toggle", "upmix", "ai_toggle", "night", "boost", "voices", "layout", "stereo", "surround" }, verb) >= 0;
            if (sound && c.Suspended) { Say(who + "Roomfill is suspended: resume it first"); return; }
            if (sound || Array.IndexOf(new[] { "output_tv", "seat", "seat_next", "repair", "suspend", "resume", "update" }, verb) >= 0)
            {
                string held = Held(); if (held.Length > 0) { Say(who + held); return; }
            }
            switch (verb)
            {
                case "ai": if (c.AiInstalled) RunScript("ai"); else Say(who + "the AI is not installed"); break;
                case "upmix": if (c.Mode == "off") RunScript(up); else Say("already upmixing"); break;
                case "off": if (c.Mode != "off" || who.Length > 0) RunScript("off"); else Say("already original stereo"); break;
                case "toggle": RunScript(c.Mode == "off" ? up : "off"); break;
                case "ai_toggle": if (!c.AiInstalled) Say("the AI is not installed"); else RunScript(c.Mode == "ai" ? "dsp" : "ai"); break;
                case "night": RunScript(cmd == "night" ? (c.Night > 0 ? "night off" : "night on") : cmd); break;
                case "voices": RunScript(NextBoost(c.Boost)); break;
                case "layout": RunScript(c.Layout == "stereo" ? "surround" : "stereo"); break;
                case "dsp": case "boost": case "stereo": case "surround": RunScript(cmd); break;
                case "output_tv":
                    if (c.Au == null || c.Au.Target == null || !c.Au.Target.Active) Say(who + "the TV is off: nothing to switch to");
                    else { int hr = Audio.SetDefault(c.Au.Target.Id); Say(hr == 0 ? who + "Windows output -> " + c.Au.Target.Name : "could not switch (0x" + hr.ToString("X8") + ")"); }
                    break;
                case "seat_next": Say(room.NextSeat("pc")); break;
                case "seat":
                    string err; int code, id; int.TryParse(cmd.Substring(4).Trim(), out id);
                    Say(!room.UseSeat(id, "pc", out err, out code) ? err : id == 0 ? "seat correction off" : ""); break;
                case "tuning": Open("notepad.exe", Path.Combine(Install.Data, "tuning.txt"), "tuning.txt opened: changes apply on the next mode switch"); break;
                case "logs": Open("explorer.exe", Path.Combine(Install.Data, "logs"), "log folder opened"); break;
                case "web_on": if (!WebRunning) Say(StartWeb()); break;
                case "web_off": if (WebRunning) { StopWeb(); Say("phone page stopped"); } break;
                case "forget":
                    try { PhoneKey.Forget(PhoneKey.File); if (web != null) web.Router.SetPhoneKey(null); Say("phones forgotten: scan the code to pair again", 8); }
                    catch (Exception e) { Say("could not forget: " + e.Message, 8); }
                    break;
                case "firewall": FixFirewall(); break;
                case "repair": Elevated("repair", "repair"); break;
                case "suspend": if (c.Suspended) Say("already suspended"); else Elevated("suspend", "suspend"); break;
                case "resume": Elevated("resume", "resume"); break;
                case "update": if (c.Update.Ready) Elevated("update -Now", "update"); else Say("no update waiting"); break;
                default: Say("unknown command: " + cmd); break;
            }
        }

        void Open(string program, string path, string said)
        {
            try { using (Process.Start(program, "\"" + path + "\"")) { } Say(said); } catch (Exception e) { Say("failed: " + e.Message); }
        }

        ProcessStartInfo Script(string cmd)
        {
            return new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" " + cmd + " -Quiet") { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
        }
        void RunScript(string cmd)
        {
            if (job != null) { Say("busy: " + jobWhat); return; }
            try { jobWhat = cmd; job = Process.Start(Script(cmd)); Say("working: " + cmd + " ..."); }
            catch (Exception e) { Say("failed: " + e.Message); }
        }
        string JobDone()
        {
            if (job == null || !job.HasExited) return null;
            string o = job.StandardOutput.ReadToEnd(), e = job.StandardError.ReadToEnd();
            int code = job.ExitCode; job.Dispose(); job = null;
            string last = (o + "\n" + e).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).LastOrDefault() ?? "";
            keeper.Soon();
            return code == 0 ? (last.Length > 0 ? last : jobWhat + ": done") : "failed: " + last;
        }
        /// <summary>For the tests, on their own threads.</summary>
        bool SetModeSync(string mode)
        {
            try
            {
                using (var p = Process.Start(Script(mode)))
                {
                    if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } return false; }
                    keeper.Soon();
                    return p.ExitCode == 0;
                }
            }
            catch { return false; }
        }
        string TvId() { var c = latest; return c != null && c.Au != null && c.Au.Target != null && c.Au.Target.Active ? c.Au.Target.Id : null; }

        /// <summary>These change scheduled tasks, so Windows asks for an administrator. That question can stay open for long.</summary>
        void Elevated(string cmd, string what)
        {
            if (elevating) { Say("Windows is still asking about the last one"); return; }
            elevating = true; Say(what + ": Windows asks for an administrator ...", 60);
            var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" " + cmd) { UseShellExecute = true, Verb = "runas", ErrorDialogParentHandle = Window };
            ThreadPool.QueueUserWorkItem(delegate
            {
                string said;
                try { using (Process.Start(psi)) { } said = what + " started in an administrator window"; }
                catch (Exception e) { said = what + " not started: " + e.Message; }
                Post(delegate { elevating = false; Say(said); });
            });
        }

        // ---------------------------------------------------------------- phone page
        string StartWeb()
        {
            if (web == null) web = new WebServer(webPort);
            web.Router.AttachSpeakerTest(spk); web.Router.AttachRoomProbe(room); web.Router.AttachAbTest(ab);
            web.Router.NewPhoneKey = delegate { return PhoneKey.LoadOrCreate(PhoneKey.File); };
            web.Router.SetPhoneKey(PhoneKey.Load(PhoneKey.File));
            if (web.Running) return "phone page already running";
            string err;
            if (!web.Start(out err)) { web = null; return "phone page failed: " + err; }
            return web.LocalhostOnly ? "phone page started, but only this PC can reach it: fix the firewall" : "phone page started on " + web.Host + ":" + web.Port;
        }
        void StopWeb() { var w = web; web = null; if (w != null) w.Stop(); }

        void FixFirewall()
        {
            if (elevating) { Say("Windows is still asking about the last one"); return; }
            elevating = true; Say("checking the firewall ...", 60);
            ThreadPool.QueueUserWorkItem(delegate
            {
                WebNetStatus st; string said; bool ok = false;
                try
                {
                    st = WebNetSetup.Check(webPort);
                    if (st.OkForLan) said = "the phone can get in already: " + st.Summary; else ok = WebNetSetup.AddAndVerify(webPort, script, out st, out said);
                }
                catch (Exception e) { st = null; said = "failed: " + e.Message; }
                Post(delegate
                {
                    elevating = false; Say(said, 8);
                    if (web == null) return;
                    if (st != null) web.SetNetStatus(st);
                    if (ok && web.LocalhostOnly) { StopWeb(); StartWeb(); }
                });
            });
        }

        // ---------------------------------------------------------------- tests, for the pages. "pc" is who did it (the phone is "phone").
        delegate bool Call(out string err, out int code);
        void Run(Call f, string said) { Post(delegate { string err; int code; Say(f(out err, out code) ? said : err); }); }
        public void SpkStart() { Run(delegate(out string e, out int k) { return spk.Start("pc", out e, out k); }, ""); }
        public void SpkAnswer(string result, string heard, int step) { Run(delegate(out string e, out int k) { return spk.Answer(result, heard, step, "pc", out e, out k); }, ""); }
        public void SpkRepeat() { Run(delegate(out string e, out int k) { return spk.Repeat("pc", out e, out k); }, ""); }
        public void SpkStop() { Post(delegate { spk.Abort("pc"); Say("speaker test stopped"); }); }
        public void RoomStop() { Post(delegate { room.Abort("pc"); Say("room check stopped"); }); }
        public void RoomRename(int id, string name) { Run(delegate(out string e, out int k) { k = 0; return room.RenameSeat(id, name, out e); }, "seat renamed"); }
        public void AbStart() { Run(delegate(out string e, out int k) { return ab.Start("pc", out e, out k); }, ""); }
        public void AbListen(string side) { Run(delegate(out string e, out int k) { return ab.Listen(side, "pc", out e, out k); }, ""); }
        public void AbVote(string pick, int trial) { Run(delegate(out string e, out int k) { return ab.Vote(pick, trial, "pc", out e, out k); }, ""); }
        public void AbStop() { Post(delegate { ab.Stop("pc"); Say("stopping ..."); }); }

        /// <summary>Stops everything and waits until the tests have put the mode back.</summary>
        public void Dispose()
        {
            stop = true; wake.Set(); if (th != null) th.Join(5000);
            if (ab != null) ab.AbortAndWait();
            if (room != null) room.AbortAndWait();
            if (spk != null) spk.AbortAndWait();
            StopWeb();
        }
    }
}
