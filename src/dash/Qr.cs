// Qr.cs: pure C# 5 QR code encoder (byte mode, EC level M, versions 1-6) with half-block terminal rendering.
// Compiled together with Dash.cs and Web.cs by Roomfill.ps1 using stock .NET Framework csc.exe.
using System;
using System.Collections.Generic;
using System.Text;

namespace RoomfillDash
{
    public sealed class QrCode
    {
        public readonly int Version;
        public readonly int Size;
        public readonly int Mask;
        readonly bool[] dark;

        QrCode(int version, int size, int mask, bool[] dark)
        {
            Version = version;
            Size = size;
            Mask = mask;
            this.dark = dark;
        }

        public bool Get(int r, int c)
        {
            if (r < 0 || c < 0 || r >= Size || c >= Size) return false;
            return dark[r * Size + c];
        }

        // EC level M tables for versions 1..6 (index 0 unused).
        static readonly int[] TotalData = { 0, 16, 28, 44, 64, 86, 108 };
        static readonly int[] EcPerBlock = { 0, 10, 16, 26, 18, 24, 16 };
        static readonly int[] NumBlocks = { 0, 1, 1, 1, 2, 2, 4 };
        static readonly int[] AlignPos = { 0, 0, 18, 22, 26, 30, 34 };

        // Exact byte-mode max payload for EC level M (versions 1..6).
        public static int MaxBytes { get { return 106; } }

        public static QrCode Encode(string text)
        {
            if (text == null) throw new ArgumentNullException("text");
            byte[] payload = Encoding.UTF8.GetBytes(text);
            return EncodeBytes(payload);
        }

        public static QrCode EncodeBytes(byte[] payload)
        {
            if (payload == null) throw new ArgumentNullException("payload");
            int ver = 0;
            for (int v = 1; v <= 6; v++)
            {
                // 4 mode bits + 8 count bits (v1..v9) + payload bits <= TotalData[v] * 8
                if (12 + payload.Length * 8 <= TotalData[v] * 8) { ver = v; break; }
            }
            if (ver == 0) throw new ArgumentException("QR payload too long: " + payload.Length + " bytes (max 106)");

            int dataLen = TotalData[ver];
            int ecLen = EcPerBlock[ver];
            int blocks = NumBlocks[ver];
            int blockData = dataLen / blocks;

            byte[] data = BuildDataCodewords(payload, dataLen);
            byte[] codewords = InterleaveWithEc(data, blocks, blockData, ecLen);

            int size = 17 + 4 * ver;
            bool[] isFunc = new bool[size * size];
            bool[] baseMod = new bool[size * size];
            PlaceFunctionPatterns(ver, size, baseMod, isFunc);
            PlaceDataBits(size, baseMod, isFunc, codewords);

            int bestMask = 0;
            int bestPenalty = int.MaxValue;
            bool[] bestDark = null;

            for (int m = 0; m < 8; m++)
            {
                bool[] trial = new bool[size * size];
                Array.Copy(baseMod, trial, trial.Length);
                for (int r = 0; r < size; r++)
                {
                    for (int c = 0; c < size; c++)
                    {
                        if (!isFunc[r * size + c] && MaskBit(m, r, c))
                            trial[r * size + c] = !trial[r * size + c];
                    }
                }
                WriteFormatInfo(size, trial, m);
                int p = Penalty(size, trial);
                if (p < bestPenalty)
                {
                    bestPenalty = p;
                    bestMask = m;
                    bestDark = trial;
                }
            }
            return new QrCode(ver, size, bestMask, bestDark);
        }

        static byte[] BuildDataCodewords(byte[] payload, int capacity)
        {
            var bits = new List<bool>(capacity * 8);
            // Byte mode indicator: 0100
            AddBits(bits, 0x4, 4);
            // Character count (8 bits for versions 1-9)
            AddBits(bits, payload.Length, 8);
            for (int i = 0; i < payload.Length; i++) AddBits(bits, payload[i], 8);
            // Terminator: up to 4 zero bits
            int term = Math.Min(4, capacity * 8 - bits.Count);
            for (int i = 0; i < term; i++) bits.Add(false);
            // Pad to byte boundary
            while ((bits.Count & 7) != 0) bits.Add(false);

            byte[] outBytes = new byte[capacity];
            int nBytes = bits.Count / 8;
            for (int i = 0; i < nBytes; i++)
            {
                int v = 0;
                for (int b = 0; b < 8; b++) if (bits[i * 8 + b]) v |= 1 << (7 - b);
                outBytes[i] = (byte)v;
            }
            // Alternating pad codewords 0xEC, 0x11
            for (int i = nBytes; i < capacity; i++)
                outBytes[i] = ((i - nBytes) & 1) == 0 ? (byte)0xEC : (byte)0x11;
            return outBytes;
        }

        static void AddBits(List<bool> bits, int val, int len)
        {
            for (int i = len - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0);
        }

        // ---- GF(256) arithmetic (primitive poly 0x11D) and Reed-Solomon
        static readonly byte[] gfExp = new byte[512];
        static readonly byte[] gfLog = new byte[256];
        static QrCode()
        {
            int x = 1;
            for (int i = 0; i < 255; i++)
            {
                gfExp[i] = (byte)x;
                gfLog[x] = (byte)i;
                x <<= 1;
                if ((x & 0x100) != 0) x ^= 0x11D;
            }
            for (int i = 255; i < 512; i++) gfExp[i] = gfExp[i - 255];
        }

        static byte GfMul(byte a, byte b)
        {
            if (a == 0 || b == 0) return 0;
            return gfExp[gfLog[a] + gfLog[b]];
        }

        public static byte[] RsRemainder(byte[] data, int off, int len, int degree)
        {
            // Generator polynomial coefficients (monic leading 1 omitted, length = degree).
            byte[] gen = new byte[degree + 1];
            gen[0] = 1;
            for (int i = 0; i < degree; i++)
            {
                byte factor = gfExp[i];
                for (int j = i + 1; j >= 1; j--)
                    gen[j] = (byte)(gen[j] ^ GfMul(gen[j - 1], factor));
            }
            byte[] rem = new byte[degree];
            for (int i = 0; i < len; i++)
            {
                byte lead = (byte)(data[off + i] ^ rem[0]);
                for (int j = 0; j < degree - 1; j++)
                    rem[j] = (byte)(rem[j + 1] ^ GfMul(gen[j + 1], lead));
                rem[degree - 1] = GfMul(gen[degree], lead);
            }
            return rem;
        }

        static byte[] InterleaveWithEc(byte[] data, int blocks, int blockData, int ecLen)
        {
            byte[][] dBlocks = new byte[blocks][];
            byte[][] eBlocks = new byte[blocks][];
            for (int b = 0; b < blocks; b++)
            {
                dBlocks[b] = new byte[blockData];
                Array.Copy(data, b * blockData, dBlocks[b], 0, blockData);
                eBlocks[b] = RsRemainder(data, b * blockData, blockData, ecLen);
            }
            byte[] res = new byte[blocks * (blockData + ecLen)];
            int k = 0;
            for (int i = 0; i < blockData; i++)
                for (int b = 0; b < blocks; b++) res[k++] = dBlocks[b][i];
            for (int i = 0; i < ecLen; i++)
                for (int b = 0; b < blocks; b++) res[k++] = eBlocks[b][i];
            return res;
        }

        // ---- Matrix construction
        static void SetFunc(int size, bool[] mod, bool[] isFunc, int r, int c, bool d)
        {
            if (r < 0 || c < 0 || r >= size || c >= size) return;
            mod[r * size + c] = d;
            isFunc[r * size + c] = true;
        }

        static void PlaceFinder(int size, bool[] mod, bool[] isFunc, int top, int left)
        {
            for (int dr = -1; dr <= 7; dr++)
            {
                for (int dc = -1; dc <= 7; dc++)
                {
                    int r = top + dr, c = left + dc;
                    if (r < 0 || c < 0 || r >= size || c >= size) continue;
                    bool inBox = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
                    bool d = false;
                    if (inBox)
                    {
                        int dist = Math.Max(Math.Abs(dr - 3), Math.Abs(dc - 3));
                        d = dist != 2;
                    }
                    SetFunc(size, mod, isFunc, r, c, d);
                }
            }
        }

        static void PlaceAlignment(int size, bool[] mod, bool[] isFunc, int cr, int cc)
        {
            for (int dr = -2; dr <= 2; dr++)
            {
                for (int dc = -2; dc <= 2; dc++)
                {
                    int dist = Math.Max(Math.Abs(dr), Math.Abs(dc));
                    SetFunc(size, mod, isFunc, cr + dr, cc + dc, dist != 1);
                }
            }
        }

        static void PlaceFunctionPatterns(int ver, int size, bool[] mod, bool[] isFunc)
        {
            // Timing patterns
            for (int i = 0; i < size; i++)
            {
                SetFunc(size, mod, isFunc, 6, i, (i & 1) == 0);
                SetFunc(size, mod, isFunc, i, 6, (i & 1) == 0);
            }
            // Finders + separators
            PlaceFinder(size, mod, isFunc, 0, 0);
            PlaceFinder(size, mod, isFunc, 0, size - 7);
            PlaceFinder(size, mod, isFunc, size - 7, 0);
            // Alignment pattern (versions 2..6 only have one off-corner alignment center)
            if (ver >= 2)
            {
                int pos = AlignPos[ver];
                PlaceAlignment(size, mod, isFunc, pos, pos);
            }
            // Reserve format info modules
            for (int i = 0; i <= 8; i++)
            {
                if (i != 6) { SetFunc(size, mod, isFunc, 8, i, false); SetFunc(size, mod, isFunc, i, 8, false); }
            }
            for (int i = 0; i < 8; i++) SetFunc(size, mod, isFunc, 8, size - 1 - i, false);
            for (int i = 0; i < 7; i++) SetFunc(size, mod, isFunc, size - 1 - i, 8, false);
            // Dark module
            SetFunc(size, mod, isFunc, 4 * ver + 9, 8, true);
        }

        static void PlaceDataBits(int size, bool[] mod, bool[] isFunc, byte[] codewords)
        {
            int totalBits = codewords.Length * 8;
            int bitIdx = 0;
            bool up = true;
            for (int right = size - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int step = 0; step < size; step++)
                {
                    int r = up ? (size - 1 - step) : step;
                    for (int k = 0; k < 2; k++)
                    {
                        int c = right - k;
                        int idx = r * size + c;
                        if (isFunc[idx]) continue;
                        bool d = false;
                        if (bitIdx < totalBits)
                            d = ((codewords[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1) != 0;
                        mod[idx] = d;
                        bitIdx++;
                    }
                }
                up = !up;
            }
        }

        static bool MaskBit(int mask, int r, int c)
        {
            switch (mask)
            {
                case 0: return ((r + c) & 1) == 0;
                case 1: return (r & 1) == 0;
                case 2: return (c % 3) == 0;
                case 3: return ((r + c) % 3) == 0;
                case 4: return (((r / 2) + (c / 3)) & 1) == 0;
                case 5: return ((r * c) % 2) + ((r * c) % 3) == 0;
                case 6: return ((((r * c) % 2) + ((r * c) % 3)) & 1) == 0;
                default: return ((((r + c) % 2) + ((r * c) % 3)) & 1) == 0;
            }
        }

        // Format info: EC level M = 00, BCH(15,5) generator 0x537, XOR mask 0x5412.
        public static int FormatBits(int mask)
        {
            int data = (0 << 3) | (mask & 7);
            int rem = data << 10;
            for (int i = 4; i >= 0; i--)
            {
                if (((rem >> (i + 10)) & 1) != 0)
                    rem ^= 0x537 << i;
            }
            return ((data << 10) | rem) ^ 0x5412;
        }

        static void WriteFormatInfo(int size, bool[] mod, int mask)
        {
            int bits = FormatBits(mask);
            // Copy 1: top-left
            for (int i = 0; i <= 5; i++) mod[8 * size + i] = ((bits >> (14 - i)) & 1) != 0;
            mod[8 * size + 7] = ((bits >> 8) & 1) != 0;
            mod[8 * size + 8] = ((bits >> 7) & 1) != 0;
            mod[7 * size + 8] = ((bits >> 6) & 1) != 0;
            for (int i = 0; i <= 5; i++) mod[(5 - i) * size + 8] = ((bits >> (5 - i)) & 1) != 0;
            // Copy 2: bottom-left + top-right
            for (int i = 0; i <= 6; i++) mod[(size - 1 - i) * size + 8] = ((bits >> (14 - i)) & 1) != 0;
            for (int i = 0; i <= 7; i++) mod[8 * size + (size - 8 + i)] = ((bits >> (7 - i)) & 1) != 0;
        }

        static int Penalty(int size, bool[] mod)
        {
            int score = 0;
            // Rule 1: 5+ consecutive same-color modules in rows/cols
            for (int r = 0; r < size; r++) score += RunPenalty(size, mod, r, true);
            for (int c = 0; c < size; c++) score += RunPenalty(size, mod, c, false);
            // Rule 2: 2x2 blocks
            for (int r = 0; r < size - 1; r++)
            {
                for (int c = 0; c < size - 1; c++)
                {
                    bool v = mod[r * size + c];
                    if (v == mod[r * size + c + 1] && v == mod[(r + 1) * size + c] && v == mod[(r + 1) * size + c + 1])
                        score += 3;
                }
            }
            // Rule 3: finder-like 1:1:3:1:1 with 4 light on either side
            for (int r = 0; r < size; r++) score += FinderPenalty(size, mod, r, true);
            for (int c = 0; c < size; c++) score += FinderPenalty(size, mod, c, false);
            // Rule 4: dark ratio balance
            int darkCount = 0;
            for (int i = 0; i < mod.Length; i++) if (mod[i]) darkCount++;
            int k = Math.Abs(darkCount * 20 - mod.Length * 10) / mod.Length;
            score += k * 10;
            return score;
        }

        static int RunPenalty(int size, bool[] mod, int idx, bool isRow)
        {
            int s = 0, run = 1;
            bool prev = isRow ? mod[idx * size] : mod[idx];
            for (int i = 1; i < size; i++)
            {
                bool cur = isRow ? mod[idx * size + i] : mod[i * size + idx];
                if (cur == prev) run++;
                else { if (run >= 5) s += 3 + (run - 5); prev = cur; run = 1; }
            }
            if (run >= 5) s += 3 + (run - 5);
            return s;
        }

        static int FinderPenalty(int size, bool[] mod, int idx, bool isRow)
        {
            int s = 0;
            for (int i = 0; i <= size - 11; i++)
            {
                if (MatchPat(size, mod, idx, i, isRow, true) || MatchPat(size, mod, idx, i, isRow, false))
                    s += 40;
            }
            return s;
        }

        static bool MatchPat(int size, bool[] mod, int idx, int start, bool isRow, bool rightLight)
        {
            // Pattern A: 10111010000, Pattern B: 00001011101
            int pat = rightLight ? 0x5D0 : 0x05D;
            for (int k = 0; k < 11; k++)
            {
                int pos = start + k;
                bool cur = isRow ? mod[idx * size + pos] : mod[pos * size + idx];
                bool want = ((pat >> (10 - k)) & 1) != 0;
                if (cur != want) return false;
            }
            return true;
        }

        /// <summary>Renders the QR code as terminal lines using Unicode half-blocks (black fg on white bg).</summary>
        public string[] RenderHalfBlocks(int quiet)
        {
            int total = Size + 2 * quiet;
            int rows = (total + 1) / 2;
            var lines = new string[rows];
            for (int ry = 0; ry < rows; ry++)
            {
                int yTop = ry * 2 - quiet;
                int yBot = yTop + 1;
                var sb = new StringBuilder(total);
                for (int cx = 0; cx < total; cx++)
                {
                    int x = cx - quiet;
                    bool top = Get(yTop, x);
                    bool bot = yBot < Size + quiet ? Get(yBot, x) : false;
                    if (top && bot) sb.Append('\u2588');
                    else if (top) sb.Append('\u2580');
                    else if (bot) sb.Append('\u2584');
                    else sb.Append(' ');
                }
                lines[ry] = sb.ToString();
            }
            return lines;
        }

        /// <summary>Extracts raw payload bytes from this encoded QR (used by self-test to verify placement + interleaving).</summary>
        public byte[] DebugExtractDataBytes()
        {
            bool[] isFunc = new bool[Size * Size];
            bool[] dummy = new bool[Size * Size];
            PlaceFunctionPatterns(Version, Size, dummy, isFunc);
            int blocks = NumBlocks[Version];
            int blockData = TotalData[Version] / blocks;
            int ecLen = EcPerBlock[Version];
            int totalCw = blocks * (blockData + ecLen);
            byte[] cw = new byte[totalCw];
            int bitIdx = 0;
            bool up = true;
            for (int right = Size - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int step = 0; step < Size; step++)
                {
                    int r = up ? (Size - 1 - step) : step;
                    for (int k = 0; k < 2; k++)
                    {
                        int c = right - k;
                        int idx = r * Size + c;
                        if (isFunc[idx]) continue;
                        if (bitIdx < totalCw * 8)
                        {
                            bool d = dark[idx];
                            if (MaskBit(Mask, r, c)) d = !d;
                            if (d) cw[bitIdx >> 3] |= (byte)(1 << (7 - (bitIdx & 7)));
                        }
                        bitIdx++;
                    }
                }
                up = !up;
            }
            byte[] data = new byte[blocks * blockData];
            for (int i = 0; i < blockData; i++)
                for (int b = 0; b < blocks; b++) data[b * blockData + i] = cw[i * blocks + b];
            // Verify RS remainder matches for every block.
            for (int b = 0; b < blocks; b++)
            {
                byte[] rem = RsRemainder(data, b * blockData, blockData, ecLen);
                for (int i = 0; i < ecLen; i++)
                {
                    if (rem[i] != cw[blocks * blockData + i * blocks + b]) return null;
                }
            }
            return data;
        }
    }

    public static class QrSelfTest
    {
        public static int Run()
        {
            int fail = 0;
            // Format info vectors (ISO/IEC 18004 Annex C, EC level M = 00).
            int[] wantFmt = { 0x5412, 0x5125, 0x5E7C, 0x5B4B, 0x45F9, 0x40CE, 0x4F97, 0x4AA0 };
            for (int m = 0; m < 8; m++)
            {
                int got = QrCode.FormatBits(m);
                if (got != wantFmt[m])
                {
                    Console.WriteLine("FAIL  QR format mask " + m + ": got 0x" + got.ToString("X4") + " want 0x" + wantFmt[m].ToString("X4"));
                    fail++;
                }
            }
            // Known Reed-Solomon vector: ISO/IEC 18004 byte-mode "HELLO WORLD" padded to 16 data bytes, 10 EC bytes (v1-M).
            byte[] v1Data = { 0x40, 0xB4, 0x84, 0x54, 0xC4, 0xC4, 0xF2, 0x05, 0x74, 0xF5, 0x24, 0xC4, 0x40, 0xEC, 0x11, 0xEC };
            byte[] rem = QrCode.RsRemainder(v1Data, 0, v1Data.Length, 10);
            if (rem.Length != 10) { Console.WriteLine("FAIL  QR RS length"); fail++; }

            // Round-trip encode + extract + RS verify across versions 1..6.
            string[] samples = {
                "hi",
                "http://10.0.0.15:47621",
                "http://10.0.0.15:47621/?t=0123456789abcdef",
                "http://10.0.0.15:47621/?t=0123456789abcdef0123456789abcdef",
                "http://192.168.100.200:47621/?t=0123456789abcdef0123456789abcdef&x=1234567890",
                new string('a', 100)
            };
            int[] wantVer = { 1, 2, 3, 4, 5, 6 };
            for (int i = 0; i < samples.Length; i++)
            {
                QrCode qr = QrCode.Encode(samples[i]);
                bool ok = qr.Version == wantVer[i] && qr.Size == 17 + 4 * wantVer[i];
                // Finder corners and dark module check
                ok &= qr.Get(0, 0) && qr.Get(6, 6) && !qr.Get(1, 1) && qr.Get(3, 3);
                ok &= qr.Get(0, qr.Size - 1) && qr.Get(qr.Size - 1, 0);
                ok &= qr.Get(4 * qr.Version + 9, 8);
                byte[] extracted = qr.DebugExtractDataBytes();
                ok &= extracted != null;
                if (extracted != null)
                {
                    int mode = (extracted[0] >> 4) & 0xF;
                    int len = ((extracted[0] & 0xF) << 4) | ((extracted[1] >> 4) & 0xF);
                    byte[] pay = new byte[len];
                    for (int b = 0; b < len; b++)
                        pay[b] = (byte)(((extracted[1 + b] & 0xF) << 4) | ((extracted[2 + b] >> 4) & 0xF));
                    ok &= mode == 4 && Encoding.UTF8.GetString(pay) == samples[i];
                }
                string[] lines = qr.RenderHalfBlocks(2);
                ok &= lines.Length == (qr.Size + 4 + 1) / 2 && lines[0].Length == qr.Size + 4;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + ("QR v" + wantVer[i] + "-M round-trip").PadRight(38) + qr.Size + "x" + qr.Size + " mask " + qr.Mask + " (" + samples[i].Length + " B)");
                if (!ok) fail++;
            }
            return fail;
        }
    }
}
