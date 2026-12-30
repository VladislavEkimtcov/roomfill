// RoomProbe.cs: PC + phone sound probe / room check (backlog R1).
// Generates sample-locked multi-channel log-sweep probe streams played via WaveOutPlayer,
// receives raw 32-bit float WAV uploads from the phone mic, fits a linear clock model using
// FL timing references, deconvolves impulse responses via FFT, estimates per-channel arrival
// times and band levels across seats, and produces a verified cut-only room.txt.
// Pure C# 5 / .NET Framework 4; pure ASCII; no external dependencies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class ProbeChannel
    {
        public string Name = "";
        public string Label = "";
        public int Slot;
        public bool IsPair;
        public bool IsLfe;
        public int RefStart;
        public int SweepStart;
        public int SweepEnd;
        public int BlockEnd;
    }

    public class ProbePlan
    {
        public int SampleRate = 48000;
        public int Channels = 6;
        public uint Mask = 0x60Fu;
        public int LeadFrames = 48000;
        public int RefFrames = 14400;       // 0.30 s FL timing reference
        public int GapFrames = 7200;        // 0.15 s gap between ref and sweep
        public int SweepFrames = 262144;    // 2^18 (~5.46 s)
        public int DecayFrames = 72000;     // 1.50 s decay
        public int TotalFrames;
        public double RefF0 = 500.0;
        public double RefF1 = 7000.0;
        public double SweepF0 = 20.0;
        public double SweepF1 = 20000.0;
        public double LfeF0 = 20.0;
        public double LfeF1 = 150.0;
        public double SweepPeakDb = -18.0;
        public double LfePeakDb = -24.0;
        public List<ProbeChannel> Blocks = new List<ProbeChannel>();
    }

    public class ProbeMicStatus
    {
        public bool Secure;
        public bool MicOk;
        public int SampleRate;
        public bool ProcessingOff;
        public string BadFlags = "";
        public double RmsDb = -120.0;
        public bool Clipping;
        public string UpdatedAt = "";
        public DateTime UpdatedUtc = DateTime.MinValue;
    }

    public class ProbeLevelResult
    {
        public double LevelDb = -40.0;
        public double NoiseDb = -120.0;
        public double ProbeDb = -120.0;
        public double SnrDb;
        public bool Ok;
        public string At = "";
    }

    public class ProbeChannelMeas
    {
        /// <summary>Direct sound against the strongest echo within 15 ms (dB). Low: the speaker is turned away or blocked.</summary>
        public double DirectDb = 99;
        public string Name = "";
        public bool IsPair;
        public bool IsLfe;
        public double ArrivalMs;
        public double LevelDb = -120.0;
        public double SnrDb;
        public bool Valid;
        public string Note = "";
    }

    public class ProbeSeatRecord
    {
        public int Seat;
        public string UploadedAt = "";
        public string WavPath = "";
        public int SampleRate;
        public int Frames;
        public double ClockOffsetMs;
        public double ClockDriftPpm;
        public double ClockRmsMs;
        public int RefsMatched;
        public int RefsTotal;
        public List<ProbeChannelMeas> Channels = new List<ProbeChannelMeas>();
        public string Error = "";
    }

    public class RoomChannelSummary
    {
        public string Name = "";
        public bool IsLfe;
        public double ArrivalMs;
        public double ArrivalSpreadMs;
        public double LevelDb = -120.0;
        public double LevelSpreadDb;
        public double DelayMs;
        public double TrimDb;
        public int SeatsValid;
        public double SnrDb;
        public double DirectDb = 99;
        public string Note = "";
    }

    /// <summary>A named place to sit: its recording, what was heard there, and the correction for it.</summary>
    public class SavedSeat
    {
        public int Id;
        public string Name = "";
        public string Wav = "";
        public DateTime Measured;
        public int LayoutCh = 6;
        public bool Quick;
        public double PeakDb = -18;
        /// <summary>What was heard; null until the recording is (again) read.</summary>
        public ProbeSeatRecord Heard;
        public RoomAnalysis Fix = new RoomAnalysis { Error = "learning from the recording..." };
        public SavedSeat Named(string name) { var c = (SavedSeat)MemberwiseClone(); c.Name = name; return c; }
    }

    public class RoomAnalysis
    {
        public bool Ok;
        public string Error = "";
        public int LayoutCh = 6;
        public int SeatCount;
        public double MaxDelayMs;
        public double LevelSpreadDb;
        /// <summary>How much too quiet the rears stay after the correction.</summary>
        public double RearShortDb;
        public bool SafetyOk;
        public List<string> SafetyIssues = new List<string>();
        public List<RoomChannelSummary> Channels = new List<RoomChannelSummary>();
        public string ProposedRoomTxt = "";
        public string Summary = "";
        public List<string> Notes = new List<string>();
    }

    public class RoomProbeSnapshot
    {
        public string Phase = "idle"; // idle | probing | ready | playing | uploading | analyzing | aborted | error
        public bool Active { get { return Phase == "probing" || Phase == "playing" || Phase == "analyzing"; } }
        public int Seq;
        public string SessionId = "";
        public int LayoutCh = 6;
        public string MaskHex = "0x60F";
        public int CurrentSeat = 1;
        public double ProbeLevelDb = -40.0;
        public double SweepPeakDb = -18.0;
        public bool QuickMode;
        public string ActiveChannel = "";
        public int ProgressPct;
        public bool Playing;
        public string PrevMode = "off";
        public bool ModeRestored;
        public bool RoomBypassed;
        public bool PreflightOk;
        public List<string> PreflightIssues = new List<string>();
        public ProbeMicStatus Mic = new ProbeMicStatus();
        public ProbeLevelResult ProbeResult;
        public List<SavedSeat> Seats = new List<SavedSeat>();
        /// <summary>The seat the sound is corrected for; 0 = off, -1 = a room.txt made by hand.</summary>
        public int ActiveSeat;
        public bool Learning;
        public SavedSeat InUse { get { return Seats.FirstOrDefault(x => x.Id == ActiveSeat); } }
        public bool RoomTxtExists;
        public bool RoomTxtActive;
        public string RoomTxtPath = "";
        public string LastBy = "";
        public string Error = "";
        public long UploadedBytes;
        public long UploadTotalBytes;
    }

    public static class RoomDsp
    {
        public static int NextPow2(int n)
        {
            int p = 1;
            while (p < n) p <<= 1;
            return p;
        }

        public static void Fft(double[] re, double[] im, bool inverse)
        {
            int n = re.Length;
            int j = 0;
            for (int i = 1; i < n; i++)
            {
                int bit = n >> 1;
                while ((j & bit) != 0)
                {
                    j ^= bit;
                    bit >>= 1;
                }
                j |= bit;
                if (i < j)
                {
                    double tr = re[i]; re[i] = re[j]; re[j] = tr;
                    double ti = im[i]; im[i] = im[j]; im[j] = ti;
                }
            }

            double sign = inverse ? 1.0 : -1.0;
            for (int len = 2; len <= n; len <<= 1)
            {
                double ang = sign * 2.0 * Math.PI / len;
                double wlenR = Math.Cos(ang);
                double wlenI = Math.Sin(ang);
                int half = len >> 1;
                for (int i = 0; i < n; i += len)
                {
                    double wr = 1.0, wi = 0.0;
                    for (int k = 0; k < half; k++)
                    {
                        int u = i + k;
                        int v = u + half;
                        double xr = re[v] * wr - im[v] * wi;
                        double xi = re[v] * wi + im[v] * wr;
                        re[v] = re[u] - xr;
                        im[v] = im[u] - xi;
                        re[u] += xr;
                        im[u] += xi;
                        double nwr = wr * wlenR - wi * wlenI;
                        wi = wr * wlenI + wi * wlenR;
                        wr = nwr;
                    }
                }
            }

            if (inverse)
            {
                double inv = 1.0 / n;
                for (int i = 0; i < n; i++)
                {
                    re[i] *= inv;
                    im[i] *= inv;
                }
            }
        }

        public static double[] GenerateLogSweep(int n, double f0, double f1, double sr, double peakAmp)
        {
            var sig = new double[n];
            double tDur = (double)n / sr;
            double ratio = Math.Log(f1 / f0);
            double k = (2.0 * Math.PI * f0 * tDur) / ratio;
            int fadeIn = Math.Min(n / 10, Math.Max(16, (int)(0.01 * sr)));
            int fadeOut = Math.Min(n / 10, Math.Max(16, (int)(0.01 * sr)));

            for (int i = 0; i < n; i++)
            {
                double t = (double)i / sr;
                double phase = k * (Math.Exp((t / tDur) * ratio) - 1.0);
                double env = 1.0;
                if (i < fadeIn) env = 0.5 * (1.0 - Math.Cos(Math.PI * i / fadeIn));
                else if (i >= n - fadeOut) env = 0.5 * (1.0 - Math.Cos(Math.PI * (n - 1 - i) / fadeOut));
                sig[i] = Math.Sin(phase) * env * peakAmp;
            }
            return sig;
        }

        // Circular deconvolution via regularized frequency-domain inverse filter.
        // Peak lands at index 0 when sig starts at exact sweep sample 0.
        public static double[] Deconvolve(double[] sig, double[] sweep, int nFft, double f0, double f1, double sr)
        {
            var srRe = new double[nFft];
            var srIm = new double[nFft];
            var swRe = new double[nFft];
            var swIm = new double[nFft];

            int sc = Math.Min(sig.Length, nFft);
            for (int i = 0; i < sc; i++) srRe[i] = sig[i];
            int wc = Math.Min(sweep.Length, nFft);
            for (int i = 0; i < wc; i++) swRe[i] = sweep[i];

            Fft(srRe, srIm, false);
            Fft(swRe, swIm, false);

            // Compute max |S|^2 inside sweep band for regularization floor
            double maxPow = 1e-12;
            double df = sr / nFft;
            int bin0 = Math.Max(1, (int)Math.Floor(f0 / df));
            int bin1 = Math.Min(nFft / 2, (int)Math.Ceiling(f1 / df));
            for (int i = bin0; i <= bin1; i++)
            {
                double p = swRe[i] * swRe[i] + swIm[i] * swIm[i];
                if (p > maxPow) maxPow = p;
            }
            double reg = maxPow * 1e-3;

            var outRe = new double[nFft];
            var outIm = new double[nFft];
            for (int i = 0; i < nFft; i++)
            {
                double freq = (i <= nFft / 2 ? i : nFft - i) * df;
                double w = BandWindow(freq, f0, f1, 0.15);
                double p = swRe[i] * swRe[i] + swIm[i] * swIm[i];
                double denom = p + reg;
                // Y = X * conj(S) / (|S|^2 + reg) * w
                double cr = srRe[i] * swRe[i] + srIm[i] * swIm[i];
                double ci = srIm[i] * swRe[i] - srRe[i] * swIm[i];
                outRe[i] = (cr / denom) * w;
                outIm[i] = (ci / denom) * w;
            }

            Fft(outRe, outIm, true);
            return outRe;
        }

        /// <summary>Plain cross-correlation with the reference inside its band. Room rumble below the band stays out of it.</summary>
        public static double[] MatchedFilter(double[] sig, double[] reference, int nFft, double f0, double f1, double sr)
        {
            var aRe = new double[nFft]; var aIm = new double[nFft]; var bRe = new double[nFft]; var bIm = new double[nFft];
            Array.Copy(sig, aRe, Math.Min(sig.Length, nFft)); Array.Copy(reference, bRe, Math.Min(reference.Length, nFft));
            Fft(aRe, aIm, false); Fft(bRe, bIm, false);
            for (int i = 0; i < nFft; i++)
            {
                double w = BandWindow((i <= nFft / 2 ? i : nFft - i) * sr / nFft, f0 * 1.2, f1 * 0.93, 0.1);
                double re = (aRe[i] * bRe[i] + aIm[i] * bIm[i]) * w, im = (aIm[i] * bRe[i] - aRe[i] * bIm[i]) * w;
                aRe[i] = re; aIm[i] = im;
            }
            Fft(aRe, aIm, true);
            return aRe;
        }

        /// <summary>How far b lies behind a (samples, with a fraction), and how alike the two are (0..1).</summary>
        public static double Lag(double[] a, double[] b, int maxLag, out double alike)
        {
            double ea = 0, eb = 0; for (int i = 0; i < a.Length; i++) ea += a[i] * a[i]; for (int i = 0; i < b.Length; i++) eb += b[i] * b[i];
            var r = new double[2 * maxLag + 1]; int best = 0;
            for (int l = -maxLag; l <= maxLag; l++)
            {
                double x = 0; int i0 = Math.Max(0, -l), i1 = Math.Min(a.Length, b.Length - l);
                for (int i = i0; i < i1; i++) x += a[i] * b[i + l];
                r[l + maxLag] = Math.Abs(x); if (r[l + maxLag] > r[best]) best = l + maxLag;
            }
            alike = r[best] / Math.Max(1e-30, Math.Sqrt(ea * eb));
            double frac = 0;
            if (best > 0 && best < r.Length - 1) { double d = r[best - 1] - 2 * r[best] + r[best + 1]; if (Math.Abs(d) > 1e-30) frac = 0.5 * (r[best - 1] - r[best + 1]) / d; }
            return best - maxLag + Math.Max(-0.5, Math.Min(0.5, frac));
        }

        static double BandWindow(double f, double fLo, double fHi, double frac)
        {
            if (f <= 0) return 0.0;
            double loEdge = fLo * (1.0 - frac);
            double hiEdge = fHi * (1.0 + frac);
            if (f < loEdge || f > hiEdge) return 0.0;
            double w = 1.0;
            if (f < fLo && fLo > loEdge)
                w *= 0.5 * (1.0 - Math.Cos(Math.PI * (f - loEdge) / (fLo - loEdge)));
            if (f > fHi && hiEdge > fHi)
                w *= 0.5 * (1.0 - Math.Cos(Math.PI * (hiEdge - f) / (hiEdge - fHi)));
            return w;
        }

        public static double[] BandpassZeroPhase(double[] x, double fLo, double fHi, double sr)
        {
            int n = NextPow2(x.Length);
            var re = new double[n];
            var im = new double[n];
            for (int i = 0; i < x.Length; i++) re[i] = x[i];
            Fft(re, im, false);
            double df = sr / n;
            for (int i = 0; i < n; i++)
            {
                double f = (i <= n / 2 ? i : n - i) * df;
                double w = BandWindow(f, fLo, fHi, 0.2);
                re[i] *= w;
                im[i] *= w;
            }
            Fft(re, im, true);
            var y = new double[x.Length];
            Array.Copy(re, 0, y, 0, x.Length);
            return y;
        }

        public static double DetectOnsetSample(double[] ir, int searchStart, int searchEnd, double threshDbBelowPeak, double sr, out int peakIdx, out double peakVal)
        {
            int n = ir.Length;
            int s0 = Math.Max(0, searchStart);
            int s1 = Math.Min(n - 1, searchEnd);
            peakIdx = s0;
            peakVal = 0.0;
            for (int i = s0; i <= s1; i++)
            {
                double a = Math.Abs(ir[i]);
                if (a > peakVal) { peakVal = a; peakIdx = i; }
            }
            if (peakVal <= 1e-12) return peakIdx;

            double thresh = peakVal * Math.Pow(10.0, threshDbBelowPeak / 20.0);
            int maxPre = Math.Max(8, (int)(0.040 * sr)); // an echo can be louder than the direct sound, up to 40 ms after it
            int scanFrom = Math.Max(s0, peakIdx - maxPre);
            for (int i = scanFrom; i <= peakIdx; i++)
            {
                double a = Math.Abs(ir[i]);
                if (a >= thresh)
                {
                    if (i > scanFrom)
                    {
                        double prev = Math.Abs(ir[i - 1]);
                        double frac = (a - prev) > 1e-12 ? (thresh - prev) / (a - prev) : 0.0;
                        return (i - 1) + Math.Max(0.0, Math.Min(1.0, frac));
                    }
                    return i;
                }
            }
            return peakIdx;
        }

        public static double[] ResampleLinear(double[] src, int srcRate, int dstRate)
        {
            if (srcRate == dstRate || srcRate <= 0 || dstRate <= 0) return src;
            double ratio = (double)dstRate / srcRate;
            int dstLen = (int)Math.Round(src.Length * ratio);
            var dst = new double[dstLen];
            for (int i = 0; i < dstLen; i++)
            {
                double pos = i / ratio;
                int idx = (int)Math.Floor(pos);
                double frac = pos - idx;
                if (idx >= src.Length - 1) dst[i] = src[src.Length - 1];
                else dst[i] = src[idx] * (1.0 - frac) + src[idx + 1] * frac;
            }
            return dst;
        }

        public static void WriteWavFloat32(string path, float[] mono, int sr)
        {
            int dataBytes = mono.Length * 4;
            using (var fs = new FileStream(path, FileMode.Create, FileAccess.Write))
            using (var bw = new BinaryWriter(fs))
            {
                bw.Write(Encoding.ASCII.GetBytes("RIFF"));
                bw.Write(36 + dataBytes);
                bw.Write(Encoding.ASCII.GetBytes("WAVE"));
                bw.Write(Encoding.ASCII.GetBytes("fmt "));
                bw.Write(16);
                bw.Write((short)3);         // IEEE float
                bw.Write((short)1);         // mono
                bw.Write(sr);
                bw.Write(sr * 4);
                bw.Write((short)4);
                bw.Write((short)32);
                bw.Write(Encoding.ASCII.GetBytes("data"));
                bw.Write(dataBytes);
                for (int i = 0; i < mono.Length; i++) bw.Write(mono[i]);
            }
        }

        public static float[] ReadWavMono(string path, out int sr)
        {
            sr = 48000;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read))
            using (var br = new BinaryReader(fs))
            {
                if (fs.Length < 44) throw new InvalidDataException("WAV file too short");
                string riff = Encoding.ASCII.GetString(br.ReadBytes(4));
                br.ReadInt32(); // file size
                string wave = Encoding.ASCII.GetString(br.ReadBytes(4));
                if (riff != "RIFF" || wave != "WAVE") throw new InvalidDataException("not a RIFF/WAVE file");

                int audioFmt = 0, ch = 0, bits = 0;
                byte[] data = null;
                while (fs.Position + 8 <= fs.Length)
                {
                    string id = Encoding.ASCII.GetString(br.ReadBytes(4));
                    int sz = br.ReadInt32();
                    if (sz < 0 || fs.Position + sz > fs.Length + 1) break;
                    long next = fs.Position + sz + (sz & 1);
                    if (id == "fmt " && sz >= 16)
                    {
                        audioFmt = br.ReadUInt16();
                        ch = br.ReadUInt16();
                        sr = br.ReadInt32();
                        br.ReadInt32(); // byteRate
                        br.ReadUInt16(); // blockAlign
                        bits = br.ReadUInt16();
                        if (audioFmt == 0xFFFE && sz >= 40)
                        {
                            br.ReadUInt16(); // cbSize
                            br.ReadUInt16(); // validBits
                            br.ReadUInt32(); // mask
                            byte[] guid = br.ReadBytes(16);
                            audioFmt = guid[0]; // 1=PCM, 3=IEEE float
                        }
                    }
                    else if (id == "data")
                    {
                        int actual = (int)Math.Min(sz, fs.Length - fs.Position);
                        data = br.ReadBytes(actual);
                    }
                    if (next <= fs.Length) fs.Position = next;
                    else break;
                }

                if (data == null || ch <= 0 || bits <= 0) throw new InvalidDataException("WAV missing fmt/data chunk");
                int frameBytes = ch * (bits / 8);
                int frames = data.Length / frameBytes;
                var mono = new float[frames];
                for (int i = 0; i < frames; i++)
                {
                    int off = i * frameBytes;
                    if (audioFmt == 3 && bits == 32)
                        mono[i] = BitConverter.ToSingle(data, off);
                    else if (audioFmt == 1 && bits == 16)
                        mono[i] = BitConverter.ToInt16(data, off) / 32768.0f;
                    else if (audioFmt == 1 && bits == 24)
                    {
                        int v = data[off] | (data[off + 1] << 8) | ((sbyte)data[off + 2] << 16);
                        mono[i] = v / 8388608.0f;
                    }
                    else throw new InvalidDataException("unsupported WAV format (fmt=" + audioFmt + " bits=" + bits + ")");
                }
                return mono;
            }
        }
    }

    public static class ProbeSignal
    {
        public const int SampleRate = 48000;
        public const int FullSweepFrames = 262144;  // 2^18 (~5.46 s)
        public const int QuickSweepFrames = 131072; // 2^17 (~2.73 s)
        public const double MinProbeDb = -40.0;
        public const double MaxProbeDb = -12.0;

        public static double ClampProbeDb(double db)
        {
            if (double.IsNaN(db) || double.IsInfinity(db)) return MinProbeDb;
            return Math.Max(MinProbeDb, Math.Min(MaxProbeDb, db));
        }

        public static ProbePlan BuildPlan(int channels, bool quick, bool includePair, double sweepPeakDb)
        {
            int chCount = channels == 8 ? 8 : 6;
            var plan = new ProbePlan
            {
                SampleRate = SampleRate,
                Channels = chCount,
                Mask = TestSignal.MaskFor(chCount),
                LeadFrames = SampleRate,
                RefFrames = (int)(0.30 * SampleRate),
                GapFrames = (int)(0.15 * SampleRate),
                SweepFrames = quick ? QuickSweepFrames : FullSweepFrames,
                DecayFrames = quick ? (int)(1.0 * SampleRate) : (int)(1.5 * SampleRate),
                SweepPeakDb = Math.Max(-36.0, Math.Min(-12.0, sweepPeakDb)),
                LfePeakDb = Math.Max(-42.0, Math.Min(-18.0, sweepPeakDb - 6.0))
            };

            int pos = plan.LeadFrames;
            foreach (var sp in TestSignal.OrderFor(chCount))
            {
                var b = new ProbeChannel
                {
                    Name = sp.Name,
                    Label = sp.Label,
                    Slot = sp.Slot,
                    IsLfe = sp.Name == "LFE",
                    IsPair = false,
                    RefStart = pos,
                    SweepStart = pos + plan.RefFrames + plan.GapFrames
                };
                b.SweepEnd = b.SweepStart + plan.SweepFrames;
                b.BlockEnd = b.SweepEnd + plan.DecayFrames;
                plan.Blocks.Add(b);
                pos = b.BlockEnd;
            }

            if (includePair)
            {
                var p = new ProbeChannel
                {
                    Name = "FL+FR",
                    Label = "Stereo Pair (FL+FR)",
                    Slot = 0,
                    IsPair = true,
                    IsLfe = false,
                    RefStart = pos,
                    SweepStart = pos + plan.RefFrames + plan.GapFrames
                };
                p.SweepEnd = p.SweepStart + plan.SweepFrames;
                p.BlockEnd = p.SweepEnd + plan.DecayFrames;
                plan.Blocks.Add(p);
                pos = p.BlockEnd;
            }

            plan.TotalFrames = pos + (int)(0.5 * SampleRate);
            return plan;
        }

        public static byte[] BuildLevelProbePcm16(int channels, double rmsDb)
        {
            int chCount = channels == 8 ? 8 : 6;
            double clampedDb = ClampProbeDb(rmsDb);
            int toneFrames = (int)(1.5 * SampleRate);
            int tailFrames = (int)(0.3 * SampleRate);
            double[] baseMono = TestSignal.GenerateMono(false, toneFrames, 777);
            // GenerateMono is normalized to -30 dBFS RMS; scale to clampedDb
            double scale = Math.Pow(10.0, (clampedDb - TestSignal.TargetRmsDb) / 20.0);
            // Divide by sqrt(2) across FL+FR so combined acoustic power matches target
            scale *= 0.70710678;
            var pcm = new byte[(toneFrames + tailFrames) * chCount * 2];
            for (int i = 0; i < toneFrames; i++)
            {
                double v = baseMono[i] * scale;
                if (v > 0.95) v = 0.95;
                else if (v < -0.95) v = -0.95;
                short s = (short)Math.Round(v * 32767.0);
                int offL = (i * chCount + 0) * 2;
                int offR = (i * chCount + 1) * 2;
                pcm[offL] = (byte)(s & 0xFF); pcm[offL + 1] = (byte)((s >> 8) & 0xFF);
                pcm[offR] = (byte)(s & 0xFF); pcm[offR + 1] = (byte)((s >> 8) & 0xFF);
            }
            return pcm;
        }

        public static byte[] BuildSweepPcm16(ProbePlan plan)
        {
            double refAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
            double swAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
            double lfeAmp = Math.Pow(10.0, plan.LfePeakDb / 20.0);

            double[] refSweep = RoomDsp.GenerateLogSweep(plan.RefFrames, plan.RefF0, plan.RefF1, plan.SampleRate, refAmp);
            double[] fullSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.SweepF0, plan.SweepF1, plan.SampleRate, swAmp);
            double[] lfeSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.LfeF0, plan.LfeF1, plan.SampleRate, lfeAmp);

            int ch = plan.Channels;
            var pcm = new byte[plan.TotalFrames * ch * 2];

            foreach (var b in plan.Blocks)
            {
                // FL timing reference always goes to slot 0 (FL)
                for (int i = 0; i < refSweep.Length; i++)
                {
                    short s = (short)Math.Round(Math.Max(-0.98, Math.Min(0.98, refSweep[i])) * 32767.0);
                    int off = ((b.RefStart + i) * ch + 0) * 2;
                    pcm[off] = (byte)(s & 0xFF);
                    pcm[off + 1] = (byte)((s >> 8) & 0xFF);
                }

                double[] sw = b.IsLfe ? lfeSweep : fullSweep;
                for (int i = 0; i < sw.Length; i++)
                {
                    if (b.IsPair)
                    {
                        double v = sw[i] * 0.70710678;
                        short s = (short)Math.Round(Math.Max(-0.98, Math.Min(0.98, v)) * 32767.0);
                        int o0 = ((b.SweepStart + i) * ch + 0) * 2;
                        int o1 = ((b.SweepStart + i) * ch + 1) * 2;
                        pcm[o0] = (byte)(s & 0xFF); pcm[o0 + 1] = (byte)((s >> 8) & 0xFF);
                        pcm[o1] = (byte)(s & 0xFF); pcm[o1 + 1] = (byte)((s >> 8) & 0xFF);
                    }
                    else
                    {
                        short s = (short)Math.Round(Math.Max(-0.98, Math.Min(0.98, sw[i])) * 32767.0);
                        int off = ((b.SweepStart + i) * ch + b.Slot) * 2;
                        pcm[off] = (byte)(s & 0xFF);
                        pcm[off + 1] = (byte)((s >> 8) & 0xFF);
                    }
                }
            }

            return pcm;
        }

        /// <summary>Equalizer APO's own channel names; it skips one it does not know without a word.</summary>
        static string ApoName(string n) { return n == "FL" ? "L" : n == "FR" ? "R" : n == "BL" ? "RL" : n == "BR" ? "RR" : n; }

        public static string BuildRoomTxt(RoomAnalysis a, DateTime when, int seat = 0, string name = "")
        {
            var sb = new StringBuilder();
            sb.AppendLine("# Roomfill room correction (generated by RoomfillDash R1, cut-only levels + delays)");
            sb.AppendLine("# Date: " + when.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture));
            sb.AppendLine("# roomfill-room-enabled=1");
            sb.AppendLine("# Seat: " + seat + " " + name);
            sb.AppendLine("# Optimizer: " + RoomProbeAnalyzer.Version);
            sb.AppendLine("# Note: covers PC PCM through Equalizer APO only (not TV apps / bitstream passthrough).");
            sb.AppendLine("Stage: post-mix");
            sb.AppendLine("If: inputChannelCount == " + a.LayoutCh);
            foreach (var ch in a.Channels)
            {
                double trim = Math.Max(-12.0, Math.Min(0.0, ch.TrimDb));
                double delay = Math.Max(0.0, Math.Min(20.0, ch.DelayMs));
                sb.AppendLine("Channel: " + ApoName(ch.Name));
                sb.AppendLine("Preamp: " + trim.ToString("0.00;-0.00;0.00", CultureInfo.InvariantCulture) + " dB");
                sb.AppendLine("Delay: " + delay.ToString("0.00", CultureInfo.InvariantCulture) + " ms");
            }
            sb.AppendLine("Channel: all");
            sb.AppendLine("EndIf:");
            return sb.ToString().Replace("\r\n", "\n").Replace("\n", "\r\n");
        }

        public static bool ValidateRoomTxt(string text, out List<string> issues)
        {
            issues = new List<string>();
            if (string.IsNullOrEmpty(text)) { issues.Add("room.txt is empty"); return false; }
            int preCount = 0;
            foreach (string raw in text.Split(new[] { "\r\n", "\n" }, StringSplitOptions.None))
            {
                string line = raw.Trim();
                if (line.Length == 0 || line.StartsWith("#")) continue;
                var mp = Regex.Match(line, @"^Preamp:\s*(-?\d+(?:\.\d+)?)\s*dB$", RegexOptions.IgnoreCase);
                if (mp.Success)
                {
                    preCount++;
                    double g;
                    if (!double.TryParse(mp.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out g))
                        issues.Add("invalid Preamp value: " + line);
                    else if (g > 0.0001)
                        issues.Add("Preamp must be cut-only (<= 0 dB): " + line);
                    else if (g < -12.0001)
                        issues.Add("Preamp cut deeper than -12 dB: " + line);
                    continue;
                }
                var md = Regex.Match(line, @"^Delay:\s*(-?\d+(?:\.\d+)?)\s*ms$", RegexOptions.IgnoreCase);
                if (md.Success)
                {
                    double d;
                    if (!double.TryParse(md.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out d))
                        issues.Add("invalid Delay value: " + line);
                    else if (d < -0.0001 || d > 20.0001)
                        issues.Add("Delay out of 0..20 ms safety range: " + line);
                    continue;
                }
            }
            if (preCount == 0) issues.Add("no Preamp entries found in room.txt");
            return issues.Count == 0;
        }
    }

    public static class RoomProbeAnalyzer
    {
        public static ProbeSeatRecord AnalyzeSeat(ProbePlan plan, float[] phoneRaw, int phoneSr, int seatNum, string wavPath)
        {
            var rec = new ProbeSeatRecord
            {
                Seat = seatNum,
                UploadedAt = DateTime.Now.ToString("HH:mm:ss"),
                WavPath = wavPath ?? "",
                SampleRate = phoneSr,
                Frames = phoneRaw != null ? phoneRaw.Length : 0,
                RefsTotal = plan.Blocks.Count
            };

            if (phoneRaw == null || phoneRaw.Length < plan.SampleRate * 2)
            {
                rec.Error = "recording is too short";
                return rec;
            }

            var phone = new double[phoneRaw.Length];
            for (int i = 0; i < phoneRaw.Length; i++) phone[i] = phoneRaw[i];
            if (phoneSr > 0 && phoneSr != plan.SampleRate)
                phone = RoomDsp.ResampleLinear(phone, phoneSr, plan.SampleRate);

            int sr = plan.SampleRate;
            double refAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
            double[] refSweep = RoomDsp.GenerateLogSweep(plan.RefFrames, plan.RefF0, plan.RefF1, sr, refAmp);

            // Step 1: find all timing chirps together. One alone can be mistaken for a sweep running through the same band.
            int nb = plan.Blocks.Count, nRefFft = 65536, hop = nRefFft - plan.RefFrames;
            const int Cell = 480;      // 10 ms
            var cells = new double[phone.Length / Cell + 1];
            var refWin = new double[nRefFft];
            var corr = new double[phone.Length];
            for (int start = 0; start < phone.Length; start += hop)
            {
                Array.Clear(refWin, 0, nRefFft);
                Array.Copy(phone, start, refWin, 0, Math.Min(nRefFft, phone.Length - start));
                double[] part = RoomDsp.MatchedFilter(refWin, refSweep, nRefFft, plan.RefF0, plan.RefF1, sr);
                for (int i = 0; i < hop && start + i < phone.Length; i++)
                {
                    double v = Math.Abs(part[i]); corr[start + i] = v;
                    if (v > cells[(start + i) / Cell]) cells[(start + i) / Cell] = v;
                }
            }
            int bestCell = -1; double bestScore = 0;
            for (int t = 0; t < cells.Length; t++)
            {
                double worst = double.MaxValue;
                foreach (var b in plan.Blocks)
                {
                    int at = t + (b.RefStart - plan.Blocks[0].RefStart) / Cell; double m = 0;
                    for (int j = Math.Max(0, at - 2); j <= at + 2 && j < cells.Length; j++) m = Math.Max(m, cells[j]);
                    worst = Math.Min(worst, m);
                    if (worst <= bestScore) break;
                }
                if (worst > bestScore) { bestScore = worst; bestCell = t; }
            }
            double usual = cells.OrderBy(x => x).ElementAt(cells.Length / 2);
            if (bestCell >= 0 && bestScore > 4 * usual)
            {
                // Step 2a: the chirps' own impulse responses. The first gives the clock's zero, the others follow it by likeness.
                int pad = (int)(0.1 * sr);
                int t0 = Math.Max(0, (bestCell - 2) * Cell);
                for (int i = t0; i < Math.Min(corr.Length, (bestCell + 3) * Cell); i++) if (corr[i] > corr[t0]) t0 = i;
                var refAt = new double[nb]; double[] first = null; double onset0 = 0;
                for (int k = 0; k < nb; k++)
                {
                    int q = t0 + plan.Blocks[k].RefStart - plan.Blocks[0].RefStart - pad;
                    var seg = new double[plan.RefFrames + 2 * pad];
                    for (int i = 0; i < seg.Length; i++) if (q + i >= 0 && q + i < phone.Length) seg[i] = phone[q + i];
                    double[] full = RoomDsp.Deconvolve(seg, refSweep, nRefFft, plan.RefF0, plan.RefF1, sr);
                    var ir = new double[2 * pad]; Array.Copy(full, ir, ir.Length);
                    double alike = 1, lag = 0;
                    if (k == 0) { int pi; double pv; onset0 = RoomDsp.DetectOnsetSample(ir, pad - (int)(0.045 * sr), pad + (int)(0.045 * sr), -12.0, sr, out pi, out pv); first = ir; }
                    else lag = RoomDsp.Lag(first, ir, (int)(0.03 * sr), out alike);
                    if (alike >= 0.5) rec.RefsMatched++;
                    refAt[k] = q + onset0 + lag;
                }
                // The phone's clock runs a little differently; a step that stands out is sound that skipped.
                var skew = new double[Math.Max(1, nb - 1)];
                for (int k = 0; k + 1 < nb; k++) { double n = plan.Blocks[k + 1].RefStart - plan.Blocks[k].RefStart; skew[k] = (refAt[k + 1] - refAt[k] - n) / n; }
                double drift = skew.OrderBy(x => x).ElementAt(skew.Length / 2), sumSqR = 0; int calm = 0;
                var skipped = new double[nb];
                for (int k = 0; k + 1 < nb; k++)
                {
                    double off = (skew[k] - drift) * (plan.Blocks[k + 1].RefStart - plan.Blocks[k].RefStart) / sr * 1000.0;
                    if (Math.Abs(off) > 1.0) skipped[k] = off; else { sumSqR += off * off; calm++; }
                }
                rec.ClockOffsetMs = (refAt[0] - plan.Blocks[0].RefStart) / sr * 1000.0;
                rec.ClockDriftPpm = drift * 1e6;
                rec.ClockRmsMs = calm > 0 ? Math.Sqrt(sumSqR / calm) : 0;
                if (rec.RefsMatched < nb) { rec.Error = "only " + rec.RefsMatched + " of " + nb + " timing chirps are clear: turn the volume up a little, keep the room quiet and measure this seat again"; return rec; }
                var heard = new Dictionary<string, double[]>();

                // Step 2: deconvolve each channel block aligned to the linear clock model
                double swAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
                double lfeAmp = Math.Pow(10.0, plan.LfePeakDb / 20.0);
                double[] fullSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.SweepF0, plan.SweepF1, sr, swAmp);
                double[] lfeSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.LfeF0, plan.LfeF1, sr, lfeAmp);

                int prePad = (int)(0.05 * sr);
                int postPad = plan.DecayFrames;
                int segLen = prePad + plan.SweepFrames + postPad;
                int nFft = RoomDsp.NextPow2(segLen);

                for (int bi = 0; bi < nb; bi++)
                {
                    var b = plan.Blocks[bi];
                    var m = new ProbeChannelMeas { Name = b.Name, IsPair = b.IsPair, IsLfe = b.IsLfe };
                    double expectedStart = refAt[bi] + (b.SweepStart - b.RefStart) * (1 + drift);      // timed from its own chirp
                    int segStart = (int)Math.Round(expectedStart) - prePad;
                    var seg = new double[segLen];
                    for (int i = 0; i < segLen; i++)
                    {
                        int srcIdx = segStart + i;
                        if (srcIdx >= 0 && srcIdx < phone.Length) seg[i] = phone[srcIdx];
                    }

                    double f0 = b.IsLfe ? plan.LfeF0 : plan.SweepF0;
                    double f1 = b.IsLfe ? plan.LfeF1 : plan.SweepF1;
                    double[] sw = b.IsLfe ? lfeSweep : fullSweep;
                    double[] rawIr = RoomDsp.Deconvolve(seg, sw, nFft, f0, f1, sr);

                    double onsetLo = b.IsLfe ? 40.0 : 300.0;
                    double onsetHi = b.IsLfe ? 140.0 : 5000.0;
                    double[] bpOnset = RoomDsp.BandpassZeroPhase(rawIr, onsetLo, onsetHi, sr);

                    // Search around expected zero-delay index (= prePad) +/- 50 ms
                    int searchLo = Math.Max(0, prePad - (int)(0.03 * sr));
                    int searchHi = Math.Min(bpOnset.Length - 1, prePad + (int)(0.08 * sr));
                    int pkIdx; double pkVal;
                    double onsetIdx = RoomDsp.DetectOnsetSample(bpOnset, searchLo, searchHi, -15.0, sr, out pkIdx, out pkVal);

                    // Estimate noise floor from quiet tail of IR
                    int noiseLo = Math.Min(bpOnset.Length - 1, prePad + (int)(0.40 * sr));
                    int noiseHi = Math.Min(bpOnset.Length - 1, prePad + (int)(0.90 * sr));
                    double noiseSq = 0;
                    int noiseN = 0;
                    for (int i = noiseLo; i < noiseHi; i++) { noiseSq += bpOnset[i] * bpOnset[i]; noiseN++; }
                    double noiseRms = noiseN > 0 ? Math.Sqrt(noiseSq / noiseN) : 1e-9;
                    m.SnrDb = 20.0 * Math.Log10(Math.Max(1e-12, pkVal) / Math.Max(1e-12, noiseRms));

                    double exactDelaySamples = (onsetIdx - prePad) + (segStart + prePad - expectedStart);
                    m.ArrivalMs = (exactDelaySamples / sr) * 1000.0;

                    if (!b.IsLfe)
                    {
                        int on = (int)Math.Round(onsetIdx), w3 = (int)(0.003 * sr); double direct = 1e-30, echo = 1e-30;
                        for (int i = on - (int)(0.0005 * sr); i < on + (int)(0.0025 * sr); i++) direct += bpOnset[i] * bpOnset[i];
                        for (int q = on + (int)(0.0025 * sr); q < on + (int)(0.012 * sr); q += w3 / 6)
                        {
                            double e = 0; for (int i = q; i < q + w3; i++) e += bpOnset[i] * bpOnset[i];
                            echo = Math.Max(echo, e);
                        }
                        m.DirectDb = 10.0 * Math.Log10(direct / echo);
                    }

                    // Band energy for level (500 Hz - 2 kHz; LFE: 40 - 120 Hz)
                    double lvlLo = b.IsLfe ? 40.0 : 500.0;
                    double lvlHi = b.IsLfe ? 120.0 : 2000.0;
                    double[] bpLvl = RoomDsp.BandpassZeroPhase(rawIr, lvlLo, lvlHi, sr);
                    int eLo = Math.Max(0, (int)Math.Round(onsetIdx) - (int)(0.002 * sr));
                    int eHi = Math.Min(bpLvl.Length - 1, (int)Math.Round(onsetIdx) + (int)(0.050 * sr));
                    double sumSq = 0;
                    for (int i = eLo; i <= eHi; i++) sumSq += bpLvl[i] * bpLvl[i];
                    double energy = Math.Max(1e-15, sumSq);
                    // Compensate LFE sweep being -6 dB below full sweep so levels stay comparable
                    double lvlComp = b.IsLfe ? (plan.SweepPeakDb - plan.LfePeakDb) : 0.0;
                    m.LevelDb = 10.0 * Math.Log10(energy) + lvlComp;
                    m.Valid = m.SnrDb >= (b.IsLfe ? 10.0 : 18.0);      // plain noise gives 10 to 13
                    if (!m.Valid) m.Note = "low SNR (" + m.SnrDb.ToString("0.0", CultureInfo.InvariantCulture) + " dB)";
                    if (skipped[bi] != 0) { m.Valid = false; m.Note = "the sound skipped " + Math.Abs(skipped[bi]).ToString("0", CultureInfo.InvariantCulture) + " ms here"; }
                    var early = new double[(int)(0.1 * sr)]; Array.Copy(bpOnset, prePad - (int)(0.03 * sr), early, 0, early.Length); heard[b.Name] = early;
                    rec.Channels.Add(m);
                }
                if (PlayedAsStereo(rec, heard, sr)) rec.Error = StereoError;
            }
            else
            {
                rec.Error = "could not detect FL timing reference in recording (check mic & speaker volume)";
            }

            return rec;
        }

        public const string StereoError = "the soundbar got stereo, not surround: the rears played exactly what the fronts did, 3 dB lower. Check that the bar is on HDMI IN (on ARC the TV passes the sound on as stereo), then measure again";

        /// <summary>A stereo downmix: each rear comes from the same place at the same moment as the front beside it, 3 dB lower.</summary>
        static bool PlayedAsStereo(ProbeSeatRecord rec, Dictionary<string, double[]> heard, int sr)
        {
            int sides = 0;
            foreach (string side in new[] { "L", "R" })
            {
                string rear = heard.ContainsKey("S" + side) ? "S" + side : "B" + side;
                if (!heard.ContainsKey("F" + side) || !heard.ContainsKey(rear)) return false;
                double alike; RoomDsp.Lag(heard["F" + side], heard[rear], (int)(0.0003 * sr), out alike);
                var f = rec.Channels.First(x => x.Name == "F" + side); var r = rec.Channels.First(x => x.Name == rear);
                if (!f.Valid || !r.Valid) continue;      // a side the sound skipped on says nothing
                if (alike < 0.7 || Math.Abs(f.LevelDb - r.LevelDb - 3.0) > 1.0) return false;
                sides++;
            }
            return sides > 0;
        }

        /// <summary>Goes up when recordings are read, or corrections worked out, differently: saved seats are then learned anew from their recordings.</summary>
        public const int Version = 3;
        /// <summary>The most the bar is turned down (average of its three) so that weak rears can keep up. The rest is for the
        /// rears' own volume: more would only make everything quiet.</summary>
        const double MaxFrontCutDb = 6.0;

        public static RoomAnalysis Aggregate(int layoutCh, List<ProbeSeatRecord> seats)
        {
            var a = new RoomAnalysis { LayoutCh = layoutCh == 8 ? 8 : 6 };
            var usable = seats == null ? new List<ProbeSeatRecord>() : seats.Where(s => string.IsNullOrEmpty(s.Error) && s.Channels.Count > 0).ToList();
            a.SeatCount = usable.Count;
            if (usable.Count == 0)
            {
                a.Ok = false;
                var bad = seats == null ? null : seats.FirstOrDefault(x => !string.IsNullOrEmpty(x.Error));
                a.Error = bad != null ? bad.Error : "no valid seat recordings to analyze";
                return a;
            }

            var order = TestSignal.OrderFor(a.LayoutCh);
            foreach (var sp in order)
            {
                var meas = usable
                    .SelectMany(s => s.Channels)
                    .Where(m => m.Name == sp.Name && m.Valid)
                    .ToList();
                var cs = new RoomChannelSummary { Name = sp.Name, IsLfe = sp.Name == "LFE", SeatsValid = meas.Count };
                if (meas.Count > 0)
                {
                    cs.ArrivalMs = meas.Average(m => m.ArrivalMs);
                    cs.ArrivalSpreadMs = meas.Count > 1 ? (meas.Max(m => m.ArrivalMs) - meas.Min(m => m.ArrivalMs)) : 0.0;
                    cs.LevelDb = meas.Average(m => m.LevelDb);
                    cs.LevelSpreadDb = meas.Count > 1 ? (meas.Max(m => m.LevelDb) - meas.Min(m => m.LevelDb)) : 0.0;
                    cs.SnrDb = meas.Average(m => m.SnrDb);
                    cs.DirectDb = meas.Min(m => m.DirectDb);
                }
                else
                {
                    cs.Note = "no valid measurement";
                }
                a.Channels.Add(cs);
            }

            var mains = a.Channels.Where(c => !c.IsLfe && c.SeatsValid > 0).ToList();
            if (mains.Count == 0)
            {
                a.Ok = false;
                a.Error = "no main channels had sufficient SNR";
                return a;
            }

            var missing = a.Channels.Where(c => !c.IsLfe && c.SeatsValid == 0).Select(c => c.Name).ToArray();
            if (missing.Length > 0)
            {
                a.Ok = false;
                a.Error = "no valid measurement for " + string.Join(", ", missing) + ": check that speaker, then measure a seat again";
                a.SafetyIssues.Add(a.Error);
                a.Summary = a.Error;
                return a;
            }

            double maxArr = mains.Max(c => c.ArrivalMs);
            a.LevelSpreadDb = mains.Max(c => c.LevelDb) - mains.Min(c => c.LevelDb);
            double maxDelay = 0;
            foreach (var c in mains)
            {
                c.DelayMs = Math.Max(0.0, Math.Min(20.0, maxArr - c.ArrivalMs));
                maxDelay = Math.Max(maxDelay, c.DelayMs);
            }
            a.MaxDelayMs = maxDelay;
            if (maxArr - mains.Min(c => c.ArrivalMs) > 15.0)
                a.Notes.Add("Some speakers arrive more than 15 ms apart: check the wireless rears, then measure again.");

            // Levels, only ever down: the bar's three alike, the rears alike, then the louder group down to the other.
            var fronts = mains.Where(c => c.Name == "FL" || c.Name == "C" || c.Name == "FR").ToList();
            var rears = mains.Except(fronts).ToList();
            double frontLvl = fronts.Min(c => c.LevelDb), rearLvl = rears.Min(c => c.LevelDb);
            foreach (var c in fronts) c.TrimDb = frontLvl - c.LevelDb;
            foreach (var c in rears) c.TrimDb = rearLvl - c.LevelDb;
            double gap = frontLvl - rearLvl;      // > 0: the rears are the weak ones
            double cut = Math.Min(Math.Max(0, gap), Math.Max(0, MaxFrontCutDb + fronts.Average(c => c.TrimDb)));
            foreach (var c in fronts) c.TrimDb -= cut;
            if (gap < 0) foreach (var c in rears) c.TrimDb += gap;
            foreach (var c in mains) c.TrimDb = Math.Max(-12.0, Math.Min(0.0, c.TrimDb));
            a.RearShortDb = Math.Max(0, gap - cut);

            // The phone can't time the sub well, so it follows the front speakers: never later than the earliest of them, and as
            // much quieter as they are. The bar already balances the two, and that balance stays.
            var lfe = a.Channels.FirstOrDefault(c => c.IsLfe);
            if (lfe != null) { lfe.DelayMs = fronts.Min(c => c.DelayMs); lfe.TrimDb = Math.Max(-12.0, fronts.Average(c => c.TrimDb)); }

            double late = rears.Average(c => c.ArrivalMs) - fronts.Average(c => c.ArrivalMs), loud = rears.Average(c => c.LevelDb) - fronts.Average(c => c.LevelDb);
            a.Summary = string.Format(CultureInfo.InvariantCulture, "Uncorrected, the rears are {0:0.0} ms {1} and {2:0.0} dB {3} here.",
                Math.Abs(late), late < 0 ? "early" : "late", Math.Abs(loud), loud > 0 ? "louder" : "quieter");
            if (a.RearShortDb >= 1.0)
                a.Notes.Add("The rears stay " + a.RearShortDb.ToString("0", CultureInfo.InvariantCulture) + " dB too quiet here: raise the rear level on the bar, then measure again.");
            foreach (var c in rears.Where(x => x.DirectDb < -3.0))      // the bar itself can't be turned
                a.Notes.Add(c.Name + " reaches this seat mostly as echo: turn it towards the seat or clear what is in front of it.");

            a.ProposedRoomTxt = ProbeSignal.BuildRoomTxt(a, DateTime.Now);
            List<string> issues;
            a.SafetyOk = ProbeSignal.ValidateRoomTxt(a.ProposedRoomTxt, out issues);
            a.SafetyIssues = issues;
            a.Ok = a.SafetyOk;
            return a;
        }
    }

    public static class RoomTxtStore
    {
        public static string PathFor(string eqDir)
        {
            return string.IsNullOrEmpty(eqDir) ? "" : Path.Combine(eqDir, @"config\room.txt");
        }

        public static void Inspect(string roomTxtPath, out bool exists, out bool active)
        {
            exists = false;
            active = false;
            if (string.IsNullOrEmpty(roomTxtPath) || !File.Exists(roomTxtPath)) return;
            exists = true;
            try
            {
                string txt = Read(roomTxtPath);
                if (txt.Contains("# roomfill-room-enabled=0")) { active = false; return; }
                active = Regex.IsMatch(txt, @"^\s*(Preamp|Delay):", RegexOptions.Multiline | RegexOptions.IgnoreCase);
            }
            catch { }
        }

        // The window, the phone page and Equalizer APO all look at room.txt while a seat is switched: a look must not stop the
        // write (File.ReadAllText would), and a write waits a moment for whoever has it open.
        public static string Read(string path) { using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) using (var r = new StreamReader(f, Encoding.UTF8)) return r.ReadToEnd(); }
        static void Write(string path, string text)
        {
            for (int i = 0; ; i++) try { File.WriteAllText(path, text, new UTF8Encoding(false)); return; } catch (IOException) { if (i >= 20) throw; Thread.Sleep(25); }
        }

        /// <summary>Which seat room.txt is for (0: none, or made by hand) and which optimizer wrote it.</summary>
        public static int SeatIn(string roomTxtPath, out int optimizer)
        {
            optimizer = 0; int seat = 0;
            try
            {
                string txt = File.Exists(roomTxtPath) ? Read(roomTxtPath) : "";
                var m = Regex.Match(txt, @"^# Seat: (\d+)", RegexOptions.Multiline); if (m.Success) seat = int.Parse(m.Groups[1].Value);
                m = Regex.Match(txt, @"^# Optimizer: (\d+)", RegexOptions.Multiline); if (m.Success) optimizer = int.Parse(m.Groups[1].Value);
            }
            catch { }
            return seat;
        }

        public static bool SetEnabled(string roomTxtPath, bool enabled, out string error)
        {
            error = "";
            if (string.IsNullOrEmpty(roomTxtPath) || !File.Exists(roomTxtPath))
            {
                error = "no room.txt calibration file yet";
                return false;
            }
            try
            {
                string[] lines = File.ReadAllLines(roomTxtPath);
                var outLines = new List<string>(lines.Length + 1);
                bool sawFlag = false;
                foreach (string raw in lines)
                {
                    if (raw.StartsWith("# roomfill-room-enabled="))
                    {
                        outLines.Add("# roomfill-room-enabled=" + (enabled ? "1" : "0"));
                        sawFlag = true;
                        continue;
                    }
                    if (!enabled && Regex.IsMatch(raw, @"^\s*(Stage|Channel|Preamp|Delay):", RegexOptions.IgnoreCase))
                        outLines.Add("#OFF# " + raw);
                    else if (enabled && raw.StartsWith("#OFF# "))
                        outLines.Add(raw.Substring(6));
                    else
                        outLines.Add(raw);
                }
                if (!sawFlag) outLines.Insert(0, "# roomfill-room-enabled=" + (enabled ? "1" : "0"));
                Write(roomTxtPath, string.Join("\r\n", outLines.ToArray()) + "\r\n");
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        public static bool Apply(string roomTxtPath, string content, out string backupPath, out string error)
        {
            backupPath = "";
            error = "";
            List<string> issues;
            if (!ProbeSignal.ValidateRoomTxt(content, out issues))
            {
                error = "safety check failed: " + string.Join("; ", issues.ToArray());
                return false;
            }
            if (string.IsNullOrEmpty(roomTxtPath))
            {
                error = "Equalizer APO config path unavailable";
                return false;
            }
            try
            {
                string dir = Path.GetDirectoryName(roomTxtPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                int opt; bool ex, act; Inspect(roomTxtPath, out ex, out act);
                if (ex && act && SeatIn(roomTxtPath, out opt) == 0)      // someone's own; a seat's can be made again
                {
                    backupPath = roomTxtPath + ".bak-" + DateTime.Now.ToString("yyyyMMdd-HHmmss");
                    File.Copy(roomTxtPath, backupPath, true);
                }
                Write(roomTxtPath, content);
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }
    }

    public sealed class RoomProbeController
    {
        readonly object gate = new object();
        // Held by a run from "switch to off" until the mode and room.txt are restored, so runs never overlap.
        readonly object pathGate = new object();
        int pathUsers;
        DateTime restoredUtc = DateTime.MinValue;
        /// <summary>Set by the dashboard: why a probe may not start now ("" = free).</summary>
        public Func<string> OtherBusy;
        readonly Func<Ctx> getCtx;
        readonly Func<string, bool> setMode;
        readonly Action<string, Col> logEvent;
        readonly ISpeakerPlayer player;
        readonly string dataDir;
        readonly Func<string> getRoomTxtPath;

        string phase = "idle";
        int seq;
        string sessionId = "";
        string sessionDir = "";
        int layoutCh = 6;
        uint mask = 0x60Fu;
        int currentSeat = 1;
        double probeLevelDb = -40.0;
        double sweepPeakDb = -18.0;
        bool quickMode;
        string activeChannel = "";
        int progressPct;
        bool playing;
        string prevMode = "off";
        bool switchedOff;
        bool modeRestored;
        bool roomBypassed;
        string restoreMode = "off";
        string lastBy = "";
        string error = "";
        long uploadedBytes;
        long uploadTotalBytes;
        ProbeMicStatus mic = new ProbeMicStatus();
        ProbeLevelResult probeResult;
        ProbePlan currentPlan;
        List<SavedSeat> seats = new List<SavedSeat>();      // replaced, never changed
        bool learning;
        string newName = "";
        volatile bool cancelPlay;
        volatile bool cancelRun;
        int runGen;
        Thread worker;
        readonly Dictionary<int, FileStream> activeUploads = new Dictionary<int, FileStream>();
        readonly Dictionary<int, string> uploadPaths = new Dictionary<int, string>();

        public RoomProbeController(Func<Ctx> getCtx, Func<string, bool> setMode, Action<string, Col> logEvent, ISpeakerPlayer player, string dataDir, Func<string> getRoomTxtPath)
        {
            this.getCtx = getCtx;
            this.setMode = setMode;
            this.logEvent = logEvent;
            this.player = player;
            this.dataDir = dataDir;
            this.getRoomTxtPath = getRoomTxtPath;
            this.sessionId = DateTime.Now.ToString("yyyyMMdd-HHmmss");
        }

        public RoomProbeSnapshot Snapshot()
        {
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string rtPath = "";
            try { if (getRoomTxtPath != null) rtPath = getRoomTxtPath() ?? ""; } catch { }
            bool rtExists, rtActive;
            RoomTxtStore.Inspect(rtPath, out rtExists, out rtActive);
            int opt, inFile = RoomTxtStore.SeatIn(rtPath, out opt);

            lock (gate)
            {
                return new RoomProbeSnapshot
                {
                    Phase = phase,
                    Seq = seq,
                    SessionId = sessionId,
                    LayoutCh = pf.LayoutCh == 8 || pf.LayoutCh == 6 ? pf.LayoutCh : layoutCh,
                    MaskHex = "0x" + TestSignal.MaskFor(pf.LayoutCh == 8 || pf.LayoutCh == 6 ? pf.LayoutCh : layoutCh).ToString("X"),
                    CurrentSeat = currentSeat,
                    ProbeLevelDb = probeLevelDb,
                    SweepPeakDb = sweepPeakDb,
                    QuickMode = quickMode,
                    ActiveChannel = activeChannel,
                    ProgressPct = progressPct,
                    Playing = playing,
                    PrevMode = prevMode,
                    ModeRestored = modeRestored,
                    RoomBypassed = roomBypassed,
                    PreflightOk = pf.Ok,
                    PreflightIssues = pf.Issues,
                    Mic = new ProbeMicStatus
                    {
                        Secure = mic.Secure,
                        MicOk = mic.MicOk,
                        SampleRate = mic.SampleRate,
                        ProcessingOff = mic.ProcessingOff,
                        BadFlags = mic.BadFlags,
                        RmsDb = mic.RmsDb,
                        Clipping = mic.Clipping,
                        UpdatedAt = mic.UpdatedAt,
                        UpdatedUtc = mic.UpdatedUtc
                    },
                    ProbeResult = probeResult,
                    Seats = seats.ToList(),
                    Learning = learning,
                    ActiveSeat = rtActive || roomBypassed ? (inFile > 0 ? inFile : -1) : 0,
                    RoomTxtExists = rtExists,
                    RoomTxtActive = rtActive,
                    RoomTxtPath = rtPath,
                    LastBy = lastBy,
                    Error = error,
                    UploadedBytes = uploadedBytes,
                    UploadTotalBytes = uploadTotalBytes
                };
            }
        }

        string SeatsFile { get { return string.IsNullOrEmpty(dataDir) ? "" : Path.Combine(dataDir, "seats.txt"); } }

        /// <summary>A name fit for the file, the screen and its [buttons].</summary>
        public static string CleanName(string name, int id)
        {
            string n = Regex.Replace(name ?? "", @"[\p{C}\[\]""\\<>|]", " ").Trim();
            if (n.Length > 16) n = n.Substring(0, 16).Trim();
            return n.Length > 0 ? n : "Seat " + id;
        }

        /// <summary>Works the correction out from the recording (about 4 s).</summary>
        static void Learn(SavedSeat s)
        {
            try
            {
                int sr; float[] mono = RoomDsp.ReadWavMono(s.Wav, out sr);
                s.Heard = RoomProbeAnalyzer.AnalyzeSeat(ProbeSignal.BuildPlan(s.LayoutCh, s.Quick, true, s.PeakDb), mono, sr, s.Id, s.Wav);
                s.Fix = RoomProbeAnalyzer.Aggregate(s.LayoutCh, new List<ProbeSeatRecord> { s.Heard });
            }
            catch (Exception ex) { s.Heard = null; s.Fix = new RoomAnalysis { Error = "the recording can't be read: " + ex.Message }; }
        }

        static string Num(double v) { return v.ToString("0.###", CultureInfo.InvariantCulture); }

        /// <summary>What was heard, as one field of seats.txt: name,arrival,level,direct,snr;...</summary>
        static string HeardText(SavedSeat s)
        {
            if (s.Heard == null || !s.Fix.Ok) return "0\t";
            return RoomProbeAnalyzer.Version + "\t" + string.Join(";", s.Heard.Channels.Where(c => c.Valid && !c.IsPair).Select(c => string.Join(",", new[] { c.Name, Num(c.ArrivalMs), Num(c.LevelDb), Num(c.DirectDb), Num(c.SnrDb) })).ToArray());
        }

        static ProbeSeatRecord HeardFrom(string text, int id)
        {
            var r = new ProbeSeatRecord { Seat = id };
            foreach (string part in text.Split(';'))
            {
                var f = part.Split(','); var v = new double[4]; if (f.Length != 5) return null;
                for (int i = 0; i < 4; i++) if (!double.TryParse(f[i + 1], NumberStyles.Float, CultureInfo.InvariantCulture, out v[i])) return null;
                r.Channels.Add(new ProbeChannelMeas { Name = f[0], IsLfe = f[0] == "LFE", ArrivalMs = v[0], LevelDb = v[1], DirectDb = v[2], SnrDb = v[3], Valid = true });
            }
            return r;
        }

        /// <summary>Reads the saved seats. Those measured by an older version are learned anew from their recordings, in the background.</summary>
        public void Load()
        {
            var l = new List<SavedSeat>();
            try
            {
                foreach (string line in File.Exists(SeatsFile) ? File.ReadAllLines(SeatsFile, Encoding.UTF8) : new string[0])
                {
                    var f = line.Split('\t'); int id; DateTime at; double pk;
                    if (line.StartsWith("#") || f.Length < 7 || !int.TryParse(f[0], out id) || id < 1 || id > 9 || l.Any(x => x.Id == id)) continue;
                    DateTime.TryParse(f[3], CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
                    if (!double.TryParse(f[6], NumberStyles.Float, CultureInfo.InvariantCulture, out pk)) pk = -18;
                    var s = new SavedSeat { Id = id, Name = CleanName(f[1], id), Wav = f[2], Measured = at, LayoutCh = f[4] == "8" ? 8 : 6, Quick = f[5] == "quick", PeakDb = pk };
                    if (f.Length > 8 && f[7] == RoomProbeAnalyzer.Version.ToString() && (s.Heard = HeardFrom(f[8], id)) != null) s.Fix = RoomProbeAnalyzer.Aggregate(s.LayoutCh, new List<ProbeSeatRecord> { s.Heard });
                    l.Add(s);
                }
            }
            catch (Exception ex) { Emit("saved seats can't be read: " + ex.Message, Col.Red); }
            l = l.OrderBy(x => x.Id).ToList();
            lock (gate) { seats = l; learning = l.Any(x => x.Heard == null); currentSeat = FreeSeat(); seq++; }
            if (l.Count == 0) return;
            new Thread((ThreadStart)delegate
            {
                var old = l.Where(x => x.Heard == null).ToList();
                foreach (var o in old)
                {
                    var s = o.Named(o.Name); Learn(s);
                    lock (gate) { seats = seats.Select(x => { if (x.Id != s.Id || x.Wav != s.Wav) return x; s.Name = x.Name; return s; }).ToList(); seq++; }
                }
                List<SavedSeat> now; lock (gate) { learning = false; now = seats; seq++; }
                if (old.Count > 0) { Save(now); Emit(old.Count + " seat" + (old.Count == 1 ? "" : "s") + " learned from the recordings", Col.DarkCyan); }
                string rt = getRoomTxtPath != null ? getRoomTxtPath() : "", err; int opt, id = RoomTxtStore.SeatIn(rt, out opt), code; bool ex2, act;
                RoomTxtStore.Inspect(rt, out ex2, out act);
                if (act && id > 0 && opt < RoomProbeAnalyzer.Version && UseSeat(id, "relearned", out err, out code)) { }
            }) { IsBackground = true, Name = "RoomfillLearn", Priority = ThreadPriority.BelowNormal }.Start();
        }

        // Call under gate.
        int FreeSeat() { for (int i = 1; i <= 9; i++) if (!seats.Any(x => x.Id == i)) return i; return 9; }

        void Save(List<SavedSeat> l)
        {
            if (SeatsFile.Length == 0) return;
            try
            {
                var sb = new StringBuilder("# Roomfill's seats: number, name, recording, measured, channels, sweep, level, analysis version, what was heard. Deleting a line's last two fields makes Roomfill learn it from the recording again.\r\n");
                foreach (var s in l) sb.Append(string.Join("\t", new[] { s.Id.ToString(), s.Name, s.Wav, s.Measured.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture), s.LayoutCh.ToString(), s.Quick ? "quick" : "full", s.PeakDb.ToString("0.0", CultureInfo.InvariantCulture), HeardText(s) })).Append("\r\n");
                File.WriteAllText(SeatsFile + ".new", sb.ToString(), new UTF8Encoding(false));
                if (File.Exists(SeatsFile)) File.Delete(SeatsFile);
                File.Move(SeatsFile + ".new", SeatsFile);
            }
            catch (Exception ex) { Emit("seats not saved: " + ex.Message, Col.Red); }
        }

        /// <summary>Corrects the sound for one seat, or for none (0).</summary>
        public bool UseSeat(int id, string by, out string err, out int code)
        {
            err = ""; code = 409;
            Ctx c = null; try { if (getCtx != null) c = getCtx(); } catch { }
            if (Locked) { err = "sound probe is busy"; return false; }
            string other = OtherBusyReason(); if (other.Length > 0) { err = other; return false; }
            string rt = getRoomTxtPath != null ? getRoomTxtPath() : "";
            if (id == 0)
            {
                bool ex, act; RoomTxtStore.Inspect(rt, out ex, out act);
                if (act && !RoomTxtStore.SetEnabled(rt, false, out err)) return false;
                Emit("seat correction off (" + by + ")", Col.Yellow);
                code = 200; return true;
            }
            SavedSeat s; lock (gate) s = seats.FirstOrDefault(x => x.Id == id);
            if (s == null) { err = "seat " + id + " is not measured yet"; code = 404; return false; }
            if (!s.Fix.Ok) { err = s.Name + ": " + s.Fix.Error; return false; }
            if (c != null && c.Suspended) { err = "Roomfill is suspended"; return false; }
            int now = TestSignal.EvaluatePreflight(c).LayoutCh;
            if ((now == 6 || now == 8) && now != s.LayoutCh) { err = s.Name + " was measured in " + (s.LayoutCh == 8 ? "7.1" : "5.1") + ": measure it again"; return false; }
            string bak;
            lock (pathGate) if (!RoomTxtStore.Apply(rt, ProbeSignal.BuildRoomTxt(s.Fix, DateTime.Now, s.Id, s.Name), out bak, out err)) return false;
            lock (gate) { lastBy = by; seq++; }
            Emit("sound corrected for " + s.Name + " (" + by + ")", Col.Green);
            code = 200; return true;
        }

        /// <summary>Off, then each usable seat in turn. Says what it did.</summary>
        public string NextSeat(string by)
        {
            var st = Snapshot(); string err; int code;
            var ok = st.Seats.Where(x => x.Fix.Ok).ToList();
            if (ok.Count == 0) return st.Learning ? "learning the saved seats, a moment..." : "no measured seat yet: [M] room check first";
            var next = st.ActiveSeat < 0 ? null : ok.FirstOrDefault(x => x.Id > st.ActiveSeat);
            if (!UseSeat(next != null ? next.Id : 0, by, out err, out code)) return err;
            return next != null ? "corrected for " + next.Name + " (PC sound only)" : "seat correction off";
        }

        public bool RenameSeat(int id, string name, out string err)
        {
            err = ""; List<SavedSeat> l;
            lock (gate)
            {
                if (!seats.Any(x => x.Id == id)) { err = "no such seat"; return false; }
                name = CleanName(name, id);
                seats = l = seats.Select(x => x.Id == id ? x.Named(name) : x).ToList(); seq++;
            }
            Save(l); return true;
        }

        /// <summary>Takes a seat off the list. Its recording stays on the disk.</summary>
        public bool RemoveSeat(int id, string by, out string err)
        {
            int code; err = "";
            if (Snapshot().ActiveSeat == id && !UseSeat(0, by, out err, out code)) return false;
            List<SavedSeat> l;
            lock (gate)
            {
                if (!seats.Any(x => x.Id == id)) { err = "no such seat"; return false; }
                seats = l = seats.Where(x => x.Id != id).ToList(); currentSeat = FreeSeat(); seq++;
            }
            Save(l); return true;
        }

        /// <summary>True while a run plays or still has the mode / room.txt switched away.</summary>
        public bool Locked
        {
            get { lock (gate) return pathUsers > 0 || phase == "probing" || phase == "playing" || phase == "analyzing"; }
        }

        string OtherBusyReason()
        {
            try { return OtherBusy != null ? (OtherBusy() ?? "") : ""; } catch { return ""; }
        }

        // Call under gate. The dashboard's mode lags a restore by a refresh, so keep the known one until it settles.
        void CapturePrevMode(string current)
        {
            if (pathUsers == 0 && (DateTime.UtcNow - restoredUtc).TotalMilliseconds > 1000) prevMode = current;
        }

        void StartWorker(string name, ThreadStart body)
        {
            lock (gate) pathUsers++;
            worker = new Thread((ThreadStart)delegate
            {
                try
                {
                    lock (pathGate)
                    {
                        try { body(); }
                        finally { RestoreAudioPath(); }
                    }
                }
                finally { lock (gate) { pathUsers--; seq++; } }
            }) { IsBackground = true, Name = name };
            worker.Start();
        }

        public void UpdateMic(bool secure, bool micOk, int sampleRate, bool processingOff, string badFlags, double rmsDb, bool clipping)
        {
            lock (gate)
            {
                mic.Secure = secure;
                mic.MicOk = micOk;
                mic.SampleRate = sampleRate;
                mic.ProcessingOff = processingOff;
                mic.BadFlags = badFlags ?? "";
                mic.RmsDb = rmsDb;
                mic.Clipping = clipping;
                mic.UpdatedAt = DateTime.Now.ToString("HH:mm:ss");
                mic.UpdatedUtc = DateTime.UtcNow;
                seq++;
            }
        }

        public bool StartLevelProbe(double? requestedDb, string by, out string err, out int code)
        {
            err = ""; code = 200;
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string other = OtherBusyReason();
            if (other.Length > 0) { err = other; code = 409; return false; }
            int myRun;
            double levelDb;
            string origMode;
            lock (gate)
            {
                if (phase == "probing" || phase == "playing" || phase == "analyzing")
                {
                    err = "sound probe is busy"; code = 409; return false;
                }
                if (!pf.Ok)
                {
                    err = string.Join("; ", pf.Issues.ToArray()); code = 409; return false;
                }
                levelDb = ProbeSignal.ClampProbeDb(requestedDb.HasValue ? requestedDb.Value : probeLevelDb);
                probeLevelDb = levelDb;
                layoutCh = pf.LayoutCh;
                mask = TestSignal.MaskFor(layoutCh);
                CapturePrevMode(pf.CurrentMode);
                origMode = prevMode;
                runGen++;
                myRun = runGen;
                cancelRun = false;
                cancelPlay = false;
                playing = true;
                phase = "probing";
                activeChannel = "FL+FR";
                progressPct = 0;
                error = "";
                lastBy = by ?? "phone";
                seq++;
            }

            Emit("room probe: level check at " + levelDb.ToString("0", CultureInfo.InvariantCulture) + " dBFS", Col.Cyan);
            int chCount = pf.LayoutCh;
            StartWorker("RoomfillProbeLevel", delegate { RunProbeWorker(myRun, origMode, chCount, levelDb); });
            return true;
        }

        void RunProbeWorker(int myRun, string origMode, int chCount, double levelDb)
        {
            if (!PrepareAudioPath(myRun, origMode)) return;
            byte[] pcm = ProbeSignal.BuildLevelProbePcm16(chCount, levelDb);
            bool cancelled; string playErr;
            bool ok = player.PlayPcm16(pcm, chCount, ProbeSignal.SampleRate, TestSignal.MaskFor(chCount), delegate { return cancelPlay || cancelRun || myRun != runGen; }, out cancelled, out playErr);
            lock (gate)
            {
                if (myRun != runGen) return;
                playing = false;
                activeChannel = "";
                if (!ok && !cancelled)
                {
                    phase = "error";
                    error = playErr;
                    seq++;
                    Emit("room probe error: " + playErr, Col.Red);
                    return;
                }
                if (!cancelRun && phase == "probing")
                {
                    phase = "ready";
                    progressPct = 100;
                    seq++;
                }
            }
        }

        /// <summary>300 Hz to 8 kHz, where the sweeps are timed. Measured 2026-12-22: sweeps 15 dB over the room there read cleanly.</summary>
        const double GoodSnrDb = 6.0;

        public void RecordProbeResult(double noiseDb, double probeDb, double snrDb)
        {
            lock (gate)
            {
                probeResult = new ProbeLevelResult
                {
                    LevelDb = probeLevelDb,
                    NoiseDb = noiseDb,
                    ProbeDb = probeDb,
                    SnrDb = snrDb,
                    Ok = snrDb >= GoodSnrDb,
                    At = DateTime.Now.ToString("HH:mm:ss")
                };
                if (probeResult.Ok)
                {
                    // Set sweep peak based on probe level (+14 to +22 dB, clamped -24..-12 dBFS peak)
                    sweepPeakDb = Math.Max(-24.0, Math.Min(-12.0, probeLevelDb + 16.0));
                }
                seq++;
            }
            Emit("room probe SNR: " + snrDb.ToString("0.0", CultureInfo.InvariantCulture) + " dB" + (snrDb >= GoodSnrDb ? " (good)" : " (low, step up +6 dB)"), snrDb >= GoodSnrDb ? Col.Green : Col.Yellow);
        }

        public bool StartSeatPlay(int seatNum, bool quick, string by, out string err, out int code, string name = "")
        {
            err = ""; code = 200;
            if (seatNum < 1 || seatNum > 9) { err = "seat must be 1..9"; code = 400; return false; }
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string other = OtherBusyReason();
            if (other.Length > 0) { err = other; code = 409; return false; }
            int myRun;
            string origMode;
            ProbePlan plan;
            lock (gate)
            {
                if (phase == "probing" || phase == "playing" || phase == "analyzing")
                {
                    err = "sound probe is busy"; code = 409; return false;
                }
                if (!pf.Ok)
                {
                    err = string.Join("; ", pf.Issues.ToArray()); code = 409; return false;
                }
                layoutCh = pf.LayoutCh;
                mask = TestSignal.MaskFor(layoutCh);
                quickMode = quick;
                currentSeat = seatNum;
                newName = name ?? "";
                plan = ProbeSignal.BuildPlan(layoutCh, quickMode, true, sweepPeakDb);
                currentPlan = plan;
                CapturePrevMode(pf.CurrentMode);
                origMode = prevMode;
                runGen++;
                myRun = runGen;
                cancelRun = false;
                cancelPlay = false;
                playing = true;
                phase = "playing";
                progressPct = 0;
                activeChannel = plan.Blocks[0].Name;
                error = "";
                lastBy = by ?? "phone";
                seq++;
            }

            Emit("room probe: playing seat " + seatNum + " sweep (" + layoutCh + " ch, " + (quick ? "quick" : "full") + ")", Col.Cyan);
            StartWorker("RoomfillProbeSweep", delegate { RunSweepWorker(myRun, origMode, plan, seatNum); });
            return true;
        }

        void RunSweepWorker(int myRun, string origMode, ProbePlan plan, int seatNum)
        {
            if (!PrepareAudioPath(myRun, origMode)) return;
            byte[] pcm = ProbeSignal.BuildSweepPcm16(plan);
            var sw = System.Diagnostics.Stopwatch.StartNew();
            int totalMs = (int)((double)plan.TotalFrames / plan.SampleRate * 1000.0);

            // Progress updater thread
            var progDone = new ManualResetEvent(false);
            ThreadPool.QueueUserWorkItem(delegate
            {
                while (!progDone.WaitOne(150))
                {
                    if (cancelRun || myRun != runGen) break;
                    long curFrame = (long)(sw.Elapsed.TotalSeconds * plan.SampleRate);
                    int pct = totalMs > 0 ? Math.Max(0, Math.Min(99, (int)(sw.Elapsed.TotalMilliseconds * 100.0 / totalMs))) : 0;
                    string chName = "";
                    foreach (var b in plan.Blocks)
                    {
                        if (curFrame >= b.RefStart && curFrame < b.BlockEnd) { chName = b.Name; break; }
                    }
                    lock (gate)
                    {
                        if (myRun == runGen && phase == "playing")
                        {
                            progressPct = pct;
                            if (chName.Length > 0) activeChannel = chName;
                        }
                    }
                }
            });

            bool cancelled; string playErr;
            bool ok = player.PlayPcm16(pcm, plan.Channels, plan.SampleRate, plan.Mask, delegate { return cancelPlay || cancelRun || myRun != runGen; }, out cancelled, out playErr);
            progDone.Set();

            lock (gate)
            {
                if (myRun != runGen) return;
                playing = false;
                activeChannel = "";
                if (!ok && !cancelled)
                {
                    phase = "error";
                    error = playErr;
                    seq++;
                    Emit("room probe error: " + playErr, Col.Red);
                    return;
                }
                if (!cancelRun && phase == "playing")
                {
                    phase = "uploading";
                    progressPct = 100;
                    seq++;
                }
            }
        }

        // Runs under pathGate; StartWorker always calls RestoreAudioPath afterwards, whatever happens here.
        bool PrepareAudioPath(int myRun, string origMode)
        {
            if (cancelRun || myRun != runGen) return false;
            string rtPath = "";
            try { if (getRoomTxtPath != null) rtPath = getRoomTxtPath() ?? ""; } catch { }
            bool ex, act;
            RoomTxtStore.Inspect(rtPath, out ex, out act);
            if (ex && act)
            {
                string berr;
                if (!RoomTxtStore.SetEnabled(rtPath, false, out berr))
                {
                    FailRun(myRun, "could not bypass room.txt before measuring: " + berr);
                    return false;
                }
                lock (gate) roomBypassed = true;
            }

            if (origMode != "off" && setMode != null)
            {
                // Marked first: a switch that fails or times out may still have taken effect.
                lock (gate) { switchedOff = true; modeRestored = false; restoreMode = origMode; }
                bool ok = false;
                try { ok = setMode("off"); } catch { ok = false; }
                if (cancelRun || myRun != runGen) return false;
                if (!ok)
                {
                    FailRun(myRun, "failed to switch Roomfill to off before measuring");
                    return false;
                }
                for (int i = 0; i < 15; i++)
                {
                    if (cancelRun || myRun != runGen) return false;
                    Thread.Sleep(20);
                }
            }
            return true;
        }

        void FailRun(int myRun, string why)
        {
            lock (gate)
            {
                if (myRun != runGen || cancelRun) return;
                phase = "error";
                playing = false;
                activeChannel = "";
                error = why;
                seq++;
            }
            Emit(why, Col.Red);
        }

        void RestoreAudioPath()
        {
            bool doMode, doRoom;
            string mode;
            lock (gate)
            {
                doMode = switchedOff; switchedOff = false; mode = restoreMode;
                doRoom = roomBypassed; roomBypassed = false;
            }
            if (doRoom)
            {
                string rtPath = "", e = "";
                try { if (getRoomTxtPath != null) rtPath = getRoomTxtPath() ?? ""; } catch { }
                if (!RoomTxtStore.SetEnabled(rtPath, true, out e))
                    Emit("room probe could not re-enable room.txt: " + e, Col.Red);
            }
            if (doMode && setMode != null)
            {
                bool ok = false;
                try { ok = setMode(mode); } catch { ok = false; }
                lock (gate) { modeRestored = ok; restoredUtc = DateTime.UtcNow; seq++; }
                if (ok) Emit("room probe restored mode -> " + mode, Col.DarkCyan);
                else Emit("room probe could not restore mode -> " + mode, Col.Red);
            }
        }

        public bool HandleUploadChunk(int seatNum, long offset, long total, bool done, byte[] chunk, out string err, out int code)
        {
            err = ""; code = 200;
            if (seatNum < 1 || seatNum > 9) { err = "invalid seat number"; code = 400; return false; }
            if (chunk == null || chunk.Length == 0) { err = "empty upload chunk"; code = 400; return false; }
            if (chunk.Length > 2 * 1024 * 1024) { err = "chunk too large (max 2 MB)"; code = 413; return false; }
            if (total > 32 * 1024 * 1024 || offset < 0 || offset + chunk.Length > 32 * 1024 * 1024)
            {
                err = "recording too large (max 32 MB)"; code = 413; return false;
            }

            string path;
            ProbePlan planCopy;
            lock (gate)
            {
                if (string.IsNullOrEmpty(sessionDir))
                {
                    string baseDir = string.IsNullOrEmpty(dataDir) ? Path.GetTempPath() : Path.Combine(dataDir, "room");
                    sessionDir = Path.Combine(baseDir, sessionId);
                }
                if (!Directory.Exists(sessionDir)) Directory.CreateDirectory(sessionDir);

                FileStream fs;
                if (offset == 0 || !activeUploads.TryGetValue(seatNum, out fs))
                {
                    if (activeUploads.TryGetValue(seatNum, out fs)) { try { fs.Dispose(); } catch { } activeUploads.Remove(seatNum); }
                    path = Path.Combine(sessionDir, "seat-" + seatNum + "-" + DateTime.Now.ToString("HHmmss") + ".wav");      // never over an earlier one
                    fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read);
                    activeUploads[seatNum] = fs;
                    uploadPaths[seatNum] = path;
                }
                else
                {
                    path = uploadPaths[seatNum];
                }
                fs.Position = offset;
                fs.Write(chunk, 0, chunk.Length);
                uploadedBytes = offset + chunk.Length;
                uploadTotalBytes = Math.Max(total, uploadedBytes);
                phase = "uploading";
                planCopy = currentPlan;
                seq++;

                if (done)
                {
                    fs.Flush();
                    fs.Dispose();
                    activeUploads.Remove(seatNum);
                }
            }

            if (done)
            {
                string finalPath = path;
                ProbePlan plan = planCopy ?? ProbeSignal.BuildPlan(layoutCh, quickMode, true, sweepPeakDb);
                Emit("room probe: received seat " + seatNum + " (" + (uploadedBytes / 1024) + " KB), analyzing...", Col.Cyan);
                ThreadPool.QueueUserWorkItem(delegate { Measured(seatNum, finalPath, plan); });
            }
            return true;
        }

        /// <summary>A new recording: replaces the seat's earlier one only if it can be used.</summary>
        void Measured(int id, string path, ProbePlan plan)
        {
            var s = new SavedSeat { Id = id, Wav = path, Measured = DateTime.Now, LayoutCh = plan.Channels, Quick = plan.SweepFrames == ProbeSignal.QuickSweepFrames, PeakDb = plan.SweepPeakDb };
            Learn(s);
            List<SavedSeat> l = null; bool had;
            lock (gate)
            {
                var old = seats.FirstOrDefault(x => x.Id == id); had = old != null;
                s.Name = had ? old.Name : CleanName(newName, id);
                if (s.Fix.Ok) { seats = l = seats.Where(x => x.Id != id).Concat(new[] { s }).OrderBy(x => x.Id).ToList(); currentSeat = FreeSeat(); }
                else error = s.Name + ": " + s.Fix.Error + (had ? ". The earlier measurement stays." : "");
                phase = "ready"; seq++;
            }
            if (l == null) { Emit(s.Name + " not measured: " + s.Fix.Error, Col.Yellow); return; }
            Save(l);
            Emit(s.Name + " measured. " + s.Fix.Summary, Col.Green);
            string err; int code;
            if (Snapshot().ActiveSeat == id && !UseSeat(id, "measured again", out err, out code)) Emit(err, Col.Yellow);
        }

        public void Abort(string by)
        {
            lock (gate)
            {
                cancelRun = true;
                cancelPlay = true;
                playing = false;
                activeChannel = "";
                if (phase == "probing" || phase == "playing" || phase == "analyzing")
                    phase = "aborted";
                lastBy = by ?? "tui";
                seq++;
            }
            player.Stop();
            Emit("room probe aborted (" + (by ?? "tui") + ")", Col.Yellow);
        }

        public void AbortAndWait()
        {
            lock (gate)
            {
                cancelRun = true;
                cancelPlay = true;
                playing = false;
                activeChannel = "";
                if (phase == "probing" || phase == "playing" || phase == "analyzing") phase = "aborted";
                foreach (var kv in activeUploads) { try { kv.Value.Dispose(); } catch { } }
                activeUploads.Clear();
            }
            player.Stop();
            // The worker restores the mode itself; a mode switch may take up to 15 s each way.
            if (worker != null) { try { worker.Join(32000); } catch { } }
        }

        void Emit(string text, Col c)
        {
            if (logEvent != null) { try { logEvent(text, c); } catch { } }
        }
    }

    public static class RoomProbeJson
    {
        /// <summary>The seats and what each correction does, for the switcher and its map.</summary>
        public static void Seats(StringBuilder sb, RoomProbeSnapshot s)
        {
            sb.Append(",\"activeSeat\":").Append(s.ActiveSeat).Append(",\"learning\":").Append(s.Learning ? "true" : "false").Append(",\"seats\":[");
            for (int i = 0; i < s.Seats.Count; i++)
            {
                var t = s.Seats[i]; var a = t.Fix;
                if (i > 0) sb.Append(',');
                sb.Append("{\"id\":").Append(t.Id).Append(",\"name\":").Append(Json.Esc(t.Name)).Append(",\"measured\":").Append(Json.Esc(t.Measured.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture)))
                  .Append(",\"ok\":").Append(a.Ok ? "true" : "false").Append(",\"error\":").Append(Json.Esc(a.Error)).Append(",\"summary\":").Append(Json.Esc(a.Summary)).Append(",\"notes\":[");
                for (int j = 0; j < a.Notes.Count; j++) { if (j > 0) sb.Append(','); sb.Append(Json.Esc(a.Notes[j])); }
                sb.Append("],\"fix\":{");
                for (int j = 0; j < a.Channels.Count; j++)
                {
                    if (j > 0) sb.Append(',');
                    sb.Append(Json.Esc(a.Channels[j].Name)).Append(":[").Append(Json.Num(a.Channels[j].TrimDb)).Append(',').Append(Json.Num(a.Channels[j].DelayMs)).Append(']');
                }
                sb.Append("}}");
            }
            sb.Append(']');
        }

        public static string ToJson(RoomProbeSnapshot s)
        {
            if (s == null) return "{\"ok\":true,\"phase\":\"idle\",\"active\":false}";
            var sb = new StringBuilder(2048);
            sb.Append("{\"ok\":true");
            sb.Append(",\"phase\":").Append(Json.Esc(s.Phase));
            sb.Append(",\"active\":").Append(s.Active ? "true" : "false");
            sb.Append(",\"seq\":").Append(s.Seq);
            sb.Append(",\"sessionId\":").Append(Json.Esc(s.SessionId));
            sb.Append(",\"layoutCh\":").Append(s.LayoutCh);
            sb.Append(",\"mask\":").Append(Json.Esc(s.MaskHex));
            sb.Append(",\"currentSeat\":").Append(s.CurrentSeat);
            sb.Append(",\"probeLevelDb\":").Append(Json.Num(s.ProbeLevelDb));
            sb.Append(",\"sweepPeakDb\":").Append(Json.Num(s.SweepPeakDb));
            sb.Append(",\"quickMode\":").Append(s.QuickMode ? "true" : "false");
            sb.Append(",\"activeChannel\":").Append(Json.Esc(s.ActiveChannel));
            sb.Append(",\"progressPct\":").Append(s.ProgressPct);
            sb.Append(",\"playing\":").Append(s.Playing ? "true" : "false");
            sb.Append(",\"prevMode\":").Append(Json.Esc(s.PrevMode));
            sb.Append(",\"modeRestored\":").Append(s.ModeRestored ? "true" : "false");
            sb.Append(",\"preflightOk\":").Append(s.PreflightOk ? "true" : "false");
            sb.Append(",\"preflightIssues\":[");
            for (int i = 0; i < s.PreflightIssues.Count; i++) { if (i > 0) sb.Append(','); sb.Append(Json.Esc(s.PreflightIssues[i])); }
            sb.Append("],\"roomTxtExists\":").Append(s.RoomTxtExists ? "true" : "false");
            sb.Append(",\"roomTxtActive\":").Append(s.RoomTxtActive ? "true" : "false");
            sb.Append(",\"error\":").Append(Json.Esc(s.Error));
            sb.Append(",\"uploadedBytes\":").Append(s.UploadedBytes);
            sb.Append(",\"uploadTotalBytes\":").Append(s.UploadTotalBytes);

            var m = s.Mic ?? new ProbeMicStatus();
            sb.Append(",\"mic\":{\"secure\":").Append(m.Secure ? "true" : "false")
              .Append(",\"micOk\":").Append(m.MicOk ? "true" : "false")
              .Append(",\"sampleRate\":").Append(m.SampleRate)
              .Append(",\"processingOff\":").Append(m.ProcessingOff ? "true" : "false")
              .Append(",\"badFlags\":").Append(Json.Esc(m.BadFlags))
              .Append(",\"rmsDb\":").Append(Json.Num(m.RmsDb))
              .Append(",\"clipping\":").Append(m.Clipping ? "true" : "false")
              .Append(",\"updatedAt\":").Append(Json.Esc(m.UpdatedAt)).Append('}');

            if (s.ProbeResult != null)
            {
                sb.Append(",\"probeResult\":{\"levelDb\":").Append(Json.Num(s.ProbeResult.LevelDb))
                  .Append(",\"noiseDb\":").Append(Json.Num(s.ProbeResult.NoiseDb))
                  .Append(",\"probeDb\":").Append(Json.Num(s.ProbeResult.ProbeDb))
                  .Append(",\"snrDb\":").Append(Json.Num(s.ProbeResult.SnrDb))
                  .Append(",\"ok\":").Append(s.ProbeResult.Ok ? "true" : "false")
                  .Append(",\"at\":").Append(Json.Esc(s.ProbeResult.At)).Append('}');
            }
            else sb.Append(",\"probeResult\":null");

            Seats(sb, s);
            sb.Append('}');
            return sb.ToString();
        }
    }

    public static class RoomProbeSelfTest
    {
        public static int Run()
        {
            int fail = 0;

            // 1. Probe level safety clamping
            Check("room: probe clamps floor to -40 dBFS", Math.Abs(ProbeSignal.ClampProbeDb(-80) - (-40.0)) < 1e-6, ref fail);
            Check("room: probe clamps ceiling to -12 dBFS", Math.Abs(ProbeSignal.ClampProbeDb(0) - (-12.0)) < 1e-6, ref fail);

            // 2. Plan layout & ordering (5.1 + FL+FR pair)
            var plan = ProbeSignal.BuildPlan(6, true, true, -18.0);
            Check("room: 5.1 plan has 7 blocks (6 + pair)", plan.Blocks.Count == 7 && plan.Blocks[6].IsPair, ref fail);

            // 3. Synthetic room recovery test (known delays + gains + phone clock offset + 150 ppm drift)
            var synthPlan = new ProbePlan
            {
                SampleRate = 48000,
                Channels = 6,
                Mask = 0x60Fu,
                LeadFrames = 9600,
                RefFrames = 14400,
                GapFrames = 4800,
                SweepFrames = 32768,
                DecayFrames = 9600,
                SweepPeakDb = -18.0,
                LfePeakDb = -24.0
            };
            int pos = synthPlan.LeadFrames;
            foreach (var sp in TestSignal.OrderFor(6))
            {
                var b = new ProbeChannel
                {
                    Name = sp.Name, Label = sp.Label, Slot = sp.Slot, IsLfe = sp.Name == "LFE",
                    RefStart = pos, SweepStart = pos + synthPlan.RefFrames + synthPlan.GapFrames
                };
                b.SweepEnd = b.SweepStart + synthPlan.SweepFrames;
                b.BlockEnd = b.SweepEnd + synthPlan.DecayFrames;
                synthPlan.Blocks.Add(b);
                pos = b.BlockEnd;
            }
            synthPlan.TotalFrames = pos + 9600;

            var delaysMs = new Dictionary<string, double> { { "FL", 0.0 }, { "C", 1.5 }, { "FR", 0.4 }, { "SR", 5.2 }, { "SL", 5.0 }, { "LFE", 8.5 } };
            var gainsDb = new Dictionary<string, double> { { "FL", -2.0 }, { "C", -1.0 }, { "FR", -2.5 }, { "SR", -6.0 }, { "SL", -5.5 }, { "LFE", -3.0 } };

            double offsetSamples = 0.420 * 48000.0; // 420 ms phone start offset
            double drift = 1.0 + 150e-6;            // +150 ppm phone clock drift
            byte[] pcm = ProbeSignal.BuildSweepPcm16(synthPlan);
            int totalPc = synthPlan.TotalFrames;
            int totalPhone = (int)Math.Ceiling((totalPc + 12000) * drift + offsetSamples);
            Func<Dictionary<string, double>, Dictionary<string, double>, int, float[]> record = delegate(Dictionary<string, double> delays, Dictionary<string, double> gains, int skipAt)
            {
            var phoneBuf = new float[totalPhone];
            var rng = new Random(42);
            // Simulate acoustic sum with per-channel delay & gain + clock offset/drift + low noise
            double[] pcMono = new double[totalPc + 2000];
            foreach (var b in synthPlan.Blocks)
            {
                double flDelay = delays["FL"] * 48.0;
                double flGain = Math.Pow(10.0, gains["FL"] / 20.0);
                for (int i = 0; i < synthPlan.RefFrames; i++)
                {
                    int off = ((b.RefStart + i) * 6 + 0) * 2;
                    short s = (short)(pcm[off] | (pcm[off + 1] << 8));
                    int dst = b.RefStart + i + (int)Math.Round(flDelay);
                    if (dst < pcMono.Length) pcMono[dst] += (s / 32767.0) * flGain;
                }
                double chDelay = delays[b.Name] * 48.0;
                double chGain = Math.Pow(10.0, gains[b.Name] / 20.0);
                for (int i = 0; i < synthPlan.SweepFrames; i++)
                {
                    int off = ((b.SweepStart + i) * 6 + b.Slot) * 2;
                    short s = (short)(pcm[off] | (pcm[off + 1] << 8));
                    int dst = b.SweepStart + i + (int)Math.Round(chDelay);
                    if (dst < pcMono.Length) pcMono[dst] += (s / 32767.0) * chGain;
                }
            }
            for (int n = 0; n < totalPhone; n++)
            {
                double pcPos = (n - offsetSamples) / drift - (skipAt > 0 && n > skipAt ? 480 : 0);
                double v = 0;
                if (pcPos >= 0 && pcPos < pcMono.Length - 1)
                {
                    int idx = (int)Math.Floor(pcPos);
                    double f = pcPos - idx;
                    v = pcMono[idx] * (1.0 - f) + pcMono[idx + 1] * f;
                }
                v += (rng.NextDouble() - 0.5) * 0.0004;
                phoneBuf[n] = (float)v;
            }

            return phoneBuf;
            };
            var phoneBuf0 = record(delaysMs, gainsDb, 0);
            var seatRec = RoomProbeAnalyzer.AnalyzeSeat(synthPlan, phoneBuf0, 48000, 1, "");
            Check("room: clock model matched all 6 refs", seatRec.RefsMatched == 6 && string.IsNullOrEmpty(seatRec.Error), ref fail);
            Check("room: recovered clock drift within 20 ppm", Math.Abs(seatRec.ClockDriftPpm - 150.0) < 20.0, ref fail);

            var folded = RoomProbeAnalyzer.AnalyzeSeat(synthPlan, record(new Dictionary<string, double> { { "FL", 0 }, { "C", 0 }, { "FR", 0.4 }, { "SR", 0.4 }, { "SL", 0 }, { "LFE", 0 } },
                new Dictionary<string, double> { { "FL", -2 }, { "C", -5 }, { "FR", -2 }, { "SR", -5 }, { "SL", -5 }, { "LFE", -60 } }, 0), 48000, 1, "");
            Check("room: a stereo downmix is noticed and refused", folded.Error == RoomProbeAnalyzer.StereoError && !RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { folded }).Ok, ref fail);
            int inFr = (int)(offsetSamples + synthPlan.Blocks[2].SweepStart + 10000);
            var jump = RoomProbeAnalyzer.AnalyzeSeat(synthPlan, record(delaysMs, gainsDb, inFr), 48000, 1, "");
            Check("room: a 10 ms skip spoils only the speaker it hit", jump.Error == "" && jump.Channels.Where(x => !x.Valid).Select(x => x.Name).SequenceEqual(new[] { "FR" }) && jump.Channels.All(x => x.Name == "FR" || x.IsLfe || Math.Abs(x.ArrivalMs - delaysMs[x.Name]) < 0.1), ref fail);
            Check("room: noise alone is refused", RoomProbeAnalyzer.AnalyzeSeat(synthPlan, record(delaysMs, gainsDb.ToDictionary(x => x.Key, x => -120.0), 0), 48000, 1, "").Error.Length > 0, ref fail);

            var agg = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { seatRec });
            Check("room: aggregate ok and safety verified", agg.Ok && agg.SafetyOk, ref fail);

            double maxDelayErr = 0.0;
            double maxGainErr = 0.0;
            double maxTrueDel = 5.2; // main channels max delay (excludes LFE)
            double minTrueGain = -6.0; // SR
            foreach (var c in agg.Channels.Where(x => !x.IsLfe))
            {
                double wantDelay = maxTrueDel - delaysMs[c.Name];
                double wantTrim = minTrueGain - gainsDb[c.Name];
                maxDelayErr = Math.Max(maxDelayErr, Math.Abs(c.DelayMs - wantDelay));
                maxGainErr = Math.Max(maxGainErr, Math.Abs(c.TrimDb - wantTrim));
            }
            Check("room: recovered delays within 0.1 ms (" + maxDelayErr.ToString("0.000", CultureInfo.InvariantCulture) + " ms)", maxDelayErr <= 0.1, ref fail);
            Check("room: recovered gains within 0.2 dB (" + maxGainErr.ToString("0.000", CultureInfo.InvariantCulture) + " dB)", maxGainErr <= 0.2, ref fail);

            // 4. Validator rejects positive gain & out-of-range delay
            List<string> iss;
            Check("room: validator rejects positive Preamp", !ProbeSignal.ValidateRoomTxt("Channel: FL\nPreamp: +1.5 dB\nDelay: 0 ms\n", out iss), ref fail);
            Check("room: validator rejects delay > 20 ms", !ProbeSignal.ValidateRoomTxt("Channel: FL\nPreamp: -1.0 dB\nDelay: 25.0 ms\n", out iss), ref fail);

            // 5. RoomTxtStore toggle round-trip + backup apply
            string tmp = Path.Combine(Path.GetTempPath(), "roomfill-rt-" + Guid.NewGuid().ToString("N") + ".txt");
            try
            {
                string bak, err;
                Check("room: Apply writes valid room.txt", RoomTxtStore.Apply(tmp, agg.ProposedRoomTxt, out bak, out err), ref fail);
                bool ex, act;
                RoomTxtStore.Inspect(tmp, out ex, out act);
                Check("room: Inspect reports active", ex && act, ref fail);
                Check("room: SetEnabled(false) comments out", RoomTxtStore.SetEnabled(tmp, false, out err), ref fail);
                RoomTxtStore.Inspect(tmp, out ex, out act);
                Check("room: Inspect reports bypassed", ex && !act, ref fail);
                Check("room: SetEnabled(true) restores", RoomTxtStore.SetEnabled(tmp, true, out err), ref fail);
                RoomTxtStore.Inspect(tmp, out ex, out act);
                Check("room: Inspect reports active again", ex && act, ref fail);
                string bak2;
                File.WriteAllText(tmp, "Preamp: -1 dB\r\n");
                Check("room: a hand-made room.txt is backed up", RoomTxtStore.Apply(tmp, agg.ProposedRoomTxt, out bak2, out err) && File.Exists(bak2), ref fail);
                if (File.Exists(bak2)) File.Delete(bak2);
            }
            finally { if (File.Exists(tmp)) File.Delete(tmp); }

            // 6. Controller preflight + state JSON
            var tv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = true };
            var au = new Snap { Default = tv, Target = tv, TargetCount = 1 };
            var ctx = new Ctx { Au = au, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai" };
            var ctrl = new RoomProbeController(delegate { return ctx; }, delegate(string m) { return true; }, null, new NullPlayer(), "", delegate { return ""; });
            var snap = ctrl.Snapshot();
            string json = RoomProbeJson.ToJson(snap);
            Check("room: snapshot json ok", json.Contains("\"phase\":\"idle\"") && json.Contains("\"preflightOk\":true"), ref fail);

            // 7. Aggregation: unmeasured speaker refused, sub follows the fronts, readable spread note
            string[] names = { "FL", "C", "FR", "SR", "SL", "LFE" };
            var seat = new ProbeSeatRecord { Seat = 1 };
            foreach (string n in names)
            {
                bool rear = n == "SR" || n == "SL";
                seat.Channels.Add(new ProbeChannelMeas { Name = n, IsLfe = n == "LFE", ArrivalMs = rear ? 9 : 0, LevelDb = rear ? -26 : -20, SnrDb = 30, Valid = true });
            }
            var late = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { seat });
            Check("room: LFE is delayed with the fronts", late.Ok && late.ProposedRoomTxt.Contains("Channel: LFE\r\nPreamp: -6.00 dB\r\nDelay: 9.00 ms"), ref fail);
            Check("room: says what is wrong at the seat", late.Summary == "Uncorrected, the rears are 9.0 ms late and 6.0 dB quieter here." && late.Notes.Count == 0 && late.RearShortDb < 0.01, ref fail);
            Func<double[], double[], RoomAnalysis> fix = delegate(double[] at, double[] lvl)
            {
                var sr = new ProbeSeatRecord { Seat = 1 };
                for (int i = 0; i < 6; i++) sr.Channels.Add(new ProbeChannelMeas { Name = names[i], IsLfe = i == 5, ArrivalMs = at[i], LevelDb = lvl[i], SnrDb = 40, Valid = true, DirectDb = names[i] == "SL" && lvl[4] < -83 ? -4.6 : 5 });
                return RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { sr });
            };
            Func<RoomAnalysis, string> trims = a => string.Join(" ", a.Channels.Select(c => c.TrimDb.ToString("0.0;-0.0;0.0", CultureInfo.InvariantCulture)).ToArray());
            // The owner's three seats, 2026-12-22: rears near and loud, rears a little weak, rears far too weak.
            var wall = fix(new[] { 0.06, -0.11, -0.02, -4.92, -5.43, 9.33 }, new[] { -78.6, -79.2, -78.6, -76.0, -75.6, -70.6 });
            var bed = fix(new[] { 0.08, -0.03, 0.08, -1.08, -1.64, 9.13 }, new[] { -77.2, -77.0, -76.5, -80.3, -79.6, -72.2 });
            var chair = fix(new[] { 0.2, -0.23, -0.16, 5.36, 5.56, 10.55 }, new[] { -76.6, -73.9, -73.3, -84.3, -83.4, -68.1 });
            Check("room: near rears are turned down, nothing else (" + trims(wall) + ")", trims(wall) == "-0.6 0.0 -0.6 -3.2 -3.6 -0.4" && wall.Notes.Count == 0, ref fail);
            Check("room: weak rears: the bar and the sub come down (" + trims(bed) + ")", trims(bed) == "-3.1 -3.3 -3.8 0.0 -0.7 -3.4" && bed.RearShortDb < 0.01, ref fail);
            Check("room: far too weak rears: the bar comes down 6 dB, balanced, and it says the rest (" + trims(chair) + ")", trims(chair) == "-4.0 -6.7 -7.3 0.0 -0.9 -6.0" && Math.Abs(chair.RearShortDb - 3.7) < 0.01
                && chair.Notes.Count == 2 && chair.Notes[0].Contains("4 dB too quiet") && chair.Notes[1].StartsWith("SL "), ref fail);
            Check("room: the channel names Equalizer APO knows", System.Text.RegularExpressions.Regex.Matches(chair.ProposedRoomTxt, @"^Channel: (L|C|R|SR|SL|LFE|all)\r$", RegexOptions.Multiline).Count == 7, ref fail);
            Check("room: written only for the layout it was measured in", chair.ProposedRoomTxt.Contains("If: inputChannelCount == 6") && chair.ProposedRoomTxt.TrimEnd().EndsWith("EndIf:"), ref fail);
            seat.Channels[2].Valid = false;
            var miss = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { seat });
            Check("room: unmeasured FR is refused", !miss.Ok && !miss.SafetyOk && miss.Error.Contains("FR") && string.IsNullOrEmpty(miss.ProposedRoomTxt), ref fail);

            // 7b. Seats: measure, save, switch, name, start anew
            string dir = Path.Combine(Path.GetTempPath(), "roomfill-seats-" + Guid.NewGuid().ToString("N")), rtx = Path.Combine(dir, "room.txt");
            Directory.CreateDirectory(dir);
            try
            {
                Func<RoomProbeController> make = delegate { return new RoomProbeController(delegate { return ctx; }, delegate(string m) { return true; }, null, new NullPlayer(), dir, delegate { return rtx; }); };
                Action<RoomProbeController, Func<RoomProbeSnapshot, bool>> until = delegate(RoomProbeController q, Func<RoomProbeSnapshot, bool> done) { for (int i = 0; i < 3000 && !done(q.Snapshot()); i++) Thread.Sleep(10); };
                Action<RoomProbeController, int, float> upload = delegate(RoomProbeController q, int id, float gain)
                {
                    var pl = ProbeSignal.BuildPlan(6, true, true, -18.0); byte[] p6 = ProbeSignal.BuildSweepPcm16(pl); var mono = new float[pl.TotalFrames + 9600];
                    int[] lag = { 0, 10, 0, 40, 200, 230 }; float[] g = { 1, 1, 1, 1, 0.5f, 0.5f };      // FL FR C LFE SL SR
                    for (int i = 0; i < pl.TotalFrames; i++) for (int k = 0; k < 6; k++) { int o = (i * 6 + k) * 2; mono[i + lag[k]] += gain * g[k] * (short)(p6[o] | (p6[o + 1] << 8)) / 32768f; }
                    string w = Path.Combine(dir, "up.wav"), e; int cd; RoomDsp.WriteWavFloat32(w, mono, 48000); byte[] all = File.ReadAllBytes(w);
                    for (int o = 0; o < all.Length; o += 1 << 20) { var part = new byte[Math.Min(1 << 20, all.Length - o)]; Array.Copy(all, o, part, 0, part.Length); q.HandleUploadChunk(id, o, all.Length, o + part.Length >= all.Length, part, out e, out cd); }
                };
                string er; int cde;
                var a1 = make(); a1.StartSeatPlay(1, true, "test", out er, out cde, "\u041a\u0440\u0435\u0441\u043b\u043e [1]\t"); until(a1, q => !q.Active); upload(a1, 1, 0.1f); until(a1, q => q.Phase == "ready" && File.Exists(Path.Combine(dir, "seats.txt")));
                var s1 = a1.Snapshot();
                Check("seats: measured, named and kept", s1.Seats.Count == 1 && s1.Seats[0].Name == "\u041a\u0440\u0435\u0441\u043b\u043e  1" && s1.Seats[0].Fix.Ok && s1.CurrentSeat == 2 && File.Exists(Path.Combine(dir, "seats.txt")) && s1.ActiveSeat == 0, ref fail);
                Check("seats: used", a1.UseSeat(1, "test", out er, out cde) && a1.Snapshot().ActiveSeat == 1 && RoomTxtStore.Read(rtx).Contains("Preamp: -6.0"), ref fail);
                bool looking = true; int looks = 0; var eyes = Enumerable.Range(0, 3).Select(i => { var th = new Thread((ThreadStart)delegate { while (looking) { a1.Snapshot(); Interlocked.Increment(ref looks); } }) { IsBackground = true }; th.Start(); return th; }).ToList();
                int refused = 0; for (int i = 0; i < 100; i++) if (!a1.UseSeat(i % 2 == 0 ? 0 : 1, "test", out er, out cde)) refused++; looking = false; foreach (var th in eyes) th.Join();
                Check("seats: switching works while others look (" + looks + " looks, " + refused + " refused)", refused == 0 && looks > 20 && a1.Snapshot().ActiveSeat == 1, ref fail);
                Check("seats: an unknown one is refused", !a1.UseSeat(4, "test", out er, out cde) && cde == 404, ref fail);
                string first = s1.Seats[0].Wav; upload(a1, 1, 0f); until(a1, q => q.Error.Length > 0);
                Check("seats: a failed repeat leaves the old one and its recording", a1.Snapshot().Error.Contains("earlier measurement stays") && a1.Snapshot().Seats[0].Wav == first && a1.Snapshot().Seats[0].Fix.Ok && File.Exists(first), ref fail);
                a1.RenameSeat(1, "Wall", out er);
                Check("seats: the switch goes round", a1.NextSeat("t").Contains("off") && a1.Snapshot().ActiveSeat == 0 && a1.NextSeat("t").Contains("Wall") && a1.Snapshot().ActiveSeat == 1, ref fail);
                File.WriteAllText(rtx, RoomTxtStore.Read(rtx).Replace("# Optimizer: " + RoomProbeAnalyzer.Version, "# Optimizer: 1").Replace("Preamp: -6.0", "Preamp: -1.0"));
                string sf = Path.Combine(dir, "seats.txt"), cur = "\t" + RoomProbeAnalyzer.Version + "\tFL,"; bool kept = RoomTxtStore.Read(sf).Contains(cur);
                var a3 = make(); a3.Load(); Check("seats: a restart has them at once", kept && !a3.Snapshot().Learning && a3.Snapshot().Seats[0].Fix.Ok && a3.Snapshot().Seats[0].Fix.Summary == s1.Seats[0].Fix.Summary, ref fail);
                until(a3, q => RoomTxtStore.Read(rtx).Contains("Optimizer: " + RoomProbeAnalyzer.Version)); File.WriteAllText(rtx, RoomTxtStore.Read(rtx).Replace("# Optimizer: " + RoomProbeAnalyzer.Version, "# Optimizer: 1").Replace("Preamp: -6.0", "Preamp: -1.0"));
                File.WriteAllText(sf, RoomTxtStore.Read(sf).Replace(cur, "\t1\tFL,"));
                var a2 = make(); a2.Load(); Check("seats: an older analysis is learned anew", a2.Snapshot().Learning, ref fail); until(a2, q => !q.Learning && RoomTxtStore.Read(rtx).Contains("Optimizer: " + RoomProbeAnalyzer.Version));
                Check("seats: ... from the recording, and renews the correction in use", RoomTxtStore.Read(sf).Contains(cur) && a2.Snapshot().Seats.Count == 1 && a2.Snapshot().InUse != null && a2.Snapshot().InUse.Name == "Wall" && a2.Snapshot().Seats[0].Fix.Ok && RoomTxtStore.Read(rtx).Contains("Preamp: -6.0"), ref fail);
                var js = new StringBuilder(); RoomProbeJson.Seats(js, a2.Snapshot());
                Check("seats: json for the switcher", js.ToString().Contains("\"activeSeat\":1") && js.ToString().Contains("\"name\":\"Wall\"") && js.ToString().Contains("\"fix\":{\"FL\":[-6"), ref fail);
                Check("seats: removing the one in use turns it off, the recording stays", a2.RemoveSeat(1, "t", out er) && a2.Snapshot().ActiveSeat == 0 && a2.Snapshot().Seats.Count == 0 && File.Exists(first), ref fail);
                Check("seats: no litter of backups", Directory.GetFiles(dir, "*.bak-*").Length == 0, ref fail);
            }
            finally { try { Directory.Delete(dir, true); } catch { } }

            // 8. Mode and room.txt always come back (slow mode switch, like the real one)
            foreach (string how in new[] { "finish", "abort in switch", "abort in play", "quit in switch", "error", "switch fails", "restart" })
            {
                string rt = Path.Combine(Path.GetTempPath(), "roomfill-rt-" + Guid.NewGuid().ToString("N") + ".txt");
                File.WriteAllText(rt, "# roomfill-room-enabled=1\r\nChannel: FL\r\nPreamp: -1.00 dB\r\n");
                try
                {
                    var calls = new List<string>();
                    bool wrongModePlay = false;
                    var pl = new SlowPlayer { Fail = how == "error" };
                    pl.OnPlay = delegate { bool e2, a2; RoomTxtStore.Inspect(rt, out e2, out a2); lock (calls) { if (calls.LastOrDefault() != "off" || a2) wrongModePlay = true; } };
                    var rc = new RoomProbeController(delegate { return ctx; }, delegate(string m)
                    {
                        Thread.Sleep(120);
                        lock (calls) calls.Add(m);
                        return !(how == "switch fails" && m == "off");
                    }, null, pl, "", delegate { return rt; });
                    string e3; int c3;
                    bool ok = rc.StartLevelProbe(null, "test", out e3, out c3);
                    bool locked = rc.Locked;
                    if (how == "abort in switch") { Thread.Sleep(40); rc.Abort("test"); }
                    if (how == "abort in play") { Thread.Sleep(550); rc.Abort("test"); }
                    if (how == "quit in switch") { Thread.Sleep(40); rc.AbortAndWait(); }
                    if (how == "restart") { Thread.Sleep(40); rc.Abort("test"); ok &= rc.StartLevelProbe(null, "test", out e3, out c3); }
                    if (how != "quit in switch") for (int i = 0; i < 400 && rc.Locked; i++) Thread.Sleep(10);
                    bool ex2, act2;
                    RoomTxtStore.Inspect(rt, out ex2, out act2);
                    string got; lock (calls) got = string.Join(",", calls.ToArray());
                    string want = how == "restart" ? "off,ai,off,ai" : "off,ai";
                    Check("room: mode + room.txt restored (" + how + ")", ok && locked && !rc.Locked && got == want && act2 && !wrongModePlay, ref fail);
                }
                finally { if (File.Exists(rt)) File.Delete(rt); }
            }
            ctrl.RecordProbeResult(-98, -90, 8);
            Check("room: a probe 8 dB over the room is enough", ctrl.Snapshot().ProbeResult.Ok, ref fail);
            ctrl.RecordProbeResult(-98, -97, 1);
            Check("room: a probe lost in the room's noise is not", !ctrl.Snapshot().ProbeResult.Ok, ref fail);
            ctrl.OtherBusy = delegate { return "speaker test is running"; };
            string e4; int c4;
            Check("room: refuses to start during another test (409)", !ctrl.StartSeatPlay(1, true, "test", out e4, out c4) && c4 == 409, ref fail);
            return fail;
        }

        class SlowPlayer : ISpeakerPlayer
        {
            public bool Fail;
            public Action OnPlay;
            volatile bool stop;
            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            {
                cancelled = false; error = ""; stop = false;
                if (OnPlay != null) OnPlay();
                if (Fail) { error = "test device error"; return false; }
                for (int i = 0; i < 40; i++) { if (stop || shouldStop()) { cancelled = true; return true; } Thread.Sleep(10); }
                return true;
            }
            public void Stop() { stop = true; }
        }

        class NullPlayer : ISpeakerPlayer
        {
            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            { cancelled = false; error = ""; return true; }
            public void Stop() { }
        }

        static void Check(string name, bool ok, ref int fail)
        {
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) fail++;
        }
    }
}
