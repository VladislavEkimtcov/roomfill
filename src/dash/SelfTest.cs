// Roomfill's window: its self-test (--selftest) and its pictures (--shots). Made-up machines in, headlines, pages, menu and icon out.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;

namespace RoomfillDash
{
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

        static List<Case> Cases()
        {
            var dead = Shm(); dead.SideFresh = false; dead.TeleFresh = false;
            var hot = Shm(); hot.LimiterDb = -6.5f;
            return new List<Case> {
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
        }

        /// <summary>All of it, or the parts named with --only=.</summary>
        public static int Run(HashSet<string> part)
        {
            var dead = Shm(); dead.SideFresh = false; dead.TeleFresh = false;
            var cases = Cases();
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
                    var fr = new Dashboard().Build(c, 104, 5); wide = fr.Count(l => Fb.Len(l) > 104);
                    if (t.Shows != null) ok &= Regex.IsMatch(string.Join("\n", fr.Select(l => string.Concat(l.Select(g => g.T).ToArray())).ToArray()), t.Shows, RegexOptions.Multiline);
                } catch (Exception e) { Console.WriteLine("      render error: " + e); }
                ok &= wide == 0;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + t.N.PadRight(38) + d.Head);
                if (!ok) { fail++; Console.WriteLine("      stage " + t.StageLabel + " = " + (st == null ? "?" : st.Text) + " (want " + t.StageText + "); notes: " + string.Join(" | ", d.Notes.Select(n => n.T).ToArray()) + "; lines over 104: " + wide); }
            }
            // every combination of states must give a headline, a text frame that fits and clean JSON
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
                            var dg = Dashboard.Diagnose(x); var fr = new Dashboard().Build(x, combos % 7 == 0 ? 80 : 104, 5);
                            string js = Json.BuildState(x, dg, new List<Tuple<string, string, Col>>(), null, null, null, false);
                            int wmax = fr.Max(l => Fb.Len(l)), wlim = combos % 7 == 0 ? 80 : 104;
                            if (dg.Head.Length < 5 || (wmax > wlim && wlim == 104) || Regex.IsMatch(js, @"[:,\[]-?(NaN|Infinity)")) { broken++; if (firstBroken.Length == 0) firstBroken = "width " + wmax + "/" + wlim + ", json " + (Regex.IsMatch(js, @"[:,\[]-?(NaN|Infinity)")) + ", mode " + mo + ": " + dg.Head; }
                        }
                        catch (Exception e) { broken++; if (firstBroken.Length == 0) firstBroken = e.ToString(); }
                    }
            Console.WriteLine((broken == 0 ? "PASS  " : "FAIL  ") + combos + " state combinations draw and export cleanly" + (broken == 0 ? "" : ": " + broken + " don't, first: " + firstBroken)); if (broken > 0) fail++;
            var cc = new Ctx { Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), K = K(), Mode = "ai", Version = "test", AiInstalled = true };
            var dash = new Dashboard(); var sw = Stopwatch.StartNew();
            for (int i = 0; i < 200; i++) dash.Build(cc, 104, 5);
            Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "frame build: {0:0.00} ms", sw.Elapsed.TotalMilliseconds / 200));
            const string tun = "# Night 1\r\nBoost 0.5\r\ncompanion = on\r\nNight 1\r\n";
            bool tk = Install.TuningValue(tun, "Night") == 1 && Install.TuningValue(tun, "Boost") == .5 && Install.TuningValue("Center 0.9", "Night") == 0 && Install.TuningValue("Night 7", "Night") == 1
                && Engine.NextBoost(0) == "boost 3" && Engine.NextBoost(.5) == "boost 6" && Engine.NextBoost(1) == "boost 0";
            Console.WriteLine((tk ? "PASS  " : "FAIL  ") + "night mode / voices are read from tuning.txt, voices go off, +3, +6"); if (!tk) fail++;
            // --only a,b runs just those parts, so that they can run side by side
            string want = part.FirstOrDefault(x => x.StartsWith("--only=")); var only = want == null ? null : want.Substring(7).Split(',');
            Action<string, Func<int>> run = delegate(string n, Func<int> f) { if (only != null && !only.Contains(n)) return; var t0 = Stopwatch.StartNew(); try { fail += f(); } catch (Exception e) { fail++; Console.WriteLine("FAIL  " + n + " broke off: " + e); } Console.WriteLine(Ui.N("      {0}: {1:0.0} s", n, t0.Elapsed.TotalSeconds)); };
            for (int i = 0; i < Views.Length; i++) { int n = i; run("view" + n, delegate { return Look(cases, Views[n]); }); }
            run("window", delegate { return Window(cases); }); run("qr", QrSelfTest.Run); run("speakers", SpeakerTestSelfTest.Run); run("room", RoomProbeSelfTest.Run); run("web", WebSelfTest.Run); run("dialogue", DialogueSelfTest.Run); run("ab", AbSelfTest.Run);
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
                string said = DialogueView.Status(dc, dlMask).T; bool ok = Regex.IsMatch(said, t.Want);
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "dialogue view: " + t.N + "  " + said); if (!ok) fail++;
            }
            Console.WriteLine();
            Console.WriteLine((fail > 0 ? "FAILED: " : "ALL PASSED: ") + fail + " failure(s)");
            return fail;
        }

        // ======================================================================== the window, drawn off the screen
        class Scene { public string Name, Page; public State S; }

        static State Make(Case t)
        {
            var c = new Ctx { Shm = t.Shm, Au = t.Au, K = t.K, Mode = t.Mode, Layout = t.Layout, Version = "0.5.0", Installed = "0.5.0", AiInstalled = true, Suspended = t.Suspended, TvAsleep = t.TvAsleep, Audiodg = "1.0%", Night = t.Night, Boost = t.Boost, Web = Phone(true, 1) };
            return new State { C = c, D = Dashboard.Diagnose(c), Room = Seats(1), Spk = Spk("idle", 6), Events = new List<Tuple<string, string, Col>> { Tuple.Create("12:00:01", "mode -> ai", Col.Cyan), Tuple.Create("12:00:00", "vlc started playing", Col.DarkCyan) } };
        }
        static WebInfo Phone(bool ok, int phones)
        {
            return new WebInfo { Running = true, Host = "10.0.0.15", Port = 47621, Url = "http://10.0.0.15:47621/?t=0123456789abcdef0123456789abcdef", ConnectedPhones = phones, LastSeenSec = 2, Paired = phones > 0,
                Net = new WebNetStatus { Checked = true, OkForLan = ok, NetworkProfile = "Private", FirewallRemote = "LocalSubnet", Issues = ok ? new List<string>() : new List<string> { "missing firewall rule 'Roomfill Companion' (TCP 47621)", "missing URL ACL for http://+:47621/" } } };
        }
        static SpeakerTestSnapshot Spk(string phase, int ch)
        {
            var o = TestSignal.OrderFor(ch).ToList(); var s = new SpeakerTestSnapshot { Phase = phase, LayoutCh = ch, PreflightOk = phase != "error", Channels = o, Total = ch, PrevMode = "ai" };
            if (phase == "error") { s.Error = "another app is playing on the TV (vlc): pause it first"; s.PreflightIssues = new List<string> { s.Error }; }
            if (phase == "playing" || phase == "waiting") { s.Index = 2; s.Current = o[2].Name; s.CurrentLabel = o[2].Label; s.Playing = phase == "playing"; }
            int n = phase == "done" ? ch : phase == "idle" || phase == "error" ? 0 : 2; for (int i = 0; i < n; i++) s.Results.Add(new SpeakerAnswer { Expected = o[i].Name, Result = i == 1 ? "wrong" : i == 4 ? "silent" : "ok", HeardAt = i == 1 ? "LFE" : "", By = "pc", At = "12:00:00" });
            if (phase == "done") { s.ModeRestored = true; s.Summary = "speaker test: 4/6 ok, FR heard at LFE, silent: SL"; s.ReportPath = @"C:\ProgramData\Roomfill\speaker-test-20261221-120000.txt"; s.Fixes.Add("silent rear(s): rears may be asleep, unplugged, or not paired. Note: Windows' built-in Speaker test isn't trustworthy here."); }
            return s;
        }
        static RoomProbeSnapshot Seats(int active, int ch = 6)
        {
            var fix = new RoomAnalysis { Ok = true, LayoutCh = ch, MaxDelayMs = 12.3, Summary = "Uncorrected, the rears are 5.5 ms late and 9.3 dB quieter here.", Notes = new List<string> { "the rears stay 4 dB too quiet here: raise the rear level on the bar, then measure again." } };
            foreach (var sp in TestSignal.OrderFor(ch)) fix.Channels.Add(new RoomChannelSummary { Name = sp.Name, IsLfe = sp.Name == "LFE", DelayMs = sp.Name == "C" ? 0 : 12.3, TrimDb = sp.Name == "SL" ? 0 : -10.4, SeatsValid = 1 });
            return new RoomProbeSnapshot { Phase = "idle", LayoutCh = ch, PreflightOk = true, ActiveSeat = active, Seats = new List<SavedSeat> { new SavedSeat { Id = 1, Name = "Sixteen letters!", Fix = fix, Measured = new DateTime(2026, 12, 22, 21, 31, 0) }, new SavedSeat { Id = 2, Name = "Bed", Fix = new RoomAnalysis { Error = "seat 2: only 3 of 7 timing chirps were found; the room was too loud, or the phone moved" } }, new SavedSeat { Id = 3, Name = "Couch", Fix = fix, Measured = new DateTime(2026, 12, 22, 21, 40, 0) } } };
        }

        static List<Scene> Scenes(List<Case> cases)
        {
            var l = new List<Scene>(); foreach (var t in cases) l.Add(new Scene { Name = "status, " + t.N, Page = "status", S = Make(t) });
            Func<State> basis = delegate { return Make(cases.First(t => t.N == "upmixing with AI")); }; Action<string, string, Action<State>> add = delegate(string page, string name, Action<State> f) { var s = basis(); f(s); l.Add(new Scene { Name = page + ", " + name, Page = page, S = s }); };
            add("status", "starting", delegate(State s) { s.C = new Ctx(); s.D = new Diag(); s.Room = new RoomProbeSnapshot(); s.Events.Clear(); });
            add("status", "update ready, busy", delegate(State s) { s.C.Update = new UpdateInfo { State = "ready", Version = "10.20.30" }; s.Busy = "ai"; s.Msg = "working: ai ..."; });
            foreach (string ph in new[] { "idle", "error", "starting", "playing", "waiting", "done", "aborted" }) foreach (int ch in new[] { 6, 8 }) { string p = ph; int n = ch; add("speakers", p + " " + n, delegate(State s) { s.Spk = Spk(p, n); }); }
            add("room", "no seats", delegate(State s) { s.Room = new RoomProbeSnapshot { PreflightIssues = new List<string> { "the TV is not the Windows output: switch back first", "vlc is playing: pause it first" } }; });
            add("room", "seat in use", delegate(State s) { }); add("room", "7.1", delegate(State s) { s.Room = Seats(3, 8); }); add("room", "off", delegate(State s) { s.Room = Seats(0); }); add("room", "own room.txt", delegate(State s) { s.Room = Seats(-1); });
            add("room", "nine seats", delegate(State s) { var a = Seats(1); for (int i = 4; i <= 9; i++) a.Seats.Add(new SavedSeat { Id = i, Name = "Seat " + i, Fix = a.Seats[0].Fix, Measured = a.Seats[0].Measured }); s.Room = a; });
            add("room", "measuring", delegate(State s) { s.Room = Seats(1); s.Room.Phase = "playing"; s.Room.ActiveChannel = "FL + FR (pair)"; s.Room.ProgressPct = 42; s.Room.Mic = new ProbeMicStatus { MicOk = true, ProcessingOff = true, SampleRate = 48000, RmsDb = -31 }; s.Room.ProbeResult = new ProbeLevelResult { LevelDb = -18, SnrDb = 31, Ok = true }; });
            add("room", "uploading, bad mic", delegate(State s) { s.Room = Seats(1); s.Room.Phase = "uploading"; s.Room.UploadedBytes = 5000000; s.Room.UploadTotalBytes = 12000000; s.Room.Error = "the recording is too short"; s.Room.Mic = new ProbeMicStatus { MicOk = true, BadFlags = "echoCancellation, noiseSuppression, autoGainControl" }; });
            add("dialogue", "active", delegate(State s) { }); add("dialogue", "off", delegate(State s) { s.C.Mode = "off"; s.D = Dashboard.Diagnose(s.C); });
            int k = 0; foreach (var ab in AbSelfTest.Samples()) { var x = ab; add("ab", "sample " + ++k, delegate(State s) { s.Ab = x; if (x.Active) { s.C = AbJson.Hide(s.C); s.D = AbJson.HiddenDiag(); } }); }
            add("phone", "ok", delegate(State s) { }); add("phone", "blocked", delegate(State s) { s.C.Web = Phone(false, 0); }); add("phone", "off", delegate(State s) { s.C.Web = null; }); add("phone", "this PC only", delegate(State s) { s.C.Web.LocalhostOnly = true; });
            return l;
        }

        static DialogueSnapshot Voice()
        {
            int n = DialogueView.Columns; var d = new DialogueSnapshot { Cols = n, Db = new float[n, DialogueTap.Rows], Mask = new float[n, DialogueTap.Rows], AnyMask = true };
            for (int x = 0; x < n; x++) for (int y = 0; y < DialogueTap.Rows; y++) { bool talk = x % 30 < 18; double f = Math.Sin(y * 1.3 + Math.Sin(x * .25) * 2); d.Db[x, y] = (float)(-62 + (talk && y < 28 ? 26 * Math.Max(0, f) : 0) + 14 * Math.Sin(x * .11 + y * .4)); d.Mask[x, y] = talk && y < 28 && f > .2 ? .9f : .05f; }
            return d;
        }

        /// <summary>What is wrong with how a window is laid out: things outside their parent, on top of each other, or cut text.</summary>
        static string Flaw(MainForm f)
        {
            if (f.Current.Used > f.Current.Height) return "needs scrolling: " + f.Current.Used + " > " + f.Current.Height;
            foreach (Control c in MainForm.All(f).Where(x => x.Visible))
            {
                if (c.Parent is Page) continue;       // a page's body scrolls
                var room = new Rectangle(Point.Empty, c.Parent.ClientSize); if (c.Width < 1 || c.Height < 1) return c.GetType().Name + " \"" + c.AccessibleName + "\" is empty";
                if (!room.Contains(c.Bounds)) return c.GetType().Name + " \"" + c.AccessibleName + "\" " + c.Bounds + " is outside " + room;
                foreach (Control d in c.Parent.Controls) if (d != c && d.Visible && d.Parent is Panel) { var o = Rectangle.Intersect(c.Bounds, d.Bounds); if (o.Width > 1 && o.Height > 1) return "\"" + c.AccessibleName + "\" lies on \"" + d.AccessibleName + "\""; }
            }
            return Ui.Cut.Count > 0 ? "cut: " + Ui.Cut[0] : "";
        }
        static Bitmap Photo(MainForm f, Scene s) { Ui.Cut.Clear(); f.Go(s.Page); f.Put(s.S); if (f.Current is DialoguePage) ((DialoguePage)f.Current).Picture(Voice()); f.PerformLayout(); var b = new Bitmap(f.ClientSize.Width, f.ClientSize.Height); f.DrawToBitmap(b, new Rectangle(Point.Empty, b.Size)); return b; }

        class View { public int Dpi, W, H; public bool Dark; }
        static readonly View[] Views = { new View { Dpi = 96, W = 760, H = 480 }, new View { Dpi = 96, W = 1120, H = 620, Dark = true }, new View { Dpi = 96, W = 1800, H = 1000 }, new View { Dpi = 120, W = 940, H = 640, Dark = true }, new View { Dpi = 144, W = 1140, H = 850 }, new View { Dpi = 288, W = 1150, H = 665, Dark = true } };

        /// <summary>Every page in every situation at one size: nothing may be cut, overlap or fail.</summary>
        static int Look(List<Case> cases, View v)
        {
            var bad = new List<string>(); var scenes = Scenes(cases);
            using (var f = new MainForm(null, v.Dpi, v.Dark))
            {
                f.ClientSize = new Size(v.W * v.Dpi / 96, v.H * v.Dpi / 96); f.Show(); f.Refit(); if (f.ClientSize.Width != v.W * v.Dpi / 96) bad.Add("size: the window is " + f.ClientSize);
                foreach (var s in scenes) { try { using (Photo(f, s)) { } string w = Flaw(f); if (w.Length > 0) bad.Add(s.Name + ": " + w); } catch (Exception e) { bad.Add(s.Name + ": " + e); } }
            }
            Console.WriteLine((bad.Count == 0 ? "PASS  " : "FAIL  ") + "window: every page in " + scenes.Count + " situations at " + v.W + "x" + v.H + ", " + v.Dpi + " dpi, " + (v.Dark ? "dark" : "light") + (bad.Count == 0 ? "" : "  (" + bad.Count + ": " + string.Join("\n        ", bad.GroupBy(x => x.Substring(x.IndexOf(": ") + 2)).Take(12).Select(g => g.Count() + "x " + g.First()).ToArray()) + ")"));
            return bad.Count == 0 ? 0 : 1;
        }

        static int Window(List<Case> cases)
        {
            int fail = 0; Action<bool, string, string> check = delegate(bool ok, string name, string got) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "window: " + name + (ok || got.Length == 0 ? "" : "  (" + got + ")")); if (!ok) fail++; };
            var scenes = Scenes(cases);
            var up = scenes.First(s => s.Name == "status, upmixing with AI").S; var blind = scenes.First(s => s.S.Blind && s.S.Ab.Phase == "trial").S; var log = new List<string>();
            using (var f = new MainForm(null, 96, false))
            {
                f.Hands.Spy = log.Add; f.ClientSize = new Size(1140, 850); f.Show(); f.Put(up); check(f.Headline == "Upmixing" && f.PageName == "status", "headline word", f.Headline);
                foreach (var k in new[] { Keys.D1, Keys.D2, Keys.A, Keys.N, Keys.V, Keys.C, Keys.L, Keys.O, Keys.E, Keys.G, Keys.Space, Keys.R, Keys.S }) f.Key(k);
                string got = string.Join(" ", log.ToArray()); check(got == "upmix off ai_toggle night voices seat_next layout output_tv tuning logs toggle repair suspend", "the keys of the old dashboard still work", got);
                string went = ""; foreach (var k in new[] { Keys.T, Keys.M, Keys.D, Keys.B, Keys.P, Keys.H }) { f.Key(k); went += f.PageName + " "; } check(went == "speakers room dialogue ab phone status ", "and open the pages", went);
                f.Put(blind); check(f.PageName == "ab", "a blind test started on the phone comes to the front", f.PageName);
                f.Go("status"); f.Put(blind); string told = string.Join(", ", MainForm.All(f.Current).OfType<Btn>().Where(b => b.On && b.Visible && b.Text != blind.Room.InUse.Name).Select(b => b.Text).ToArray()); check(told == "", "the status page doesn't give the mode away", told);
                f.Go("ab"); told = string.Join("|", MainForm.All(f).Where(x => x.Visible).Select(x => x.Text + " " + x.AccessibleName + " " + (x is Btn && ((Btn)x).Lines != null ? string.Join(" ", ((Btn)x).Lines) : "")).ToArray()); check(!Regex.IsMatch(told, "upmix|original|surround|dsp|\\bAI\\b", RegexOptions.IgnoreCase), "the blind test's own page doesn't either", told);
                log.Clear(); f.Go("ab"); foreach (var k in new[] { Keys.D1, Keys.N, Keys.R, Keys.T }) f.Key(k); check(log.Count == 0 && f.PageName == "ab", "no other key does anything during a trial", string.Join(" ", log.ToArray()) + f.PageName);
            }
            log.Clear();
            using (var m = new ContextMenuStrip())
            {
                Menus.Fill(m.Items, up, log.Add, delegate(string p) { log.Add("page " + p); }, delegate { log.Add("exit"); }); Func<string, ToolStripMenuItem> it = delegate(string t) { return m.Items.OfType<ToolStripMenuItem>().First(x => x.Text.StartsWith(t)); };
                foreach (string t in new[] { "Open", "Surround + AI", "Original", "Night", "Repair", "Suspend", "Speaker", "Phone", "Exit" }) it(t).PerformClick(); it("Voices").DropDownItems[2].PerformClick(); it("Seat:").DropDownItems[0].PerformClick();
                string got = string.Join("|", log.ToArray()); check(got == "page |ai|off|night|repair|suspend|page speakers|page phone|exit|boost 6|seat 0", "tray menu: every item does its thing", got);
                check(it("Surround + AI").Checked && !it("Original").Checked && it("Seat:").Text == "Seat: Sixteen letters!", "tray menu: ticks", "");
                m.Items.Clear(); Menus.Fill(m.Items, blind, log.Add, delegate { }, delegate { }); string all = string.Join("|", m.Items.OfType<ToolStripMenuItem>().Select(x => x.Text + x.Checked).ToArray()); check(!all.Contains("Surround") && !all.Contains("True"), "tray menu: says nothing during a blind test", all);
            }
            Func<string, string> look = delegate(string n) { return RoomIcon.For(scenes.First(s => s.Name == "status, " + n).S).Key; };
            var looks = new[] { "upmixing with AI", "real 5.1 playing", "original stereo mode", "idle", "output not hooked", "AI sidecar dead", "suspended on purpose" }.Select(look).ToArray(); check(looks.Distinct().Count() == looks.Length, "tray icon: each situation has its own look", string.Join(" ", looks));
            check(RoomIcon.For(blind).Key == RoomIcon.For(new State { Ab = new AbSnapshot { Active = true }, C = new Ctx { Mode = "ai" } }).Key, "tray icon: the same whatever mode a blind test plays", "");
            using (var ms = new MemoryStream()) { RoomIcon.Write(ms); ms.Position = 0; using (var i = new Icon(ms, 32, 32)) check(i.Width == 32 && ms.Length > 2000 && ms.Length < 60000, "program icon", i.Width + " px, " + ms.Length + " bytes"); }
            char key; string label, text = Ui.Split("HALTED   the TV output is not hooked into the audio engine.  [R] repair", out key, out label); check(key == 'r' && label == "Repair" && text == "HALTED the TV output is not hooked into the audio engine.", "a headline's advice becomes a button", key + "/" + label + "/" + text);
            text = Ui.Split("AI PAUSED: the PC is busy.", out key, out label); check(key == '\0' && label == "" && text == "AI PAUSED: the PC is busy.", "one without advice stays as it is", text);
            // opaque channel distribution overlay
            bool yHit = false;
            using (var f = new MainForm(null, 96, false)) { f.ToggleOverlay = delegate { yHit = true; }; f.ClientSize = new Size(1140, 850); f.Show(); f.Key(Keys.Y); check(yHit, "window: Y toggles the overlay", ""); }
            int ovHit = 0;
            using (var m = new ContextMenuStrip())
            {
                Menus.Fill(m.Items, up, log.Add, delegate { }, delegate { }, true, delegate { ovHit++; });
                var ovItem = m.Items.OfType<ToolStripMenuItem>().FirstOrDefault(x => x.Text == "Channel overlay");
                if (ovItem != null) ovItem.PerformClick();
                check(ovItem != null && ovItem.Checked && ovHit == 1, "tray menu: Channel overlay toggles and shows tick", "");
                m.Items.Clear(); Menus.Fill(m.Items, blind, log.Add, delegate { }, delegate { }, true, delegate { ovHit++; });
                check(!m.Items.OfType<ToolStripMenuItem>().Any(x => x.Text == "Channel overlay"), "tray menu: hides Channel overlay during a blind test", "");
            }
            cases = Cases(); var d51 = ChannelDist.From(up); check(d51.FromPlugin && d51.Channels == 6 && d51.Front + d51.Centre + d51.Surround == 100 && d51.Centre > d51.Front && d51.Title == "5.1 upmix with AI", "overlay: 5.1 shares add up to 100%", Ui.N("{0} {1} {2} {3}", d51.Front, d51.Centre, d51.Surround, d51.Title));
            var lfe = Make(cases.First(c => c.N == "real 5.1 playing")); lfe.C.Shm.OutRms = new float[] { .1f, .1f, 0, .9f, 0, 0, 0, 0 }; var dl = ChannelDist.From(lfe); check(dl.Front == 100 && dl.Title == "Real 5.1", "overlay: the sub doesn't count as front", dl.Front + " " + dl.Title);
            var st71 = Make(cases.First(c => c.N == "7.1 output")); st71.C.Shm.OutRms = new float[] { .1f, .1f, .1f, 0f, .5f, .5f, .2f, .2f }; var d71 = ChannelDist.From(st71);
            check(d71.Channels == 8 && d71.Rms["BL"] == .5f && d71.Rms["SR"] == .2f, "overlay: 7.1 in the plugin's order", Ui.N("BL={0:0.00} SR={1:0.00}", d71.Rms["BL"], d71.Rms["SR"]));
            var win = Make(cases.First(c => c.N == "upmixing with AI")); win.C.Shm = null; win.C.Au = new Snap { TargetPeaks = new float[] { .1f, .1f, .2f, 0f, .4f, .4f, .15f, .15f } }; var dw = ChannelDist.From(win);
            check(dw.HasData && !dw.FromPlugin && dw.Channels == 8 && dw.Rms["SL"] == .4f && dw.Rms["BL"] == .15f, "overlay: 7.1 in Windows' order", Ui.N("SL={0:0.00} BL={1:0.00}", dw.Rms["SL"], dw.Rms["BL"]));
            var db = ChannelDist.From(blind); check(db.Hidden && !db.HasData && db.Silent && db.Rms.Values.All(v => v == 0f), "overlay: says nothing during a blind test", "");
            var hush = Make(cases.First(c => c.N == "idle")); hush.C.Shm.OutRms = new float[8]; hush.C.Shm.OutPeak = new float[8]; var dh = ChannelDist.From(hush); check(dh.Silent && dh.Title == "Nothing playing", "overlay: silence has no shares", dh.Front + " " + dh.Title);
            check(OverlayForm.Inside(new Rectangle(3000, 1900, 792, 570), new Rectangle(0, 0, 1920, 1040)) == new Point(1128, 470) && OverlayForm.Inside(new Rectangle(50, 60, 792, 570), new Rectangle(0, 0, 1920, 1040)) == new Point(50, 60), "overlay: comes back in when the screen gets smaller", "");
            var odd = Make(cases.First(c => c.N == "7.1 output")); for (int i = 0; i < 8; i++) { odd.C.Shm.OutRms[i] = i % 2 == 0 ? float.NaN : 1e-3f; odd.C.Shm.OutPeak[i] = float.PositiveInfinity; }
            string flaw = ""; foreach (var v in OverlayScenes()) foreach (int dpi in new[] { 96, 120, 144, 192, 288 }) foreach (bool dark in new[] { true, false })
                try { Ui.Cut.Clear(); using (OverlayPhoto(v.Item2, dpi, dark)) { } if (Ui.Cut.Count > 0) flaw += v.Item1 + " " + dpi + ": " + Ui.Cut[0] + "; "; } catch (Exception e) { flaw += v.Item1 + ": " + e.Message + "; "; }
            try { using (OverlayPhoto(odd, 96, true)) { } } catch (Exception e) { flaw += "odd values: " + e.Message; }
            Ui.Cut.Clear(); check(flaw == "", "overlay: every situation at five scales, dark and light", flaw);
            return fail;
        }

        static List<Tuple<string, State>> OverlayScenes()
        {
            var cases = Cases(); var l = new[] { "upmixing with AI", "real 5.1 playing", "7.1 output", "original stereo mode", "idle" }.Select(n => Tuple.Create(n, Make(cases.First(c => c.N == n)))).ToList();
            l[0].Item2.C.Shm.OutRms = new float[] { .06f, .05f, .11f, .02f, .035f, .03f, 0, 0 }; l[2].Item2.C.Shm.OutRms = new float[] { .06f, .05f, .11f, .02f, .02f, .02f, .03f, .03f }; l[2].Item2.C.Shm.OutPeak = new float[] { .2f, .2f, .4f, .05f, .08f, .08f, .1f, .1f };
            l[4].Item2.C.Shm.OutRms = new float[8]; l[4].Item2.C.Shm.OutPeak = new float[8];
            var win = Make(cases.First(c => c.N == "upmixing with AI")); win.C.Shm = null; l.Add(Tuple.Create("from Windows", win)); var none = Make(cases.First(c => c.N == "upmixing with AI")); none.C.Shm = null; none.C.Au = null; l.Add(Tuple.Create("no data", none));
            var full = Make(Cases().First(c => c.N == "real 5.1 playing")); full.C.Shm.OutRms = new float[] { 0, 0, 0, 1, 1e-3f, 1, 0, 0 }; full.C.Shm.OutPeak = new float[] { 1, 1, 1, 1, 1, 1, 0, 0 }; l.Add(Tuple.Create("all surround", full));
            l.Add(Tuple.Create("blind", Scenes(cases).First(s => s.S.Blind && s.S.Ab.Phase == "trial").S)); return l;
        }
        static Bitmap OverlayPhoto(State s, int dpi, bool dark)
        {
            using (var o = new OverlayForm(dpi, dark)) { o.Show(); o.Put(s); var b = new Bitmap(o.ClientSize.Width, o.ClientSize.Height); o.DrawToBitmap(b, new Rectangle(Point.Empty, b.Size)); return b; }
        }

        /// <summary>--shots folder: the pages as pictures, for the README and for looking them over.</summary>
        public static int Shots(string dir)
        {
            Directory.CreateDirectory(dir); var scenes = Scenes(Cases()); foreach (var x in scenes) foreach (var q in x.S.Room.Seats) if (q.Id == 1) q.Name = "Sofa";
            foreach (var v in new[] { new { Dpi = 96, W = 1200, H = 670, Dark = true, N = "dark" }, new { Dpi = 96, W = 1120, H = 620, Dark = false, N = "light" }, new { Dpi = 144, W = 940, H = 640, Dark = false, N = "small" } })
                using (var f = new MainForm(null, v.Dpi, v.Dark))
                {
                    f.ClientSize = new Size(v.W * v.Dpi / 96, v.H * v.Dpi / 96); f.Show(); f.Refit(); for (int i = 0; i < 130; i++) { var s = scenes.First(x => x.Name == "status, upmixing with AI").S; s.C.Shm.Corr = (float)(.6 + .3 * Math.Sin(i * .15)); s.C.Shm.CentreShare = (float)(.4 + .15 * Math.Sin(i * .3)); s.C.Shm.Dialogue = (float)(.5 + .4 * Math.Sin(i * .4)); s.C.Shm.CpuOther = (float)(25 + 9 * Math.Sin(i * .5)); f.Put(s); }
                    foreach (var s in scenes) using (var b = Photo(f, s)) b.Save(Path.Combine(dir, v.N + " " + Regex.Replace(s.Name, @"[^\w, .+-]", "") + ".png"));
                }
            var ov = OverlayScenes(); using (var b = new Bitmap(ov.Count * 544, 784)) using (var g = Graphics.FromImage(b)) { g.Clear(Color.SteelBlue); for (int i = 0; i < ov.Count; i++) foreach (bool dark in new[] { true, false }) using (var o = OverlayPhoto(ov[i].Item2, 192, dark)) g.DrawImage(o, i * 544 + 8, dark ? 8 : 396, o.Width, o.Height); b.Save(Path.Combine(dir, "overlay.png")); }
            var up = scenes.Where(s => s.Page == "status").GroupBy(s => RoomIcon.For(s.S).Key).Select(g => g.First()).ToList();
            using (var b = new Bitmap(up.Count * 100, 200)) using (var g = Graphics.FromImage(b)) { g.Clear(Color.FromArgb(0x1F, 0x1F, 0x1F)); g.FillRectangle(Brushes.WhiteSmoke, 0, 100, b.Width, 100); for (int i = 0; i < up.Count; i++) { var k = RoomIcon.For(up[i].S); foreach (int y in new[] { 0, 100 }) { using (var x = RoomIcon.Picture(16, k, false)) g.DrawImage(x, i * 100 + 6, y + 40, 16, 16); using (var x = RoomIcon.Picture(64, k, false)) g.DrawImage(x, i * 100 + 30, y + 18, 64, 64); } Console.WriteLine(i + ": " + up[i].Name); } b.Save(Path.Combine(dir, "icons.png")); }
            using (var b = RoomIcon.Picture(256, new Look { Lit = "C FL FR SL SR", C = Col.Green, Middle = Col.Cyan }, true)) b.Save(Path.Combine(dir, "app.png"));
            return 0;
        }
    }
}
