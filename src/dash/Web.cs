// Web.cs: optional LAN companion web server inside RoomfillDash.exe (R0).
// Starts only while the dashboard is open and companion=on (or toggled with [W] / [P]).
// Pure C# 5 / .NET Framework 4; no external dependencies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class WebResponse
    {
        public int Status = 200;
        public string ContentType = "text/plain; charset=utf-8";
        public string Body = "";
        public string SetCookie;
    }

    public class WebInfo
    {
        public bool Running;
        public bool LocalhostOnly;
        public int Port = 47621;
        public string Host = "";
        public string Token = "";
        public string Url = "";
        public string Warning = "";
        public int ConnectedPhones;
        public int LastSeenSec = -1;
        public bool PublicNetwork;
    }

    public class WebRouter
    {
        public readonly string Token;
        readonly object gate = new object();
        readonly Queue<Tuple<string, string>> cmdQueue = new Queue<Tuple<string, string>>();
        readonly Queue<Tuple<string, Col>> eventQueue = new Queue<Tuple<string, Col>>();
        readonly Dictionary<string, DateTime> clients = new Dictionary<string, DateTime>();
        readonly Dictionary<string, DateTime> lastConnectLog = new Dictionary<string, DateTime>();
        readonly List<DateTime> cmdTimes = new List<DateTime>();
        string stateJson = "{\"ok\":false,\"error\":\"starting\"}";
        bool aiInstalled;
        string mode = "off";
        bool targetActive;
        SpeakerTestController speakerTest;

        static readonly string[] AllowedCmds = { "ai", "dsp", "off", "toggle", "surround", "stereo", "output_tv" };

        public WebRouter(string token)
        {
            if (string.IsNullOrEmpty(token)) throw new ArgumentException("token required");
            Token = token;
        }

        public void AttachSpeakerTest(SpeakerTestController ctrl)
        {
            lock (gate) speakerTest = ctrl;
        }

        public void UpdateState(string json, string currentMode, bool hasAi, bool hasTarget)
        {
            lock (gate)
            {
                stateJson = json;
                mode = currentMode ?? "off";
                aiInstalled = hasAi;
                targetActive = hasTarget;
            }
        }

        public Tuple<string, string> DequeueCommand()
        {
            lock (gate) { return cmdQueue.Count > 0 ? cmdQueue.Dequeue() : null; }
        }

        public Tuple<string, Col> DequeueEvent()
        {
            lock (gate) { return eventQueue.Count > 0 ? eventQueue.Dequeue() : null; }
        }

        public void ClientSummary(DateTime now, out int count, out int lastSec)
        {
            count = 0;
            lastSec = -1;
            lock (gate)
            {
                double minAge = double.MaxValue;
                var stale = new List<string>();
                foreach (var kv in clients)
                {
                    double age = (now - kv.Value).TotalSeconds;
                    if (age <= 15.0)
                    {
                        count++;
                        if (age < minAge) minAge = age;
                    }
                    else if (age > 600.0) stale.Add(kv.Key);
                }
                foreach (string s in stale) clients.Remove(s);
                if (count > 0) lastSec = Math.Max(0, (int)Math.Round(minAge));
            }
        }

        static bool ConstantTimeEquals(string a, string b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            int diff = 0;
            for (int i = 0; i < a.Length; i++) diff |= a[i] ^ b[i];
            return diff == 0;
        }

        static string QueryParam(string query, string key)
        {
            if (string.IsNullOrEmpty(query)) return null;
            string q = query.StartsWith("?") ? query.Substring(1) : query;
            foreach (string part in q.Split('&'))
            {
                int eq = part.IndexOf('=');
                if (eq <= 0) continue;
                string k = Uri.UnescapeDataString(part.Substring(0, eq).Replace('+', ' '));
                if (k == key) return Uri.UnescapeDataString(part.Substring(eq + 1).Replace('+', ' '));
            }
            return null;
        }

        static string CookieValue(string cookieHeader, string name)
        {
            if (string.IsNullOrEmpty(cookieHeader)) return null;
            foreach (string part in cookieHeader.Split(';'))
            {
                string t = part.Trim();
                int eq = t.IndexOf('=');
                if (eq <= 0) continue;
                if (t.Substring(0, eq).Trim() == name) return t.Substring(eq + 1).Trim();
            }
            return null;
        }

        bool CheckToken(string query, string cookieHeader, string headerToken, out bool fromQuery)
        {
            fromQuery = false;
            string qTok = QueryParam(query, "t");
            if (qTok != null && ConstantTimeEquals(qTok, Token)) { fromQuery = true; return true; }
            string cTok = CookieValue(cookieHeader, "rf_token");
            if (cTok != null && ConstantTimeEquals(cTok, Token)) return true;
            if (headerToken != null && ConstantTimeEquals(headerToken.Trim(), Token)) return true;
            return false;
        }

        bool AllowCommand(DateTime now)
        {
            lock (gate)
            {
                while (cmdTimes.Count > 0 && (now - cmdTimes[0]).TotalSeconds > 1.0)
                    cmdTimes.RemoveAt(0);
                if (cmdTimes.Count >= 5) return false;
                cmdTimes.Add(now);
                return true;
            }
        }

        void TouchClient(string remoteIp, DateTime now)
        {
            if (string.IsNullOrEmpty(remoteIp)) return;
            lock (gate)
            {
                clients[remoteIp] = now;
                DateTime prev;
                if (!lastConnectLog.TryGetValue(remoteIp, out prev) || (now - prev).TotalSeconds > 60.0)
                {
                    eventQueue.Enqueue(Tuple.Create("phone connected (" + remoteIp + ")", Col.DarkCyan));
                }
                lastConnectLog[remoteIp] = now;
            }
        }

        static string ParseCmd(string body)
        {
            if (string.IsNullOrEmpty(body)) return null;
            string t = body.Trim();
            var mj = Regex.Match(t, "\"cmd\"\\s*:\\s*\"([a-z_]+)\"");
            if (mj.Success) return mj.Groups[1].Value;
            var mf = Regex.Match(t, "(?:^|&)cmd=([a-z_]+)(?:&|$)");
            if (mf.Success) return mf.Groups[1].Value;
            return null;
        }

        static string ParseJsonStr(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*\"([a-zA-Z0-9_\\- ]*)\"");
            if (mj.Success) return mj.Groups[1].Value;
            var mf = Regex.Match(body, "(?:^|&)" + Regex.Escape(key) + "=([a-zA-Z0-9_\\-%+]*)(?:&|$)");
            if (mf.Success) return Uri.UnescapeDataString(mf.Groups[1].Value.Replace('+', ' '));
            return null;
        }

        static int? ParseJsonInt(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(-?\\d+)");
            if (mj.Success) { int v; if (int.TryParse(mj.Groups[1].Value, out v)) return v; }
            var mf = Regex.Match(body, "(?:^|&)" + Regex.Escape(key) + "=(-?\\d+)(?:&|$)");
            if (mf.Success) { int v; if (int.TryParse(mf.Groups[1].Value, out v)) return v; }
            return null;
        }

        WebResponse HandleSpeakerTest(string method, string p, string body, string setCookie, DateTime now)
        {
            SpeakerTestController st;
            lock (gate) st = speakerTest;
            if (st == null)
                return new WebResponse { Status = 503, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"speaker test unavailable\"}", SetCookie = setCookie };

            if (method == "GET" && p == "/api/test/state")
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = SpeakerTestJson.ToJson(st.Snapshot()), SetCookie = setCookie };

            if (method == "POST" && p == "/api/test/stop")
            {
                // Stop is never rate-limited so audio halts immediately
                st.Abort("phone");
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = SpeakerTestJson.ToJson(st.Snapshot()), SetCookie = setCookie };
            }

            if (method == "POST" && (p == "/api/test/start" || p == "/api/test/repeat" || p == "/api/test/answer"))
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                if (body != null && body.Length > 4096)
                    return new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}", SetCookie = setCookie };

                string err;
                int code;
                bool ok;
                if (p == "/api/test/start")
                    ok = st.Start("phone", out err, out code);
                else if (p == "/api/test/repeat")
                    ok = st.Repeat("phone", out err, out code);
                else
                {
                    string ans = ParseJsonStr(body, "answer");
                    string heardAt = ParseJsonStr(body, "heardAt");
                    int? step = ParseJsonInt(body, "step");
                    ok = st.Answer(ans, heardAt, step, "phone", out err, out code);
                }

                string state = SpeakerTestJson.ToJson(st.Snapshot());
                if (ok)
                    return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = state, SetCookie = setCookie };
                return new WebResponse { Status = code, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + ",\"state\":" + state + "}", SetCookie = setCookie };
            }

            return new WebResponse { Status = 404, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"not found\"}", SetCookie = setCookie };
        }

        public WebResponse Handle(string method, string path, string query, string cookieHeader, string headerToken, string body, string remoteIp, DateTime now)
        {
            bool fromQuery;
            if (!CheckToken(query, cookieHeader, headerToken, out fromQuery))
            {
                return new WebResponse
                {
                    Status = 403,
                    ContentType = path.StartsWith("/api/") ? "application/json; charset=utf-8" : "text/plain; charset=utf-8",
                    Body = path.StartsWith("/api/") ? "{\"ok\":false,\"error\":\"forbidden\"}" : "Forbidden: open the URL shown in RoomfillDash ([P]).\n"
                };
            }

            string setCookie = fromQuery ? "rf_token=" + Token + "; Path=/; HttpOnly; SameSite=Strict" : null;
            TouchClient(remoteIp, now);

            string p = string.IsNullOrEmpty(path) ? "/" : path;
            if (method == "GET" && (p == "/" || p == "/index.html"))
                return new WebResponse { Status = 200, ContentType = "text/html; charset=utf-8", Body = WebPage.Html, SetCookie = setCookie };
            if (method == "GET" && p == "/favicon.ico")
                return new WebResponse { Status = 204, ContentType = "image/x-icon", Body = "", SetCookie = setCookie };
            if (method == "GET" && p == "/api/state")
            {
                string json;
                lock (gate) json = stateJson;
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = json, SetCookie = setCookie };
            }
            if (method == "POST" && p == "/api/cmd")
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                if (body != null && body.Length > 4096)
                    return new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}", SetCookie = setCookie };
                string cmd = ParseCmd(body);
                if (cmd == null || !AllowedCmds.Contains(cmd))
                    return new WebResponse { Status = 400, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"unknown command\"}", SetCookie = setCookie };

                lock (gate)
                {
                    if (cmd == "ai" && !aiInstalled)
                        return new WebResponse { Status = 409, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"AI is not installed\"}", SetCookie = setCookie };
                    if (cmd == "output_tv" && !targetActive)
                        return new WebResponse { Status = 409, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"TV output is off\"}", SetCookie = setCookie };
                    cmdQueue.Enqueue(Tuple.Create(cmd, remoteIp ?? "phone"));
                    eventQueue.Enqueue(Tuple.Create("phone: " + DescribeCmd(cmd), Col.Cyan));
                }
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":true,\"cmd\":\"" + cmd + "\",\"queued\":true}", SetCookie = setCookie };
            }
            if (p.StartsWith("/api/test/"))
                return HandleSpeakerTest(method, p, body, setCookie, now);
            if (p.StartsWith("/api/ab/") || p.StartsWith("/api/room/") || p == "/api/dialogue")
                return new WebResponse { Status = 501, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"not implemented yet\"}", SetCookie = setCookie };
            return new WebResponse
            {
                Status = 404,
                ContentType = p.StartsWith("/api/") ? "application/json; charset=utf-8" : "text/plain; charset=utf-8",
                Body = p.StartsWith("/api/") ? "{\"ok\":false,\"error\":\"not found\"}" : "Not found\n",
                SetCookie = setCookie
            };
        }

        static string DescribeCmd(string cmd)
        {
            switch (cmd)
            {
                case "ai": return "mode -> ai";
                case "dsp": return "mode -> dsp";
                case "off": return "mode -> off";
                case "toggle": return "mode toggle";
                case "surround": return "layout -> surround";
                case "stereo": return "layout -> stereo";
                case "output_tv": return "output -> TV";
                default: return cmd;
            }
        }
    }

    public static class Json
    {
        public static string Esc(string s)
        {
            if (s == null) return "null";
            var b = new StringBuilder(s.Length + 2);
            b.Append('"');
            foreach (char ch in s)
            {
                switch (ch)
                {
                    case '"': b.Append("\\\""); break;
                    case '\\': b.Append("\\\\"); break;
                    case '\b': b.Append("\\b"); break;
                    case '\f': b.Append("\\f"); break;
                    case '\n': b.Append("\\n"); break;
                    case '\r': b.Append("\\r"); break;
                    case '\t': b.Append("\\t"); break;
                    default:
                        if (ch < 0x20 || ch > 0x7E) b.Append("\\u").Append(((int)ch).ToString("x4"));
                        else b.Append(ch);
                        break;
                }
            }
            b.Append('"');
            return b.ToString();
        }

        public static string Num(double v)
        {
            if (double.IsNaN(v) || double.IsInfinity(v)) return "0";
            return v.ToString("0.###", CultureInfo.InvariantCulture);
        }

        static double Db(double a) { return a <= 1e-6 ? -120.0 : 20.0 * Math.Log10(a); }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web)
        {
            return BuildState(c, d, events, web, null);
        }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web, SpeakerTestSnapshot test)
        {
            var sb = new StringBuilder(4096);
            var shm = c.Shm;
            var au = c.Au;
            bool live = shm != null && shm.PluginFresh;
            bool sideFresh = shm != null && shm.SideFresh;
            bool teleFresh = shm != null && shm.TeleFresh;

            sb.Append("{\"ok\":true");
            sb.Append(",\"ts\":").Append(Esc(DateTime.Now.ToString("HH:mm:ss")));
            sb.Append(",\"version\":").Append(Esc(c.Version ?? ""));
            sb.Append(",\"mode\":").Append(Esc(c.Mode ?? "off"));
            sb.Append(",\"layout\":").Append(Esc(c.Layout ?? "auto"));
            sb.Append(",\"aiInstalled\":").Append(c.AiInstalled ? "true" : "false");
            sb.Append(",\"audiodg\":").Append(Esc(c.Audiodg ?? "-"));
            sb.Append(",\"sev\":").Append(Esc(d.Sev));
            sb.Append(",\"head\":").Append(Esc(d.Head));

            sb.Append(",\"notes\":[");
            for (int i = 0; i < d.Notes.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append(Esc(d.Notes[i].T));
            }
            sb.Append(']');

            sb.Append(",\"stages\":[");
            for (int i = 0; i < d.Stages.Count; i++)
            {
                if (i > 0) sb.Append(',');
                var st = d.Stages[i];
                sb.Append("{\"label\":").Append(Esc(st.Label))
                  .Append(",\"text\":").Append(Esc(st.Text))
                  .Append(",\"color\":").Append(Esc(st.C.ToString().ToLowerInvariant()))
                  .Append('}');
            }
            sb.Append(']');

            sb.Append(",\"keeper\":{\"present\":").Append(c.K.Present ? "true" : "false")
              .Append(",\"hooked\":").Append(c.K.Hooked ? "true" : "false")
              .Append(",\"hookKnown\":").Append(c.K.HookKnown ? "true" : "false")
              .Append(",\"apoOk\":").Append(c.K.ApoOk ? "true" : "false")
              .Append(",\"format\":").Append(Esc(c.K.Format ?? ""))
              .Append(",\"accepts\":").Append(Esc(c.K.Accepts ?? ""))
              .Append('}');

            bool tgtActive = au != null && au.Target != null && au.Target.Active;
            sb.Append(",\"target\":{\"active\":").Append(tgtActive ? "true" : "false")
              .Append(",\"name\":").Append(Esc(au != null && au.Target != null ? (au.Target.Name ?? "") : ""))
              .Append(",\"defaultName\":").Append(Esc(au != null && au.Default != null ? (au.Default.Name ?? "") : ""))
              .Append('}');

            sb.Append(",\"levels\":{\"source\":").Append(Esc(live ? "plugin" : (au != null && au.TargetPeaks.Length > 0 ? "windows" : "none")));
            sb.Append(",\"in\":[");
            if (live)
            {
                for (int i = 0; i < 2; i++)
                {
                    if (i > 0) sb.Append(',');
                    sb.Append("{\"label\":").Append(Esc(i == 0 ? "L" : "R"))
                      .Append(",\"rmsDb\":").Append(Num(Db(shm.InRms[i])))
                      .Append(",\"peakDb\":").Append(Num(Db(shm.InPeak[i])))
                      .Append('}');
                }
            }
            sb.Append("],\"out\":[");
            if (live)
            {
                string[] ch = shm.Channels == 8 ? new[] { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" } : new[] { "FL", "FR", "C", "LFE", "SL", "SR" };
                for (int i = 0; i < ch.Length; i++)
                {
                    if (i > 0) sb.Append(',');
                    sb.Append("{\"label\":").Append(Esc(ch[i]))
                      .Append(",\"rmsDb\":").Append(Num(Db(shm.OutRms[i])))
                      .Append(",\"peakDb\":").Append(Num(Db(shm.OutPeak[i])))
                      .Append('}');
                }
            }
            else if (au != null && au.TargetPeaks.Length > 0)
            {
                string[] ch = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
                for (int i = 0; i < au.TargetPeaks.Length && i < ch.Length; i++)
                {
                    if (i > 0) sb.Append(',');
                    float p = au.TargetPeaks[i];
                    sb.Append("{\"label\":").Append(Esc(ch[i]))
                      .Append(",\"rmsDb\":").Append(Num(Db(p)))
                      .Append(",\"peakDb\":").Append(Num(Db(p)))
                      .Append('}');
                }
            }
            sb.Append("]}");

            sb.Append(",\"sources\":[");
            if (au != null)
            {
                var srcs = au.Sessions.Where(s => s.Process != "system sounds" || s.Active)
                    .OrderBy(s => s.Active ? 0 : 1).ThenBy(s => -s.Peak).Take(5).ToList();
                for (int i = 0; i < srcs.Count; i++)
                {
                    if (i > 0) sb.Append(',');
                    var s = srcs[i];
                    sb.Append("{\"process\":").Append(Esc(s.Process))
                      .Append(",\"active\":").Append(s.Active ? "true" : "false")
                      .Append(",\"onTarget\":").Append(s.OnTarget ? "true" : "false")
                      .Append(",\"device\":").Append(Esc(s.Device ?? ""))
                      .Append(",\"peakDb\":").Append(Num(Db(s.Peak)))
                      .Append('}');
                }
            }
            sb.Append(']');

            sb.Append(",\"upmix\":{\"live\":").Append(live ? "true" : "false");
            if (live)
            {
                sb.Append(",\"channels\":").Append(shm.Channels)
                  .Append(",\"corr\":").Append(Num(shm.Corr))
                  .Append(",\"centreShare\":").Append(Num(shm.CentreShare))
                  .Append(",\"rearShare\":").Append(Num(shm.RearShare))
                  .Append(",\"limiterDb\":").Append(Num(shm.LimiterDb))
                  .Append(",\"mixW\":").Append(Num(shm.MixW))
                  .Append(",\"hops\":").Append(shm.Hops);
            }
            sb.Append('}');

            string[] sceneNames = { "none", "speech", "music", "crowd", "nature" };
            int sceneId = sideFresh ? Math.Max(0, Math.Min(4, shm.SceneId)) : 0;
            sb.Append(",\"ai\":{\"fresh\":").Append(sideFresh ? "true" : "false")
              .Append(",\"state\":").Append(sideFresh ? shm.SideState : 0)
              .Append(",\"gpu\":").Append(sideFresh && (shm.Flags & 8) != 0 ? "true" : "false")
              .Append(",\"sceneLoaded\":").Append(sideFresh && (shm.Flags & 32) != 0 ? "true" : "false")
              .Append(",\"scene\":").Append(Esc(sceneNames[sceneId]))
              .Append(",\"reason\":").Append(Esc(sideFresh ? (shm.Reason ?? "") : ""))
              .Append(",\"inferMs\":").Append(Num(sideFresh ? shm.InferMs : 0))
              .Append(",\"nnWeight\":").Append(Num(sideFresh ? shm.NnWeight : 0))
              .Append(",\"dialogue\":").Append(Num(live ? shm.Dialogue : 0))
              .Append(",\"scores\":[")
              .Append(Num(sideFresh ? shm.Score[0] : 0)).Append(',')
              .Append(Num(sideFresh ? shm.Score[1] : 0)).Append(',')
              .Append(Num(sideFresh ? shm.Score[2] : 0)).Append(',')
              .Append(Num(sideFresh ? shm.Score[3] : 0)).Append("]}");

            sb.Append(",\"res\":{\"fresh\":").Append(teleFresh ? "true" : "false");
            if (teleFresh)
            {
                sb.Append(",\"ownCpu\":").Append(Num(shm.OwnCpu))
                  .Append(",\"ownMb\":").Append(Num(shm.OwnMb))
                  .Append(",\"duty\":").Append(Num(shm.Duty))
                  .Append(",\"cpuOther\":").Append(Num(shm.CpuOther))
                  .Append(",\"gpu\":").Append(Num(shm.Gpu))
                  .Append(",\"vram\":").Append(Num(shm.Vram))
                  .Append(",\"vramTot\":").Append(Num(shm.VramTot))
                  .Append(",\"temp\":").Append(Num(shm.Temp));
            }
            sb.Append('}');

            sb.Append(",\"events\":[");
            if (events != null)
            {
                for (int i = 0; i < Math.Min(5, events.Count); i++)
                {
                    if (i > 0) sb.Append(',');
                    sb.Append("{\"time\":").Append(Esc(events[i].Item1))
                      .Append(",\"text\":").Append(Esc(events[i].Item2))
                      .Append('}');
                }
            }
            sb.Append(']');

            sb.Append(",\"web\":{\"connectedPhones\":").Append(web != null ? web.ConnectedPhones : 0)
              .Append(",\"localhostOnly\":").Append(web != null && web.LocalhostOnly ? "true" : "false")
              .Append('}');

            sb.Append(",\"testActive\":").Append(test != null && test.Active ? "true" : "false")
              .Append(",\"testPhase\":").Append(Esc(test != null ? test.Phase : "idle"));

            sb.Append('}');
            return sb.ToString();
        }
    }

    public sealed class WebServer : IDisposable
    {
        public readonly int Port;
        public readonly string Token;
        public readonly WebRouter Router;
        public bool Running { get; private set; }
        public bool LocalhostOnly { get; private set; }
        public string Host { get; private set; }
        public string Url { get; private set; }
        public string Warning { get; private set; }
        public bool PublicNetwork { get; private set; }

        HttpListener listener;
        Thread loopThread;
        volatile bool stopping;

        public WebServer(int port)
        {
            Port = port > 0 && port < 65536 ? port : 47621;
            Token = NewToken();
            Router = new WebRouter(Token);
            Host = DetectLanIp() ?? "127.0.0.1";
            Warning = "";
        }

        static string NewToken()
        {
            byte[] buf = new byte[16];
            using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(buf);
            var sb = new StringBuilder(32);
            for (int i = 0; i < buf.Length; i++) sb.Append(buf[i].ToString("x2"));
            return sb.ToString();
        }

        public static string DetectLanIp()
        {
            try
            {
                string best = null;
                int bestScore = -1;
                foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.OperationalStatus != OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType == NetworkInterfaceType.Loopback || ni.NetworkInterfaceType == NetworkInterfaceType.Tunnel) continue;
                    string desc = (ni.Description ?? "") + " " + (ni.Name ?? "");
                    bool virt = desc.IndexOf("virtual", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("hyper-v", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("vmware", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("wsl", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("vethernet", StringComparison.OrdinalIgnoreCase) >= 0;
                    IPInterfaceProperties props = ni.GetIPProperties();
                    bool hasGw = props.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && !IPAddress.IsLoopback(g.Address) && g.Address.ToString() != "0.0.0.0");
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        string ip = ua.Address.ToString();
                        if (ip.StartsWith("127.") || ip.StartsWith("169.254.")) continue;
                        int score = (hasGw ? 10 : 0) + (virt ? 0 : 4) + (ip.StartsWith("10.") || ip.StartsWith("192.168.") ? 2 : 1);
                        if (score > bestScore) { bestScore = score; best = ip; }
                    }
                }
                return best;
            }
            catch { return null; }
        }

        public static bool DetectPublicNetwork()
        {
            try
            {
                var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe",
                    "-NoProfile -NonInteractive -Command \"if (Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -eq 'Public' }) { 'PUBLIC' }\"")
                { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
                using (var p = System.Diagnostics.Process.Start(psi))
                {
                    if (!p.WaitForExit(2000)) { try { p.Kill(); } catch { } return false; }
                    return p.StandardOutput.ReadToEnd().Contains("PUBLIC");
                }
            }
            catch { return false; }
        }

        public bool Start(out string error)
        {
            error = "";
            if (Running) return true;
            stopping = false;
            Host = DetectLanIp() ?? "127.0.0.1";
            LocalhostOnly = false;
            Warning = "";

            if (TryBind("http://+:" + Port + "/", out error))
            {
                LocalhostOnly = false;
                Url = "http://" + Host + ":" + Port + "/?t=" + Token;
                ThreadPool.QueueUserWorkItem(delegate { PublicNetwork = DetectPublicNetwork(); });
            }
            else if (error.IndexOf("denied", StringComparison.OrdinalIgnoreCase) >= 0 || error.IndexOf("Access", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                string err2;
                if (TryBind("http://localhost:" + Port + "/", out err2))
                {
                    LocalhostOnly = true;
                    Host = "localhost";
                    Url = "http://localhost:" + Port + "/?t=" + Token;
                    Warning = "localhost only (missing URL ACL: [R] repair)";
                    error = "";
                }
                else
                {
                    error = err2;
                    return false;
                }
            }
            else
            {
                return false;
            }

            Running = true;
            loopThread = new Thread(AcceptLoop) { IsBackground = true, Name = "RoomfillWeb" };
            loopThread.Start();
            return true;
        }

        bool TryBind(string prefix, out string error)
        {
            error = "";
            HttpListener l = null;
            try
            {
                l = new HttpListener();
                l.Prefixes.Add(prefix);
                l.Start();
                listener = l;
                return true;
            }
            catch (HttpListenerException ex)
            {
                error = ex.ErrorCode == 5 ? "access denied (missing URL ACL)" : ex.Message;
                try { if (l != null) l.Close(); } catch { }
                return false;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                try { if (l != null) l.Close(); } catch { }
                return false;
            }
        }

        public WebInfo Info()
        {
            int count, lastSec;
            Router.ClientSummary(DateTime.Now, out count, out lastSec);
            return new WebInfo
            {
                Running = Running,
                LocalhostOnly = LocalhostOnly,
                Port = Port,
                Host = Host,
                Token = Token,
                Url = Url ?? "",
                Warning = Warning ?? "",
                ConnectedPhones = count,
                LastSeenSec = lastSec,
                PublicNetwork = PublicNetwork
            };
        }

        void AcceptLoop()
        {
            while (!stopping)
            {
                HttpListenerContext ctx;
                try { ctx = listener.GetContext(); }
                catch { break; }
                ThreadPool.QueueUserWorkItem(delegate { Serve(ctx); });
            }
        }

        void Serve(HttpListenerContext ctx)
        {
            try
            {
                var req = ctx.Request;
                string body = "";
                if (req.HasEntityBody)
                {
                    if (req.ContentLength64 > 4096)
                    {
                        Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}" });
                        return;
                    }
                    using (var sr = new StreamReader(req.InputStream, Encoding.UTF8))
                    {
                        char[] buf = new char[4097];
                        int total = 0, read;
                        while (total < buf.Length && (read = sr.Read(buf, total, buf.Length - total)) > 0) total += read;
                        if (total > 4096)
                        {
                            Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}" });
                            return;
                        }
                        body = new string(buf, 0, total);
                    }
                }
                string ip = req.RemoteEndPoint != null ? req.RemoteEndPoint.Address.ToString() : "";
                var res = Router.Handle(
                    req.HttpMethod,
                    req.Url.AbsolutePath,
                    req.Url.Query,
                    req.Headers["Cookie"],
                    req.Headers["X-Roomfill-Token"],
                    body,
                    ip,
                    DateTime.Now);
                Write(ctx.Response, res);
            }
            catch
            {
                try { ctx.Response.StatusCode = 500; ctx.Response.Close(); } catch { }
            }
        }

        static void Write(HttpListenerResponse resp, WebResponse r)
        {
            resp.StatusCode = r.Status;
            resp.ContentType = r.ContentType;
            resp.Headers["Cache-Control"] = "no-store";
            resp.Headers["X-Content-Type-Options"] = "nosniff";
            if (!string.IsNullOrEmpty(r.SetCookie))
                resp.Headers["Set-Cookie"] = r.SetCookie;
            byte[] bytes = Encoding.UTF8.GetBytes(r.Body ?? "");
            resp.ContentLength64 = bytes.Length;
            if (bytes.Length > 0) resp.OutputStream.Write(bytes, 0, bytes.Length);
            resp.OutputStream.Close();
        }

        public void Stop()
        {
            stopping = true;
            Running = false;
            try { if (listener != null) { listener.Stop(); listener.Close(); } } catch { }
            listener = null;
            if (loopThread != null)
            {
                try { loopThread.Join(500); } catch { }
                loopThread = null;
            }
        }

        public void Dispose() { Stop(); }
    }

    public static class WebPage
    {
        public static readonly string Html =
            "<!doctype html><html lang='en'><head><meta charset='utf-8'>" +
            "<meta name='viewport' content='width=device-width,initial-scale=1,viewport-fit=cover'>" +
            "<title>Roomfill</title><style>" +
            ":root{--bg:#0d1014;--card:#161b22;--line:#262d36;--fg:#d6dde6;--dim:#7d8794;--cyan:#4fd1e8;--green:#45d483;--yellow:#e5b94c;--red:#f06565;--mag:#c78bfa}" +
            "*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}" +
            "body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.4 -apple-system,Segoe UI,Roboto,sans-serif;padding-bottom:24px}" +
            "header{position:sticky;top:0;z-index:10;background:#0d1014ee;backdrop-filter:blur(8px);border-bottom:1px solid var(--line);padding:10px 14px 0}" +
            ".top{display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:8px}" +
            ".brand{font-weight:700;letter-spacing:.08em;color:var(--cyan);font-size:14px}" +
            ".pill{display:inline-flex;align-items:center;gap:6px;padding:3px 10px;border-radius:99px;font-size:12px;font-weight:700;background:var(--card);border:1px solid var(--line)}" +
            ".dot{width:8px;height:8px;border-radius:50%;background:var(--dim)}" +
            ".ok .dot{background:var(--green)}.info .dot{background:var(--cyan)}.warn .dot{background:var(--yellow)}.halt .dot,.stop .dot{background:var(--red)}" +
            "nav{display:flex;gap:4px;overflow-x:auto;scrollbar-width:none}nav::-webkit-scrollbar{display:none}" +
            "nav button{flex:0 0 auto;background:none;border:0;color:var(--dim);padding:10px 12px;font-family:inherit;font-size:13px;font-weight:600;border-bottom:2px solid transparent}" +
            "nav button.on{color:var(--fg);border-bottom-color:var(--cyan)}" +
            "main{padding:12px 14px;max-width:640px;margin:0 auto}" +
            ".card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px;margin-bottom:12px}" +
            ".h{font-size:11px;font-weight:700;letter-spacing:.09em;color:var(--cyan);margin:0 0 8px;display:flex;justify-content:space-between}" +
            ".head{font-size:14px;margin:0 0 6px;font-weight:600}.note{color:var(--yellow);font-size:13px;margin:4px 0 0}" +
            ".stages{display:grid;grid-template-columns:repeat(3,1fr);gap:6px;margin-top:8px}" +
            ".st{background:#0f1318;border:1px solid var(--line);border-radius:8px;padding:6px 8px}" +
            ".st b{display:block;font-size:10px;color:var(--dim);letter-spacing:.05em}.st span{font-size:12px;font-weight:600}" +
            ".c-green{color:var(--green)}.c-cyan{color:var(--cyan)}.c-yellow{color:var(--yellow)}.c-red{color:var(--red)}.c-darkgray{color:var(--dim)}" +
            ".row{display:flex;align-items:center;gap:8px;margin:6px 0;font-size:13px}" +
            ".lbl{width:46px;color:var(--dim);flex:0 0 auto;font-family:ui-monospace,Consolas,monospace}" +
            ".bar{flex:1;height:10px;background:#0f1318;border-radius:99px;overflow:hidden;position:relative}" +
            ".fill{height:100%;background:var(--green);border-radius:99px;transition:width .18s linear}" +
            ".fill.y{background:var(--yellow)}.fill.r{background:var(--red)}.fill.c{background:var(--cyan)}.fill.m{background:var(--mag)}" +
            ".val{width:56px;text-align:right;font-family:ui-monospace,Consolas,monospace;font-size:12px;color:var(--dim)}" +
            ".btns{display:grid;grid-template-columns:1fr 1fr;gap:10px}" +
            ".btn{min-height:52px;border-radius:12px;border:1px solid var(--line);background:#1b222c;color:var(--fg);font-family:inherit;font-size:15px;font-weight:600;padding:10px 12px;cursor:pointer}" +
            ".btn.wide{grid-column:1 / -1}.btn.on{background:#123426;border-color:var(--green);color:#b7f7d0}" +
            ".btn:active{transform:scale(.98)}.btn:disabled{opacity:.4}" +
            ".msg{margin-top:10px;font-size:13px;color:var(--cyan);min-height:18px}" +
            ".muted{color:var(--dim);font-size:13px}.hide{display:none}" +
            ".ev{font-size:12px;color:var(--dim);padding:3px 0;border-top:1px solid #20262e}.ev:first-child{border-top:0}.ev b{color:var(--fg);font-weight:500}" +
            ".banner{background:#122a38;border:1px solid var(--cyan);border-radius:10px;padding:8px 12px;margin-bottom:10px;display:flex;justify-content:space-between;align-items:center;font-size:13px;cursor:pointer}" +
            ".room{background:#0f1318;border:1px solid var(--line);border-radius:12px;padding:14px 10px;margin:8px 0 12px;display:flex;flex-direction:column;gap:16px}" +
            ".rrow{display:flex;justify-content:space-around;align-items:center;gap:6px}.rrow.mid{justify-content:space-between;padding:0 4px}" +
            ".spk{min-width:52px;padding:7px 8px;border-radius:8px;border:1px solid var(--line);background:#161b22;color:var(--dim);font-family:ui-monospace,Consolas,monospace;font-size:12px;font-weight:700;text-align:center}" +
            ".spk.cur{background:var(--green);border-color:var(--green);color:#09140e;box-shadow:0 0 0 4px #45d48333}" +
            ".spk.cur.play{animation:pulse .8s ease-in-out infinite alternate}" +
            ".spk.ok{background:#123426;border-color:var(--green);color:#9ef5c0}" +
            ".spk.wrong{background:#3a2f12;border-color:var(--yellow);color:#f9de8a}" +
            ".spk.silent{background:#3b1616;border-color:var(--red);color:#ffb0b0}" +
            ".seat{font-size:11px;color:var(--dim);border:1px dashed var(--line);border-radius:99px;padding:5px 14px;letter-spacing:.04em}" +
            "@keyframes pulse{from{transform:scale(1)}to{transform:scale(1.08)}}" +
            ".btn.okbtn{background:#123426;border-color:var(--green);color:#c7f9db}" +
            ".btn.warnbtn{background:#2d2612;border-color:var(--yellow);color:#fae29b}" +
            ".btn.badbtn{background:#2f1515;border-color:var(--red);color:#ffb5b5}" +
            ".btn.stopbtn{background:#1b222c;border-color:var(--red);color:var(--red)}" +
            ".pickgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-top:8px}" +
            ".stepdots{display:flex;gap:4px;flex-wrap:wrap;margin:6px 0 8px}" +
            ".sdot{padding:2px 7px;border-radius:6px;font-size:11px;font-family:ui-monospace,Consolas,monospace;border:1px solid var(--line);color:var(--dim)}" +
            ".sdot.cur{border-color:var(--cyan);color:var(--cyan);font-weight:700}.sdot.ok{border-color:var(--green);color:var(--green)}.sdot.wrong{border-color:var(--yellow);color:var(--yellow)}.sdot.silent{border-color:var(--red);color:var(--red)}" +
            ".tbig{font-size:20px;font-weight:700;margin:4px 0 2px}.tsub{font-size:13px;color:var(--dim);margin-bottom:10px}" +
            ".fix{font-size:13px;color:var(--yellow);padding:4px 0;border-top:1px solid #20262e}.fix:first-child{border-top:0}" +
            ".pf{font-size:13px;padding:4px 0}.pf.err{color:var(--red)}.pf.ok{color:var(--green)}" +
            ".mono{font-family:ui-monospace,Consolas,monospace;font-size:12px;word-break:break-all}" +
            "</style></head><body>" +
            "<header><div class='top'><div class='brand'>ROOMFILL <span id='ver' class='muted'></span></div>" +
            "<div id='sev' class='pill'><span class='dot'></span><span id='sevTxt'>CONNECTING</span></div></div>" +
            "<nav id='tabs'>" +
            "<button data-t='status' class='on'>Status</button>" +
            "<button data-t='modes'>Modes</button>" +
            "<button data-t='test'>Speaker test</button>" +
            "<button data-t='ab'>A/B</button>" +
            "<button data-t='room'>Room check</button>" +
            "<button data-t='dlg'>Dialogue</button>" +
            "</nav></header><main>" +
            "<div id='conn' class='card hide'><div class='head c-red'>Disconnected from RoomfillDash</div><div class='muted'>Retrying automatically. Keep Roomfill open on the PC.</div></div>" +
            "<div id='tban' class='banner hide' onclick=\"openTab('test')\"><span><b>Speaker test running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<section id='t-status'>" +
            "<div class='card'><div class='h'><span>SIGNAL PATH</span><span id='ts'></span></div>" +
            "<div id='head' class='head'>Loading...</div><div id='notes'></div><div id='stages' class='stages'></div></div>" +
            "<div class='card'><div class='h'><span>LEVELS</span><span id='lvlSrc'></span></div><div id='levels'></div></div>" +
            "<div class='card'><div class='h'><span>SOURCES</span></div><div id='sources'></div></div>" +
            "<div class='card'><div class='h'><span>UPMIX &amp; AI</span><span id='aiTag'></span></div><div id='upmix'></div><div id='scenes'></div></div>" +
            "<div class='card'><div class='h'><span>EVENTS</span></div><div id='events'></div></div>" +
            "</section>" +
            "<section id='t-modes' class='hide'>" +
            "<div class='card'><div class='h'><span>UPMIX MODE</span><span id='curMode'></span></div>" +
            "<div class='btns'>" +
            "<button id='b-ai' class='btn' onclick=\"send('ai')\">Surround + AI</button>" +
            "<button id='b-dsp' class='btn' onclick=\"send('dsp')\">Surround (DSP)</button>" +
            "<button id='b-off' class='btn' onclick=\"send('off')\">Original stereo</button>" +
            "<button id='b-tog' class='btn' onclick=\"send('toggle')\">Toggle</button>" +
            "</div></div>" +
            "<div class='card'><div class='h'><span>OUTPUT</span><span id='curLay'></span></div>" +
            "<div class='btns'>" +
            "<button id='b-sur' class='btn' onclick=\"send('surround')\">Layout: surround</button>" +
            "<button id='b-ste' class='btn' onclick=\"send('stereo')\">Layout: stereo</button>" +
            "<button id='b-tv' class='btn wide' onclick=\"send('output_tv')\">Send Windows audio to TV</button>" +
            "</div><div id='msg' class='msg'></div></div>" +
            "</section>" +
            "<section id='t-test' class='hide'>" +
            "<div class='card'><div class='h'><span>SPEAKER TEST</span><span id='t-tag'></span></div>" +
            "<div id='t-body'><div class='muted'>Loading speaker test state...</div></div>" +
            "<div id='t-msg' class='msg'></div></div>" +
            "</section>" +
            "<section id='t-ab' class='hide'><div class='card'><div class='h'>BLIND A/B</div><p class='muted'>Not built yet (backlog R5). Level-matched blind listening test voting will live here.</p></div></section>" +
            "<section id='t-room' class='hide'><div class='card'><div class='h'>ROOM CHECK</div><p class='muted'>Not built yet (backlog R1). Phone mic capture for level/delay alignment will live here.</p></div></section>" +
            "<section id='t-dlg' class='hide'><div class='card'><div class='h'>DIALOGUE</div><p class='muted'>Not built yet (backlog R3). Live AI dialogue-mask spectrogram will live here.</p></div></section>" +
            "</main><script>" +
            "if(location.search.indexOf('t=')>=0&&history.replaceState)history.replaceState(null,'',location.pathname);" +
            "var $=function(id){return document.getElementById(id)};" +
            "var sevMap={ok:['LIVE','ok'],info:['LIVE','info'],warn:['CHECK','warn'],halt:['HALTED','halt'],stop:['STOPPED','stop'],idle:['READY','']};" +
            "var curTab='status',testState=null,picking=false,lastPickKey='';" +
            "function openTab(t){curTab=t;var tabs=document.querySelectorAll('#tabs button');for(var j=0;j<tabs.length;j++)tabs[j].className=tabs[j].getAttribute('data-t')===t?'on':'';var s=document.querySelectorAll('main>section');for(var k=0;k<s.length;k++)s[k].className=s[k].id==='t-'+t?'':'hide';if(t==='test')pollTest();updateBanner();}" +
            "var tabs=document.querySelectorAll('#tabs button');for(var i=0;i<tabs.length;i++){tabs[i].onclick=function(){openTab(this.getAttribute('data-t'));};}" +
            "function updateBanner(){var on=testState&&testState.active&&curTab!=='test';$('tban').className=on?'banner':'banner hide';}" +
            "function esc(s){return String(s==null?'':s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}" +
            "function meter(lbl,db,cls){var p=Math.max(0,Math.min(100,(db+60)/60*100));var c=cls||(db>-6?'r':db>-18?'y':'');var t=db<=-90?'-inf':db.toFixed(1)+' dB';return \"<div class='row'><div class='lbl'>\"+esc(lbl)+\"</div><div class='bar'><div class='fill \"+c+\"' style='width:\"+p+\"%'></div></div><div class='val'>\"+t+\"</div></div>\";}" +
            "function frac(lbl,v,cls){var p=Math.max(0,Math.min(100,v*100));return \"<div class='row'><div class='lbl'>\"+esc(lbl)+\"</div><div class='bar'><div class='fill \"+cls+\"' style='width:\"+p+\"%'></div></div><div class='val'>\"+Math.round(p)+\"%</div></div>\";}" +
            "function render(d){" +
            "$('conn').className='card hide';$('ver').textContent=d.version||'';$('ts').textContent=d.ts||'';" +
            "var sv=sevMap[d.sev]||['READY',''];$('sev').className='pill '+sv[1];$('sevTxt').textContent=sv[0];" +
            "$('head').textContent=d.head||'';" +
            "var nh='';for(var i=0;i<(d.notes||[]).length;i++)nh+=\"<div class='note'>\"+esc(d.notes[i])+\"</div>\";$('notes').innerHTML=nh;" +
            "var sh='';for(var i=0;i<(d.stages||[]).length;i++){var x=d.stages[i];sh+=\"<div class='st'><b>\"+esc(x.label)+\"</b><span class='c-\"+esc(x.color)+\"'>\"+esc(x.text)+\"</span></div>\";}$('stages').innerHTML=sh;" +
            "var lv=d.levels||{};$('lvlSrc').textContent=lv.source||'';" +
            "var lh='';for(var i=0;i<(lv['in']||[]).length;i++)lh+=meter('in '+lv['in'][i].label,lv['in'][i].rmsDb,'c');" +
            "for(var i=0;i<(lv.out||[]).length;i++)lh+=meter(lv.out[i].label,lv.out[i].rmsDb,'');" +
            "$('levels').innerHTML=lh||\"<div class='muted'>No signal</div>\";" +
            "var sr=d.sources||[],so='';for(var i=0;i<sr.length;i++){var z=sr[i];so+=z.active?meter(z.process.slice(0,6),z.peakDb,''):\"<div class='row'><span class='muted'>\"+esc(z.process)+\" (paused)</span></div>\";}" +
            "$('sources').innerHTML=so||\"<div class='muted'>No app has audio open</div>\";" +
            "var u=d.upmix||{},ai=d.ai||{};" +
            "$('aiTag').textContent=ai.fresh?(ai.state===1?'AI ACTIVE':ai.state===2?'YIELDING':'AI idle'):'';" +
            "var uh='';if(u.live){uh+=frac('ctr',u.centreShare,'c')+frac('rear',u.rearShare,'c')+frac('dlg',ai.dialogue||0,'');}else{uh=\"<div class='muted'>Waiting for sound</div>\";}$('upmix').innerHTML=uh;" +
            "var sc='',sn=['speech','music','crowd','nature'];if(ai.sceneLoaded){for(var i=0;i<4;i++)sc+=frac(sn[i],(ai.scores||[])[i]||0,ai.scene===sn[i]?'m':'c');}$('scenes').innerHTML=sc;" +
            "var ev=d.events||[],eh='';for(var i=0;i<ev.length;i++)eh+=\"<div class='ev'>\"+esc(ev[i].time)+\"  <b>\"+esc(ev[i].text)+\"</b></div>\";$('events').innerHTML=eh||\"<div class='muted'>No events yet</div>\";" +
            "$('curMode').textContent=d.mode;$('curLay').textContent='layout '+d.layout;" +
            "$('b-ai').className='btn'+(d.mode==='ai'?' on':'');$('b-ai').disabled=!d.aiInstalled;" +
            "$('b-dsp').className='btn'+(d.mode==='dsp'?' on':'');$('b-off').className='btn'+(d.mode==='off'?' on':'');" +
            "$('b-sur').className='btn'+(d.layout!=='stereo'?' on':'');$('b-ste').className='btn'+(d.layout==='stereo'?' on':'');" +
            "$('b-tv').disabled=!(d.target&&d.target.active);" +
            "if(d.testActive&&curTab!=='test'){$('tban').className='banner';}else if(!d.testActive){$('tban').className='banner hide';}" +
            "}" +
            "function spkNode(name,st){var res='',i;for(i=0;i<(st.results||[]).length;i++)if(st.results[i].expected===name)res=st.results[i].result;var cls='spk';if(st.active&&st.current===name)cls+=' cur'+(st.playing?' play':'');else if(res)cls+=' '+res;return \"<div class='\"+cls+\"'>\"+esc(name)+\"</div>\";}" +
            "function roomHtml(st){var is71=st.layoutCh===8;var h=\"<div class='room'>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('FL',st)+spkNode('C',st)+spkNode('FR',st)+\"</div>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('LFE',st)+\"</div>\";" +
            "if(is71){h+=\"<div class='rrow mid'>\"+spkNode('SL',st)+\"<div class='seat'>YOU</div>\"+spkNode('SR',st)+\"</div>\";h+=\"<div class='rrow'>\"+spkNode('BL',st)+spkNode('BR',st)+\"</div>\";}" +
            "else{h+=\"<div class='rrow'><div class='seat'>YOU</div></div>\";h+=\"<div class='rrow'>\"+spkNode('SL',st)+spkNode('SR',st)+\"</div>\";}" +
            "h+=\"</div>\";return h;}" +
            "function renderTest(st){testState=st;updateBanner();$('t-tag').textContent=(st.phase||'idle').toUpperCase();var key=st.phase+':'+st.index;if(key!==lastPickKey){picking=false;lastPickKey=key;}" +
            "var b=$('t-body'),h='';" +
            "if(st.phase==='idle'||st.phase==='error'){" +
            "if(st.error)h+=\"<div class='pf err'>\"+esc(st.error)+\"</div>\";" +
            "h+=\"<p class='muted'>Plays -30 dBFS pink noise (LFE: 30-120 Hz) one speaker at a time in Roomfill mode off, then restores your previous mode.</p>\";" +
            "if(st.preflightOk){h+=\"<div class='pf ok'>Ready: TV is default output, 5.1/7.1 layout, no active app audio.</div>\";}" +
            "else{for(var i=0;i<(st.preflightIssues||[]).length;i++)h+=\"<div class='pf err'>- \"+esc(st.preflightIssues[i])+\"</div>\";}" +
            "h+=\"<div class='btns' style='margin-top:10px'><button class='btn wide okbtn' onclick='testStart()'\"+(st.preflightOk?'':' disabled')+\">Start speaker test</button></div>\";" +
            "b.innerHTML=h;return;}" +
            "if(st.phase==='starting'){" +
            "h+=\"<div class='tbig'>Preparing...</div><div class='tsub'>Switching Roomfill to off before playing tones.</div>\";" +
            "h+=\"<div class='btns'><button class='btn wide stopbtn' onclick='testStop()'>Stop</button></div>\";" +
            "b.innerHTML=h;return;}" +
            "if(st.phase==='playing'||st.phase==='waiting'){" +
            "h+=\"<div class='stepdots'>\";for(var i=0;i<(st.channels||[]).length;i++){var ch=st.channels[i],cls='sdot';if(i===st.index)cls+=' cur';else if(i<(st.results||[]).length)cls+=' '+st.results[i].result;h+=\"<span class='\"+cls+\"'>\"+esc(ch.name)+\"</span>\";}h+=\"</div>\";" +
            "h+=roomHtml(st);" +
            "h+=\"<div class='tbig'>\"+esc(st.currentLabel||st.current)+\" (\"+esc(st.current)+\")</div>\";" +
            "h+=\"<div class='tsub'>Step \"+(st.index+1)+\" of \"+st.total+\" - \"+(st.playing?'Playing -30 dBFS pink noise...':'Did you hear it from the right place?')+\"</div>\";" +
            "if(picking){h+=\"<div class='muted'>Where did you actually hear \"+esc(st.current)+\"?</div><div class='pickgrid'>\";" +
            "for(var i=0;i<(st.channels||[]).length;i++){var cn=st.channels[i].name;if(cn===st.current)continue;h+=\"<button class='btn' onclick=\\\"testAnswer('wrong','\"+cn+\"')\\\">\"+esc(cn)+\"</button>\";}" +
            "h+=\"</div><div class='btns' style='margin-top:8px'><button class='btn wide' onclick='picking=false;renderTest(testState)'>Cancel</button></div>\";}" +
            "else{h+=\"<div class='btns'>\"+" +
            "\"<button class='btn wide okbtn' onclick=\\\"testAnswer('ok','')\\\">Heard it there</button>\"+" +
            "\"<button class='btn warnbtn' onclick='picking=true;renderTest(testState)'>Wrong place</button>\"+" +
            "\"<button class='btn badbtn' onclick=\\\"testAnswer('silent','')\\\">Silent</button>\"+" +
            "\"<button class='btn' onclick='testRepeat()'>Repeat</button>\"+" +
            "\"<button class='btn stopbtn' onclick='testStop()'>Stop</button></div>\";}" +
            "b.innerHTML=h;return;}" +
            "h+=roomHtml(st);" +
            "h+=\"<div class='tbig'>\"+esc(st.phase==='aborted'?'Test aborted':(st.summary||'Test complete'))+\"</div>\";" +
            "if(st.prevMode&&st.prevMode!=='off')h+=\"<div class='tsub'>\"+(st.modeRestored?('Restored mode: '+esc(st.prevMode)):('Restoring mode: '+esc(st.prevMode)+'...'))+\"</div>\";" +
            "if((st.results||[]).length){h+=\"<div style='margin:8px 0'>\";for(var i=0;i<st.results.length;i++){var r=st.results[i],t=r.expected+': '+r.result+(r.result==='wrong'?' -> heard at '+r.heardAt:'');h+=\"<div class='ev'><b>\"+esc(t)+\"</b> <span class='muted'>(\"+esc(r.by)+\")</span></div>\";}h+=\"</div>\";}" +
            "if((st.fixes||[]).length){h+=\"<div class='card' style='margin:10px 0;background:#0f1318'><div class='h'><span>SUGGESTIONS</span></div>\";for(var i=0;i<st.fixes.length;i++)h+=\"<div class='fix'>\"+esc(st.fixes[i])+\"</div>\";h+=\"</div>\";}" +
            "if(st.reportPath)h+=\"<div class='mono muted' style='margin-bottom:10px'>Saved: \"+esc(st.reportPath)+\"</div>\";" +
            "h+=\"<div class='btns'><button class='btn wide okbtn' onclick='testStart()'\"+(st.preflightOk?'':' disabled')+\">Run again</button></div>\";" +
            "b.innerHTML=h;}" +
            "function testPost(url,payload){$('t-msg').textContent='';fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload||{})}).then(function(r){return r.json().then(function(j){if(j&&j.phase)renderTest(j);else if(j&&j.state)renderTest(j.state);if(!j.ok)$('t-msg').textContent='Error: '+(j.error||r.status);});}).catch(function(){$('t-msg').textContent='Request failed';});}" +
            "function testStart(){testPost('/api/test/start',{});}" +
            "function testRepeat(){testPost('/api/test/repeat',{});}" +
            "function testStop(){testPost('/api/test/stop',{});}" +
            "function testAnswer(ans,heard){if(!testState)return;testPost('/api/test/answer',{answer:ans,heardAt:heard,step:testState.index});}" +
            "var tBusy=false;function pollTest(){if(tBusy||document.hidden)return;tBusy=true;fetch('/api/test/state',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderTest).catch(function(){}).then(function(){tBusy=false;});}" +
            "function send(cmd){$('msg').textContent='Sending '+cmd+'...';fetch('/api/cmd',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({cmd:cmd})}).then(function(r){return r.json().then(function(j){$('msg').textContent=j.ok?('Sent: '+cmd):('Error: '+(j.error||r.status));poll();});}).catch(function(e){$('msg').textContent='Request failed';});}" +
            "var busy=false;function poll(){if(busy||document.hidden)return;busy=true;fetch('/api/state',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(render).catch(function(){$('conn').className='card';}).then(function(){busy=false;});}" +
            "poll();setInterval(poll,500);setInterval(function(){if(curTab==='test'||(testState&&testState.active))pollTest();},250);" +
            "document.addEventListener('visibilitychange',function(){if(!document.hidden){poll();if(curTab==='test')pollTest();}});" +
            "</script></body></html>";
    }

    public static class WebSelfTest
    {
        public static int Run()
        {
            int fail = 0;
            var r = new WebRouter("0123456789abcdef0123456789abcdef");
            r.UpdateState("{\"ok\":true,\"mode\":\"ai\"}", "ai", true, true);
            DateTime t0 = new DateTime(2026, 12, 21, 12, 0, 0);

            // 1. No token -> 403
            var res = r.Handle("GET", "/", "", null, null, "", "10.0.0.20", t0);
            Check("web: no token on / -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/state", "", null, null, "", "10.0.0.20", t0);
            Check("web: no token on /api/state -> 403", res.Status == 403, ref fail);
            res = r.Handle("POST", "/api/cmd", "", null, null, "{\"cmd\":\"off\"}", "10.0.0.20", t0);
            Check("web: no token on /api/cmd -> 403", res.Status == 403, ref fail);

            // 2. Wrong token -> 403
            res = r.Handle("GET", "/", "?t=badtoken", null, null, "", "10.0.0.20", t0);
            Check("web: wrong token -> 403", res.Status == 403, ref fail);

            // 3. Query token on / -> 200 + Set-Cookie + HTML
            res = r.Handle("GET", "/", "?t=" + r.Token, null, null, "", "10.0.0.20", t0);
            Check("web: query token on / -> 200 + cookie", res.Status == 200 && res.SetCookie != null && res.SetCookie.Contains("rf_token=" + r.Token) && res.Body.Contains("<title>Roomfill</title>"), ref fail);

            // 4. Cookie auth on /api/state -> 200 JSON
            res = r.Handle("GET", "/api/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(1));
            Check("web: cookie token on /api/state -> 200", res.Status == 200 && res.Body.Contains("\"ok\":true"), ref fail);

            // 5. Whitelisted command -> 200 + queued
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"dsp\"}", "10.0.0.20", t0.AddSeconds(2));
            var q = r.DequeueCommand();
            Check("web: valid cmd dsp queued", res.Status == 200 && q != null && q.Item1 == "dsp", ref fail);

            // 6. Disallowed command -> 400
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"uninstall\"}", "10.0.0.20", t0.AddSeconds(2.1));
            Check("web: unknown cmd -> 400", res.Status == 400 && r.DequeueCommand() == null, ref fail);

            // 7. Arbitrary injection attempt -> 400
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"off; calc.exe\"}", "10.0.0.20", t0.AddSeconds(2.2));
            Check("web: injection cmd -> 400", res.Status == 400 && r.DequeueCommand() == null, ref fail);

            // 8. Oversized body -> 413
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, new string('x', 5000), "10.0.0.20", t0.AddSeconds(2.3));
            Check("web: oversized body -> 413", res.Status == 413, ref fail);

            // 9. Placeholder routes -> 501 (behind auth); unattached /api/test/* -> 503 / 403
            res = r.Handle("POST", "/api/ab/start", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: placeholder /api/ab/start -> 501", res.Status == 501, ref fail);
            res = r.Handle("POST", "/api/test/start", "", null, null, "{}", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: /api/test/start without token -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/test/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: unattached /api/test/state -> 503", res.Status == 503, ref fail);

            // 9b. Attached speaker test endpoints
            var tv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = true };
            var au = new Snap { Default = tv, Target = tv, TargetCount = 1 };
            var spkCtx = new Ctx { Au = au, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "off" };
            var spkCtrl = new SpeakerTestController(delegate { return spkCtx; }, delegate(string m) { return true; }, null, new NullSpeakerPlayer(), "");
            r.AttachSpeakerTest(spkCtrl);
            res = r.Handle("GET", "/api/test/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.5));
            Check("web: /api/test/state returns idle json", res.Status == 200 && res.Body.Contains("\"phase\":\"idle\"") && res.Body.Contains("\"preflightOk\":true"), ref fail);
            res = r.Handle("POST", "/api/test/start", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(3.0));
            Check("web: /api/test/start starts test", res.Status == 200 && res.Body.Contains("\"active\":true"), ref fail);
            Thread.Sleep(50);
            res = r.Handle("POST", "/api/test/answer", "", "rf_token=" + r.Token, null, "{\"answer\":\"ok\",\"step\":0}", "10.0.0.20", t0.AddSeconds(3.2));
            Check("web: /api/test/answer advances to C", res.Status == 200 && res.Body.Contains("\"current\":\"C\""), ref fail);
            res = r.Handle("POST", "/api/test/stop", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(3.3));
            Check("web: /api/test/stop aborts immediately", res.Status == 200 && res.Body.Contains("\"phase\":\"aborted\""), ref fail);
            r.AttachSpeakerTest(null);

            // 10. Rate limit (>5 cmds in 1 s) -> 429
            int limited = 0;
            for (int i = 0; i < 8; i++)
            {
                res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"toggle\"}", "10.0.0.20", t0.AddSeconds(10).AddMilliseconds(i * 50));
                if (res.Status == 429) limited++;
            }
            Check("web: rate limit triggers 429", limited >= 2, ref fail);

            // 11. Client summary counts active phone
            int count, lastSec;
            r.ClientSummary(t0.AddSeconds(12), out count, out lastSec);
            Check("web: client summary tracks phone", count == 1 && lastSec == 2, ref fail);

            // 12. JSON escape & state serialization
            string esc = Json.Esc("a\"b\\c\nd");
            Check("web: json escape", esc == "\"a\\\"b\\\\c\\nd\"", ref fail);
            var c = new Ctx { K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai", Layout = "auto", Version = "0.3.0", AiInstalled = true };
            var d = Dashboard.Diagnose(c);
            string j = Json.BuildState(c, d, new List<Tuple<string, string, Col>>(), new WebInfo { Running = true, ConnectedPhones = 1 });
            Check("web: state json well-formed fields", j.Contains("\"ok\":true") && j.Contains("\"mode\":\"ai\"") && j.Contains("\"stages\":[") && j.Contains("\"connectedPhones\":1"), ref fail);

            // 13. WebPage is pure ASCII
            bool ascii = true;
            foreach (char ch in WebPage.Html) if (ch > 127) { ascii = false; break; }
            Check("web: embedded HTML is pure ASCII", ascii && WebPage.Html.Length > 2000, ref fail);

            return fail;
        }

        static void Check(string name, bool ok, ref int fail)
        {
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) fail++;
        }

        class NullSpeakerPlayer : ISpeakerPlayer
        {
            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            {
                cancelled = false;
                error = "";
                return true;
            }
            public void Stop() { }
        }
    }
}
