// Web.cs: optional LAN companion web server inside RoomfillDash.exe (R0).
// Starts only while Roomfill's window or icon runs and companion=on (or toggled with [W] / [P]).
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

    public class WebNetStatus
    {
        public bool Checked;
        public int Port = 47621;
        public bool UrlAclOk;
        public string UrlAclUser = "";
        public bool FirewallExists;
        public bool FirewallEnabled;
        public bool FirewallPortOk;
        public string FirewallProfiles = "";
        public string FirewallRemote = "";
        public string NetworkProfile = "Unknown";
        public bool PublicNetwork;
        public bool ProfileCovered;
        public bool OkForLan;
        public string Summary = "";
        public List<string> Issues = new List<string>();
        public string CheckedAt = "";
    }

    public static class WebNetSetup
    {
        public const string RuleName = "Roomfill Companion";

        public static void ParseUrlAcl(string text, int port, out bool ok, out string user)
        {
            ok = false;
            user = "";
            if (string.IsNullOrEmpty(text)) return;
            string needle = "http://+:" + port + "/";
            int idx = text.IndexOf(needle, StringComparison.OrdinalIgnoreCase);
            if (idx < 0) return;
            ok = true;
            string tail = text.Substring(idx);
            var m = Regex.Match(tail, @"User:\s*(.+)", RegexOptions.IgnoreCase);
            if (m.Success) user = m.Groups[1].Value.Trim();
        }

        public static bool ProfileMatches(string ruleProfiles, string activeProfile)
        {
            if (string.IsNullOrEmpty(ruleProfiles)) return false;
            string rp = ruleProfiles.Trim();
            if (rp.Equals("Any", StringComparison.OrdinalIgnoreCase)) return true;
            if (string.IsNullOrEmpty(activeProfile) || activeProfile.Equals("Unknown", StringComparison.OrdinalIgnoreCase))
                return rp.IndexOf("Private", StringComparison.OrdinalIgnoreCase) >= 0;
            var active = activeProfile.Split(new[] { ',', ' ' }, StringSplitOptions.RemoveEmptyEntries);
            if (active.Length > 1) return active.All(a => ProfileMatches(ruleProfiles, a));      // several networks at once
            var tokens = rp.Split(new[] { ',', ' ', ';' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string t in tokens)
            {
                if (activeProfile.StartsWith("Domain", StringComparison.OrdinalIgnoreCase) && t.Equals("Domain", StringComparison.OrdinalIgnoreCase)) return true;
                if (t.Equals(activeProfile, StringComparison.OrdinalIgnoreCase)) return true;
            }
            return false;
        }

        public static WebNetStatus ParseCheckOutput(string output, int port)
        {
            var st = new WebNetStatus { Checked = true, Port = port, CheckedAt = DateTime.Now.ToString("HH:mm:ss") };
            string aclBuf = "";
            bool inAcl = false;
            string[] lines = (output ?? "").Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
            foreach (string raw in lines)
            {
                string line = raw.Trim();
                if (line == "---ACL---") { inAcl = true; continue; }
                if (line == "---ENDACL---") { inAcl = false; continue; }
                if (inAcl) { aclBuf += raw + "\n"; continue; }
                if (line.StartsWith("NET="))
                {
                    string v = line.Substring(4).Trim();
                    if (v.Length > 0) st.NetworkProfile = v;
                }
                else if (line.StartsWith("FW_ERROR=")) { st.Checked = false; st.Summary = "the firewall could not be read: " + line.Substring(9).Trim(); return st; }
                else if (line.StartsWith("FW_EXISTS=")) st.FirewallExists = line.Substring(10).Trim().Equals("True", StringComparison.OrdinalIgnoreCase);
                else if (line.StartsWith("FW_ENABLED=")) st.FirewallEnabled = line.Substring(11).Trim().Equals("True", StringComparison.OrdinalIgnoreCase);
                else if (line.StartsWith("FW_PORT="))
                {
                    string v = line.Substring(8).Trim();
                    st.FirewallPortOk = v == port.ToString(CultureInfo.InvariantCulture) || v.Split(',').Any(p => p.Trim() == port.ToString(CultureInfo.InvariantCulture));
                }
                else if (line.StartsWith("FW_PROFILES=")) st.FirewallProfiles = line.Substring(12).Trim();
                else if (line.StartsWith("FW_REMOTE=")) st.FirewallRemote = line.Substring(10).Trim();
            }

            bool aclOk; string aclUser;
            ParseUrlAcl(aclBuf, port, out aclOk, out aclUser);
            st.UrlAclOk = aclOk;
            st.UrlAclUser = aclUser;
            st.PublicNetwork = st.NetworkProfile.IndexOf("Public", StringComparison.OrdinalIgnoreCase) >= 0;
            st.ProfileCovered = st.FirewallExists && ProfileMatches(st.FirewallProfiles, st.NetworkProfile);

            if (!st.UrlAclOk) st.Issues.Add("missing URL ACL for http://+:" + port + "/");
            if (!st.FirewallExists) st.Issues.Add("missing firewall rule '" + RuleName + "' (TCP " + port + ")");
            else
            {
                if (!st.FirewallEnabled) st.Issues.Add("firewall rule '" + RuleName + "' is disabled");
                if (!st.FirewallPortOk) st.Issues.Add("firewall rule '" + RuleName + "' does not allow TCP " + port);
                if (!st.ProfileCovered)
                    st.Issues.Add("network is " + st.NetworkProfile + " but firewall rule allows " + (st.FirewallProfiles.Length > 0 ? st.FirewallProfiles : "none") + " only");
            }

            st.OkForLan = st.UrlAclOk && st.FirewallExists && st.FirewallEnabled && st.FirewallPortOk && st.ProfileCovered;
            if (st.OkForLan)
                st.Summary = "LAN ready (ACL ok, firewall TCP " + port + " on " + st.FirewallProfiles + "/" + (st.FirewallRemote.Length > 0 ? st.FirewallRemote : "LocalSubnet") + ")";
            else
                st.Summary = string.Join("; ", st.Issues.ToArray());
            return st;
        }

        public static WebNetStatus Check(int port)
        {
            try
            {
                string ps =
                    // the firewall's COM interface: Get-NetFirewallRule is denied without administrator rights, which looked like a missing rule
                    "function N($p) { if ($p -eq 0x7FFFFFFF) { 'Any' } else { (@('Domain','Private','Public') | Where-Object { $p -band @{Domain=1;Private=2;Public=4}[$_] }) -join ',' } }; " +
                    "'---ACL---'; netsh http show urlacl url=http://+:" + port + "/ 2>&1; '---ENDACL---'; " +
                    "try { $c = New-Object -ComObject HNetCfg.FwPolicy2; 'NET=' + (N $c.CurrentProfileTypes); " +
                    "  $r = @($c.Rules | Where-Object { $_.Name -eq '" + RuleName + "' })[0]; " +
                    "  if ($r) { 'FW_EXISTS=True'; 'FW_ENABLED=' + $r.Enabled; 'FW_PORT=' + $r.LocalPorts; 'FW_PROFILES=' + (N $r.Profiles); 'FW_REMOTE=' + $r.RemoteAddresses } " +
                    "  else { 'FW_EXISTS=False' } } catch { 'FW_ERROR=' + $_.Exception.Message }";
                var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe",
                    "-NoProfile -NonInteractive -Command \"" + ps + "\"")
                { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
                using (var p = System.Diagnostics.Process.Start(psi))
                {
                    if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } return new WebNetStatus { Checked = false, Port = port, Summary = "network check timed out" }; }
                    return ParseCheckOutput(p.StandardOutput.ReadToEnd(), port);
                }
            }
            catch (Exception ex)
            {
                return new WebNetStatus { Checked = false, Port = port, Summary = "check failed: " + ex.Message };
            }
        }

        public static bool AddAndVerify(int port, string scriptPath, out WebNetStatus after, out string message)
        {
            after = null;
            message = "";
            if (string.IsNullOrEmpty(scriptPath) || !File.Exists(scriptPath))
            {
                message = "Roomfill.ps1 not found for elevated setup";
                after = Check(port);
                return false;
            }
            try
            {
                string args = "-NoProfile -ExecutionPolicy Bypass -File \"" + scriptPath + "\" setup-companion -Port " + port;
                var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe", args)
                { UseShellExecute = true, Verb = "runas", WindowStyle = System.Diagnostics.ProcessWindowStyle.Normal };
                using (var p = System.Diagnostics.Process.Start(psi))
                {
                    if (p == null) { message = "could not launch elevated setup"; after = Check(port); return false; }
                    if (!p.WaitForExit(30000)) { message = "setup still running (check admin window)"; after = Check(port); return false; }
                    after = Check(port);
                    if (after.OkForLan) { message = "firewall + URL ACL verified: " + after.Summary; return true; }
                    message = "setup finished (code " + p.ExitCode + "), still needs: " + after.Summary;
                    return false;
                }
            }
            catch (Exception ex)
            {
                after = Check(port);
                message = "cancelled or failed: " + ex.Message;
                return false;
            }
        }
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
        public bool Paired;
        public WebNetStatus Net;
    }

    /// <summary>What a paired phone app signs in with, so it needs no new QR code after every start. In the user's own profile.</summary>
    public static class PhoneKey
    {
        public static string File { get { return Path.Combine(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Roomfill"), "phone.key"); } }
        public static bool Valid(string k) { return k != null && Regex.IsMatch(k, "^[0-9a-f]{64}$"); }
        public static string Load(string path)
        {
            try { string k = System.IO.File.ReadAllText(path).Trim(); return Valid(k) ? k : null; } catch { return null; }
        }
        public static string LoadOrCreate(string path)
        {
            string k = Load(path); if (k != null) return k;
            byte[] b = new byte[32]; using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(b);
            k = string.Concat(b.Select(x => x.ToString("x2")).ToArray());
            Directory.CreateDirectory(Path.GetDirectoryName(path)); System.IO.File.WriteAllText(path, k);
            return k;
        }
        public static void Forget(string path) { if (System.IO.File.Exists(path)) System.IO.File.Delete(path); }
    }

    public class WebRouter
    {
        string phoneKey;
        /// <summary>Makes (or reads) the key for POST /api/pair; null = pairing is not offered.</summary>
        public Func<string> NewPhoneKey;
        public bool Paired { get { lock (gate) return phoneKey != null; } }
        public void SetPhoneKey(string k) { lock (gate) phoneKey = PhoneKey.Valid(k) ? k : null; }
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
        RoomProbeController roomProbe;
        AbTestController abTest;

        static readonly string[] AllowedCmds = { "ai", "dsp", "off", "toggle", "surround", "stereo", "output_tv", "night_on", "night_off", "boost_off", "boost_low", "boost_high" };

        public WebRouter(string token)
        {
            if (string.IsNullOrEmpty(token)) throw new ArgumentException("token required");
            Token = token;
        }

        public void AttachSpeakerTest(SpeakerTestController ctrl)
        {
            lock (gate) speakerTest = ctrl;
        }

        public void AttachRoomProbe(RoomProbeController ctrl)
        {
            lock (gate) roomProbe = ctrl;
        }

        public void AttachAbTest(AbTestController ctrl)
        {
            lock (gate) abTest = ctrl;
        }

        /// <summary>Why mode, layout and output may not change now ("" = free).</summary>
        public string TestLock()
        {
            SpeakerTestController st; RoomProbeController rp; AbTestController ab;
            lock (gate) { st = speakerTest; rp = roomProbe; ab = abTest; }
            if (ab != null && ab.Locked) return "blind A/B test is running: stop it first";
            if (rp != null && rp.Locked) return "room check is running: stop it first";
            if (st != null && st.Locked) return "speaker test is running: stop it first";
            return "";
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

        bool Known(string t)
        {
            string k; lock (gate) k = phoneKey;
            return t != null && (ConstantTimeEquals(t, Token) || (k != null && ConstantTimeEquals(t, k)));
        }

        /// <param name="fromQuery">the token to keep as a cookie, when it came in the link</param>
        bool CheckToken(string query, string cookieHeader, string headerToken, out string fromQuery)
        {
            fromQuery = null;
            string qTok = QueryParam(query, "t");
            if (Known(qTok)) { fromQuery = qTok; return true; }
            return Known(CookieValue(cookieHeader, "rf_token")) || (headerToken != null && Known(headerToken.Trim()));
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

        // A seat's name may be in any language; the page leaves quotes and backslashes out.
        static string ParseName(string body)
        {
            var m = Regex.Match(body ?? "", "\"name\"\\s*:\\s*\"([^\"\\\\]*)\"");
            return m.Success ? m.Groups[1].Value : "";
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

        static double? ParseJsonDouble(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(-?\\d+(?:\\.\\d+)?)");
            if (mj.Success) { double v; if (double.TryParse(mj.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v)) return v; }
            return null;
        }

        static bool? ParseJsonBool(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(true|false)", RegexOptions.IgnoreCase);
            if (mj.Success) return mj.Groups[1].Value.Equals("true", StringComparison.OrdinalIgnoreCase);
            return null;
        }

        WebResponse HandleRoomProbe(string method, string p, string query, string body, byte[] rawBody, string setCookie, DateTime now)
        {
            RoomProbeController rp;
            lock (gate) rp = roomProbe;
            if (rp == null)
                return new WebResponse { Status = 503, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"room probe unavailable\"}", SetCookie = setCookie };

            if (method == "GET" && p == "/api/room/state")
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };

            if (method == "POST" && p == "/api/room/stop")
            {
                rp.Abort("phone");
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };
            }

            if (method == "POST" && p == "/api/room/upload")
            {
                if (rawBody == null || rawBody.Length == 0)
                    return new WebResponse { Status = 400, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"empty upload body\"}", SetCookie = setCookie };
                int seat = 0; long offset = 0, total = rawBody.Length;
                int.TryParse(QueryParam(query, "seat") ?? "0", out seat);
                long.TryParse(QueryParam(query, "offset") ?? "0", out offset);
                long.TryParse(QueryParam(query, "total") ?? rawBody.Length.ToString(CultureInfo.InvariantCulture), out total);
                bool done = (QueryParam(query, "done") ?? "0") == "1";
                string err; int code;
                bool ok = rp.HandleUploadChunk(seat, offset, total, done, rawBody, out err, out code);
                if (ok)
                    return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };
                return new WebResponse { Status = code, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + "}", SetCookie = setCookie };
            }

            if (method == "POST" && p == "/api/room/mic")
            {
                bool secure = ParseJsonBool(body, "secure") ?? false;
                bool micOk = ParseJsonBool(body, "micOk") ?? false;
                int sr = ParseJsonInt(body, "sampleRate") ?? 0;
                bool procOff = ParseJsonBool(body, "processingOff") ?? false;
                string badFlags = ParseJsonStr(body, "badFlags") ?? "";
                double rmsDb = ParseJsonDouble(body, "rmsDb") ?? -120.0;
                bool clip = ParseJsonBool(body, "clipping") ?? false;
                rp.UpdateMic(secure, micOk, sr, procOff, badFlags, rmsDb, clip);
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":true}", SetCookie = setCookie };
            }

            if (method == "POST" && p == "/api/room/probe/result")
            {
                double noiseDb = ParseJsonDouble(body, "noiseDb") ?? -120.0;
                double probeDb = ParseJsonDouble(body, "probeDb") ?? -120.0;
                double snrDb = ParseJsonDouble(body, "snrDb") ?? 0.0;
                rp.RecordProbeResult(noiseDb, probeDb, snrDb);
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };
            }

            if (method == "POST" && (p == "/api/room/probe" || p == "/api/room/play" || p == "/api/room/seat" || p == "/api/room/name" || p == "/api/room/remove"))
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                string err = ""; int code = 200; bool ok = true;
                if (p == "/api/room/probe")
                    ok = rp.StartLevelProbe(ParseJsonDouble(body, "levelDb"), "phone", out err, out code);
                else if (p == "/api/room/play")
                {
                    int seat = ParseJsonInt(body, "seat") ?? 1;
                    bool quick = ParseJsonBool(body, "quick") ?? false;
                    ok = rp.StartSeatPlay(seat, quick, "phone", out err, out code, ParseName(body));
                }
                else if (p == "/api/room/seat")
                    ok = rp.UseSeat(ParseJsonInt(body, "seat") ?? -1, "phone", out err, out code);
                else if (p == "/api/room/name") { ok = rp.RenameSeat(ParseJsonInt(body, "seat") ?? 0, ParseName(body), out err); code = ok ? 200 : 404; }
                else if (p == "/api/room/remove") { ok = rp.RemoveSeat(ParseJsonInt(body, "seat") ?? 0, "phone", out err); code = ok ? 200 : 409; }

                string state = RoomProbeJson.ToJson(rp.Snapshot());
                if (ok)
                    return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = state, SetCookie = setCookie };
                return new WebResponse { Status = code, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + ",\"state\":" + state + "}", SetCookie = setCookie };
            }

            return new WebResponse { Status = 404, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"not found\"}", SetCookie = setCookie };
        }

        WebResponse HandleAb(string method, string p, string body, string setCookie, DateTime now)
        {
            const string json = "application/json; charset=utf-8";
            AbTestController ab;
            lock (gate) ab = abTest;
            if (ab == null)
                return new WebResponse { Status = 503, ContentType = json, Body = "{\"ok\":false,\"error\":\"blind A/B test unavailable\"}", SetCookie = setCookie };
            if (method == "GET" && p == "/api/ab/state")
                return new WebResponse { ContentType = json, Body = AbJson.ToJson(ab.Snapshot()), SetCookie = setCookie };
            if (method == "POST" && p == "/api/ab/stop")
            {
                ab.Stop("phone");           // never rate-limited
                return new WebResponse { ContentType = json, Body = AbJson.ToJson(ab.Snapshot()), SetCookie = setCookie };
            }
            if (method == "POST" && (p == "/api/ab/start" || p == "/api/ab/listen" || p == "/api/ab/vote"))
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = json, Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                if (body != null && body.Length > 4096)
                    return new WebResponse { Status = 413, ContentType = json, Body = "{\"ok\":false,\"error\":\"body too large\"}", SetCookie = setCookie };
                string err; int code;
                bool ok = p == "/api/ab/start" ? ab.Start("phone", out err, out code)
                        : p == "/api/ab/listen" ? ab.Listen(ParseJsonStr(body, "side"), "phone", out err, out code)
                        : ab.Vote(ParseJsonStr(body, "pick"), ParseJsonInt(body, "trial"), "phone", out err, out code);
                string state = AbJson.ToJson(ab.Snapshot());
                return ok ? new WebResponse { ContentType = json, Body = state, SetCookie = setCookie }
                          : new WebResponse { Status = code, ContentType = json, Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + ",\"state\":" + state + "}", SetCookie = setCookie };
            }
            return new WebResponse { Status = 404, ContentType = json, Body = "{\"ok\":false,\"error\":\"not found\"}", SetCookie = setCookie };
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
            return HandleBytes(method, path, query, cookieHeader, headerToken, body, null, remoteIp, now);
        }

        public WebResponse HandleBytes(string method, string path, string query, string cookieHeader, string headerToken, string body, byte[] rawBody, string remoteIp, DateTime now)
        {
            string fromQuery;
            if (!CheckToken(query, cookieHeader, headerToken, out fromQuery))
            {
                return new WebResponse
                {
                    Status = 403,
                    ContentType = path.StartsWith("/api/") ? "application/json; charset=utf-8" : "text/plain; charset=utf-8",
                    Body = path.StartsWith("/api/") ? "{\"ok\":false,\"error\":\"forbidden\"}" : "Forbidden: open the URL shown on the Phone page of the Roomfill window.\n"
                };
            }

            string setCookie = fromQuery != null ? "rf_token=" + fromQuery + "; Path=/; HttpOnly; SameSite=Strict" : null;
            TouchClient(remoteIp, now);

            string p = string.IsNullOrEmpty(path) ? "/" : path;
            if (method == "GET" && (p == "/" || p == "/index.html"))
                return new WebResponse { Status = 200, ContentType = "text/html; charset=utf-8", Body = WebPage.Html, SetCookie = setCookie };
            if (method == "GET" && p == "/favicon.ico")
                return new WebResponse { Status = 204, ContentType = "image/x-icon", Body = "", SetCookie = setCookie };
            if (method == "POST" && p == "/api/pair")
            {
                try
                {
                    if (NewPhoneKey == null) throw new InvalidOperationException("pairing is not available");
                    bool first = !Paired; string k = NewPhoneKey(); SetPhoneKey(k);
                    if (first) lock (gate) eventQueue.Enqueue(Tuple.Create("phone app paired (" + remoteIp + ")", Col.Cyan));
                    return new WebResponse { ContentType = "application/json; charset=utf-8", Body = "{\"ok\":true,\"key\":\"" + k + "\"}" };
                }
                catch (Exception ex) { return new WebResponse { Status = 503, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(ex.Message) + "}" }; }
            }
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
                string held = TestLock();
                if (held.Length > 0)
                    return new WebResponse { Status = 409, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(held) + "}", SetCookie = setCookie };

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
            if (p.StartsWith("/api/room/"))
                return HandleRoomProbe(method, p, query, body, rawBody, setCookie, now);
            if (p.StartsWith("/api/ab/"))
                return HandleAb(method, p, body, setCookie, now);
            if (p == "/api/dialogue")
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
                case "night_on": return "night mode on";
                case "night_off": return "night mode off";
                case "boost_off": return "voices: normal";
                case "boost_low": return "voices +3 dB";
                case "boost_high": return "voices +6 dB";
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
            return BuildState(c, d, events, web, null, null);
        }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web, SpeakerTestSnapshot test)
        {
            return BuildState(c, d, events, web, test, null);
        }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web, SpeakerTestSnapshot test, RoomProbeSnapshot room, bool abActive = false)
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

            sb.Append(",\"roomActive\":").Append(room != null && room.Active ? "true" : "false")
              .Append(",\"roomPhase\":").Append(Esc(room != null ? room.Phase : "idle"));
            RoomProbeJson.Seats(sb, room ?? new RoomProbeSnapshot());
            sb.Append(",\"night\":").Append(Num(c.Night)).Append(",\"boost\":").Append(Num(c.Boost)).Append(",\"nightDb\":").Append(Num(live ? shm.NightDb : 0));
            sb.Append(",\"abActive\":").Append(abActive ? "true" : "false");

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
        public WebNetStatus NetStatus { get; private set; }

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
                RefreshNetStatusAsync();
            }
            else if (error.IndexOf("denied", StringComparison.OrdinalIgnoreCase) >= 0 || error.IndexOf("Access", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                string err2;
                if (TryBind("http://localhost:" + Port + "/", out err2))
                {
                    LocalhostOnly = true;
                    Host = "localhost";
                    Url = "http://localhost:" + Port + "/?t=" + Token;
                    Warning = "localhost only (missing URL ACL: [F] fix firewall/ACL)";
                    error = "";
                    RefreshNetStatusAsync();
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
                try { l.TimeoutManager.EntityBody = l.TimeoutManager.DrainEntityBody = TimeSpan.FromSeconds(10); } catch { }      // a stalled phone must not hold a thread for 2 minutes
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

        public void RefreshNetStatusAsync()
        {
            ThreadPool.QueueUserWorkItem(delegate
            {
                var ns = WebNetSetup.Check(Port);
                NetStatus = ns;
                PublicNetwork = ns.PublicNetwork;
            });
        }

        public void SetNetStatus(WebNetStatus ns)
        {
            NetStatus = ns;
            if (ns != null) PublicNetwork = ns.PublicNetwork;
        }

        DateTime nextHost = DateTime.MinValue; int hostBusy;
        /// <summary>The PC's address can change (sleep, another network): the link and the QR code follow.</summary>
        void FollowAddress()
        {
            if (!Running || LocalhostOnly || DateTime.Now < nextHost || Interlocked.Exchange(ref hostBusy, 1) == 1) return;
            nextHost = DateTime.Now.AddSeconds(15);
            ThreadPool.QueueUserWorkItem(delegate
            {
                try { string ip = DetectLanIp(); if (ip != null && ip != Host) { Host = ip; Url = "http://" + ip + ":" + Port + "/?t=" + Token; } }
                finally { Interlocked.Exchange(ref hostBusy, 0); }
            });
        }

        public WebInfo Info()
        {
            FollowAddress();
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
                PublicNetwork = PublicNetwork,
                Paired = Router.Paired,
                Net = NetStatus
            };
        }

        void AcceptLoop()
        {
            while (!stopping)
            {
                HttpListenerContext ctx;
                var l = listener;
                try { ctx = l.GetContext(); }
                catch
                {
                    // one broken connection must not end the server
                    if (stopping || l == null || !l.IsListening) break;
                    Thread.Sleep(50); continue;
                }
                ThreadPool.QueueUserWorkItem(delegate { Serve(ctx); });
            }
        }

        void Serve(HttpListenerContext ctx)
        {
            try
            {
                var req = ctx.Request;
                string absPath = req.Url.AbsolutePath;
                bool isUpload = req.HttpMethod == "POST" && absPath == "/api/room/upload";
                string body = "";
                byte[] rawBody = null;
                if (req.HasEntityBody)
                {
                    long maxBytes = isUpload ? (2 * 1024 * 1024) : 4096;
                    if (req.ContentLength64 > maxBytes)
                    {
                        Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}" });
                        return;
                    }
                    if (isUpload)
                    {
                        using (var ms = new MemoryStream())
                        {
                            byte[] buf = new byte[65536];
                            int read;
                            while ((read = req.InputStream.Read(buf, 0, buf.Length)) > 0)
                            {
                                if (ms.Length + read > maxBytes)
                                {
                                    Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"chunk too large\"}" });
                                    return;
                                }
                                ms.Write(buf, 0, read);
                            }
                            rawBody = ms.ToArray();
                        }
                    }
                    else
                    {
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
                }
                string ip = req.RemoteEndPoint != null ? req.RemoteEndPoint.Address.ToString() : "";
                var res = Router.HandleBytes(
                    req.HttpMethod,
                    absPath,
                    req.Url.Query,
                    req.Headers["Cookie"],
                    req.Headers["X-Roomfill-Token"],
                    body,
                    rawBody,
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
            ".ok .dot{background:var(--green)}.info .dot{background:var(--cyan)}.warn .dot{background:var(--yellow)}.pause .dot{background:var(--yellow)}.halt .dot,.stop .dot{background:var(--red)}" +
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
            ".muted{color:var(--dim);font-size:13px}.hide{display:none!important}" +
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
            ".spk small{display:block;font-weight:500;font-size:11px;color:var(--dim)}.spk.fix{color:var(--cyan)}.spk small.t{color:var(--yellow)}.spk small.d{color:var(--green)}" +
            "input.nm{width:100%;min-height:44px;border-radius:10px;border:1px solid var(--line);background:#0f1318;color:var(--fg);font-family:inherit;font-size:16px;padding:8px 12px;margin:8px 0}" +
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
            "pre.code{background:#0f1318;border:1px solid var(--line);border-radius:8px;padding:10px;overflow-x:auto;font:12px/1.35 ui-monospace,Consolas,monospace;color:var(--fg);margin:8px 0}" +
            ".rtbl{width:100%;border-collapse:collapse;font:12px/1.4 ui-monospace,Consolas,monospace;margin:8px 0}" +
            ".rtbl th,.rtbl td{text-align:right;padding:4px 6px;border-bottom:1px solid #20262e}.rtbl th:first-child,.rtbl td:first-child{text-align:left;color:var(--fg);font-weight:700}.rtbl th{color:var(--dim);font-weight:600}" +
            ".chk{display:flex;align-items:center;gap:6px;font-size:13px;margin:8px 0;color:var(--dim)}" +
            ".stepbox{background:#0f1318;border:1px solid var(--line);border-radius:10px;padding:10px;margin:8px 0}" +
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
            "</nav></header><main><div id='appbar' style='margin-bottom:12px'></div>" +
            "<div id='conn' class='card hide'><div class='head c-red'>Disconnected from RoomfillDash</div><div class='muted'>Retrying automatically. Keep Roomfill open on the PC.</div></div>" +
            "<div id='tban' class='banner hide' onclick=\"openTab('test')\"><span><b>Speaker test running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<div id='rban' class='banner hide' onclick=\"openTab('room')\"><span><b>Room sound probe running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<div id='aban' class='banner hide' onclick=\"openTab('ab')\"><span><b>Blind A/B test running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<section id='t-status'>" +
            "<div class='card'><div class='h'><span>SIGNAL PATH</span><span id='ts'></span></div>" +
            "<div id='head' class='head'>Loading...</div><div id='notes'></div><div id='stages' class='stages'></div></div>" +
            "<div class='card'><div class='h'><span>SEAT</span><span id='s-tag'></span></div><div id='s-body'><div class='muted'>Loading...</div></div><div id='s-msg' class='msg'></div></div>" +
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
            "<div class='card'><div class='h'><span>NIGHT MODE</span><span id='curNight'></span></div>" +
            "<div class='btns'>" +
            "<button id='b-n0' class='btn' onclick=\"send('night_off')\">Off</button>" +
            "<button id='b-n1' class='btn' onclick=\"send('night_on')\">On: tame loud effects</button>" +
            "</div><div class='h' style='margin-top:14px'><span>VOICES</span></div>" +
            "<div class='btns'>" +
            "<button id='b-v0' class='btn wide' onclick=\"send('boost_off')\">Normal</button>" +
            "<button id='b-v1' class='btn' onclick=\"send('boost_low')\">Clearer (+3 dB)</button>" +
            "<button id='b-v2' class='btn' onclick=\"send('boost_high')\">Clearest (+6 dB)</button>" +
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
            "<section id='t-ab' class='hide'><div class='card'><div class='h'><span>BLIND A/B</span><span id='a-tag'></span></div><div id='a-body'><div class='muted'>Loading...</div></div><div id='a-msg' class='msg'></div></div></section>" +
            "<section id='t-room' class='hide'>" +
            "<div class='card'><div class='h'><span>ROOM CHECK (SOUND PROBE)</span><span id='r-tag'></span></div>" +
            "<div id='r-sec' class='hide'></div>" +
            "<div id='r-mic' class='stepbox'></div>" +
            "<div id='r-body'><div class='muted'>Loading room check state...</div></div>" +
            "<div id='r-msg' class='msg'></div></div>" +
            "</section>" +
            "<section id='t-dlg' class='hide'><div class='card'><div class='h'>DIALOGUE</div><p class='muted'>On the PC for now: the Dialogue page of the Roomfill window.</p></div></section>" +
            "</main><script>" +
            "var app=window.RoomfillApp||null,linkTok=(/[?&]t=([0-9a-f]+)/.exec(location.search)||[])[1]||'';" +
            "if(location.search.indexOf('t=')>=0&&history.replaceState)history.replaceState(null,'',location.pathname);" +
            "var $=function(id){return document.getElementById(id)};" +
            "var sevMap={ok:['LIVE','ok'],info:['LIVE','info'],warn:['CHECK','warn'],halt:['HALTED','halt'],pause:['PAUSED','pause'],stop:['STOPPED','stop'],idle:['READY',''],tvoff:['TV OFF','']};" +
            "var curTab='status',testState=null,abState=null,abHtml='',picking=false,lastPickKey='',roomState=null,micCtx=null,micStream=null,micNode=null,micOk=false,micProcOff=false,micBad='',micSr=0,micRmsDb=-120,micClip=false,recActive=false,recChunks=[],recLen=0,roomQuick=false,uploadPct=0,uploadingNow=false;" +
            "function openTab(t){curTab=t;var tabs=document.querySelectorAll('#tabs button');for(var j=0;j<tabs.length;j++)tabs[j].className=tabs[j].getAttribute('data-t')===t?'on':'';var s=document.querySelectorAll('main>section');for(var k=0;k<s.length;k++)s[k].className=s[k].id==='t-'+t?'':'hide';if(t==='test')pollTest();if(t==='ab')pollAb();if(t==='room'){renderMicBox();pollRoom();}updateBanner();}" +
            "var tabs=document.querySelectorAll('#tabs button');for(var i=0;i<tabs.length;i++){tabs[i].onclick=function(){openTab(this.getAttribute('data-t'));};}" +
            "function updateBanner(){var on=testState&&testState.active&&curTab!=='test';$('tban').className=on?'banner':'banner hide';var ron=roomState&&roomState.active&&curTab!=='room';$('rban').className=ron?'banner':'banner hide';$('aban').className=abState&&abState.active&&curTab!=='ab'?'banner':'banner hide';}" +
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
            "$('curMode').textContent=d.mode==='hidden'?'hidden: blind test running':d.mode;$('curLay').textContent='layout '+d.layout;" +
            "$('b-ai').className='btn'+(d.mode==='ai'?' on':'');$('b-ai').disabled=!d.aiInstalled;" +
            "$('b-dsp').className='btn'+(d.mode==='dsp'?' on':'');$('b-off').className='btn'+(d.mode==='off'?' on':'');" +
            "$('b-sur').className='btn'+(d.layout!=='stereo'?' on':'');$('b-ste').className='btn'+(d.layout==='stereo'?' on':'');" +
            "$('b-n0').className='btn'+(!d.night?' on':'');$('b-n1').className='btn'+(d.night?' on':'');$('b-v0').className='btn wide'+(d.boost<0.25?' on':'');$('b-v1').className='btn'+(d.boost>=0.25&&d.boost<0.75?' on':'');$('b-v2').className='btn'+(d.boost>=0.75?' on':'');" +
            "$('curNight').textContent=(d.night||d.boost)&&d.mode==='off'?'waits for the upmix':d.nightDb<-0.5?'holding back '+(-d.nightDb).toFixed(0)+' dB':'';" +
            "renderSeats(d);$('b-tv').disabled=!(d.target&&d.target.active);" +
            "if(d.testActive&&curTab!=='test'){$('tban').className='banner';}else if(!d.testActive){$('tban').className='banner hide';}" +
            "$('aban').className=d.abActive&&curTab!=='ab'?'banner':'banner hide';" +
            "if(d.roomActive&&curTab!=='room'){$('rban').className='banner';}else if(!d.roomActive){$('rban').className='banner hide';}" +
            "}" +
            "function spkNode(name,st){var res='',i;for(i=0;i<(st.results||[]).length;i++)if(st.results[i].expected===name)res=st.results[i].result;var cls='spk';if(st.active&&st.current===name)cls+=' cur'+(st.playing?' play':'');else if(res)cls+=' '+res;return \"<div class='\"+cls+\"'>\"+esc(name)+\"</div>\";}" +
            "function roomHtml(st){var is71=st.layoutCh===8;var h=\"<div class='room'>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('FL',st)+spkNode('C',st)+spkNode('FR',st)+\"</div>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('LFE',st)+\"</div>\";" +
            "if(is71){h+=\"<div class='rrow mid'>\"+spkNode('SL',st)+\"<div class='seat'>YOU</div>\"+spkNode('SR',st)+\"</div>\";h+=\"<div class='rrow'>\"+spkNode('BL',st)+spkNode('BR',st)+\"</div>\";}" +
            "else{h+=\"<div class='rrow'><div class='seat'>YOU</div></div>\";h+=\"<div class='rrow'>\"+spkNode('SL',st)+spkNode('SR',st)+\"</div>\";}" +
            "h+=\"</div>\";return h;}" +
            "function fixNode(n,x){var v=x.fix[n];if(!v)return '';var t=v[0]>-0.05,d=v[1]<0.05;return \"<div class='spk fix'>\"+(n==='LFE'?'SUB':n)+\"<small\"+(t?'':\" class='t'\")+\">\"+(t?'0':v[0].toFixed(1))+\" dB</small><small\"+(d?'':\" class='d'\")+\">\"+(d?'0':'+'+v[1].toFixed(1))+\" ms</small></div>\";}" +
            "function seatMap(x){function r(l){var h='';for(var i=0;i<l.length;i++)h+=l[i]?fixNode(l[i],x):\"<div class='seat'>\"+esc(x.name)+\"</div>\";return \"<div class='rrow'>\"+h+\"</div>\";}var h=\"<div class='room'>\"+r(['FL','C','FR'])+r(['LFE'])+(x.fix.BL?r(['SL','','SR'])+r(['BL','BR']):r([''])+r(['SL','SR']))+\"</div><div class='muted'>\"+esc(x.summary)+\"</div>\";for(var i=0;i<x.notes.length;i++)h+=\"<div class='fix'>\"+esc(x.notes[i])+\"</div>\";return h;}" +
            "var seatHtml='';function renderSeats(d){var l=d.seats||[],a=d.activeSeat,cur=null,h='';$('s-tag').textContent=d.learning?'learning...':'';if(!l.length)h=\"<div class='muted'>No seat measured yet: open the Room check tab.</div>\";" +
            "else{h=\"<div class='btns'><button class='btn\"+(a===0?' on':'')+\"' onclick='useSeat(0)'>Off</button>\";for(var i=0;i<l.length;i++){if(l[i].id===a)cur=l[i];h+=\"<button class='btn\"+(l[i].id===a?' on':'')+\"' onclick='useSeat(\"+l[i].id+\")'\"+(l[i].ok?'':' disabled')+\">\"+esc(l[i].name)+\"</button>\";}h+='</div>';if(a<0)h+=\"<div class='muted' style='margin-top:8px'>Your own room.txt is in use.</div>\";if(cur&&cur.ok)h+=seatMap(cur);}" +
            "if(h!==seatHtml){seatHtml=h;$('s-body').innerHTML=h;}}" +
            "function useSeat(n){$('s-msg').textContent='Switching...';fetch('/api/room/seat',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({seat:n})}).then(function(r){return r.json();}).then(function(j){$('s-msg').textContent=j.ok?'':(j.error||'failed');if(j.seats)renderSeats(j);if(j.phase)renderRoom(j);}).catch(function(){$('s-msg').textContent='Request failed';});}" +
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
            "var tBusy=false;function pollTest(){if(tBusy||document.hidden)return;tBusy=true;fetch('/api/test/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderTest).catch(function(){}).then(function(){tBusy=false;});}" +
            "function abPairs(t,l){if(!l||!l.length)return '';var h=\"<div class='stepbox'><div class='h'><span>\"+t+\"</span></div>\";for(var i=0;i<l.length;i++)h+=\"<div class='ev'><b>\"+esc(l[i].text)+\"</b><br>\"+esc(l[i].verdict)+\"</div>\";return h+'</div>';}" +
            "function abSide(st,x){var on=st.side===x,hd=x==='A'?st.heardA:st.heardB;return \"<button class='btn\"+(on?' on':'')+\"' style='min-height:96px;font-size:22px' onclick=\\\"abPost('listen',{side:'\"+x+\"'})\\\">\"+x+\"<div class='muted'>\"+(on?'playing':hd?'heard':'tap to play')+\"</div></button>\";}" +
            "function renderAb(st){abState=st;updateBanner();$('a-tag').textContent=st.active&&st.phase==='trial'?'TRIAL '+(st.index+1)+' OF '+st.total:(st.phase||'').toUpperCase();var h='';" +
            "if(st.active&&st.phase==='trial'){var rdy=st.heardA&&st.heardB,dis=rdy?'':' disabled';" +
            "h+=\"<div class='bar' style='margin:4px 0 12px'><div class='fill c' style='width:\"+(100*st.index/st.total)+\"%'></div></div>\";" +
            "if(st.note)h+=\"<div class='note' style='margin-bottom:8px'>\"+esc(st.note)+\"</div>\";" +
            "h+=\"<div class='btns'>\"+abSide(st,'A')+abSide(st,'B')+\"</div><div class='tsub' style='margin-top:12px'>\"+(rdy?'Which sounds better to you?':'Listen to both, then vote.')+\"</div>\";" +
            "h+=\"<div class='btns'><button class='btn okbtn'\"+dis+\" onclick=\\\"abVote('A')\\\">Prefer A</button><button class='btn okbtn'\"+dis+\" onclick=\\\"abVote('B')\\\">Prefer B</button><button class='btn wide'\"+dis+\" onclick=\\\"abVote('none')\\\">No difference</button><button class='btn wide stopbtn' onclick=\\\"abPost('stop',{})\\\">Stop the test</button></div>\";}" +
            "else if(st.active){h+=\"<div class='tbig'>\"+(st.phase==='matching'?'Matching loudness...':'Preparing...')+\"</div><div class='tsub'>Keep the sound playing. This takes about 20 seconds.</div><div class='bar' style='margin:8px 0 12px'><div class='fill c' style='width:\"+st.matchPct+\"%'></div></div><div class='btns'><button class='btn wide stopbtn' onclick=\\\"abPost('stop',{})\\\">Stop</button></div>\";}" +
            "else{if(st.error)h+=\"<div class='pf err'>\"+esc(st.error)+\"</div>\";" +
            "if((st.reveal||[]).length){h+=\"<div class='tbig'>\"+(st.phase==='done'?'Finished':'Stopped early')+\"</div><div class='tsub'>\"+esc(st.summary)+\"</div>\"+abPairs('THIS TEST',st.results)+abPairs('ALL TESTS SO FAR',st.allTime)+\"<div class='stepbox'><div class='h'><span>WHAT A AND B WERE</span></div>\";" +
            "for(var i=0;i<st.reveal.length;i++){var v=st.reveal[i];h+=\"<div class='ev'>\"+(i+1)+'. '+(v.pick==='A'?'<b>A '+esc(v.a)+'</b>':'A '+esc(v.a))+' / '+(v.pick==='B'?'<b>B '+esc(v.b)+'</b>':'B '+esc(v.b))+(v.counted?(v.pick==='none'?' (no difference)':''):' (not counted)')+\"</div>\";}h+='</div>';}" +
            "else h+=\"<p class='muted'>Which do you really prefer: the original stereo, the upmix, or the upmix with AI? Play something in stereo; Roomfill makes them equally loud and hides them behind A and B. About 5 minutes.</p>\";" +
            "if(st.preflightOk)h+=\"<div class='pf ok'>Ready: \"+esc(st.app)+\" is playing on the TV.</div>\";else for(var i=0;i<(st.preflightIssues||[]).length;i++)h+=\"<div class='pf err'>- \"+esc(st.preflightIssues[i])+\"</div>\";" +
            "h+=\"<div class='btns' style='margin-top:10px'><button class='btn wide okbtn' onclick=\\\"abPost('start',{})\\\"\"+(st.preflightOk?'':' disabled')+\">Start blind test</button></div>\";}" +
            "if(h!==abHtml){abHtml=h;$('a-body').innerHTML=h;}}" +
            "function abPost(a,d){$('a-msg').textContent='';fetch('/api/ab/'+a,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(d)}).then(function(r){return r.json().then(function(j){if(j.phase)renderAb(j);else if(j.state)renderAb(j.state);if(!j.ok)$('a-msg').textContent=j.error||('Error '+r.status);});}).catch(function(){$('a-msg').textContent='Request failed';});}" +
            "function abVote(p){if(abState)abPost('vote',{pick:p,trial:abState.index});}" +
            "var aBusy=false;function pollAb(){if(aBusy||document.hidden)return;aBusy=true;fetch('/api/ab/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderAb).catch(function(){}).then(function(){aBusy=false;});}" +
            "function appLink(){return linkTok&&!app&&/Android/.test(navigator.userAgent)?\"<a class='btn wide' style='display:block;text-align:center;text-decoration:none' href='roomfill://\"+esc(location.host)+\"/?t=\"+linkTok+\"'>Open in the Roomfill app</a>\":'';}" +
            "$('appbar').innerHTML=appLink();if(!$('appbar').innerHTML)$('appbar').className='hide';" +
            "function look(){return {cache:'no-store',signal:window.AbortSignal&&AbortSignal.timeout?AbortSignal.timeout(4000):undefined};}" +
            "function hasMicApi(){return !!app||!!(window.isSecureContext&&navigator.mediaDevices&&navigator.mediaDevices.getUserMedia);}" +
            "function copyTxt(s){if(navigator.clipboard&&navigator.clipboard.writeText)navigator.clipboard.writeText(s);}" +
            "function renderMicBox(){" +
            "var sec=$('r-sec'),mb=$('r-mic');if(!sec||!mb)return;" +
            "if(!hasMicApi()){sec.className='stepbox';sec.innerHTML=\"<div class='pf err'>Microphone blocked: a browser only gives it to secure pages.</div><div class='muted' style='margin:4px 0'>Use the Roomfill app for Android (scan the code again if the button is missing):</div>\"+appLink()+\"<div class='muted' style='margin:12px 0 4px'>Or, in Chrome, open:</div><div class='mono'>chrome://flags/#unsafely-treat-insecure-origin-as-secure</div><div class='muted' style='margin:4px 0'>Add this origin, set Enabled, and relaunch Chrome:</div><div class='mono' style='color:#4fd1e8'>\"+esc(location.origin)+\"</div><div class='btns' style='margin-top:8px'><button class='btn wide' onclick=\\\"copyTxt('\"+esc(location.origin)+\"')\\\">Copy origin</button></div>\";}" +
            "else{sec.className='hide';}" +
            "var h=\"<div class='h'><span>1. PHONE MICROPHONE</span><span>\"+(micOk?(micProcOff?'RAW READY':'BLOCKED'):'OFF')+\"</span></div>\";" +
            "if(!micOk){h+=\"<div class='muted'>Requests raw mono PCM (48 kHz) with echo cancellation, noise suppression, and AGC disabled.</div><div class='btns' style='margin-top:8px'><button class='btn wide okbtn' onclick='enableMic()'\"+(hasMicApi()?'':' disabled')+\">Enable mic &amp; check</button></div>\";}" +
            "else if(!micProcOff){h+=\"<div class='pf err'>Refused: browser kept audio processing ON: \"+esc(micBad)+\". Disable processing or try Chrome on Android.</div><div class='btns' style='margin-top:8px'><button class='btn wide' onclick='disableMic()'>Release mic</button></div>\";}" +
            "else{h+=meter('mic',micRmsDb,micClip?'r':(micRmsDb>-12?'y':''));h+=\"<div class='pf ok'>Raw mic active (\"+micSr+\" Hz, EC/NS/AGC off)\"+(micClip?' - CLIPPING!':'')+\"</div>\";}" +
            "mb.innerHTML=h;}" +
            "function postMic(){fetch('/api/room/mic',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({secure:hasMicApi(),micOk:micOk,sampleRate:micSr,processingOff:micProcOff,badFlags:micBad,rmsDb:Math.round(micRmsDb*10)/10,clipping:micClip})}).catch(function(){});}" +
            "function disableMic(){if(app)app.micStop();if(micStream){var tr=micStream.getTracks();for(var i=0;i<tr.length;i++)tr[i].stop();micStream=null;}if(micNode){try{micNode.disconnect();}catch(e){}micNode=null;}if(micCtx){try{micCtx.close();}catch(e){}micCtx=null;}micOk=false;micProcOff=false;micBad='';micRmsDb=-120;renderMicBox();postMic();}" +
            "function enableMic(){$('r-msg').textContent='';if(!hasMicApi()){renderMicBox();return;}if(app){app.micStart();return;}navigator.mediaDevices.getUserMedia({audio:{echoCancellation:false,noiseSuppression:false,autoGainControl:false,channelCount:1,sampleRate:48000}}).then(function(stream){" +
            "micStream=stream;var tr=stream.getAudioTracks()[0],ts=tr&&tr.getSettings?tr.getSettings():{};var bad=[];" +
            "if(ts.echoCancellation===true)bad.push('echoCancellation');if(ts.noiseSuppression===true)bad.push('noiseSuppression');if(ts.autoGainControl===true)bad.push('autoGainControl');" +
            "micOk=true;micBad=bad.join(', ');micProcOff=bad.length===0;micSr=ts.sampleRate||48000;" +
            "if(!micProcOff){renderMicBox();postMic();return;}" +
            "var AC=window.AudioContext||window.webkitAudioContext;micCtx=new AC({sampleRate:48000});micSr=micCtx.sampleRate;" +
            "var code=\"class PcmCap extends AudioWorkletProcessor{process(ins){var x=ins[0];if(x&&x[0]&&x[0].length)this.port.postMessage(x[0].slice(0));return true;}}registerProcessor('pcm-cap',PcmCap);\";" +
            "var url=URL.createObjectURL(new Blob([code],{type:'application/javascript'}));" +
            "return micCtx.audioWorklet.addModule(url).then(function(){URL.revokeObjectURL(url);var src=micCtx.createMediaStreamSource(stream);micNode=new AudioWorkletNode(micCtx,'pcm-cap');" +
            "micNode.port.onmessage=function(ev){micFrame(ev.data);};" +
            "src.connect(micNode);renderMicBox();postMic();});" +
            "}).catch(function(e){$('r-msg').textContent='Mic error: '+(e&&e.message?e.message:e);renderMicBox();});}" +
            // the Android app records by itself and calls these three
            "window.rfMicOn=function(sr,raw,why){micOk=true;micSr=sr;micProcOff=!!raw;micBad=why||'';renderMicBox();postMic();};" +
            "window.rfMicPcm=function(b){var s=atob(b),u=new Uint8Array(s.length);for(var i=0;i<s.length;i++)u[i]=s.charCodeAt(i);micFrame(new Float32Array(u.buffer));};" +
            "window.rfMicOff=function(why){var cut=recActive;micOk=false;micProcOff=false;micRmsDb=-120;renderMicBox();postMic();if(cut){stopCap();if(roomState&&roomState.active)roomPost('/api/room/stop',{});}if(why)$('r-msg').textContent=why;};" +
            "function micFrame(a){var sq=0,pk=0;for(var i=0;i<a.length;i++){var v=a[i];sq+=v*v;var av=v<0?-v:v;if(av>pk)pk=av;}var rms=Math.sqrt(sq/Math.max(1,a.length));micRmsDb=rms<=1e-6?-120:20*Math.log(rms)/Math.LN10;micClip=pk>=0.98;if(recActive){recChunks.push(a);recLen+=a.length;}}" +
            "function startCap(){recChunks=[];recLen=0;recActive=true;}" +
            "function stopCap(){recActive=false;var out=new Float32Array(recLen),off=0;for(var i=0;i<recChunks.length;i++){out.set(recChunks[i],off);off+=recChunks[i].length;}recChunks=[];recLen=0;return out;}" +
            "function capRmsDb(arr){if(!arr||!arr.length)return -120;var sq=0;for(var i=0;i<arr.length;i++)sq+=arr[i]*arr[i];var rms=Math.sqrt(sq/arr.length);return rms<=1e-6?-120:20*Math.log(rms)/Math.LN10;}" +
            "function buildWavFloat32(samples,sr){var dataLen=samples.length*4,buf=new ArrayBuffer(44+dataLen),dv=new DataView(buf);" +
            "function ws(o,s){for(var i=0;i<s.length;i++)dv.setUint8(o+i,s.charCodeAt(i));}" +
            "ws(0,'RIFF');dv.setUint32(4,36+dataLen,true);ws(8,'WAVE');ws(12,'fmt ');dv.setUint32(16,16,true);dv.setUint16(20,3,true);dv.setUint16(22,1,true);dv.setUint32(24,sr,true);dv.setUint32(28,sr*4,true);dv.setUint16(32,4,true);dv.setUint16(34,32,true);ws(36,'data');dv.setUint32(40,dataLen,true);" +
            "var f32=new Float32Array(buf,44);f32.set(samples);return new Uint8Array(buf);}" +
            "function uploadWav(seat,bytes){uploadingNow=true;uploadPct=0;var chunk=524288,off=0,total=bytes.length;" +
            "function next(){var end=Math.min(total,off+chunk),done=end>=total?1:0,slice=bytes.slice(off,end);" +
            "return fetch('/api/room/upload?seat='+seat+'&offset='+off+'&total='+total+'&done='+done,{method:'POST',headers:{'Content-Type':'application/octet-stream'},body:slice}).then(function(r){return r.json();}).then(function(j){" +
            "if(!j.ok)throw new Error(j.error||'upload failed');off=end;uploadPct=Math.round(off*100/Math.max(1,total));renderRoom(j);if(done){uploadingNow=false;$('r-msg').textContent='Seat '+seat+' uploaded.';return;}return next();});}" +
            "return next().catch(function(e){uploadingNow=false;$('r-msg').textContent='Upload error: '+e.message;});}" +
            "function bandDb(a,sr,pct){if(!a||!a.length)return -120;var y=Float64Array.from(a);function bq(f,hp){var w=2*Math.PI*f/sr,q=Math.sin(w)/1.41421356,k=Math.cos(w),n=1+q,b1=hp?-(1+k):1-k,b0=Math.abs(b1)/2,x1=0,x2=0,y1=0,y2=0;for(var i=0;i<y.length;i++){var x=y[i],v=(b0*x+b1*x1+b0*x2+2*k*y1-(1-q)*y2)/n;x2=x1;x1=x;y2=y1;y1=v;y[i]=v;}}" +
            "bq(300,1);bq(300,1);bq(8000,0);var w=Math.round(sr/10),r=[];for(var i=w;i+w<=y.length;i+=w){var sq=0;for(var j=i;j<i+w;j++)sq+=y[j]*y[j];r.push(10*Math.log(sq/w+1e-12)/Math.LN10);}if(!r.length)return -120;r.sort(function(p,q){return p-q;});return r[Math.min(r.length-1,Math.floor(r.length*pct))];}" +
            "function runLevelProbe(levelDb){if(!micOk||!micProcOff){$('r-msg').textContent='Enable raw mic first.';return;}" +
            "$('r-msg').textContent='Measuring room noise floor (1 s)...';startCap();" +
            "setTimeout(function(){var noiseArr=stopCap(),nDb=bandDb(noiseArr,micSr,0.5);$('r-msg').textContent='Playing level probe at '+levelDb+' dBFS...';startCap();" +
            "fetch('/api/room/probe',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({levelDb:levelDb})}).then(function(r){return r.json();}).then(function(j){" +
            "if(!j.ok){stopCap();$('r-msg').textContent='Error: '+(j.error||'probe failed');if(j.state)renderRoom(j.state);return;}" +
            "renderRoom(j);setTimeout(function(){var pArr=stopCap(),pDb=bandDb(pArr,micSr,0.8),snr=pDb-nDb;" +
            "fetch('/api/room/probe/result',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({noiseDb:Math.round(nDb*10)/10,probeDb:Math.round(pDb*10)/10,snrDb:Math.round(snr*10)/10})}).then(function(r){return r.json();}).then(function(st){renderRoom(st);if(st.probeResult&&!st.probeResult.ok&&levelDb<-12&&!st.active){runLevelProbe(Math.min(-12,levelDb+6));return;}$('r-msg').textContent=(st.probeResult&&st.probeResult.ok)?'Loud enough. Now start the seat.':'Still too quiet: turn the soundbar up and run the probe again.';}).catch(function(){$('r-msg').textContent='Probe request failed';});},3200);" +
            "}).catch(function(){stopCap();$('r-msg').textContent='Probe request failed';});},1000);}" +
            "function runSeatSweep(seat,name){if(!micOk||!micProcOff){$('r-msg').textContent='Enable raw mic first.';return;}" +
            "$('r-msg').textContent='Starting seat '+seat+' sweep - keep phone still...';startCap();" +
            "fetch('/api/room/play',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({seat:seat,quick:roomQuick,name:clean(name)})}).then(function(r){return r.json();}).then(function(j){" +
            "if(!j.ok){stopCap();$('r-msg').textContent='Error: '+(j.error||'play failed');if(j.state)renderRoom(j.state);return;}" +
            "renderRoom(j);var waitTimer=setInterval(function(){fetch('/api/room/state',look()).then(function(r){return r.json();}).then(function(st){renderRoom(st);" +
            "if(st.phase==='aborted'||st.phase==='error'){clearInterval(waitTimer);stopCap();$('r-msg').textContent='Stopped: '+(st.error||st.phase);return;}" +
            "if(!st.playing&&(st.phase==='uploading'||st.phase==='ready')){clearInterval(waitTimer);$('r-msg').textContent='Capturing decay tail...';setTimeout(function(){var raw=stopCap(),wav=buildWavFloat32(raw,micSr);$('r-msg').textContent='Uploading seat '+seat+' ('+Math.round(wav.length/1024)+' KB)...';uploadWav(seat,wav);},600);}" +
            "});},350);" +
            "}).catch(function(){stopCap();$('r-msg').textContent='Play request failed';});}" +
            "function roomPost(url,payload){$('r-msg').textContent='';fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload||{})}).then(function(r){return r.json();}).then(function(j){if(j&&j.phase)renderRoom(j);else if(j&&j.state)renderRoom(j.state);if(!j.ok)$('r-msg').textContent='Error: '+(j.error||'failed');}).catch(function(){$('r-msg').textContent='Request failed';});}" +
            "function renderRoom(st){roomState=st;updateBanner();$('r-tag').textContent=(st.phase||'idle').toUpperCase();var b=$('r-body'),h='';" +
            "if(st.error)h+=\"<div class='pf err'>\"+esc(st.error)+\"</div>\";" +
            "if(!st.preflightOk){for(var i=0;i<(st.preflightIssues||[]).length;i++)h+=\"<div class='pf err'>- \"+esc(st.preflightIssues[i])+\"</div>\";}" +
            "else{h+=\"<div class='pf ok'>PC ready: \"+st.layoutCh+\" ch (\"+esc(st.mask)+\"), TV default, no active app audio.</div>\";}" +
            "var nextLvl=Math.min(-12,(st.probeLevelDb||-40)+6);" +
            "h+=\"<div class='stepbox'><div class='h'><span>2. LEVEL PROBE</span><span>\"+esc(st.probeLevelDb)+' dBFS'+\"</span></div>\";" +
            "h+=\"<div class='muted'>Put the phone where your head is, screen up, do not hold it.</div>\";" +
            "if(st.probeResult){h+=\"<div class='pf \"+(st.probeResult.ok?'ok':'err')+\"'>Noise \"+st.probeResult.noiseDb.toFixed(1)+\" dB, probe \"+st.probeResult.probeDb.toFixed(1)+\" dB, SNR \"+st.probeResult.snrDb.toFixed(1)+\" dB \"+(st.probeResult.ok?'(loud enough)':'(too quiet)')+\"</div>\";}" +
            "h+=\"<div class='btns' style='margin-top:8px'><button class='btn' onclick='runLevelProbe(\"+(st.probeLevelDb||-40)+\")'\"+((st.preflightOk&&micProcOff&&!st.active)?'':' disabled')+\">Run probe</button>\"+" +
            "\"<button class='btn warnbtn' onclick='runLevelProbe(\"+nextLvl+\")'\"+((st.preflightOk&&micProcOff&&!st.active&&(st.probeLevelDb||-40)<-12)?'':' disabled')+\">Step +6 dB</button></div></div>\";" +
            "h+=\"<div class='stepbox'><div class='h'><span>3. MEASURE A SEAT</span></div>\";" +
            "var can=(st.preflightOk&&micProcOff&&!st.active&&st.probeResult&&(st.probeResult.ok||st.probeLevelDb>=-12))?'':' disabled',sl=st.seats||[];" +
            "if(st.playing){h+=\"<div class='tbig'>Measuring \"+esc(seatName(st))+\" (\"+esc(st.activeChannel)+\")</div><div class='bar' style='margin:8px 0'><div class='fill c' style='width:\"+(st.progressPct||0)+\"%'></div></div><div class='btns'><button class='btn wide stopbtn' onclick=\\\"roomPost('/api/room/stop',{})\\\">Stop</button></div>\";}" +
            "else if(uploadingNow){h+=\"<div class='tsub'>Sending the recording: \"+uploadPct+\"%</div><div class='bar'><div class='fill' style='width:\"+uploadPct+\"%'></div></div>\";}" +
            "else{if(!st.probeResult)h+=\"<div class='muted'>Run the level probe first.</div>\";h+=\"<label class='chk'><input type='checkbox' \"+(roomQuick?'checked ':'')+\"onchange='roomQuick=this.checked'> Quick sweep (~30 s, less exact)</label>\";" +
            "if(sl.length<9)h+=\"<input class='nm' maxlength='16' placeholder='Name of a new seat' value='\"+escA(newSeat)+\"' oninput='newSeat=this.value'><div class='btns'><button class='btn wide okbtn' onclick='runSeatSweep(\"+st.currentSeat+\",newSeat)'\"+can+\">Measure this new seat</button></div>\";}h+='</div>';" +
            "if(sl.length){h+=\"<div class='stepbox'><div class='h'><span>SAVED SEATS</span><span>\"+(st.learning?'learning...':'')+\"</span></div>\";for(var i=0;i<sl.length;i++){var x=sl[i],on=x.id===st.activeSeat;h+=\"<div style='padding:8px 0;border-top:1px solid #20262e'><b>\"+esc(x.name)+\"</b> <span class='\"+(on?'c-green':'muted')+\"'>\"+(on?'in use':esc(x.measured))+\"</span><div class='\"+(x.ok?'muted':'c-red')+\"'>\"+esc(x.ok?x.summary:x.error)+\"</div>\";" +
            "if(editSeat===x.id)h+=\"<input class='nm' maxlength='16' value='\"+escA(editName)+\"' oninput='editName=this.value'><div class='btns'><button class='btn okbtn' onclick='saveName()'>Save name</button><button class='btn' onclick='done();again()'>Cancel</button><button class='btn wide badbtn' onclick='dropSeat()'>Remove from the list</button></div>\";" +
            "else h+=\"<div class='btns' style='margin-top:8px'><button class='btn\"+(on?' on':'')+\"' onclick='useSeat(\"+(on?0:x.id)+\")'\"+(x.ok?'':' disabled')+\">\"+(on?'Turn off':'Use')+\"</button><button class='btn' onclick='editIt(\"+x.id+\")'>Rename</button><button class='btn wide' onclick='runSeatSweep(\"+x.id+\")'\"+can+\">Measure again</button></div>\";h+='</div>';}h+='</div>';}" +
            "if(h!==roomHtml_){var ae=document.activeElement;if(ae&&ae.className==='nm'&&b.contains(ae))return;roomHtml_=h;b.innerHTML=h;}}" +
            "var newSeat='',editSeat=0,editName='',roomHtml_='';function escA(s){return esc(s).replace(/'/g,'&#39;').replace(/\"/g,'&quot;');}function done(){var e=document.activeElement;if(e&&e.blur)e.blur();editSeat=0;}function again(){roomHtml_='';if(roomState)renderRoom(roomState);}" +
            "function seatName(st){for(var i=0;i<st.seats.length;i++)if(st.seats[i].id===st.currentSeat)return st.seats[i].name;return newSeat||('Seat '+st.currentSeat);}" +
            "function editIt(n){editSeat=n;for(var i=0;i<roomState.seats.length;i++)if(roomState.seats[i].id===n)editName=roomState.seats[i].name;again();}" +
            "function clean(s){return String(s||'').replace(/[\"\\\\]/g,'').trim();}function saveName(){var n=editSeat;done();roomPost('/api/room/name',{seat:n,name:clean(editName)});}function dropSeat(){var n=editSeat;done();roomPost('/api/room/remove',{seat:n});}" +
            "var rBusy=false;function pollRoom(){if(rBusy||document.hidden)return;rBusy=true;fetch('/api/room/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderRoom).catch(function(){}).then(function(){rBusy=false;});}" +
            "function send(cmd){$('msg').textContent='Sending '+cmd+'...';fetch('/api/cmd',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({cmd:cmd})}).then(function(r){return r.json().then(function(j){$('msg').textContent=j.ok?('Sent: '+cmd):('Error: '+(j.error||r.status));poll();});}).catch(function(e){$('msg').textContent='Request failed';});}" +
            "var busy=false;function poll(){if(busy||document.hidden)return;busy=true;fetch('/api/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(render).catch(function(){$('conn').className='card';}).then(function(){busy=false;});}" +
            "poll();setInterval(poll,500);setInterval(function(){if(curTab==='test'||(testState&&testState.active))pollTest();if(curTab==='ab'||(abState&&abState.active))pollAb();if(curTab==='room'||(roomState&&roomState.active)){if(micOk&&micProcOff){renderMicBox();postMic();}if(!uploadingNow)pollRoom();}},350);" +
            "document.addEventListener('visibilitychange',function(){if(!document.hidden){poll();if(curTab==='test')pollTest();if(curTab==='ab')pollAb();if(curTab==='room')pollRoom();}});" +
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

            // 8b. the phone app: pair once, then its own key works, also after a restart, until it is forgotten
            string kf = Path.Combine(Path.GetTempPath(), "rfkey" + Guid.NewGuid().ToString("N"), "phone.key");
            try
            {
                Check("pair: not offered -> 503", r.Handle("POST", "/api/pair", "", null, r.Token, "", "10.0.0.20", t0.AddSeconds(2.31)).Status == 503, ref fail);
                r.NewPhoneKey = delegate { return PhoneKey.LoadOrCreate(kf); };
                Check("pair: needs the link's token", r.Handle("POST", "/api/pair", "", null, "x", "", "10.0.0.20", t0.AddSeconds(2.31)).Status == 403 && !System.IO.File.Exists(kf), ref fail);
                res = r.Handle("POST", "/api/pair", "", null, r.Token, "", "10.0.0.20", t0.AddSeconds(2.32));
                string pk = PhoneKey.Load(kf);
                Check("pair: hands out the saved key", res.Status == 200 && pk != null && res.Body.Contains(pk) && r.Paired, ref fail);
                Check("pair: pairing again gives the same key", r.Handle("POST", "/api/pair", "", null, r.Token, "", "10.0.0.20", t0.AddSeconds(2.33)).Body.Contains(pk), ref fail);
                var r2 = new WebRouter("ffffffffffffffffffffffffffffffff"); r2.SetPhoneKey(PhoneKey.Load(kf));
                res = r2.Handle("GET", "/", "?t=" + pk, null, null, "", "10.0.0.20", t0);
                Check("pair: works after a restart and stays in the cookie", res.Status == 200 && res.SetCookie.Contains("rf_token=" + pk) && r2.Handle("GET", "/api/state", "", "rf_token=" + pk, null, "", "10.0.0.20", t0).Status == 200, ref fail);
                PhoneKey.Forget(kf); r2.SetPhoneKey(PhoneKey.Load(kf));
                Check("pair: forgotten -> 403", r2.Handle("GET", "/api/state", "", "rf_token=" + pk, null, "", "10.0.0.20", t0).Status == 403 && !r2.Paired, ref fail);
                r.NewPhoneKey = null; r.SetPhoneKey(null);
            }
            finally { try { Directory.Delete(Path.GetDirectoryName(kf), true); } catch { } }

            // 9. Placeholder routes -> 501 (behind auth); unattached /api/test/* & /api/room/* -> 503 / 403
            res = r.Handle("GET", "/api/dialogue", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: hidden banners stay hidden", WebPage.Html.Contains(".hide{display:none!important}"), ref fail);
            Check("web: placeholder /api/dialogue -> 501", res.Status == 501, ref fail);
            res = r.Handle("POST", "/api/test/start", "", null, null, "{}", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: /api/test/start without token -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/test/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: unattached /api/test/state -> 503", res.Status == 503, ref fail);
            res = r.Handle("GET", "/api/room/state", "", null, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: /api/room/state without token -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/room/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: unattached /api/room/state -> 503", res.Status == 503, ref fail);

            // 9c. Attached room probe endpoints
            var rpTv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = true };
            var rpAu = new Snap { Default = rpTv, Target = rpTv, TargetCount = 1 };
            var rpCtx = new Ctx { Au = rpAu, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "off" };
            var rpCtrl = new RoomProbeController(delegate { return rpCtx; }, delegate(string m) { return true; }, null, new NullSpeakerPlayer(), "", delegate { return ""; });
            r.AttachRoomProbe(rpCtrl);
            res = r.Handle("GET", "/api/room/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.45));
            Check("web: /api/room/state returns idle json", res.Status == 200 && res.Body.Contains("\"phase\":\"idle\"") && res.Body.Contains("\"preflightOk\":true"), ref fail);
            res = r.Handle("POST", "/api/room/mic", "", "rf_token=" + r.Token, null, "{\"secure\":true,\"micOk\":true,\"sampleRate\":48000,\"processingOff\":true,\"rmsDb\":-48.5,\"clipping\":false}", "10.0.0.20", t0.AddSeconds(2.46));
            Check("web: /api/room/mic accepts status", res.Status == 200 && rpCtrl.Snapshot().Mic.ProcessingOff, ref fail);
            res = r.Handle("POST", "/api/room/stop", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(2.47));
            Check("web: /api/room/stop responds 200", res.Status == 200, ref fail);
            r.AttachRoomProbe(null);

            // 9d. WebNetSetup parser & evaluator checks
            var nsOk = WebNetSetup.ParseCheckOutput("NET=Private\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Private\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: Private + ACL + rule -> OkForLan", nsOk.OkForLan && nsOk.UrlAclOk && nsOk.ProfileCovered, ref fail);
            var nsPubBlocked = WebNetSetup.ParseCheckOutput("NET=Public\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Private\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: Public + Private-only rule -> blocked", !nsPubBlocked.OkForLan && nsPubBlocked.PublicNetwork && !nsPubBlocked.ProfileCovered, ref fail);
            var nsPubOk = WebNetSetup.ParseCheckOutput("NET=Public\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Private,Public\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: Public + Private,Public rule -> OkForLan", nsPubOk.OkForLan && nsPubOk.ProfileCovered, ref fail);
            var nsMissing = WebNetSetup.ParseCheckOutput("NET=Private\n---ACL---\nURL Reservations:\n---ENDACL---\nFW_EXISTS=False\n", 47621);
            Check("net: missing ACL + rule -> issues listed", !nsMissing.OkForLan && !nsMissing.UrlAclOk && !nsMissing.FirewallExists && nsMissing.Issues.Count == 2, ref fail);
            var nsAny = WebNetSetup.ParseCheckOutput("---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nNET=Private,Public\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Any\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: two networks, rule for any -> OkForLan", nsAny.OkForLan, ref fail);
            Check("net: two networks, rule for one -> not covered", !WebNetSetup.ProfileMatches("Private", "Private,Public") && WebNetSetup.ProfileMatches("Private,Public", "Private,Public"), ref fail);
            var nsDenied = WebNetSetup.ParseCheckOutput("---ACL---\n---ENDACL---\nFW_ERROR=Access is denied\n", 47621);
            Check("net: an unreadable firewall is unknown, not missing", !nsDenied.Checked && nsDenied.Issues.Count == 0 && nsDenied.Summary.Contains("denied"), ref fail);
            var nsLive = WebNetSetup.Check(47621);
            Check("net: this PC's firewall can be read (" + nsLive.NetworkProfile + ")", nsLive.Checked, ref fail);
            var nsWrongPort = WebNetSetup.ParseCheckOutput("NET=Private\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=12345\nFW_PROFILES=Private\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: wrong port -> blocked", !nsWrongPort.OkForLan && !nsWrongPort.FirewallPortOk, ref fail);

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
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"dsp\"}", "10.0.0.20", t0.AddSeconds(3.1));
            Check("web: mode change during a test -> 409", res.Status == 409 && r.DequeueCommand() == null, ref fail);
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

            while (r.DequeueCommand() != null) { }
            int fine = 0; foreach (string nc in new[] { "night_on", "night_off", "boost_off", "boost_low", "boost_high" }) { res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"" + nc + "\"}", "10.0.0.20", t0.AddSeconds(100 + 2 * fine)); var nq = r.DequeueCommand(); if (res.Status == 200 && nq != null && nq.Item1 == nc) fine++; }
            Check("web: night mode and voices commands queued", fine == 5, ref fail);

            // 12. JSON escape & state serialization
            string esc = Json.Esc("a\"b\\c\nd");
            Check("web: json escape", esc == "\"a\\\"b\\\\c\\nd\"", ref fail);
            var c = new Ctx { K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai", Layout = "auto", Version = "0.3.0", AiInstalled = true };
            var d = Dashboard.Diagnose(c);
            string j = Json.BuildState(c, d, new List<Tuple<string, string, Col>>(), new WebInfo { Running = true, ConnectedPhones = 1 });
            Check("web: state json well-formed fields", j.Contains("\"ok\":true") && j.Contains("\"mode\":\"ai\"") && j.Contains("\"stages\":[") && j.Contains("\"connectedPhones\":1") && j.Contains("\"night\":0,\"boost\":0,\"nightDb\":0"), ref fail);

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
