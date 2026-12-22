// SpeakerTest.cs: per-channel speaker test sequencer, pink noise generator, waveOut player,
// preflight safety checks, and report analyzer (backlog R4).
// Pure C# 5 / .NET Framework 4; pure ASCII; no external dependencies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class SpeakerChannel
    {
        public string Name;
        public string Label;
        public int Slot;

        public SpeakerChannel(string name, string label, int slot)
        {
            Name = name;
            Label = label;
            Slot = slot;
        }
    }

    public class SpeakerAnswer
    {
        public string Expected = "";
        public string Result = "";   // ok | wrong | silent
        public string HeardAt = "";  // channel name when wrong
        public string By = "";       // tui | phone
        public string At = "";
    }

    public class SpeakerPreflight
    {
        public bool Ok;
        public int LayoutCh;
        public string FormatText = "";
        public string CurrentMode = "off";
        public bool TvActive;
        public bool TvIsDefault;
        public string ActiveApps = "";
        public List<string> Issues = new List<string>();
    }

    public class SpeakerAnalysis
    {
        public int OkCount;
        public int WrongCount;
        public int SilentCount;
        public int Total;
        public string Summary = "";
        public List<string> Fixes = new List<string>();
    }

    public class SpeakerTestSnapshot
    {
        public string Phase = "idle"; // idle | starting | playing | waiting | done | aborted | error
        public int LayoutCh = 6;
        public string MaskHex = "0x60F";
        public int Index;
        public int Total;
        public string Current = "";
        public string CurrentLabel = "";
        public string PrevMode = "off";
        public bool Playing;
        public bool Active { get { return Phase == "starting" || Phase == "playing" || Phase == "waiting"; } }
        public int Seq;
        public string LastBy = "";
        public string Error = "";
        public string Summary = "";
        public string ReportPath = "";
        public bool ModeRestored;
        public bool PreflightOk;
        public List<string> PreflightIssues = new List<string>();
        public List<SpeakerChannel> Channels = new List<SpeakerChannel>();
        public List<SpeakerAnswer> Results = new List<SpeakerAnswer>();
        public List<string> Fixes = new List<string>();
    }

    public interface ISpeakerPlayer
    {
        /// <summary>Plays a 6/8-ch interleaved 16-bit PCM buffer. Returns false with error on failure or cancellation.</summary>
        bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error);
        void Stop();
    }

    public static class TestSignal
    {
        public const int SampleRate = 48000;
        public const double ToneSeconds = 2.0;
        public const double GapSeconds = 0.5;
        public const double TargetRmsDb = -30.0;
        public static readonly double TargetRms = Math.Pow(10.0, TargetRmsDb / 20.0);

        public static uint MaskFor(int channels) { return channels == 8 ? 0x63Fu : 0x60Fu; }

        public static SpeakerChannel[] OrderFor(int channels)
        {
            if (channels == 8)
            {
                // WAVE_FORMAT_EXTENSIBLE 0x63F order: FL(0), FR(1), C(2), LFE(3), BL(4), BR(5), SL(6), SR(7)
                return new[]
                {
                    new SpeakerChannel("FL", "Front Left", 0),
                    new SpeakerChannel("C", "Center", 2),
                    new SpeakerChannel("FR", "Front Right", 1),
                    new SpeakerChannel("SR", "Side Right", 7),
                    new SpeakerChannel("BR", "Back Right", 5),
                    new SpeakerChannel("BL", "Back Left", 4),
                    new SpeakerChannel("SL", "Side Left", 6),
                    new SpeakerChannel("LFE", "Subwoofer (LFE)", 3)
                };
            }
            // WAVE_FORMAT_EXTENSIBLE 0x60F order: FL(0), FR(1), C(2), LFE(3), SL(4), SR(5)
            return new[]
            {
                new SpeakerChannel("FL", "Front Left", 0),
                new SpeakerChannel("C", "Center", 2),
                new SpeakerChannel("FR", "Front Right", 1),
                new SpeakerChannel("SR", "Surround Right", 5),
                new SpeakerChannel("SL", "Surround Left", 4),
                new SpeakerChannel("LFE", "Subwoofer (LFE)", 3)
            };
        }

        public static int DetectLayoutCh(Ctx c)
        {
            if (c == null) return 0;
            string fmt = c.K != null ? (c.K.Format ?? "") : "";
            if (Regex.IsMatch(fmt, @"(7\.1|8ch|0x63F)", RegexOptions.IgnoreCase)) return 8;
            if (Regex.IsMatch(fmt, @"(5\.1|6ch|0x60F|0x3F)", RegexOptions.IgnoreCase)) return 6;
            if (Regex.IsMatch(fmt, @"(2ch|stereo|0x3\b)", RegexOptions.IgnoreCase)) return 2;
            if (c.Shm != null && c.Shm.PluginFresh && (c.Shm.Channels == 6 || c.Shm.Channels == 8)) return c.Shm.Channels;
            return 0;
        }

        public static SpeakerPreflight EvaluatePreflight(Ctx c)
        {
            var pf = new SpeakerPreflight();
            if (c == null)
            {
                pf.Issues.Add("dashboard state unavailable");
                return pf;
            }
            pf.CurrentMode = c.Mode ?? "off";
            pf.FormatText = c.K != null ? (c.K.Format ?? "") : "";
            pf.LayoutCh = DetectLayoutCh(c);
            var au = c.Au;
            Endpoint tgt = au != null ? au.Target : null;
            Endpoint def = au != null ? au.Default : null;
            pf.TvActive = tgt != null && tgt.Active;
            pf.TvIsDefault = pf.TvActive && def != null && def.Id == tgt.Id;

            if (!pf.TvActive)
                pf.Issues.Add("TV / soundbar is off or unplugged");
            else if (!pf.TvIsDefault)
                pf.Issues.Add("TV is not the default Windows output (currently \"" + (def != null ? def.Name : "none") + "\")");

            if (pf.LayoutCh != 6 && pf.LayoutCh != 8)
            {
                if (pf.LayoutCh == 2)
                    pf.Issues.Add("layout is stereo (" + pf.FormatText + "): switch to 5.1/7.1 first");
                else
                    pf.Issues.Add("could not confirm 5.1/7.1 layout (" + (pf.FormatText.Length > 0 ? pf.FormatText : "unknown") + ")");
            }

            if (au != null)
            {
                var playing = au.Sessions
                    .Where(s => s.Active && s.Process != "system sounds")
                    .Select(s => s.Process)
                    .Distinct()
                    .ToList();
                if (playing.Count > 0)
                {
                    pf.ActiveApps = string.Join(", ", playing.ToArray());
                    pf.Issues.Add("another app is playing audio (" + pf.ActiveApps + "): pause it first");
                }
            }

            pf.Ok = pf.Issues.Count == 0;
            return pf;
        }

        // Biquad coefficients (RBJ cookbook, Q = 1/sqrt(2) Butterworth)
        struct Biquad
        {
            double b0, b1, b2, a1, a2, z1, z2;
            public static Biquad HighPass(double fc, double sr)
            {
                double w = 2.0 * Math.PI * fc / sr;
                double cs = Math.Cos(w);
                double sn = Math.Sin(w);
                double alpha = sn / Math.Sqrt(2.0);
                double a0 = 1.0 + alpha;
                return new Biquad
                {
                    b0 = ((1.0 + cs) * 0.5) / a0,
                    b1 = (-(1.0 + cs)) / a0,
                    b2 = ((1.0 + cs) * 0.5) / a0,
                    a1 = (-2.0 * cs) / a0,
                    a2 = (1.0 - alpha) / a0
                };
            }
            public static Biquad LowPass(double fc, double sr)
            {
                double w = 2.0 * Math.PI * fc / sr;
                double cs = Math.Cos(w);
                double sn = Math.Sin(w);
                double alpha = sn / Math.Sqrt(2.0);
                double a0 = 1.0 + alpha;
                return new Biquad
                {
                    b0 = ((1.0 - cs) * 0.5) / a0,
                    b1 = (1.0 - cs) / a0,
                    b2 = ((1.0 - cs) * 0.5) / a0,
                    a1 = (-2.0 * cs) / a0,
                    a2 = (1.0 - alpha) / a0
                };
            }
            public double Process(double x)
            {
                double y = b0 * x + z1;
                z1 = b1 * x - a1 * y + z2;
                z2 = b2 * x - a2 * y;
                return y;
            }
        }

        public static double[] GenerateMono(bool isLfe, int frames, int seed)
        {
            var rng = new Random(seed);
            var sig = new double[frames];
            // Paul Kellet's refined pink noise filter (accurate within +/-0.05 dB above ~10 Hz)
            double b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0;
            var hp = Biquad.HighPass(30.0, SampleRate);
            var lp1 = Biquad.LowPass(120.0, SampleRate);
            var lp2 = Biquad.LowPass(120.0, SampleRate);
            // Warm up filters so transient settles before frame 0
            int warmup = isLfe ? 4800 : 1200;
            for (int i = -warmup; i < frames; i++)
            {
                // Box-Muller-free uniform sum approximation (~Gaussian, fast, deterministic)
                double white = (rng.NextDouble() + rng.NextDouble() + rng.NextDouble() - 1.5) * 1.1547;
                b0 = 0.99886 * b0 + white * 0.0555179;
                b1 = 0.99332 * b1 + white * 0.0750759;
                b2 = 0.96900 * b2 + white * 0.1538520;
                b3 = 0.86650 * b3 + white * 0.3104856;
                b4 = 0.55000 * b4 + white * 0.5329522;
                b5 = -0.7616 * b5 - white * 0.0168980;
                double pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362;
                b6 = white * 0.115926;
                double y = hp.Process(pink);
                if (isLfe) y = lp2.Process(lp1.Process(y));
                if (i >= 0) sig[i] = y;
            }

            // Normalize exact RMS to -30 dBFS
            double sumSq = 0;
            for (int i = 0; i < frames; i++) sumSq += sig[i] * sig[i];
            double rms = Math.Sqrt(sumSq / Math.Max(1, frames));
            double gain = rms > 1e-12 ? TargetRms / rms : 0.0;

            int fade = Math.Min(frames / 4, (int)(0.02 * SampleRate));
            for (int i = 0; i < frames; i++)
            {
                double env = 1.0;
                if (i < fade) env = 0.5 * (1.0 - Math.Cos(Math.PI * i / fade));
                else if (i >= frames - fade) env = 0.5 * (1.0 - Math.Cos(Math.PI * (frames - 1 - i) / fade));
                double v = sig[i] * gain * env;
                if (v > 0.95) v = 0.95;
                else if (v < -0.95) v = -0.95;
                sig[i] = v;
            }
            return sig;
        }

        public static byte[] BuildChannelPcm16(int channels, int targetSlot, bool isLfe, int seed)
        {
            int toneFrames = (int)Math.Round(ToneSeconds * SampleRate);
            int gapFrames = (int)Math.Round(GapSeconds * SampleRate);
            int totalFrames = toneFrames + gapFrames;
            double[] mono = GenerateMono(isLfe, toneFrames, seed);
            byte[] pcm = new byte[totalFrames * channels * 2];
            for (int i = 0; i < toneFrames; i++)
            {
                short sample = (short)Math.Round(mono[i] * 32767.0);
                int off = (i * channels + targetSlot) * 2;
                pcm[off] = (byte)(sample & 0xFF);
                pcm[off + 1] = (byte)((sample >> 8) & 0xFF);
            }
            return pcm;
        }

        public static double ChannelRmsDb(byte[] pcm, int channels, int slot, int startFrame, int frameCount)
        {
            double sumSq = 0;
            for (int i = 0; i < frameCount; i++)
            {
                int off = ((startFrame + i) * channels + slot) * 2;
                short s = (short)(pcm[off] | (pcm[off + 1] << 8));
                double v = s / 32767.0;
                sumSq += v * v;
            }
            double rms = Math.Sqrt(sumSq / Math.Max(1, frameCount));
            return rms <= 1e-9 ? -180.0 : 20.0 * Math.Log10(rms);
        }

        public static SpeakerAnalysis Analyze(List<SpeakerChannel> channels, List<SpeakerAnswer> results)
        {
            var a = new SpeakerAnalysis();
            a.Total = channels != null ? channels.Count : 0;
            if (results == null) results = new List<SpeakerAnswer>();

            var wrongNotes = new List<string>();
            var silentList = new List<string>();
            var wrongMap = new Dictionary<string, string>();

            foreach (var r in results)
            {
                if (r.Result == "ok") a.OkCount++;
                else if (r.Result == "wrong")
                {
                    a.WrongCount++;
                    wrongNotes.Add(r.Expected + " heard at " + r.HeardAt);
                    wrongMap[r.Expected] = r.HeardAt;
                }
                else if (r.Result == "silent")
                {
                    a.SilentCount++;
                    silentList.Add(r.Expected);
                }
            }

            if (results.Count == 0)
            {
                a.Summary = "speaker test: no answers recorded";
                return a;
            }

            var parts = new List<string>();
            parts.Add(a.OkCount + "/" + a.Total + " ok");
            parts.AddRange(wrongNotes);
            if (silentList.Count > 0) parts.Add("silent: " + string.Join(", ", silentList.ToArray()));
            a.Summary = "speaker test: " + string.Join(", ", parts.ToArray());

            // Detect direct swaps
            var reportedSwaps = new HashSet<string>();
            foreach (var kv in wrongMap)
            {
                string back;
                if (wrongMap.TryGetValue(kv.Value, out back) && back == kv.Key)
                {
                    string pair = string.CompareOrdinal(kv.Key, kv.Value) < 0 ? kv.Key + "/" + kv.Value : kv.Value + "/" + kv.Key;
                    if (reportedSwaps.Add(pair))
                        a.Fixes.Add("swap detected (" + pair + "): check the soundbar's rear pairing / L-R placement and Windows speaker layout (0x60F vs 0x3F).");
                }
            }

            bool rearWrong = wrongMap.Keys.Any(k => k == "SL" || k == "SR" || k == "BL" || k == "BR");
            if (rearWrong && reportedSwaps.Count == 0)
                a.Fixes.Add("rear misrouted: check the bar's Surround setting (On vs Dual), rear pairing, and Windows channel mask (0x60F / 0x63F).");

            bool frontWrong = wrongMap.Keys.Any(k => k == "FL" || k == "FR" || k == "C" || k == "LFE");
            if (frontWrong && reportedSwaps.Count == 0)
                a.Fixes.Add("front/center/sub misrouted: check Windows speaker layout, HDMI/eARC negotiation, and ensure Roomfill was off.");

            if (silentList.Any(s => s == "SL" || s == "SR" || s == "BL" || s == "BR"))
                a.Fixes.Add("silent rear(s): rears may be asleep, unplugged, or not paired. Note: Windows' built-in Speaker test isn't trustworthy here.");

            if (silentList.Contains("LFE"))
                a.Fixes.Add("silent LFE (30-120 Hz): check subwoofer pairing, power, and volume/crossover.");

            if (silentList.Any(s => s == "FL" || s == "FR" || s == "C"))
                a.Fixes.Add("silent front/center: check soundbar power, active input, mute state, and volume.");

            if (a.OkCount == a.Total && a.WrongCount == 0 && a.SilentCount == 0)
                a.Fixes.Add("all channels verified in the right location.");

            return a;
        }
    }

    public sealed class WaveOutPlayer : ISpeakerPlayer
    {
        const int CALLBACK_NULL = 0;
        const int WAVE_FORMAT_EXTENSIBLE = 0xFFFE;
        const int WHDR_DONE = 1;
        const int ChunkFrames = 2400; // 50 ms at 48 kHz
        const int NumBuffers = 3;

        static readonly Guid SubtypePcm = new Guid("00000001-0000-0010-8000-00aa00389b71");

        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        public struct WAVEFORMATEXTENSIBLE
        {
            public ushort wFormatTag;
            public ushort nChannels;
            public uint nSamplesPerSec;
            public uint nAvgBytesPerSec;
            public ushort nBlockAlign;
            public ushort wBitsPerSample;
            public ushort cbSize;
            public ushort wValidBitsPerSample;
            public uint dwChannelMask;
            public Guid SubFormat;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct WAVEHDR
        {
            public IntPtr lpData;
            public uint dwBufferLength;
            public uint dwBytesRecorded;
            public IntPtr dwUser;
            public uint dwFlags;
            public uint dwLoops;
            public IntPtr lpNext;
            public IntPtr reserved;
        }

        [DllImport("winmm.dll")] static extern uint waveOutGetNumDevs();
        [DllImport("winmm.dll")] static extern int waveOutMessage(IntPtr dev, int msg, IntPtr p1, IntPtr p2);
        [DllImport("winmm.dll")] static extern int waveOutOpen(out IntPtr hwo, uint devId, ref WAVEFORMATEXTENSIBLE fmt, IntPtr cb, IntPtr inst, int flags);
        [DllImport("winmm.dll")] static extern int waveOutPrepareHeader(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutWrite(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutUnprepareHeader(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutReset(IntPtr hwo);
        [DllImport("winmm.dll")] static extern int waveOutClose(IntPtr hwo);

        volatile bool stopRequested;
        readonly ManualResetEvent stopEvent = new ManualResetEvent(false);

        readonly Func<string> endpoint;
        /// <summary>endpoint: id of the output to play to. Test sounds are bound to it: the "default device" would
        /// carry them over to headphones that connect halfway.</summary>
        public WaveOutPlayer(Func<string> endpoint) { this.endpoint = endpoint; }

        /// <summary>waveOut's number for a Core Audio endpoint, -1 if it isn't there (any more).</summary>
        public static int FindDevice(string id)
        {
            if (string.IsNullOrEmpty(id)) return -1;
            uint n = waveOutGetNumDevs();
            IntPtr len = Marshal.AllocHGlobal(8);
            try
            {
                for (int i = 0; i < n; i++)
                {
                    Marshal.WriteInt64(len, 0);
                    if (waveOutMessage((IntPtr)i, 0x812, len, IntPtr.Zero) != 0) continue;       // DRV_QUERYFUNCTIONINSTANCEIDSIZE
                    int bytes = Marshal.ReadInt32(len); if (bytes <= 2 || bytes > 4096) continue;
                    IntPtr s = Marshal.AllocHGlobal(bytes + 2);
                    try
                    {
                        if (waveOutMessage((IntPtr)i, 0x811, s, (IntPtr)bytes) != 0) continue;   // DRV_QUERYFUNCTIONINSTANCEID
                        Marshal.WriteInt16(s, bytes, 0);
                        if (string.Equals(Marshal.PtrToStringUni(s), id, StringComparison.OrdinalIgnoreCase)) return i;
                    }
                    finally { Marshal.FreeHGlobal(s); }
                }
            }
            finally { Marshal.FreeHGlobal(len); }
            return -1;
        }

        public static WAVEFORMATEXTENSIBLE MakeFormat(int channels, int sampleRate, uint channelMask)
        {
            ushort blockAlign = (ushort)(channels * 2);
            return new WAVEFORMATEXTENSIBLE
            {
                wFormatTag = WAVE_FORMAT_EXTENSIBLE,
                nChannels = (ushort)channels,
                nSamplesPerSec = (uint)sampleRate,
                nAvgBytesPerSec = (uint)(sampleRate * blockAlign),
                nBlockAlign = blockAlign,
                wBitsPerSample = 16,
                cbSize = 22,
                wValidBitsPerSample = 16,
                dwChannelMask = channelMask,
                SubFormat = SubtypePcm
            };
        }

        public void Stop()
        {
            stopRequested = true;
            try { stopEvent.Set(); } catch { }
        }

        public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
        {
            cancelled = false;
            error = "";
            stopRequested = false;
            stopEvent.Reset();

            var fmt = MakeFormat(channels, sampleRate, channelMask);
            IntPtr hwo;
            string id = null; try { id = endpoint == null ? null : endpoint(); } catch { }
            int dev = FindDevice(id);
            if (dev < 0) { error = "the TV output is gone: is the TV / soundbar on?"; return false; }
            int mmr = waveOutOpen(out hwo, (uint)dev, ref fmt, IntPtr.Zero, IntPtr.Zero, CALLBACK_NULL);
            if (mmr != 0)
            {
                error = "waveOutOpen failed (code " + mmr + ")";
                return false;
            }

            int frameBytes = channels * 2;
            int chunkBytes = ChunkFrames * frameBytes;
            int hdrSize = Marshal.SizeOf(typeof(WAVEHDR));
            IntPtr[] hdrPtrs = new IntPtr[NumBuffers];
            GCHandle[] dataPins = new GCHandle[NumBuffers];
            byte[][] dataBufs = new byte[NumBuffers][];
            bool[] prepared = new bool[NumBuffers];
            bool[] inFlight = new bool[NumBuffers];

            try
            {
                for (int i = 0; i < NumBuffers; i++)
                {
                    hdrPtrs[i] = Marshal.AllocHGlobal(hdrSize);
                    dataBufs[i] = new byte[chunkBytes];
                    dataPins[i] = GCHandle.Alloc(dataBufs[i], GCHandleType.Pinned);
                }

                int pos = 0;
                var progress = System.Diagnostics.Stopwatch.StartNew();      // an output that vanishes may never hand a buffer back
                while (true)
                {
                    if (progress.ElapsedMilliseconds > 3000) { error = "the TV output stopped taking sound (switched off?)"; waveOutReset(hwo); return false; }
                    if (stopRequested || (shouldStop != null && shouldStop()))
                    {
                        cancelled = true;
                        waveOutReset(hwo);
                        break;
                    }

                    bool anyBusy = false;
                    for (int i = 0; i < NumBuffers; i++)
                    {
                        if (inFlight[i])
                        {
                            var h = (WAVEHDR)Marshal.PtrToStructure(hdrPtrs[i], typeof(WAVEHDR));
                            if ((h.dwFlags & WHDR_DONE) != 0)
                            {
                                waveOutUnprepareHeader(hwo, hdrPtrs[i], hdrSize);
                                prepared[i] = false;
                                inFlight[i] = false;
                                progress.Restart();
                            }
                            else anyBusy = true;
                        }

                        if (!inFlight[i] && pos < pcm.Length)
                        {
                            int len = Math.Min(chunkBytes, pcm.Length - pos);
                            Buffer.BlockCopy(pcm, pos, dataBufs[i], 0, len);
                            pos += len;
                            var hdr = new WAVEHDR
                            {
                                lpData = dataPins[i].AddrOfPinnedObject(),
                                dwBufferLength = (uint)len
                            };
                            Marshal.StructureToPtr(hdr, hdrPtrs[i], false);
                            int pr = waveOutPrepareHeader(hwo, hdrPtrs[i], hdrSize);
                            if (pr != 0) { error = "waveOutPrepareHeader failed (code " + pr + ")"; waveOutReset(hwo); return false; }
                            prepared[i] = true;
                            int wr = waveOutWrite(hwo, hdrPtrs[i], hdrSize);
                            if (wr != 0) { error = "waveOutWrite failed (code " + wr + ")"; waveOutReset(hwo); return false; }
                            inFlight[i] = true;
                            anyBusy = true;
                        }
                    }

                    if (pos >= pcm.Length && !anyBusy) break;
                    stopEvent.WaitOne(5);
                }
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                try { waveOutReset(hwo); } catch { }
                return false;
            }
            finally
            {
                for (int i = 0; i < NumBuffers; i++)
                {
                    if (prepared[i])
                    {
                        try { waveOutUnprepareHeader(hwo, hdrPtrs[i], hdrSize); } catch { }
                    }
                    if (dataPins[i].IsAllocated) dataPins[i].Free();
                    if (hdrPtrs[i] != IntPtr.Zero) Marshal.FreeHGlobal(hdrPtrs[i]);
                }
                try { waveOutClose(hwo); } catch { }
            }
        }
    }

    public sealed class SpeakerTestController
    {
        readonly object gate = new object();
        readonly Func<Ctx> getCtx;
        readonly Func<string, bool> setMode;
        readonly Action<string, Col> logEvent;
        readonly ISpeakerPlayer player;
        readonly string dataDir;

        string phase = "idle";
        int layoutCh = 6;
        uint mask = 0x60Fu;
        List<SpeakerChannel> channels = new List<SpeakerChannel>();
        List<SpeakerAnswer> results = new List<SpeakerAnswer>();
        int index;
        string prevMode = "off";
        bool switchedOff;
        bool modeRestored;
        bool playing;
        int seq;
        int runGen;
        int playGen;
        string lastBy = "";
        string error = "";
        string summary = "";
        string reportPath = "";
        List<string> fixes = new List<string>();
        Thread worker;
        volatile bool cancelPlay;
        volatile bool cancelRun;
        int pendingRestores;
        DateTime restoredUtc = DateTime.MinValue;
        /// <summary>Set by the dashboard: why a test may not start now ("" = free).</summary>
        public Func<string> OtherBusy;
        readonly Dictionary<string, byte[]> pcmCache = new Dictionary<string, byte[]>();

        public SpeakerTestController(Func<Ctx> getCtx, Func<string, bool> setMode, Action<string, Col> logEvent, ISpeakerPlayer player, string dataDir)
        {
            this.getCtx = getCtx;
            this.setMode = setMode;
            this.logEvent = logEvent;
            this.player = player;
            this.dataDir = dataDir;
        }

        public SpeakerTestSnapshot Snapshot()
        {
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            lock (gate)
            {
                var s = new SpeakerTestSnapshot
                {
                    Phase = phase,
                    LayoutCh = layoutCh,
                    MaskHex = "0x" + mask.ToString("X"),
                    Index = index,
                    Total = channels.Count,
                    PrevMode = prevMode,
                    Playing = playing,
                    Seq = seq,
                    LastBy = lastBy,
                    Error = error,
                    Summary = summary,
                    ReportPath = reportPath,
                    ModeRestored = modeRestored,
                    PreflightOk = pf.Ok,
                    PreflightIssues = pf.Issues,
                    Channels = channels.ToList(),
                    Results = results.ToList(),
                    Fixes = fixes.ToList()
                };
                if (channels.Count > 0 && index >= 0 && index < channels.Count)
                {
                    s.Current = channels[index].Name;
                    s.CurrentLabel = channels[index].Label;
                }
                return s;
            }
        }

        /// <summary>True while a test runs or the previous mode is still being restored.</summary>
        public bool Locked
        {
            get { lock (gate) return phase == "starting" || phase == "playing" || phase == "waiting" || PathBusy(); }
        }

        bool PathBusy()
        {
            var w = worker;
            return Thread.VolatileRead(ref pendingRestores) > 0 || (w != null && w.IsAlive);
        }

        void QueueRestore(int myRun, string mode)
        {
            Interlocked.Increment(ref pendingRestores);
            ThreadPool.QueueUserWorkItem(delegate
            {
                try { DoRestore(myRun, mode); }
                finally { Interlocked.Decrement(ref pendingRestores); }
            });
        }

        public bool Start(string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string other = "";
            try { if (OtherBusy != null) other = OtherBusy() ?? ""; } catch { }
            if (other.Length > 0) { err = other; statusCode = 409; return false; }
            int myRun;
            Thread before;
            lock (gate)
            {
                if (phase == "starting" || phase == "playing" || phase == "waiting")
                {
                    err = "speaker test is already running";
                    statusCode = 409;
                    return false;
                }
                if (!pf.Ok)
                {
                    phase = "error";
                    error = string.Join("; ", pf.Issues.ToArray());
                    seq++;
                    err = error;
                    statusCode = 409;
                    return false;
                }

                runGen++;
                myRun = runGen;
                cancelRun = false;
                cancelPlay = false;
                layoutCh = pf.LayoutCh;
                mask = TestSignal.MaskFor(layoutCh);
                channels = TestSignal.OrderFor(layoutCh).ToList();
                results = new List<SpeakerAnswer>();
                fixes = new List<string>();
                index = 0;
                before = worker;
                // The dashboard's mode lags a restore by a refresh, so keep the known one until it settles.
                if (!PathBusy() && (DateTime.UtcNow - restoredUtc).TotalMilliseconds > 1000) prevMode = pf.CurrentMode;
                modeRestored = false;
                playing = false;
                phase = "starting";
                error = "";
                summary = "";
                reportPath = "";
                lastBy = by ?? "tui";
                seq++;
            }

            Emit("speaker test started (" + layoutCh + " ch, " + lastBy + ")", Col.Cyan);
            worker = new Thread((ThreadStart)delegate { RunStartAndPlay(myRun, prevMode, before); }) { IsBackground = true, Name = "RoomfillSpeakerTest" };
            worker.Start();
            return true;
        }

        void RunStartAndPlay(int myRun, string origMode, Thread before)
        {
            // Let an earlier run finish putting the mode back before switching it again.
            if (before != null) { try { before.Join(); } catch { } }
            while (Thread.VolatileRead(ref pendingRestores) > 0) Thread.Sleep(10);
            lock (gate)
            {
                if (myRun != runGen || cancelRun) return;
                switchedOff = false;
                modeRestored = false;
            }
            if (origMode != "off" && setMode != null)
            {
                bool ok = false;
                try { ok = setMode("off"); } catch { ok = false; }
                lock (gate)
                {
                    if (myRun != runGen || cancelRun)
                    {
                        RestoreModeLocked(origMode);
                        return;
                    }
                    if (!ok)
                    {
                        phase = "error";
                        error = "failed to switch Roomfill to off before testing";
                        seq++;
                        Emit(error, Col.Red);
                        QueueRestore(myRun, origMode);   // a timed-out switch may still have taken effect
                        return;
                    }
                    switchedOff = true;
                }
                // Give Equalizer APO a short moment to pick up roomfill.txt
                for (int i = 0; i < 15; i++)
                {
                    if (cancelRun || myRun != runGen) { FinishRestore(myRun, origMode); return; }
                    Thread.Sleep(20);
                }
            }

            StartCurrentTone(myRun);
        }

        void StartCurrentTone(int myRun)
        {
            SpeakerChannel ch;
            int chCount;
            uint chMask;
            int myPlay;
            lock (gate)
            {
                if (myRun != runGen || cancelRun) return;
                if (index < 0 || index >= channels.Count) return;
                ch = channels[index];
                chCount = layoutCh;
                chMask = mask;
                playGen++;
                myPlay = playGen;
                cancelPlay = false;
                playing = true;
                phase = "playing";
                seq++;
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                byte[] pcm = GetCachedPcm(chCount, ch);
                bool cancelled = false;
                string playErr = "";
                bool ok = player.PlayPcm16(pcm, chCount, TestSignal.SampleRate, chMask, delegate { return cancelPlay || cancelRun || myPlay != playGen || myRun != runGen; }, out cancelled, out playErr);
                lock (gate)
                {
                    if (myRun != runGen || myPlay != playGen) return;
                    playing = false;
                    if (!ok && !cancelled)
                    {
                        phase = "error";
                        error = playErr;
                        seq++;
                        Emit("speaker test error: " + playErr, Col.Red);
                        if (switchedOff && !modeRestored)
                        {
                            switchedOff = false;
                            string restoreTo = prevMode;
                            QueueRestore(myRun, restoreTo);
                        }
                        return;
                    }
                    if (!cancelRun && (phase == "playing"))
                    {
                        phase = "waiting";
                        seq++;
                    }
                }
            });
        }

        byte[] GetCachedPcm(int chCount, SpeakerChannel ch)
        {
            string key = chCount + ":" + ch.Name;
            lock (gate)
            {
                byte[] cached;
                if (pcmCache.TryGetValue(key, out cached)) return cached;
            }
            byte[] built = TestSignal.BuildChannelPcm16(chCount, ch.Slot, ch.Name == "LFE", 100 + ch.Slot * 17);
            lock (gate) pcmCache[key] = built;
            return built;
        }

        public bool Repeat(string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            int myRun;
            lock (gate)
            {
                if (phase != "playing" && phase != "waiting")
                {
                    err = "no active speaker step to repeat";
                    statusCode = 409;
                    return false;
                }
                myRun = runGen;
                lastBy = by ?? "tui";
                cancelPlay = true;
            }
            player.Stop();
            lock (gate)
            {
                if (myRun != runGen || cancelRun) { err = "test stopped"; statusCode = 409; return false; }
                cancelPlay = false;
            }
            StartCurrentTone(myRun);
            return true;
        }

        public bool Answer(string result, string heardAt, int? expectedStep, string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            string r = (result ?? "").Trim().ToLowerInvariant();
            string h = (heardAt ?? "").Trim().ToUpperInvariant();
            if (r != "ok" && r != "wrong" && r != "silent")
            {
                err = "invalid answer (use ok, wrong, or silent)";
                statusCode = 400;
                return false;
            }

            bool finish = false;
            int myRun;
            string origMode = "off";
            bool needRestore = false;
            List<SpeakerChannel> chCopy = null;
            List<SpeakerAnswer> resCopy = null;
            int chCount = 6;
            uint chMask = 0x60Fu;

            lock (gate)
            {
                if (phase != "playing" && phase != "waiting")
                {
                    err = "speaker test is not waiting for an answer";
                    statusCode = 409;
                    return false;
                }
                if (expectedStep.HasValue && expectedStep.Value != index)
                {
                    err = "step already changed";
                    statusCode = 409;
                    return false;
                }
                SpeakerChannel cur = channels[index];
                if (r == "wrong")
                {
                    if (string.IsNullOrEmpty(h) || !channels.Any(c => c.Name == h))
                    {
                        err = "pick which speaker you heard it from";
                        statusCode = 400;
                        return false;
                    }
                    if (h == cur.Name)
                    {
                        err = "heardAt matches active channel " + cur.Name;
                        statusCode = 400;
                        return false;
                    }
                }
                else h = "";

                cancelPlay = true;
                playGen++;
                playing = false;
                lastBy = by ?? "tui";
                results.Add(new SpeakerAnswer
                {
                    Expected = cur.Name,
                    Result = r,
                    HeardAt = h,
                    By = lastBy,
                    At = DateTime.Now.ToString("HH:mm:ss")
                });
                index++;
                myRun = runGen;
                if (index >= channels.Count)
                {
                    finish = true;
                    phase = "done";
                    chCopy = channels.ToList();
                    resCopy = results.ToList();
                    chCount = layoutCh;
                    chMask = mask;
                    origMode = prevMode;
                    needRestore = switchedOff && !modeRestored;
                    if (needRestore) switchedOff = false;
                }
                else
                {
                    phase = "playing";
                }
                seq++;
            }

            player.Stop();

            if (finish)
            {
                var analysis = TestSignal.Analyze(chCopy, resCopy);
                string saved = SaveReport(chCount, chMask, origMode, chCopy, resCopy, analysis);
                lock (gate)
                {
                    if (myRun == runGen)
                    {
                        summary = analysis.Summary;
                        fixes = analysis.Fixes;
                        reportPath = saved;
                        seq++;
                    }
                }
                Emit(analysis.Summary, analysis.OkCount == analysis.Total ? Col.Green : Col.Yellow);
                if (needRestore)
                {
                    QueueRestore(myRun, origMode);
                }
                return true;
            }

            StartCurrentTone(myRun);
            return true;
        }

        public void Abort(string by)
        {
            string origMode;
            bool needRestore;
            int myRun;
            lock (gate)
            {
                if (phase != "starting" && phase != "playing" && phase != "waiting") return;
                cancelRun = true;
                cancelPlay = true;
                playGen++;
                playing = false;
                phase = "aborted";
                lastBy = by ?? "tui";
                origMode = prevMode;
                myRun = runGen;
                needRestore = switchedOff && !modeRestored;
                if (needRestore) switchedOff = false;
                seq++;
            }
            player.Stop();
            Emit("speaker test aborted (" + (by ?? "tui") + ")", Col.Yellow);
            if (needRestore)
            {
                QueueRestore(myRun, origMode);
            }
        }

        public void AbortAndWait()
        {
            string origMode = "off";
            bool needRestore = false;
            lock (gate)
            {
                if (phase == "starting" || phase == "playing" || phase == "waiting")
                {
                    cancelRun = true;
                    cancelPlay = true;
                    playGen++;
                    playing = false;
                    phase = "aborted";
                    origMode = prevMode;
                    needRestore = switchedOff && !modeRestored;
                    if (needRestore) switchedOff = false;
                    seq++;
                }
            }
            player.Stop();
            if (worker != null)
            {
                // A run still switching to off restores the mode itself (up to 15 s each way).
                try { worker.Join(32000); } catch { }
            }
            for (int i = 0; i < 1600 && Thread.VolatileRead(ref pendingRestores) > 0; i++) Thread.Sleep(10);
            if (needRestore && setMode != null)
            {
                try { setMode(origMode); } catch { }
                lock (gate) { modeRestored = true; seq++; }
            }
        }

        void FinishRestore(int myRun, string origMode)
        {
            bool need;
            lock (gate)
            {
                need = switchedOff && !modeRestored;
                if (need) switchedOff = false;
            }
            if (need) DoRestore(myRun, origMode);
        }

        void RestoreModeLocked(string origMode)
        {
            switchedOff = false;
            if (setMode != null)
            {
                try { setMode(origMode); } catch { }
                modeRestored = true;
                restoredUtc = DateTime.UtcNow;
                seq++;
            }
        }

        void DoRestore(int myRun, string origMode)
        {
            if (setMode == null) return;
            bool ok = false;
            try { ok = setMode(origMode); } catch { ok = false; }
            lock (gate)
            {
                restoredUtc = DateTime.UtcNow;
                if (myRun == runGen)
                {
                    modeRestored = ok;
                    seq++;
                }
            }
            if (ok) Emit("speaker test restored mode -> " + origMode, Col.DarkCyan);
            else Emit("speaker test could not restore mode -> " + origMode, Col.Yellow);
        }

        string SaveReport(int chCount, uint chMask, string origMode, List<SpeakerChannel> chs, List<SpeakerAnswer> res, SpeakerAnalysis a)
        {
            if (string.IsNullOrEmpty(dataDir)) return "";
            try
            {
                if (!Directory.Exists(dataDir)) Directory.CreateDirectory(dataDir);
                string file = Path.Combine(dataDir, "speaker-test-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".txt");
                var sb = new StringBuilder();
                sb.AppendLine("Roomfill Speaker Test Report");
                sb.AppendLine("Date: " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"));
                sb.AppendLine("Layout: " + chCount + " ch (mask 0x" + chMask.ToString("X") + ")");
                sb.AppendLine("Previous mode: " + origMode);
                sb.AppendLine("Signal: pink noise -30 dBFS RMS (LFE 30-120 Hz), 2.0 s tone + 0.5 s gap");
                sb.AppendLine("Summary: " + a.Summary);
                sb.AppendLine();
                sb.AppendLine("Results:");
                foreach (var r in res)
                {
                    string line = "  " + r.Expected.PadRight(4) + " " + r.Result;
                    if (r.Result == "wrong") line += " -> heard at " + r.HeardAt;
                    line += " (" + r.By + " at " + r.At + ")";
                    sb.AppendLine(line);
                }
                if (a.Fixes.Count > 0)
                {
                    sb.AppendLine();
                    sb.AppendLine("Suggested fixes:");
                    foreach (var f in a.Fixes) sb.AppendLine("  - " + f);
                }
                File.WriteAllText(file, sb.ToString(), new UTF8Encoding(false));
                return file;
            }
            catch { return ""; }
        }

        void Emit(string text, Col c)
        {
            if (logEvent != null)
            {
                try { logEvent(text, c); } catch { }
            }
        }
    }

    public static class SpeakerTestJson
    {
        public static string ToJson(SpeakerTestSnapshot s)
        {
            if (s == null) return "{\"ok\":true,\"phase\":\"idle\",\"active\":false}";
            var sb = new StringBuilder(1024);
            sb.Append("{\"ok\":true");
            sb.Append(",\"phase\":").Append(Json.Esc(s.Phase));
            sb.Append(",\"active\":").Append(s.Active ? "true" : "false");
            sb.Append(",\"seq\":").Append(s.Seq);
            sb.Append(",\"layoutCh\":").Append(s.LayoutCh);
            sb.Append(",\"mask\":").Append(Json.Esc(s.MaskHex));
            sb.Append(",\"index\":").Append(s.Index);
            sb.Append(",\"total\":").Append(s.Total);
            sb.Append(",\"current\":").Append(Json.Esc(s.Current));
            sb.Append(",\"currentLabel\":").Append(Json.Esc(s.CurrentLabel));
            sb.Append(",\"prevMode\":").Append(Json.Esc(s.PrevMode));
            sb.Append(",\"playing\":").Append(s.Playing ? "true" : "false");
            sb.Append(",\"lastBy\":").Append(Json.Esc(s.LastBy));
            sb.Append(",\"modeRestored\":").Append(s.ModeRestored ? "true" : "false");
            sb.Append(",\"preflightOk\":").Append(s.PreflightOk ? "true" : "false");
            sb.Append(",\"preflightIssues\":[");
            for (int i = 0; i < s.PreflightIssues.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append(Json.Esc(s.PreflightIssues[i]));
            }
            sb.Append("],\"channels\":[");
            for (int i = 0; i < s.Channels.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append("{\"name\":").Append(Json.Esc(s.Channels[i].Name))
                  .Append(",\"label\":").Append(Json.Esc(s.Channels[i].Label))
                  .Append(",\"slot\":").Append(s.Channels[i].Slot).Append('}');
            }
            sb.Append("],\"results\":[");
            for (int i = 0; i < s.Results.Count; i++)
            {
                if (i > 0) sb.Append(',');
                var r = s.Results[i];
                sb.Append("{\"expected\":").Append(Json.Esc(r.Expected))
                  .Append(",\"result\":").Append(Json.Esc(r.Result))
                  .Append(",\"heardAt\":").Append(Json.Esc(r.HeardAt))
                  .Append(",\"by\":").Append(Json.Esc(r.By))
                  .Append(",\"at\":").Append(Json.Esc(r.At)).Append('}');
            }
            sb.Append("],\"fixes\":[");
            for (int i = 0; i < s.Fixes.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append(Json.Esc(s.Fixes[i]));
            }
            sb.Append("],\"summary\":").Append(Json.Esc(s.Summary));
            sb.Append(",\"reportPath\":").Append(Json.Esc(s.ReportPath));
            sb.Append(",\"error\":").Append(Json.Esc(s.Error));
            sb.Append('}');
            return sb.ToString();
        }
    }

    public static class SpeakerTestSelfTest
    {
        class MockPlayer : ISpeakerPlayer
        {
            public readonly List<Tuple<int, uint, int>> Calls = new List<Tuple<int, uint, int>>();
            public readonly ManualResetEvent Stopped = new ManualResetEvent(false);
            public int WaitMs;
            public bool FailNext;
            public volatile bool StopCalled;

            public void Stop()
            {
                StopCalled = true;
                Stopped.Set();
            }

            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            {
                cancelled = false;
                error = "";
                StopCalled = false;
                Stopped.Reset();
                if (FailNext) { FailNext = false; error = "mock device busy"; return false; }
                Calls.Add(Tuple.Create(channels, channelMask, pcm.Length));
                int waited = 0;
                while (waited < WaitMs)
                {
                    if (StopCalled || (shouldStop != null && shouldStop())) { cancelled = true; return true; }
                    Thread.Sleep(5);
                    waited += 5;
                }
                return true;
            }
        }

        static Ctx MakeCtx(bool tvActive, bool tvDef, string format, string mode, params Session[] sessions)
        {
            var tv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = tvActive };
            var def = tvDef ? tv : new Endpoint { Id = "bt", Name = "WH-1000XM4", Desc = "WH-1000XM4", FormFactor = 3, Active = true };
            var au = new Snap { Default = def, Target = tv, TargetCount = 1 };
            au.Sessions.AddRange(sessions);
            return new Ctx { Au = au, K = new KeeperInfo { Format = format, Present = tvActive, Hooked = true, HookKnown = true }, Mode = mode };
        }

        static void WaitFor(Func<bool> pred, int maxMs)
        {
            int t = 0;
            while (!pred() && t < maxMs) { Thread.Sleep(10); t += 10; }
        }

        public static int Run()
        {
            int fail = 0;

            // 1. WAVEFORMATEXTENSIBLE layout & masks
            Check("spk: an output that isn't there is not played to", WaveOutPlayer.FindDevice(null) == -1 && WaveOutPlayer.FindDevice("{0.0.0.00000000}.{00000000-0000-0000-0000-000000000000}") == -1, ref fail);
            // The other way round, on a machine with sound: a real output is found and takes 5.1 (silence, so nothing is heard).
            var live = Audio.Take(null); string liveId = live != null && live.Default != null ? live.Default.Id : null;
            if (liveId == null) Console.WriteLine("SKIP  spk: a real output is found and played to (no sound output here)");
            else
            {
                bool liveC; string liveE;
                Check("spk: a real output is found", WaveOutPlayer.FindDevice(liveId) >= 0, ref fail);
                bool played = new WaveOutPlayer(delegate { return liveId; }).PlayPcm16(new byte[48000 * 12 / 2], 6, 48000, 0x60F, null, out liveC, out liveE);
                Check("spk: a real output takes the test sound", played, ref fail);
                if (!played) Console.WriteLine("      " + liveE);
            }
            bool goneC; string goneE;
            Check("spk: gone TV is an error, not the default output", !new WaveOutPlayer(delegate { return "gone"; }).PlayPcm16(new byte[9600], 2, 48000, 3, null, out goneC, out goneE) && goneE.Contains("TV output is gone"), ref fail);
            var fmt6 = WaveOutPlayer.MakeFormat(6, 48000, 0x60F);
            var fmt8 = WaveOutPlayer.MakeFormat(8, 48000, 0x63F);
            Check("spk: WAVEFORMATEXTENSIBLE size == 40", Marshal.SizeOf(typeof(WaveOutPlayer.WAVEFORMATEXTENSIBLE)) == 40, ref fail);
            Check("spk: 5.1/7.1 format fields", fmt6.nBlockAlign == 12 && fmt6.dwChannelMask == 0x60F && fmt8.nBlockAlign == 16 && fmt8.dwChannelMask == 0x63F, ref fail);

            // 2. Signal level, isolation, and silence gap
            byte[] pcmC = TestSignal.BuildChannelPcm16(6, 2, false, 42);
            int toneFrames = (int)(TestSignal.ToneSeconds * TestSignal.SampleRate);
            int gapFrames = (int)(TestSignal.GapSeconds * TestSignal.SampleRate);
            double rmsC = TestSignal.ChannelRmsDb(pcmC, 6, 2, 0, toneFrames);
            double otherMax = -180.0;
            for (int ch = 0; ch < 6; ch++) if (ch != 2) otherMax = Math.Max(otherMax, TestSignal.ChannelRmsDb(pcmC, 6, ch, 0, toneFrames));
            double gapRms = TestSignal.ChannelRmsDb(pcmC, 6, 2, toneFrames, gapFrames);
            Check("spk: pink noise RMS near -30 dBFS (" + rmsC.ToString("0.00", CultureInfo.InvariantCulture) + " dB)", Math.Abs(rmsC - (-30.0)) < 0.25, ref fail);
            Check("spk: non-target channels strictly silent", otherMax < -170.0, ref fail);
            Check("spk: trailing 0.5 s gap strictly silent", gapRms < -170.0, ref fail);

            byte[] pcmLfe = TestSignal.BuildChannelPcm16(6, 3, true, 99);
            double rmsLfe = TestSignal.ChannelRmsDb(pcmLfe, 6, 3, 0, toneFrames);
            Check("spk: LFE RMS near -30 dBFS (" + rmsLfe.ToString("0.00", CultureInfo.InvariantCulture) + " dB)", Math.Abs(rmsLfe - (-30.0)) < 0.25, ref fail);

            // 3. Preflight checks
            var pfOk = TestSignal.EvaluatePreflight(MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai"));
            var pfOff = TestSignal.EvaluatePreflight(MakeCtx(false, true, "5.1 (0x60F) 48000 Hz", "ai"));
            var pfBt = TestSignal.EvaluatePreflight(MakeCtx(true, false, "5.1 (0x60F) 48000 Hz", "ai"));
            var pfSt = TestSignal.EvaluatePreflight(MakeCtx(true, true, "stereo (0x3) 48000 Hz", "ai"));
            var pfPlay = TestSignal.EvaluatePreflight(MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai", new Session { Process = "vlc", Active = true, OnTarget = true }));
            Check("spk: preflight passes when TV 5.1 default & idle", pfOk.Ok && pfOk.LayoutCh == 6, ref fail);
            Check("spk: preflight refuses TV off", !pfOff.Ok, ref fail);
            Check("spk: preflight refuses non-TV default", !pfBt.Ok, ref fail);
            Check("spk: preflight refuses stereo layout", !pfSt.Ok, ref fail);
            Check("spk: preflight refuses active app session", !pfPlay.Ok && pfPlay.ActiveApps.Contains("vlc"), ref fail);

            // 4. Sequencer: switches mode off, advances, stale step guard, saves report, restores mode
            var modeCalls = new List<string>();
            var events = new List<string>();
            var mock = new MockPlayer { WaitMs = 0 };
            string tmpDir = Path.Combine(Path.GetTempPath(), "rf-spk-test-" + Guid.NewGuid().ToString("N"));
            var ctrl = new SpeakerTestController(
                delegate { return MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai"); },
                delegate(string m) { modeCalls.Add(m); return true; },
                delegate(string t, Col c) { events.Add(t); },
                mock,
                tmpDir);

            string err; int code;
            bool started = ctrl.Start("phone", out err, out code);
            WaitFor(delegate { return ctrl.Snapshot().Phase == "waiting"; }, 2000);
            Check("spk: start switches mode to off & enters waiting", started && modeCalls.Count == 1 && modeCalls[0] == "off" && ctrl.Snapshot().Current == "FL", ref fail);

            // Stale step rejected
            bool staleOk = ctrl.Answer("ok", "", 3, "tui", out err, out code);
            Check("spk: stale step answer rejected (409)", !staleOk && code == 409, ref fail);

            // Wrong == same speaker rejected
            bool sameWrong = ctrl.Answer("wrong", "FL", 0, "tui", out err, out code);
            Check("spk: wrong==current rejected (400)", !sameWrong && code == 400, ref fail);

            // Complete full 6ch test with SL/SR swap
            string[] picks = { "ok", "ok", "ok", "wrong", "wrong", "ok" };
            string[] heard = { "", "", "", "SL", "SR", "" };
            for (int i = 0; i < 6; i++)
            {
                WaitFor(delegate { var sn = ctrl.Snapshot(); return sn.Phase == "waiting" || sn.Phase == "playing"; }, 1000);
                bool aok = ctrl.Answer(picks[i], heard[i], i, i % 2 == 0 ? "tui" : "phone", out err, out code);
                if (!aok) Check("spk: step " + i + " answer failed: " + err, false, ref fail);
            }
            WaitFor(delegate { return ctrl.Snapshot().ModeRestored; }, 2000);
            var doneSnap = ctrl.Snapshot();
            Check("spk: done summary detects 4/6 ok & SL/SR swap", doneSnap.Phase == "done" && doneSnap.Summary.Contains("4/6 ok") && doneSnap.Fixes.Any(f => f.Contains("swap")), ref fail);
            Check("spk: restores original mode ai", modeCalls.Count == 2 && modeCalls[1] == "ai" && doneSnap.ModeRestored, ref fail);
            Check("spk: report file saved", !string.IsNullOrEmpty(doneSnap.ReportPath) && File.Exists(doneSnap.ReportPath), ref fail);
            Check("spk: JSON contains expected fields", SpeakerTestJson.ToJson(doneSnap).Contains("\"phase\":\"done\"") && SpeakerTestJson.ToJson(doneSnap).Contains("\"heardAt\":\"SL\""), ref fail);

            // 5. Abort stops playback & restores mode immediately
            modeCalls.Clear();
            mock.WaitMs = 5000;
            bool st2 = ctrl.Start("tui", out err, out code);
            WaitFor(delegate { return ctrl.Snapshot().Phase == "playing"; }, 2000);
            ctrl.Abort("phone");
            WaitFor(delegate { return ctrl.Snapshot().ModeRestored; }, 2000);
            Check("spk: abort stops player & restores ai", st2 && mock.StopCalled && ctrl.Snapshot().Phase == "aborted" && modeCalls.LastOrDefault() == "ai", ref fail);

            // 5b. Quit during the switch to off, or right after an abort: the mode is back before the process ends
            foreach (bool abortFirst in new[] { false, true })
            {
                var qCalls = new List<string>();
                var qc = new SpeakerTestController(
                    delegate { return MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai"); },
                    delegate(string m) { Thread.Sleep(700); lock (qCalls) qCalls.Add(m); return true; },
                    null, new MockPlayer { WaitMs = 5000 }, "");
                qc.Start("tui", out err, out code);
                if (abortFirst) { WaitFor(delegate { return qc.Snapshot().Phase == "playing"; }, 3000); qc.Abort("tui"); }
                else Thread.Sleep(50);
                qc.AbortAndWait();
                string qGot; lock (qCalls) qGot = string.Join(",", qCalls.ToArray());
                Check("spk: quit " + (abortFirst ? "right after abort" : "during switch") + " restores ai", qGot == "off,ai" && !qc.Locked, ref fail);
            }

            // 6. Silent rear analysis note mentions Windows speaker test caveat
            var silentAns = TestSignal.Analyze(
                TestSignal.OrderFor(6).ToList(),
                new List<SpeakerAnswer> {
                    new SpeakerAnswer { Expected = "FL", Result = "ok" },
                    new SpeakerAnswer { Expected = "SL", Result = "silent" }
                });
            Check("spk: silent rear fix mentions Windows Speaker test", silentAns.Fixes.Any(f => f.Contains("not paired") && f.Contains("Windows")), ref fail);

            // 7. 7.1 order has 8 unique speakers
            var ord8 = TestSignal.OrderFor(8);
            Check("spk: 7.1 order has 8 unique channels incl. BL/BR", ord8.Length == 8 && ord8.Any(c => c.Name == "BL") && ord8.Any(c => c.Name == "BR") && ord8.Select(c => c.Slot).Distinct().Count() == 8, ref fail);

            // 8. Clean up temp dir
            try { if (Directory.Exists(tmpDir)) Directory.Delete(tmpDir, true); } catch { }
            return fail;
        }

        static void Check(string name, bool ok, ref int fail)
        {
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) fail++;
        }
    }
}
