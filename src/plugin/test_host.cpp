// Offline tests for Roomfill. Build: build.cmd (produces test_host.exe).
// Usage: test_host.exe [path\to\Roomfill.dll] [--wav in.wav out.wav]
#define RF_TEST_HOST
#include "roomfill.cpp"
#include <thread>
#include <random>
#include <chrono>
#include <string>

static int failures = 0;
#define CHECK(cond, ...) do { bool ok_ = (cond); printf("%s  ", ok_ ? "PASS" : "FAIL"); printf(__VA_ARGS__); printf("\n"); if (!ok_) failures++; } while (0)

typedef std::vector<std::vector<float>> Buf;   // [ch][n]
static Buf make(int ch, int n) { return Buf(ch, std::vector<float>(n, 0.f)); }

static Buf run(Roomfill& r, const Buf& in, std::mt19937* rnd = nullptr) {
    int n = (int)in[0].size();
    Buf out = make(NCH, n);
    Buf inn = in; inn.resize(NCH, std::vector<float>(n, 0.f));
    int i = 0;
    while (i < n) {
        int bs = rnd ? 1 + (int)((*rnd)() % 1024) : 480;
        bs = std::min(bs, n - i);
        float* ip[NCH]; float* op[NCH];
        for (int c = 0; c < NCH; c++) { ip[c] = inn[c].data() + i; op[c] = out[c].data() + i; }
        r.process(ip, op, bs, NCH);
        i += bs;
    }
    return out;
}
static double energy(const std::vector<float>& x, int from = 0) { double e = 0; for (size_t i = from; i < x.size(); i++) e += (double)x[i] * x[i]; return e; }
static double db(double r) { return 10 * log10(r + 1e-30); }
static double peakOf(const Buf& b) { double p = 0; for (auto& c : b) for (float v : c) p = std::max(p, (double)fabsf(v)); return p; }
static bool allFinite(const Buf& b) { for (auto& c : b) for (float v : c) if (!std::isfinite(v)) return false; return true; }

static void noise(std::vector<float>& x, std::mt19937& g, float amp) { std::normal_distribution<float> d(0, amp); for (auto& v : x) v = d(g); }
// cheap pink-ish noise: sum of filtered white
static void pinkish(std::vector<float>& x, std::mt19937& g, float amp) {
    std::normal_distribution<float> d(0, 1); float b0 = 0, b1 = 0, b2 = 0;
    for (auto& v : x) { float w = d(g); b0 = 0.99765f * b0 + w * 0.0990460f; b1 = 0.96300f * b1 + w * 0.2965164f; b2 = 0.57000f * b2 + w * 1.0526913f; v = amp * 0.2f * (b0 + b1 + b2 + w * 0.1848f); }
}

struct Split { double fl, fr, c, lfe, sl, sr, total, in; };
static Split split(const Buf& out, const Buf& in, int skip) {
    Split s{ energy(out[0], skip), energy(out[1], skip), energy(out[2], skip), energy(out[3], skip), energy(out[4], skip), energy(out[5], skip), 0, energy(in[0], skip) + energy(in[1], skip) };
    s.total = s.fl + s.fr + s.c + s.lfe + s.sl + s.sr; return s;
}
static void show(const char* name, const Split& s) {
    printf("      %-22s FL %6.1f  FR %6.1f  C %6.1f  SL %6.1f  SR %6.1f dB (rel. input)  total %+5.2f dB\n", name,
        db(s.fl / s.in), db(s.fr / s.in), db(s.c / s.in), db(s.sl / s.in), db(s.sr / s.in), db(s.total / s.in));
}

// ------------------------------------------------------------------ WAV I/O (float or 16-bit PCM)
static bool readWav(const char* path, Buf& b, int& sr) {
    FILE* f = fopen(path, "rb"); if (!f) return false;
    char id[4]; uint32_t sz; fread(id, 1, 4, f); fread(&sz, 4, 1, f); fread(id, 1, 4, f);
    uint16_t fmt = 0, ch = 0, bits = 0; uint32_t rate = 0;
    while (fread(id, 1, 4, f) == 4 && fread(&sz, 4, 1, f) == 1) {
        if (!memcmp(id, "fmt ", 4)) { std::vector<uint8_t> d(sz); fread(d.data(), 1, sz, f); memcpy(&fmt, &d[0], 2); memcpy(&ch, &d[2], 2); memcpy(&rate, &d[4], 4); memcpy(&bits, &d[14], 2); if (fmt == 0xFFFE) memcpy(&fmt, &d[24], 2); }
        else if (!memcmp(id, "data", 4)) {
            int n = sz / (ch * bits / 8); b = make(ch, n);
            for (int i = 0; i < n; i++) for (int c = 0; c < ch; c++) {
                if (fmt == 3 && bits == 32) { float v; fread(&v, 4, 1, f); b[c][i] = v; }
                else if (bits == 16) { int16_t v; fread(&v, 2, 1, f); b[c][i] = v / 32768.f; }
                else { fclose(f); return false; }
            }
            sr = rate; fclose(f); return true;
        } else fseek(f, sz + (sz & 1), SEEK_CUR);
    }
    fclose(f); return false;
}
static void writeWav(const char* path, const Buf& b, int sr) {
    FILE* f = fopen(path, "wb"); int ch = (int)b.size(), n = (int)b[0].size();
    uint32_t data = n * ch * 4, riff = 4 + (8 + 40) + (8 + data);
    fwrite("RIFF", 1, 4, f); fwrite(&riff, 4, 1, f); fwrite("WAVE", 1, 4, f);
    uint32_t fsz = 40; fwrite("fmt ", 1, 4, f); fwrite(&fsz, 4, 1, f);
    uint16_t tag = 0xFFFE, c16 = (uint16_t)ch, bits = 32, align = (uint16_t)(ch * 4), cb = 22, valid = 32; uint32_t rate = sr, avg = sr * ch * 4, mask = ch == 6 ? 0x60F : 0x3;
    fwrite(&tag, 2, 1, f); fwrite(&c16, 2, 1, f); fwrite(&rate, 4, 1, f); fwrite(&avg, 4, 1, f); fwrite(&align, 2, 1, f); fwrite(&bits, 2, 1, f);
    fwrite(&cb, 2, 1, f); fwrite(&valid, 2, 1, f); fwrite(&mask, 4, 1, f);
    static const uint8_t floatGuid[16] = { 3,0,0,0, 0,0, 0x10,0, 0x80,0,0,0xAA,0,0x38,0x9B,0x71 }; fwrite(floatGuid, 1, 16, f);
    fwrite("data", 1, 4, f); fwrite(&data, 4, 1, f);
    for (int i = 0; i < n; i++) for (int c = 0; c < ch; c++) fwrite(&b[c][i], 4, 1, f);
    fclose(f);
}

// noise limited to lo..hi Hz, with a 4 Hz syllable-like swell when speech is true; rms is the overall level
static void band(std::vector<float>& x, std::mt19937& g, float lo, float hi, float rms, bool speech, int from = 0, int to = -1) {
    if (to < 0) to = (int)x.size();
    std::normal_distribution<float> d(0, 1); Biquad a, b, c, e; a.lowpass(48000, hi, 0.7f); b.lowpass(48000, hi, 0.7f); c.lowpass(48000, lo, 0.7f); e.lowpass(48000, lo, 0.7f);
    std::vector<float> y(to - from); double en = 0;
    for (size_t i = 0; i < y.size(); i++) {
        float v = b.run(a.run(d(g))); v -= e.run(c.run(v));
        if (speech) v *= 0.3f + 0.7f * (0.5f - 0.5f * cosf(2 * PI_F * 4 * i / 48000.f));
        y[i] = v; en += (double)v * v;
    }
    float s = rms / (float)sqrt(en / y.size());
    for (size_t i = 0; i < y.size(); i++) x[from + i] += y[i] * s;
}
// power in dB of one channel (or all: ch < 0) over a..b seconds
static double lvl(const Buf& b, int ch, double t0, double t1) {
    double e = 0; int a = (int)(t0 * 48000), z = std::min((int)b[0].size(), (int)(t1 * 48000));
    for (int c = 0; c < (int)b.size(); c++) if (ch < 0 || c == ch) for (int i = a; i < z; i++) e += (double)b[c][i] * b[c][i];
    return db(e / (z - a));
}

int main(int argc, char** argv) {
    const int SR = 48000;
    std::mt19937 g(1234);

    // --wav in out [ai|dsp [Boost 1] [Night 1] ...]: process a file (for listening / sidecar end-to-end tests)
    if (argc >= 4 && std::string(argv[1]) == "--wav") {
        Buf in; int sr;
        if (!readWav(argv[2], in, sr)) { printf("cannot read %s\n", argv[2]); return 2; }
        Roomfill r; r.fs = (float)sr; r.resetState();
        r.params[P_AI] = (argc >= 5 && std::string(argv[4]) == "ai") ? 1.f : 0.f;
        for (int a = 5; a + 1 < argc; a += 2) for (int p = 0; p < P_COUNT; p++) if (std::string(argv[a]) == kParamNames[p]) r.params[p] = (float)atof(argv[a + 1]);
        bool realtime = r.params[P_AI] > 0.5f;   // pace like a sound card so the sidecar keeps up
        int n = (int)in[0].size();
        Buf inn = in; inn.resize(NCH, std::vector<float>(n, 0.f));
        if (in.size() == 1) inn[1] = inn[0];
        Buf out = make(NCH, n);
        auto t0 = std::chrono::steady_clock::now();
        double nnSum = 0; int hops = 0;
        for (int i = 0; i + HOP <= n; i += HOP) {
            float* ip[NCH]; float* op[NCH];
            for (int c = 0; c < NCH; c++) { ip[c] = inn[c].data() + i; op[c] = out[c].data() + i; }
            r.process(ip, op, HOP, NCH);
            nnSum += r.nnW; hops++;
            if (realtime) std::this_thread::sleep_until(t0 + std::chrono::microseconds((long long)(i + HOP) * 1000000 / sr));
        }
        writeWav(argv[3], out, sr);
        Split s = split(out, inn, N);
        printf("wrote %s (%d ch, %.1f s), mean AI weight %.2f\n", argv[3], NCH, n / (double)sr, hops ? nnSum / hops : 0.0);
        show("file", s);
        return 0;
    }

    printf("== FFT\n");
    {
        Fft f; f.init(N);
        std::vector<cpx> x(N), X(N), y(N), tmp;
        std::normal_distribution<float> d(0, 1);
        for (auto& v : x) v = cpx(d(g), d(g));
        f.forward(x.data(), X.data());
        double maxErr = 0;
        for (int k = 0; k < N; k += 37) {
            std::complex<double> acc = 0;
            for (int n = 0; n < N; n++) acc += std::complex<double>(x[n]) * std::polar(1.0, -2 * 3.14159265358979323846 * k * n / N);
            maxErr = std::max(maxErr, std::abs(acc - std::complex<double>(X[k])));
        }
        CHECK(maxErr < 1e-2, "forward FFT vs naive DFT, max abs error %.2e (factors %d)", maxErr, (int)f.fac.size() / 2);
        f.inverse(X.data(), y.data(), tmp);
        double rt = 0; for (int i = 0; i < N; i++) rt = std::max(rt, (double)std::abs(y[i] / (float)N - x[i]));
        CHECK(rt < 1e-5, "inverse round trip, max error %.2e", rt);
    }

    const int LEN = SR * 4, SKIP = SR;   // 4 s signals, analyse after 1 s settle
    printf("== passthrough & latency\n");
    {
        Buf in = make(NCH, LEN);
        for (int c = 0; c < NCH; c++) noise(in[c], g, 0.1f);
        Roomfill r; Buf out = run(r, in);
        double maxd = 0; for (int c = 0; c < NCH; c++) for (int i = N; i < LEN; i++) maxd = std::max(maxd, (double)fabsf(out[c][i] - in[c][i - N]));
        CHECK(maxd == 0.0, "discrete 5.1 input passes bit-exact, delayed %d samples (%.0f ms); max diff %.3g", N, N * 1000.0 / SR, maxd);
        CHECK(r.mode == RF_MODE_DISCRETE, "mode is DISCRETE (%d)", r.mode);

        Buf st = make(2, LEN); pinkish(st[0], g, 0.2f); pinkish(st[1], g, 0.2f);
        Roomfill off; off.params[P_ENABLE] = 0; Buf o2 = run(off, st);
        double md = 0; for (int i = N; i < LEN; i++) md = std::max(md, (double)fabsf(o2[0][i] - st[0][i - N]));
        double ex = energy(o2[2]) + energy(o2[3]) + energy(o2[4]) + energy(o2[5]);
        CHECK(md == 0.0 && ex == 0.0, "Enable=off: stereo bit-exact on FL/FR, other channels silent");

        Buf z = make(2, LEN); Roomfill rz; Buf oz = run(rz, z);
        CHECK(peakOf(oz) == 0.0, "silence in -> exact silence out");
    }

    printf("== upmix behaviour (stereo in, AI off)\n");
    {
        // centred mono content
        Buf in = make(2, LEN); pinkish(in[0], g, 0.15f); in[1] = in[0];
        Roomfill r; r.params[P_AI] = 0; Split s = split(run(r, in), in, SKIP); show("centre (L=R)", s);
        CHECK(s.c / s.total > 0.80 && db(s.sl / s.in) < -20, "centred content -> centre channel (C share %.0f%%)", 100 * s.c / s.total);
        CHECK(fabs(db(s.total / s.in)) < 1.5, "centred: power preserved (%+.2f dB)", db(s.total / s.in));

        // hard left
        Buf hl = make(2, LEN); pinkish(hl[0], g, 0.15f);
        Roomfill r2; r2.params[P_AI] = 0; Split s2 = split(run(r2, hl), hl, SKIP); show("hard left", s2);
        CHECK(s2.fl / s2.total > 0.9 && db(s2.c / s2.in) < -20 && db(s2.fr / s2.in) < -30, "hard-left stays front-left (FL share %.0f%%)", 100 * s2.fl / s2.total);

        // uncorrelated ambience
        Buf amb = make(2, LEN); pinkish(amb[0], g, 0.15f); pinkish(amb[1], g, 0.15f);
        Roomfill r3; r3.params[P_AI] = 0; Split s3 = split(run(r3, amb), amb, SKIP); show("uncorrelated L/R", s3);
        CHECK((s3.sl + s3.sr) / s3.total > 0.25 && s3.c / s3.total < 0.1, "uncorrelated content feeds the surrounds (rear share %.0f%%)", 100 * (s3.sl + s3.sr) / s3.total);
        CHECK(fabs(db(s3.total / s3.in)) < 1.5, "uncorrelated: power preserved (%+.2f dB)", db(s3.total / s3.in));

        // anti-phase
        Buf ap = make(2, LEN); pinkish(ap[0], g, 0.15f); for (int i = 0; i < LEN; i++) ap[1][i] = -ap[0][i];
        Roomfill r4; r4.params[P_AI] = 0; Split s4 = split(run(r4, ap), ap, SKIP); show("anti-phase", s4);
        CHECK(s4.c / s4.total < 0.05, "anti-phase content does not go to centre (C share %.1f%%)", 100 * s4.c / s4.total);
    }

    printf("== meters\n");
    {
        // mono-ish centred dialogue + uncorrelated ambience, AI off
        Buf in = make(2, LEN), amb = make(2, LEN), c = make(1, LEN);
        pinkish(c[0], g, 0.15f); noise(amb[0], g, 0.05f); noise(amb[1], g, 0.05f);
        for (int i = 0; i < LEN; i++) { in[0][i] = c[0][i] + amb[0][i]; in[1][i] = c[0][i] + amb[1][i]; }
        Roomfill r; r.fs = (float)SR; r.resetState();
        Buf out = run(r, in);
        double inR = sqrt(energy(in[0], LEN - SR / 4) / (SR / 4));
        CHECK(fabs(r.mInRms[0] / inR - 1) < 0.15, "input RMS meter %.3f vs measured %.3f", r.mInRms[0], inR);
        double cR = sqrt(energy(out[2], LEN - SR / 4) / (SR / 4));
        CHECK(fabs(r.mOutRms[2] / cR - 1) < 0.2, "centre RMS meter %.3f vs measured %.3f", r.mOutRms[2], cR);
        CHECK(r.mInPk[0] >= r.mInRms[0] && r.mInPk[0] <= 1.f, "input peak %.3f >= RMS", r.mInPk[0]);
        double den = sqrt(r.mLL * r.mRR), corr = den > 0 ? r.mLR / den : 0;
        CHECK(corr > 0.6 && corr < 0.98, "L/R correlation %.2f for centred + ambience", corr);
        CHECK(r.mCentre > 0.3 && r.mCentre < 0.9, "centre share %.2f", r.mCentre);
        CHECK(r.mRear > 0.02 && r.mRear < 0.4, "surround share %.2f", r.mRear);
        CHECK(r.mDlg == 0.f, "dialogue meter 0 with AI off (%.2f)", r.mDlg);
        Buf q = make(2, 2 * SR); run(r, q);
        CHECK(r.mOutRms[2] < 0.01 * cR && r.mInRms[0] < 1e-3, "meters fall in silence (C %.4f)", r.mOutRms[2]);
    }

    printf("== 7.1 layout\n");
    {
        Buf amb = make(2, LEN); pinkish(amb[0], g, 0.15f); pinkish(amb[1], g, 0.15f);
        Roomfill r; r.params[P_AI] = 0; r.params[P_LAYOUT] = 1; Buf o = run(r, amb);
        double side = energy(o[6], SKIP) + energy(o[7], SKIP), back = energy(o[4], SKIP) + energy(o[5], SKIP);
        double tot = 0; for (int c = 0; c < NCH; c++) tot += energy(o[c], SKIP);
        double in = energy(amb[0], SKIP) + energy(amb[1], SKIP);
        printf("      uncorrelated, 7.1: sides %.1f%%  backs %.1f%%  total %+.2f dB\n", 100 * side / tot, 100 * back / tot, db(tot / in));
        CHECK(side > 0 && back > 0 && fabs(side / back - 1.5) < 0.2 && fabs(db(tot / in)) < 1.5, "7.1: ambience split 60/40 sides/backs, power preserved");
        Buf d = make(NCH, LEN); for (int c = 0; c < NCH; c++) noise(d[c], g, 0.1f);
        Roomfill r2; r2.params[P_LAYOUT] = 1; Buf o2 = run(r2, d);
        double md = 0; for (int c = 0; c < NCH; c++) for (int i = N; i < LEN; i++) md = std::max(md, (double)fabsf(o2[c][i] - d[c][i - N]));
        CHECK(md == 0.0 && r2.mode == RF_MODE_DISCRETE, "discrete 7.1 input passes bit-exact");
        Buf s51 = make(2, LEN); pinkish(s51[0], g, 0.15f); pinkish(s51[1], g, 0.15f);
        Roomfill r3; r3.params[P_AI] = 0; Buf o3 = run(r3, s51);
        CHECK(energy(o3[6]) == 0 && energy(o3[7]) == 0, "5.1 layout leaves channels 7-8 silent");
    }

    printf("== dialogue boost and night mode\n");
    {
        const double LAG = N / 48000.0;
        std::vector<float> speechMask(BINS, 0.f); for (int k = 6; k <= 70; k++) speechMask[k] = 1.f;      // 300..3500 Hz
        // stereo film: a centred voice, plus ambience that is only below or above the voice band so both can be measured
        const int L10 = SR * 10;
        Buf voice = make(1, L10), in = make(2, L10); band(voice[0], g, 400, 3000, 0.03f, true);
        for (int c = 0; c < 2; c++) { in[c] = voice[0]; band(in[c], g, 6000, 9000, 0.03f, false); }
        auto runAi = [&](const Buf& x, float boost, float night, bool ai) {
            Roomfill* r = new Roomfill(); r->params[P_AI] = 0; r->params[P_BOOST] = boost; r->params[P_NIGHT] = night; if (ai) r->testMask = speechMask.data();
            Buf o = run(*r, x); delete r; return o; };
        auto split2 = [&](const Buf& o, double a, double b, double& lo, double& hi) {      // power in 300..3500 Hz and 5.5..10 kHz, all channels
            double el = 0, eh = 0; Fft f; f.init(N); std::vector<cpx> x(N), X(N);
            for (auto& ch : o) for (int i = (int)(a * SR); i + N <= (int)(b * SR); i += N) {
                for (int n = 0; n < N; n++) x[n] = ch[i + n] * (0.5f - 0.5f * cosf(2 * PI_F * n / N));
                f.forward(x.data(), X.data());
                for (int k = 6; k <= 70; k++) el += std::norm(X[k]);
                for (int k = 110; k <= 200; k++) eh += std::norm(X[k]);
            }
            lo = db(el); hi = db(eh); };
        double v0, a0, v6, a6, v3, a3, vn, an;
        Buf o0 = runAi(in, 0, 0, true), o6 = runAi(in, 1, 0, true), o3 = runAi(in, 0.5f, 0, true), oN = runAi(in, 1, 0, false), oN0 = runAi(in, 0, 0, false);
        split2(o0, 3, 10, v0, a0); split2(o6, 3, 10, v6, a6); split2(o3, 3, 10, v3, a3); split2(oN, 3, 10, vn, an);
        printf("      boost +3: voice %+.1f, rest %+.1f dB   +6: voice %+.1f, rest %+.1f dB\n", v3 - v0, a3 - a0, v6 - v0, a6 - a0);
        CHECK((v6 - a6) - (v0 - a0) > 5 && (v3 - a3) - (v0 - a0) > 2.5 && v6 > v0 + 0.5, "AI upmix: +6 lifts the voice %.1f dB over the rest, +3 lifts it %.1f dB", (v6 - a6) - (v0 - a0), (v3 - a3) - (v0 - a0));
        double t0 = lvl(o0, -1, 3, 10), t6 = lvl(o6, -1, 3, 10);
        CHECK(t6 - t0 < 0.3 && t6 - t0 > -2, "boost is paid for: total %+.2f dB", t6 - t0);
        double md = 0; for (int c = 0; c < NCH; c++) for (int i = 0; i < L10; i++) md = std::max(md, (double)fabsf(oN[c][i] - oN0[c][i]));
        CHECK(md < 1e-5, "without the AI, boost leaves stereo content alone (max diff %.1g)", md);

        // night, stereo: 6 s of dialogue, a 1.5 s explosion 20 dB louder, then dialogue again
        Buf film = make(2, L10); Buf boom = make(2, L10), talk = make(1, L10);
        band(talk[0], g, 400, 3000, 0.03f, true); talk[0].resize(L10);
        for (int i = 6 * SR; i < (int)(7.5 * SR); i++) talk[0][i] = 0;
        for (int c = 0; c < 2; c++) band(boom[c], g, 5, 300, 0.3f, false, 6 * SR, (int)(7.5 * SR));
        for (int c = 0; c < 2; c++) for (int i = 0; i < L10; i++) film[c][i] = talk[0][i] + boom[c][i];
        for (int ai = 1; ai >= 0; ai--) {
            Buf d = runAi(film, 0, 0, ai), n = runAi(film, 0, 1, ai), h = runAi(film, 0, 0.5f, ai);
            double dTalk = lvl(n, -1, 2, 5.9) - lvl(d, -1, 2, 5.9), dBoom = lvl(n, -1, 6.05 + LAG, 7.5) - lvl(d, -1, 6.05 + LAG, 7.5), dHalf = lvl(h, -1, 6.05 + LAG, 7.5) - lvl(d, -1, 6.05 + LAG, 7.5);
            double on = -99; for (double t = 6.0; t < 6.05; t += 0.005) on = std::max(on, lvl(n, -1, t + LAG, t + LAG + 0.005)); on -= lvl(d, -1, 6.05 + LAG, 7.5);
            double back = lvl(n, -1, 9.2, 10) - lvl(d, -1, 9.2, 10);
            printf("      %s: talk %+.1f, explosion %+.1f (half strength %+.1f), loudest 5 ms at its start %+.1f, talk 1.7 s later %+.1f dB\n", ai ? "with AI" : "no AI  ", dTalk, dBoom, dHalf, on, back);
            CHECK(fabs(dTalk) < 1 && dBoom < -8 && dHalf < -4 && dHalf > dBoom && on < 0 && back > -1, "night (%s): the explosion comes down, the talking doesn't", ai ? "AI" : "no AI");
        }

        // real 5.1: voice in C, explosion everywhere
        Buf ds = make(NCH, L10); ds[2] = talk[0];
        for (int c : { 0, 1, 4, 5 }) { band(ds[c], g, 100, 8000, 0.01f, false); for (int i = 0; i < L10; i++) ds[c][i] += boom[c & 1][i] * 0.6f; }
        for (int i = 0; i < L10; i++) { ds[2][i] += boom[0][i] * 0.6f; ds[3][i] = boom[1][i]; }
        Buf p0 = runAi(ds, 0, 0, false), p1 = runAi(ds, 1, 0, false), pn = runAi(ds, 0, 1, false);
        bool exact = true; for (int c = 0; c < NCH; c++) for (int i = N; i < L10; i++) if (p0[c][i] != ds[c][i - N]) exact = false;
        CHECK(exact, "real 5.1 stays bit-exact with both off");
        double dc = lvl(p1, 2, 3, 5.9) - lvl(p0, 2, 3, 5.9), df = lvl(p1, 0, 3, 5.9) - lvl(p0, 0, 3, 5.9), dt = lvl(p1, -1, 3, 5.9) - lvl(p0, -1, 3, 5.9);
        CHECK(dc - df > 5 && dt < 0.3, "real 5.1, boost: centre %+.1f, fronts %+.1f, total %+.1f dB", dc, df, dt);
        double nt = lvl(pn, 2, 2, 5.9) - lvl(p0, 2, 2, 5.9), nf = lvl(pn, 0, 6.05, 7.5) - lvl(p0, 0, 6.05, 7.5), nl = lvl(pn, 3, 6.05, 7.5) - lvl(p0, 3, 6.05, 7.5), nc = lvl(pn, 2, 6.05, 7.5) - lvl(p0, 2, 6.05, 7.5);
        CHECK(fabs(nt) < 1 && nf < -8 && nl < nf && nc > nf, "real 5.1, night: talk %+.1f; explosion fronts %+.1f, sub %+.1f, centre %+.1f dB", nt, nf, nl, nc);

        // turned on and off again while playing: exact again, no step
        Roomfill* sw = new Roomfill(); sw->params[P_AI] = 0; sw->params[P_BOOST] = 1; sw->params[P_NIGHT] = 1; run(*sw, ds);
        sw->params[P_BOOST] = 0; sw->params[P_NIGHT] = 0; run(*sw, ds); Buf again = run(*sw, ds); delete sw;
        exact = true; for (int c = 0; c < NCH; c++) for (int i = SR; i < L10; i++) if (again[c][i] != ds[c][i - N]) exact = false;
        CHECK(exact, "switched off again: real 5.1 is bit-exact again");

        // hard cases: both on, far over full scale, NaN burst, random block sizes
        bool fine = true; double pk = 0;
        for (int disc = 0; disc < 2; disc++) {
            Buf x = make(NCH, LEN); for (int c = 0; c < (disc ? 6 : 2); c++) { pinkish(x[c], g, 3.0f); for (int i = SR; i < SR + 50; i++) x[c][i] = c ? INFINITY : NAN; }
            Roomfill* r = new Roomfill(); r->params[P_AI] = 0; r->params[P_BOOST] = r->params[P_NIGHT] = 1; if (!disc) r->testMask = speechMask.data();
            Buf o = run(*r, x, &g); delete r; fine = fine && allFinite(o); pk = std::max(pk, peakOf(o));
        }
        CHECK(fine && pk <= 1.0, "both on, 10 dB over full scale plus NaN/Inf: finite, peak %.3f", pk);
        auto c0 = std::chrono::high_resolution_clock::now(); runAi(film, 1, 1, true); auto c1 = std::chrono::high_resolution_clock::now(); runAi(film, 0, 0, true); auto c2 = std::chrono::high_resolution_clock::now();
        double on = std::chrono::duration<double, std::milli>(c1 - c0).count(), off = std::chrono::duration<double, std::milli>(c2 - c1).count();
        CHECK(on < 1000, "both on cost %.1f%% of one core (off: %.1f%%)", on / 100, off / 100);
    }

    printf("== robustness\n");
    {
        Buf in = make(2, LEN); pinkish(in[0], g, 0.2f); pinkish(in[1], g, 0.2f);
        Roomfill a, b; a.params[P_AI] = b.params[P_AI] = 0;
        Buf oa = run(a, in), ob = run(b, in, &g);
        double md = 0; for (int c = 0; c < NCH; c++) for (int i = 0; i < LEN; i++) md = std::max(md, (double)fabsf(oa[c][i] - ob[c][i]));
        CHECK(md < 1e-6, "random host block sizes (1..1024) give the same output (max diff %.2g)", md);

        Buf sq = make(2, LEN); for (int i = 0; i < LEN; i++) sq[0][i] = sq[1][i] = ((i / 60) & 1) ? 1.f : -1.f;
        Roomfill c; c.params[P_AI] = 0; Buf oc = run(c, sq);
        CHECK(peakOf(oc) <= 1.0, "full-scale square wave: output peak %.4f (limiter %.1f dB)", peakOf(oc), 20 * log10(c.limG));

        Buf hot = make(2, LEN); pinkish(hot[0], g, 3.0f); pinkish(hot[1], g, 3.0f);   // +10 dB over full scale
        Roomfill h; h.params[P_AI] = 0; Buf oh = run(h, hot);
        CHECK(peakOf(oh) <= 1.0 && allFinite(oh), "input 10 dB over full scale: output peak %.4f", peakOf(oh));

        Buf nanb = make(2, LEN); pinkish(nanb[0], g, 0.2f); pinkish(nanb[1], g, 0.2f);
        for (int i = SR; i < SR + 100; i++) { nanb[0][i] = NAN; nanb[1][i] = INFINITY; }
        Roomfill nn; nn.params[P_AI] = 0; Buf on = run(nn, nanb);
        CHECK(allFinite(on) && peakOf(on) <= 1.0, "NaN/Inf input burst: output finite, peak %.3f", peakOf(on));

        // 20 fresh heap instances (heap reused, dirtied in between) must give bit-identical output:
        // any uninitialised state would show up here
        Buf ref; bool same = true; bool firstHopZero = true;
        for (int k = 0; k < 20; k++) {
            { std::vector<uint8_t> junk(sizeof(Roomfill) * 2, (uint8_t)(0x5A + k)); }
            Roomfill* f = new Roomfill(); f->params[P_AI] = 0; Buf o = run(*f, in); delete f;
            for (int ch = 0; ch < NCH; ch++) for (int i = 0; i < HOP; i++) if (o[ch][i] != 0.f) firstHopZero = false;
            if (k == 0) ref = o; else for (int ch = 0; ch < NCH; ch++) if (o[ch] != ref[ch]) same = false;
        }
        CHECK(same && firstHopZero, "20 fresh instances: bit-identical output, first hop exactly 0 (no uninitialised state)");

        // stereo -> discrete switch: crossfade, no spike
        Buf mix = make(NCH, LEN); pinkish(mix[0], g, 0.2f); pinkish(mix[1], g, 0.2f);
        for (int i = 2 * SR; i < LEN; i++) for (int ch = 2; ch < NCH; ch++) mix[ch][i] = mix[0][i] * 0.5f;
        Roomfill sw; sw.params[P_AI] = 0; Buf os = run(sw, mix);
        CHECK(peakOf(os) <= 1.0 && sw.mode == RF_MODE_DISCRETE, "stereo -> 5.1 mid-stream switches to passthrough (peak %.3f)", peakOf(os));
    }

    printf("== Real surround with only the front playing\n");
    {
        // seconds: 'M' multichannel, 'S' only front left/right, '0' silence. When does upmixing start in the last part?
        struct Part { char kind; double sec; };
        auto play = [&](std::vector<Part> parts, Buf* inOut, Buf* outOut) {
            double sec = 0; for (auto& q : parts) sec += q.sec;
            Buf in = make(NCH, (int)(sec * SR)); double at = 0;
            for (auto& q : parts) {
                int a = (int)(at * SR), z = std::min((int)in[0].size(), (int)((at + q.sec) * SR)); at += q.sec;
                if (q.kind == '0') continue;
                std::vector<float> l(z - a), rr(z - a); pinkish(l, g, 0.2f); pinkish(rr, g, 0.2f);
                for (int i = a; i < z; i++) { in[0][i] = l[i - a]; in[1][i] = rr[i - a]; if (q.kind == 'M') in[2][i] = in[4][i] = 0.3f * l[i - a]; }
            }
            Roomfill r; r.params[P_AI] = 0;
            double last = sec - parts.back().sec, began = -1; int n = (int)in[0].size();
            Buf out = make(NCH, n);
            for (int i = 0; i + HOP <= n; i += HOP) {
                float* ip[NCH]; float* op[NCH];
                for (int c = 0; c < NCH; c++) { ip[c] = in[c].data() + i; op[c] = out[c].data() + i; }
                r.process(ip, op, HOP, NCH);
                double t = (double)i / SR;
                if (t >= last && began < 0 && r.mode == RF_MODE_UPMIX) began = t - last;
            }
            if (inOut) *inOut = in; if (outOut) *outOut = out;
            return began;
        };
        Buf fi, fo;
        double t = play({ { 'M', 15 }, { 'S', 20 } }, &fi, &fo);
        double maxd = 0; for (int c = 0; c < NCH; c++) for (size_t i = N; i < fi[c].size() / HOP * HOP; i++) maxd = std::max(maxd, (double)fabsf(fo[c][i] - fi[c][i - N]));
        CHECK(t < 0 && maxd == 0.0, "a film's 20 s with only the front playing pass bit-exact (max diff %.3g)", maxd);
        t = play({ { 'M', 15 }, { '0', 0.5 }, { 'S', 20 } }, nullptr, nullptr); CHECK(t < 0, "... also after half a second of black");
        t = play({ { 'M', 15 }, { 'S', 35 } }, nullptr, nullptr); CHECK(t > 29 && t < 31, "stereo straight after a film is upmixed after %.1f s", t);
        t = play({ { 'M', 15 }, { '0', 1.5 }, { 'S', 5 } }, nullptr, nullptr); CHECK(t >= 0 && t < 2, "film stopped, then stereo: upmixed after %.1f s", t);
        t = play({ { 'M', 15 }, { '0', 4 }, { 'S', 5 } }, nullptr, nullptr); CHECK(t >= 0 && t < 0.1, "a longer stop: upmixed at once (%.2f s)", t);
        t = play({ { 'S', 3 }, { 'M', 0.2 }, { 'S', 8 } }, nullptr, nullptr); CHECK(t > 1.9 && t < 3, "a blip in stereo holds only %.1f s", t);
    }

    printf("== CPU\n");
    {
        Buf in = make(2, SR * 10); pinkish(in[0], g, 0.2f); pinkish(in[1], g, 0.2f);
        Roomfill r; r.params[P_AI] = 0;
        auto t0 = std::chrono::high_resolution_clock::now(); run(r, in); auto t1 = std::chrono::high_resolution_clock::now();
        double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
        CHECK(ms < 1000, "10 s of audio processed in %.0f ms (%.1f%% of one core)", ms, ms / 100.0);
    }

    if (argc >= 2) {
        printf("== DLL ABI (%s)\n", argv[1]);
        HMODULE m = LoadLibraryA(argv[1]);
        CHECK(m != nullptr, "LoadLibrary");
        if (m) {
            auto entry = (AEffect* (*)(audioMasterCallback))GetProcAddress(m, "VSTPluginMain");
            auto entry2 = GetProcAddress(m, "main");
            CHECK(entry && entry2, "exports VSTPluginMain and main");
            if (entry) {
                AEffect* e = entry([](AEffect*, int32_t op, int32_t, intptr_t, void*, float) -> intptr_t { return op == audioMasterVersion ? 2400 : 0; });
                CHECK(e && e->magic == kEffectMagic && e->numInputs == 8 && e->numOutputs == 8 && e->numParams == P_COUNT, "AEffect: magic ok, 8 in / 8 out, %d params", e ? e->numParams : -1);
                char name[64] = {}; std::string names;
                for (int i = 0; i < e->numParams; i++) { e->dispatcher(e, effGetParamName, i, 0, name, 0); names += name; names += " "; }
                printf("      params: %s\n", names.c_str());
                e->dispatcher(e, effOpen, 0, 0, nullptr, 0);
                e->dispatcher(e, effSetSampleRate, 0, 0, nullptr, 48000.f);
                e->dispatcher(e, effMainsChanged, 0, 1, nullptr, 0);
                e->setParameter(e, P_AI, 0.f);
                Buf in = make(NCH, SR); pinkish(in[0], g, 0.2f); in[1] = in[0];
                Buf out = make(NCH, SR);
                for (int i = 0; i < SR; i += 512) {
                    int bs = std::min(512, SR - i); float* ip[NCH]; float* op[NCH];
                    for (int c = 0; c < NCH; c++) { ip[c] = in[c].data() + i; op[c] = out[c].data() + i; }
                    e->processReplacing(e, ip, op, bs);
                }
                CHECK(energy(out[2], SR / 2) > 0.5 * (energy(in[0], SR / 2) + energy(in[1], SR / 2)) * 0.8, "DLL processReplacing upmixes centred stereo to C");
                e->dispatcher(e, effClose, 0, 0, nullptr, 0);
            }
        }
    }
    printf("\n%s: %d failure(s)\n", failures ? "FAILED" : "ALL PASSED", failures);
    return failures ? 1 : 0;
}
