// Roomfill: stereo -> 5.1 upmixer for Equalizer APO (VST2, post-mix, 6 ch).
//
// * Real multichannel content (anything in C/LFE/SL/SR) passes through untouched.
// * Stereo content is upmixed in the STFT domain (960-pt vorbis window, 480 hop,
//   the same frames DeepFilterNet3 uses):
//     - centre: inter-channel similarity (in-phase, centre-panned energy),
//     - surrounds: inter-channel incoherence (ambience), delayed for precedence,
//     - power preserving per bin; constant 20 ms latency in every mode.
// * Optional AI steering: a sidecar (roomfill_ai.py, DeepFilterNet3 on the GPU)
//   reads the stereo audio from shared memory and writes back a dialogue mask
//   per bin. Dialogue is pulled to the centre and kept out of the rears. The
//   audio thread never waits for it; stale or missing masks fade the AI out.
// * Optional, off by default: "Boost" lifts dialogue up to 6 dB relative to the rest
//   without raising the total power; "Night" holds back whatever is much louder
//   than the dialogue. Both also act on real multichannel content, where the centre channel
//   stands in for the dialogue. At 0 / 0 the audio is the same as without them.
// * Safety: all state is initialised, non-finite input is zeroed, non-finite
//   output resets the state, output is limited to -0.3 dBFS.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <sddl.h>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <complex>
#include <vector>
#include <algorithm>
#include "vst2_min.h"
#include "shm_layout.h"

typedef std::complex<float> cpx;
static const int N = RF_FFT, HOP = RF_HOP, BINS = RF_BINS, NCH = 8;   // 7.1 max; 5.1 uses the first 6
static const float PI_F = 3.14159265358979f;

// ---------------------------------------------------------------- FFT (mixed radix, kissfft-style)
struct Fft {
    int n = 0;
    std::vector<cpx> tw;
    std::vector<int> fac;
    void init(int n_) {
        n = n_; tw.resize(n);
        for (int i = 0; i < n; i++) { double a = -2.0 * 3.14159265358979323846 * i / n; tw[i] = cpx((float)cos(a), (float)sin(a)); }
        fac.clear(); int p = 4, m = n;
        do {
            while (m % p) { if (p == 4) p = 2; else if (p == 2) p = 3; else p += 2; if (p * p > m) p = m; }
            m /= p; fac.push_back(p); fac.push_back(m);
        } while (m > 1);
    }
    void bfly(cpx* out, size_t fstride, int p, int m) const {
        cpx scratch[16];
        for (int u = 0; u < m; u++) {
            int k = u;
            for (int q1 = 0; q1 < p; q1++) { scratch[q1] = out[k]; k += m; }
            k = u;
            for (int q1 = 0; q1 < p; q1++) {
                size_t twidx = 0; cpx acc = scratch[0];
                for (int q = 1; q < p; q++) { twidx += fstride * k; if (twidx >= (size_t)n) twidx -= n; acc += scratch[q] * tw[twidx]; }
                out[k] = acc; k += m;
            }
        }
    }
    void work(cpx* out, const cpx* f, size_t fstride, const int* fc) const {
        cpx* beg = out; int p = fc[0], m = fc[1]; cpx* end = out + p * m;
        if (m == 1) { do { *out = *f; f += fstride; } while (++out != end); }
        else { do { work(out, f, fstride * p, fc + 2); f += fstride; } while ((out += m) != end); }
        bfly(beg, fstride, p, m);
    }
    void forward(const cpx* in, cpx* out) const { work(out, in, 1, fac.data()); }
    void inverse(const cpx* in, cpx* out, std::vector<cpx>& tmp) const {   // unscaled
        tmp.resize(n);
        for (int i = 0; i < n; i++) tmp[i] = std::conj(in[i]);
        work(out, tmp.data(), 1, fac.data());
        for (int i = 0; i < n; i++) out[i] = std::conj(out[i]);
    }
};

// ---------------------------------------------------------------- parameters
enum { P_ENABLE, P_AI, P_CENTER, P_REAR, P_DIALOG, P_LFE, P_DELAY, P_SHARP, P_LAYOUT, P_SCENE, P_BOOST, P_NIGHT, P_COUNT };
static const char* kParamNames[P_COUNT] = { "Enable", "AI", "Center", "Rear", "DialogLock", "LFE", "RearDelay", "Sharpness", "Layout", "Scene", "Boost", "Night" };
static const float kParamDefaults[P_COUNT] = { 1.0f, 1.0f, 0.9f, 0.8f, 0.9f, 0.0f, 0.5f, 0.5f, 0.0f, 1.0f, 0.0f, 0.0f };
static_assert(P_COUNT <= RF_NPARAMS, "param count");
// Channel order (WAVEFORMATEXTENSIBLE): 5.1 0x60F/0x3F = FL FR C LFE SL SR; 7.1 0x63F = FL FR C LFE BL BR SL SR

struct Biquad {   // direct form I, lowpass
    float b0 = 0, b1 = 0, b2 = 0, a1 = 0, a2 = 0, x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    void lowpass(float fs, float fc, float q) {
        float w = 2 * PI_F * fc / fs, c = cosf(w), s = sinf(w), al = s / (2 * q), a0 = 1 + al;
        b0 = (1 - c) / 2 / a0; b1 = (1 - c) / a0; b2 = b0; a1 = -2 * c / a0; a2 = (1 - al) / a0;
    }
    void reset() { x1 = x2 = y1 = y2 = 0; }
    float run(float x) { float y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2; x2 = x1; x1 = x; y2 = y1; y1 = y; return y; }
};

// ---------------------------------------------------------------- dialogue boost + night mode
static float dbToAmp(float db) { return powf(10.f, db * 0.05f); }

// Broadband decisions once per hop; the caller applies them per bin (upmix) or per channel (real surround).
struct Dynamics {
    float eD = 0, eB = 0;            // smoothed energies: dialogue, everything else (mean squares)
    float voiceDb = 0, restDb = 0;   // boost: gain on the dialogue, gain on the rest
    float env = 0;                   // night: level of what may be held back (mean square)
    float anchorDb = -24.f;          // night: how loud this programme's dialogue is
    float anchorT = 0;               // seconds of dialogue heard so far
    float nightDb = 0;               // night: gain, <= 0
    int hold = 0;
    void reset() { *this = Dynamics(); }
    bool idle() const { return voiceDb == 0 && restDb == 0 && nightDb == 0; }

    // dlg, rest: mean squares of this hop. loud: the part night mode may hold back.
    // ref: level of what is probably dialogue; anchorW 0..1: how sure we are of that.
    void step(float dlg, float rest, float loud, float ref, float anchorW, float boost, float night, float hopSec) {
        // boost: the dialogue ends up 6 dB (at full) above where it was relative to the rest, total power unchanged:
        // over loud effects the voice rises, over quiet ones they drop
        eD += (dlg - eD) * 0.05f; eB += (rest - eB) * 0.05f;                 // ~200 ms
        float v = 0, b = 0;
        if (boost > 0 && eD > 1e-9f) {
            b = 10.f * log10f((eD + eB) / (dbToAmp(12.f * boost) * eD + eB));
            v = b + 6.f * boost;
        }
        glide(voiceDb, v, 0.08f); glide(restDb, b, 0.08f);
        // night: anything well above the dialogue level comes down; dialogue itself is left alone
        env = loud > env ? loud : env + (loud - env) * 0.05f;
        if (ref > 1e-6f && anchorW > 0) {                                     // above -60 dBFS
            anchorT = std::min(10.f, anchorT + anchorW * hopSec);
            const float l = std::max(-40.f, std::min(-16.f, 10.f * log10f(ref)));
            anchorDb += (l - anchorDb) * std::min(1.f, anchorW * hopSec / std::max(1.f, anchorT));
        }
        float n = 0;
        if (night > 0 && env > 1e-9f) {
            const float x = 10.f * log10f(env) - (anchorDb + 5.f), knee = 6.f;   // 5 dB above dialogue is fine
            const float overDb = x <= -knee / 2 ? 0.f : x >= knee / 2 ? x : (x + knee / 2) * (x + knee / 2) / (2 * knee);
            n = -std::min(24.f, overDb * 0.85f * night);                         // about 7:1 at full strength
        }
        if (n < nightDb) { nightDb += (n - nightDb) * 0.6f; hold = 30; }         // down within ~20 ms
        else if (hold > 0) hold--;                                               // 300 ms hold
        else { nightDb = std::min(n, nightDb + 12.f * hopSec); if (nightDb > -0.01f && n == 0) nightDb = 0; }   // back at 12 dB/s
        if (!std::isfinite(voiceDb + restDb + nightDb + anchorDb + env + eD + eB)) reset();
    }
    static void glide(float& x, float to, float k) { x += (to - x) * k; if (to == 0 && fabsf(x) < 0.01f) x = 0; }
};

// ---------------------------------------------------------------- plugin
struct Roomfill {
    AEffect fx{};
    audioMasterCallback host = nullptr;
    float params[P_COUNT];
    float fs = 48000.f;

    Fft fft;
    float win[N];
    // streaming I/O
    float pending[NCH][HOP];   // current input hop being filled
    float prevHop[NCH][HOP];   // previous input hop (dry path, delayed N)
    float ready[NCH][HOP];     // output hop being played
    int pos = 0;
    // analysis
    float histL[N], histR[N];  // last N input samples
    float ola[5][N];           // FL FR C SL SR overlap-add accumulators
    float pll[BINS], prr[BINS];
    cpx plr[BINS];
    float gcS[BINS], gaS[BINS];
    float nnHold[BINS];
    // rear delay lines
    static const int DMAX = 2048;
    float dl[2][DMAX];          // surround ambience L/R before delay
    int dpos = 0;
    Biquad lfe1, lfe2;
    // state
    float mixW = 0.f;          // 0 = dry passthrough, 1 = upmix
    int discreteHold = 0, discreteSeen = 0, quietHops = 0;   // real multichannel, in hops: still to hold; heard so far; all channels silent
    int silentHops = 0;
    float limG = 1.f;
    float nnW = 0.f;
    Dynamics dyn;              // dialogue boost + night mode
    float dryG[NCH];           // their gains on real multichannel content, as of the end of the last hop
    float sceneD[3] = { 0, 0, 0 };   // smoothed scene shifts actually applied (Center, Rear, DialogLock)
    int64_t frame = 0;
    int mode = RF_MODE_SILENT;
    // shared memory
    HANDLE hMap = nullptr;
    uint8_t* shm = nullptr;
    bool owner = false;
    LONG myToken = 0;          // (pid << 4) | instance: audiodg may host several instances
    int64_t nextShmTry = 0;
    uint64_t hopsUpmixed = 0;
    // meters (published to RfMeters)
    float mInRms[2] = { 0, 0 }, mInPk[2] = { 0, 0 }, mOutRms[NCH] = {}, mOutPk[NCH] = {};
    double mLL = 0, mRR = 0, mLR = 0;
    float mCentre = 0, mRear = 0, mDlg = 0;
#ifdef RF_TEST_HOST
    const float* testMask = nullptr;     // stands in for the sidecar
#endif
    // scratch
    std::vector<cpx> zin, zout, tmp;

    Roomfill() {
        for (int i = 0; i < P_COUNT; i++) params[i] = kParamDefaults[i];
        static volatile LONG instances = 0;
        myToken = (LONG)((GetCurrentProcessId() << 4) | (InterlockedIncrement(&instances) & 15));
        fft.init(N);
        zin.resize(N); zout.resize(N); tmp.resize(N);
        for (int i = 0; i < N; i++) {   // vorbis window (power complementary at 50% overlap)
            double s = sin(0.5 * 3.14159265358979323846 * (i + 0.5) / (N / 2));
            win[i] = (float)sin(0.5 * 3.14159265358979323846 * s * s);
        }
        resetState();
    }
    ~Roomfill() { closeShm(); }

    void resetState() {
        memset(pending, 0, sizeof pending); memset(prevHop, 0, sizeof prevHop); memset(ready, 0, sizeof ready);
        memset(histL, 0, sizeof histL); memset(histR, 0, sizeof histR); memset(ola, 0, sizeof ola);
        memset(pll, 0, sizeof pll); memset(prr, 0, sizeof prr);
        for (int k = 0; k < BINS; k++) plr[k] = cpx(0, 0);
        memset(gcS, 0, sizeof gcS); memset(gaS, 0, sizeof gaS); memset(nnHold, 0, sizeof nnHold);
        memset(dl, 0, sizeof dl); dpos = 0;
        lfe1.lowpass(fs, 100.f, 0.7071f); lfe2.lowpass(fs, 100.f, 0.7071f); lfe1.reset(); lfe2.reset();
        pos = 0; mixW = 0; discreteHold = discreteSeen = quietHops = 0; silentHops = 0; limG = 1; nnW = 0;
        sceneD[0] = sceneD[1] = sceneD[2] = 0;
        dyn.reset(); for (float& g : dryG) g = 1.f;
    }

    // ------------------------------------------------------------ shared memory
    void openShm() {
        if (shm) return;
        SECURITY_ATTRIBUTES sa{ sizeof sa, nullptr, FALSE };
        PSECURITY_DESCRIPTOR sd = nullptr;
        // Everyone + SYSTEM full access; low integrity label so a normal-user sidecar can write.
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:(A;;GA;;;WD)(A;;GA;;;SY)S:(ML;;NW;;;LW)", SDDL_REVISION_1, &sd, nullptr))
            sa.lpSecurityDescriptor = sd;
        hMap = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, RF_SHM_SIZE, RF_SHM_NAME);
        DWORD err = GetLastError();
        if (sd) LocalFree(sd);
        if (!hMap) return;
        shm = (uint8_t*)MapViewOfFile(hMap, FILE_MAP_ALL_ACCESS, 0, 0, RF_SHM_SIZE);
        if (!shm) { CloseHandle(hMap); hMap = nullptr; return; }
        RfHeader* h = hdr();
        if (err != ERROR_ALREADY_EXISTS || h->magic != RF_MAGIC || h->version != RF_VERSION) {
            memset(shm, 0, RF_SHM_SIZE);
            h->sampleRate = (uint32_t)fs; h->hop = HOP; h->bins = BINS; h->ring = RF_RING;
            h->writerFrame = -1; h->maskFrame = -1;
            int64_t* ii = (int64_t*)(shm + RF_OFF_INIDX); int64_t* mi = (int64_t*)(shm + RF_OFF_MASKIDX);
            for (int i = 0; i < RF_RING; i++) { ii[i] = -1; mi[i] = -1; }
            h->version = RF_VERSION;
            MemoryBarrier();
            h->magic = RF_MAGIC;
        }
    }
    void closeShm() {
        if (shm) {
            if (owner) InterlockedExchange((volatile LONG*)&hdr()->ownerPid, 0);
            UnmapViewOfFile(shm); shm = nullptr;
        }
        if (hMap) { CloseHandle(hMap); hMap = nullptr; }
        owner = false;
    }
    RfHeader* hdr() { return (RfHeader*)shm; }

    // Claim the rings if nobody (alive) owns them. Called once per hop.
    void claim() {
        if (!shm) return;
        RfHeader* h = hdr();
        LONG me = myToken;
        LONG cur = (LONG)h->ownerPid;
        uint64_t now = GetTickCount64();
        if (cur == me) { owner = true; return; }
        bool stale = now - h->pluginBeatMs > 2000;
        if (cur == 0 || stale) owner = InterlockedCompareExchange((volatile LONG*)&h->ownerPid, me, cur) == cur;
        else owner = false;
        if (owner) { h->writerFrame = -1; h->sampleRate = (uint32_t)fs; }
    }

    // ------------------------------------------------------------ processing
    void process(float** in, float** out, int frames, int nch) {
        for (int i = 0; i < frames; i++) {
            for (int c = 0; c < NCH; c++) {
                float x = c < nch && in[c] ? in[c][i] : 0.f;
                if (!std::isfinite(x)) x = 0.f;
                pending[c][pos] = x;
            }
            for (int c = 0; c < nch && c < NCH; c++) out[c][i] = ready[c][pos];   // channels past the layout stay 0
            if (++pos == HOP) { processHop(nch); pos = 0; }
        }
    }

    void processHop(int nch) {
        const bool enabled = params[P_ENABLE] >= 0.5f;
        const int nOut = params[P_LAYOUT] >= 0.5f ? 8 : 6;    // set by the config's If: inputChannelCount
        // --- what is playing?
        double eFront = 0, eExtra = 0;
        for (int i = 0; i < HOP; i++) {
            eFront += (double)pending[0][i] * pending[0][i] + (double)pending[1][i] * pending[1][i];
            for (int c = 2; c < nOut; c++) eExtra += (double)pending[c][i] * pending[c][i];
        }
        // Real multichannel is anything above -100 dBFS in C/LFE/SL/SR. A film can play only its front left and
        // right for a while, and must not be taken for stereo then: the hold grows from about 2 s for a blip to 30 s
        // after 10 s of it. A second of silence everywhere is a stop or another source: back to 2 s.
        const bool extra = eExtra > 1e-10 * HOP;
        quietHops = !extra && eFront < 1e-12 * HOP ? quietHops + 1 : 0;
        if (extra) { discreteSeen = std::min(discreteSeen + 1, 1000); discreteHold = 200 + discreteSeen * 14 / 5; }
        else if (discreteHold > 0) discreteHold--;
        if (quietHops >= 100) { discreteSeen = 0; discreteHold = std::min(discreteHold, 200); }
        if (discreteHold == 0) discreteSeen = 0;
        if (eFront < 1e-12 * HOP) silentHops++; else silentHops = 0;

        float target;
        if (!enabled) { mode = RF_MODE_OFF; target = 0; }
        else if (nch < nOut) { mode = RF_MODE_NARROW; target = 0; }
        else if (discreteHold > 0) { mode = RF_MODE_DISCRETE; target = 0; }
        else { mode = silentHops > 50 ? RF_MODE_SILENT : RF_MODE_UPMIX; target = 1; }

        // --- shared memory bookkeeping (never blocks)
        if (frame >= nextShmTry && !shm) { openShm(); nextShmTry = frame + 200; }   // meters in every mode; rings only with AI
        if (shm) claim();

        // --- analysis: shift history, add new hop
        memmove(histL, histL + HOP, sizeof(float) * (N - HOP)); memcpy(histL + N - HOP, pending[0], sizeof(float) * HOP);
        memmove(histR, histR + HOP, sizeof(float) * (N - HOP)); memcpy(histR + N - HOP, pending[1], sizeof(float) * HOP);

        bool publish = owner && mode == RF_MODE_UPMIX && params[P_AI] >= 0.5f;
        if (publish) {
            RfHeader* h = hdr();
            int slot = (int)(frame % RF_RING);
            float* d = (float*)(shm + RF_OFF_INDATA) + (size_t)slot * 2 * HOP;
            memcpy(d, pending[0], sizeof(float) * HOP); memcpy(d + HOP, pending[1], sizeof(float) * HOP);
            MemoryBarrier();
            ((volatile int64_t*)(shm + RF_OFF_INIDX))[slot] = frame;
            MemoryBarrier();
            h->writerFrame = frame;
        }

        // --- AI mask (newest available, with hold)
        bool fresh = false;
        float maskAge = 999.f;
        const float* mask = nullptr;
        if (owner && params[P_AI] >= 0.5f) {
            RfHeader* h = hdr();
            int64_t mf = h->maskFrame;
            uint64_t now = GetTickCount64();
            if (mf >= 0 && mf <= frame && frame - mf <= 12 && now - h->sidecarBeatMs < 500) {
                int slot = (int)(mf % RF_RING);
                if (((volatile int64_t*)(shm + RF_OFF_MASKIDX))[slot] == mf) {
                    mask = (const float*)(shm + RF_OFF_MASKDATA) + (size_t)slot * BINS;
                    fresh = true; maskAge = (float)(frame - mf);
                }
            }
        }
#ifdef RF_TEST_HOST
        if (testMask) { mask = testMask; fresh = true; maskAge = 0; }
#endif
        nnW += ((fresh ? 1.f : 0.f) - nnW) * (fresh ? 0.15f : 0.05f);
        // scene classifier shifts: follow slowly (~2 s), fall back to 0 when the sidecar is gone
        {
            float tgt[3] = { 0, 0, 0 };
            if (owner && params[P_AI] >= 0.5f && params[P_SCENE] >= 0.5f && GetTickCount64() - hdr()->sidecarBeatMs < 3000)
                for (int j = 0; j < 3; j++) { float v = hdr()->sceneDelta[j]; tgt[j] = std::isfinite(v) ? std::max(-0.5f, std::min(0.5f, v)) : 0.f; }
            for (int j = 0; j < 3; j++) sceneD[j] += (tgt[j] - sceneD[j]) * 0.005f;
        }
        if (nnW < 1e-4f) nnW = 0;
        for (int k = 0; k < BINS; k++) {
            float m = mask ? mask[k] : 0.f;
            if (!(m >= 0.f)) m = 0.f; if (m > 1.f) m = 1.f;     // also rejects NaN
            nnHold[k] = std::max(m, nnHold[k] * 0.93f);          // ~140 ms release covers mask staleness
        }

        // --- STFT of L and R packed into one complex FFT
        for (int i = 0; i < N; i++) zin[i] = cpx(histL[i] * win[i], histR[i] * win[i]);
        fft.forward(zin.data(), zout.data());

        const float a = 0.88f;                                   // ~80 ms smoothing of channel statistics
        auto clamp01 = [](float v) { return std::max(0.f, std::min(1.f, v)); };
        const float cAmt = clamp01(params[P_CENTER] + sceneD[0]), rAmt = clamp01(params[P_REAR] + sceneD[1]), dLock = clamp01(params[P_DIALOG] + sceneD[2]);
        const float sharp = 1.f + 2.f * params[P_SHARP];
        const float binHz = fs / N;
        static thread_local cpx FL[BINS], FR[BINS], CC[BINS], SL[BINS], SR[BINS];
        double dNum = 0, dDen = 0;
        const float boost = params[P_BOOST], night = params[P_NIGHT];
        const bool shaping = boost > 0 || night > 0;
        static thread_local float dlgP[BINS];
        double eVoice = 0, eAll = 0, eMidC = 0, eMid = 0;      // spectral energies for boost/night
        for (int k = 0; k < BINS; k++) {
            cpx Z = zout[k], Zc = std::conj(zout[(N - k) % N]);
            cpx XL = 0.5f * (Z + Zc);
            cpx XR = cpx(0, -0.5f) * (Z - Zc);
            float l2 = std::norm(XL), r2 = std::norm(XR);
            pll[k] = a * pll[k] + (1 - a) * l2;
            prr[k] = a * prr[k] + (1 - a) * r2;
            plr[k] = a * plr[k] + (1 - a) * (XL * std::conj(XR));
            float cr = std::abs(plr[k]);
            float gm = sqrtf(pll[k] * prr[k]), am = 0.5f * (pll[k] + prr[k]);
            float coh = std::min(1.f, cr / (gm + 1e-20f));
            float sim = std::min(1.f, cr / (am + 1e-20f));
            float bal = gm / (am + 1e-20f);                       // 1: equal levels, 0: one channel only
            // short averages overestimate coherence of unrelated signals: debias
            coh = std::max(0.f, (coh - 0.25f) / 0.75f);
            sim = std::max(0.f, (sim - 0.15f) / 0.85f);
            if (plr[k].real() < 0) sim = 0;                       // anti-phase content is not centre

            float f = k * binHz;
            float s = nnHold[k] * nnW;                            // dialogue probability
            if (f >= 150.f && f <= 4000.f) { dNum += (double)s * (l2 + r2); dDen += (double)(l2 + r2); }
            float gc = powf(sim, sharp);
            gc = std::max(gc, s * sqrtf(sim));                    // AI: reverberant dialogue still goes centre
            gc = std::min(1.f, gc * cAmt);
            float ga = sqrtf(std::max(0.f, 1.f - coh)) * sqrtf(bal) * rAmt;   // ambience needs both channels
            ga *= 1.f - dLock * s;                                // AI: keep dialogue out of the rears
            if (f < 120.f) ga = 0;                                // no bass to the surrounds
            else if (f > 6000.f) ga *= std::max(0.35f, 1.f - (f - 6000.f) / 10000.f);
            gcS[k] += 0.5f * (gc - gcS[k]);
            gaS[k] += 0.5f * (ga - gaS[k]);

            cpx M = 0.5f * (XL + XR);
            cpx dL = XL - gcS[k] * M, dR = XR - gcS[k] * M;
            float eIn = l2 + r2, eD = std::norm(dL) + std::norm(dR);
            float cPow = std::max(0.f, eIn - eD);                 // centre gets exactly the energy removed
            float mAbs = std::abs(M);
            CC[k] = mAbs > 1e-12f ? M * (sqrtf(cPow) / mAbs) : cpx(0, 0);
            float g = std::min(gaS[k], 0.95f), keep = sqrtf(1.f - g * g);
            FL[k] = keep * dL; FR[k] = keep * dR;
            SL[k] = g * dL;    SR[k] = g * dR;
            if (shaping) {
                dlgP[k] = s; eAll += eIn; eVoice += (double)s * cPow;
                if (f >= 150.f && f <= 4000.f) { eMidC += cPow; eMid += eIn; }
            }
        }

        // --- dialogue boost + night mode
        float dryTo[NCH]; for (float& g : dryTo) g = 1.f;
        if (shaping && mode == RF_MODE_DISCRETE) {
            // real surround: the centre channel stands in for the dialogue (no AI on this path)
            double e[NCH] = {}, tot = 0;
            for (int c = 0; c < nOut; c++) { for (int i = 0; i < HOP; i++) e[c] += (double)pending[c][i] * pending[c][i]; e[c] /= HOP; tot += e[c]; }
            const float cShare = tot > 0 ? (float)(e[2] / tot) : 0.f;
            dyn.step((float)e[2], (float)(tot - e[2]), (float)tot, (float)e[2], cShare > 0.5f ? cShare : 0.f, boost, night, HOP / fs);
            for (int c = 0; c < nOut; c++) {
                const float share = c == 2 ? 0.5f : c == 3 ? 1.5f : 1.f;       // night: centre half as much, LFE more
                dryTo[c] = dbToAmp((c == 2 ? dyn.voiceDb : dyn.restDb) + share * dyn.nightDb);
            }
        } else if (shaping && mode == RF_MODE_UPMIX) {
            const float ms = 4.f / ((float)N * N);                               // half spectrum -> mean square, L + R
            const float dShare = dDen > 1e-12 ? (float)(dNum / dDen) : 0.f, cShare = eMid > 1e-12 ? (float)(eMidC / eMid) : 0.f;
            const float aw = nnW > 0.5f ? (dShare > 0.4f ? dShare : 0.f) : (cShare > 0.5f ? 0.3f * cShare : 0.f);
            dyn.step((float)eVoice * ms, (float)(eAll - eVoice) * ms, (float)(eAll - eVoice) * ms, (float)(nnW > 0.5f ? eVoice : eAll) * ms, aw, boost, night, HOP / fs);
            if (!dyn.idle()) {
                const float gV = dbToAmp(dyn.voiceDb), gR = dbToAmp(dyn.restDb), nLn = dyn.nightDb * 0.115129255f;
                for (int k = 0; k < BINS; k++) {
                    const float s = dlgP[k];
                    float gn = nLn == 0 ? 1.f : expf(nLn * (1.f - 0.8f * s) * (k * binHz < 120.f ? 1.5f : 1.f));   // dialogue is spared, bass isn't
                    CC[k] *= gn * (s * gV + (1.f - s) * gR);
                    const float g = gn * gR;
                    FL[k] *= g; FR[k] *= g; SL[k] *= g; SR[k] *= g;
                }
            }
        } else dyn.step(0, 0, 0, 0, 0, 0, 0, HOP / fs);                             // let go smoothly

        // --- synthesis: three inverse FFTs of Hermitian pairs
        const float scale = 1.f / N;
        auto synth = [&](const cpx* A, const cpx* B, float* oa, float* ob) {
            for (int k = 0; k < BINS; k++) {
                zin[k] = A[k] + cpx(0, 1) * (B ? B[k] : cpx(0, 0));
                if (k > 0 && k < N / 2) zin[N - k] = std::conj(A[k]) + cpx(0, 1) * (B ? std::conj(B[k]) : cpx(0, 0));
            }
            fft.inverse(zin.data(), zout.data(), tmp);
            for (int i = 0; i < N; i++) {
                oa[i] += zout[i].real() * scale * win[i];
                if (ob) ob[i] += zout[i].imag() * scale * win[i];
            }
        };
        synth(FL, FR, ola[0], ola[1]);
        synth(CC, SL, ola[2], ola[3]);
        synth(SR, nullptr, ola[4], nullptr);

        // completed block = first HOP of each accumulator; it lines up with prevHop (delay N)
        float up[NCH][HOP];
        memset(up, 0, sizeof up);
        const int dSamp = std::min(DMAX - 1, (int)(params[P_DELAY] * 0.024f * fs));
        const int dSampR = std::min(DMAX - 1, dSamp + (int)(0.003f * fs));   // 3 ms apart: decorrelates the pair
        const int dBack = std::min(DMAX - 1, dSamp + (int)(0.009f * fs));    // 7.1 backs: later still
        const int dBackR = std::min(DMAX - 1, dSamp + (int)(0.012f * fs));
        const float gSide = nOut == 8 ? 0.7746f : 1.f, gBack = 0.6325f;      // 60/40 power split in 7.1
        const float lfeG = params[P_LFE];
        for (int i = 0; i < HOP; i++) {
            up[0][i] = ola[0][i]; up[1][i] = ola[1][i]; up[2][i] = ola[2][i];
            float lf = lfe2.run(lfe1.run(0.5f * (prevHop[0][i] + prevHop[1][i])));
            up[3][i] = lfeG * lf;
            dl[0][dpos] = ola[3][i]; dl[1][dpos] = ola[4][i];
            float sl = dl[0][(dpos - dSamp + DMAX) % DMAX], sr = dl[1][(dpos - dSampR + DMAX) % DMAX];
            if (nOut == 6) { up[4][i] = sl; up[5][i] = sr; }
            else {
                up[6][i] = gSide * sl; up[7][i] = gSide * sr;
                up[4][i] = gBack * dl[0][(dpos - dBack + DMAX) % DMAX];
                up[5][i] = gBack * dl[1][(dpos - dBackR + DMAX) % DMAX];
            }
            dpos = (dpos + 1) % DMAX;
        }
        for (int c = 0; c < 5; c++) { memmove(ola[c], ola[c] + HOP, sizeof(float) * (N - HOP)); memset(ola[c] + N - HOP, 0, sizeof(float) * HOP); }

        // --- crossfade with the dry (equally delayed) signal, then limit
        const float step = 1.f / (0.05f * fs);                  // 50 ms crossfade
        bool bad = false;
        float minG = 1.f;
        bool dryShaped = false;
        for (int c = 0; c < NCH; c++) if (dryG[c] != 1.f || dryTo[c] != 1.f) dryShaped = true;
        for (int i = 0; i < HOP; i++) {
            mixW += std::max(-step, std::min(step, target - mixW));
            float o[NCH], peak = 0;
            for (int c = 0; c < NCH; c++) {
                o[c] = mixW * up[c][i] + (1.f - mixW) * (dryShaped ? prevHop[c][i] * (dryG[c] + (dryTo[c] - dryG[c]) * (i + 1) / HOP) : prevHop[c][i]);
                if (!std::isfinite(o[c])) bad = true;
                peak = std::max(peak, fabsf(o[c]));
            }
            if (mixW > 0.f || dryShaped) {                                  // limiter only when we are changing the signal
                const float thr = 0.966f;                        // -0.3 dBFS
                float want = peak > thr ? thr / peak : 1.f;
                limG = want < limG ? want : limG + (1.f - limG) * 0.0005f;
                minG = std::min(minG, limG);
                for (int c = 0; c < NCH; c++) o[c] = std::max(-1.f, std::min(1.f, o[c] * limG));
            }
            for (int c = 0; c < NCH; c++) ready[c][i] = o[c];
        }
        memcpy(dryG, dryTo, sizeof dryG);
        // --- meters
        {
            const float ar = 0.967f, pf = 0.99f;                   // ~300 ms RMS, ~9 dB/s peak fall
            double e[NCH] = {}, eTot = 0, sLL = 0, sRR = 0, sLR = 0;
            float pk[NCH] = {};
            for (int i = 0; i < HOP; i++) {
                for (int c = 0; c < NCH; c++) { float v = ready[c][i]; e[c] += (double)v * v; pk[c] = std::max(pk[c], fabsf(v)); }
                float l = pending[0][i], r = pending[1][i];
                sLL += (double)l * l; sRR += (double)r * r; sLR += (double)l * r;
                mInPk[0] = std::max(mInPk[0] * (i ? 1.f : pf), fabsf(l)); mInPk[1] = std::max(mInPk[1] * (i ? 1.f : pf), fabsf(r));
            }
            mInRms[0] = ar * mInRms[0] + (1 - ar) * (float)sqrt(sLL / HOP);
            mInRms[1] = ar * mInRms[1] + (1 - ar) * (float)sqrt(sRR / HOP);
            mLL = ar * mLL + (1 - ar) * sLL; mRR = ar * mRR + (1 - ar) * sRR; mLR = ar * mLR + (1 - ar) * sLR;
            for (int c = 0; c < NCH; c++) {
                mOutRms[c] = ar * mOutRms[c] + (1 - ar) * (float)sqrt(e[c] / HOP);
                mOutPk[c] = std::max(mOutPk[c] * pf, pk[c]);
                if (c != 3) eTot += e[c];
            }
            if (eTot > 1e-9 * HOP) {
                double rear = e[4] + e[5] + (nOut == 8 ? e[6] + e[7] : 0);
                mCentre = ar * mCentre + (1 - ar) * (float)(e[2] / eTot);
                mRear = ar * mRear + (1 - ar) * (float)(rear / eTot);
            }
            float dNow = dDen > 1e-12 ? (float)(dNum / dDen) : 0.f;
            mDlg = 0.9f * mDlg + 0.1f * dNow;
            for (float* v : { &mInRms[0], &mInRms[1], &mInPk[0], &mInPk[1], &mCentre, &mRear, &mDlg }) if (!std::isfinite(*v)) *v = 0;
            for (int c = 0; c < NCH; c++) { if (!std::isfinite(mOutRms[c])) mOutRms[c] = 0; if (!std::isfinite(mOutPk[c])) mOutPk[c] = 0; }
            if (!std::isfinite(mLL) || !std::isfinite(mRR) || !std::isfinite(mLR)) mLL = mRR = mLR = 0;
        }
        memcpy(prevHop, pending, sizeof prevHop);
        if (bad) {   // should never happen; never let garbage reach the speakers
            resetState();
            memset(ready, 0, sizeof ready);
        }
        if (mode == RF_MODE_UPMIX) hopsUpmixed++;

        if (owner) {
            RfHeader* h = hdr();
            h->pluginMode = mode; h->nnWeight = nnW; h->maskAgeFrames = maskAge;
            h->limiterDb = 20.f * log10f(std::max(minG, 1e-6f));
            for (int p = 0; p < P_COUNT; p++) h->params[p] = params[p];
            h->hopsUpmixed = hopsUpmixed; h->channels = nOut;
            for (int j = 0; j < 3; j++) h->sceneApplied[j] = sceneD[j];
            h->sampleRate = (uint32_t)fs;
            RfMeters* m = (RfMeters*)(shm + RF_OFF_METERS);
            for (int c = 0; c < 2; c++) { m->inRms[c] = mInRms[c]; m->inPeak[c] = mInPk[c]; }
            for (int c = 0; c < NCH; c++) { m->outRms[c] = mOutRms[c]; m->outPeak[c] = mOutPk[c]; }
            double den = sqrt(mLL * mRR);
            m->corr = den > 1e-12 ? (float)(mLR / den) : 0.f;
            m->centreShare = mCentre; m->rearShare = mRear; m->dialogue = mDlg;
            m->inChannels = (uint32_t)nch; m->mixW = mixW;
            m->voiceDb = dyn.voiceDb; m->restDb = dyn.restDb; m->nightDb = dyn.nightDb; m->anchorDb = dyn.anchorDb;
            uint64_t now = GetTickCount64();
            m->beatMs = now;
            h->pluginBeatMs = now;
        }
        frame++;
    }
};

// ---------------------------------------------------------------- VST glue
static Roomfill* self(AEffect* e) { return (Roomfill*)e->object; }
static void copyStr(void* dst, const char* s, size_t max) { if (dst) { strncpy((char*)dst, s, max - 1); ((char*)dst)[max - 1] = 0; } }

static intptr_t VST_CALL dispatcher(AEffect* e, int32_t op, int32_t idx, intptr_t val, void* ptr, float opt) {
    Roomfill* r = self(e);
    switch (op) {
    case effOpen: return 0;
    case effClose: delete r; return 0;
    case effSetSampleRate: if (opt > 8000 && opt < 400000) { r->fs = opt; r->resetState(); } return 0;
    case effSetBlockSize: return 0;
    case effMainsChanged: if (val) r->resetState(); return 0;
    case effGetParamName: if (idx >= 0 && idx < P_COUNT) copyStr(ptr, kParamNames[idx], 8 + 1); return 0;
    case effGetParamLabel: copyStr(ptr, idx == P_DELAY ? "ms" : "", 8); return 0;
    case effGetParamDisplay:
        if (idx >= 0 && idx < P_COUNT) {
            char b[32];
            if (idx == P_DELAY) snprintf(b, sizeof b, "%.1f", r->params[idx] * 24.f);
            else if (idx == P_LAYOUT) snprintf(b, sizeof b, "%s", r->params[idx] >= 0.5f ? "7.1" : "5.1");
            else if (idx == P_ENABLE || idx == P_AI || idx == P_SCENE) snprintf(b, sizeof b, "%s", r->params[idx] >= 0.5f ? "on" : "off");
            else snprintf(b, sizeof b, "%.2f", r->params[idx]);
            copyStr(ptr, b, 8);
        }
        return 0;
    case effCanBeAutomated: return 1;
    case effGetPlugCategory: return kPlugCategEffect;
    case effGetEffectName: copyStr(ptr, "Roomfill", 32); return 1;
    case effGetProductString: copyStr(ptr, "Roomfill Upmix", 64); return 1;
    case effGetVendorString: copyStr(ptr, "Roomfill", 64); return 1;
    case effGetVendorVersion: return 100;
    case effGetVstVersion: return 2400;
    case effGetTailSize: return N;
    case effCanDo: return 0;
    default: return 0;
    }
}
static void VST_CALL processRep(AEffect* e, float** in, float** out, int32_t frames) { self(e)->process(in, out, frames, e->numInputs); }
static void VST_CALL processAcc(AEffect* e, float** in, float** out, int32_t frames) {
    // legacy accumulate: rarely used; process into scratch then add
    static thread_local std::vector<float> buf[NCH];
    float* tmp[NCH];
    for (int c = 0; c < NCH; c++) { buf[c].assign(frames, 0.f); tmp[c] = buf[c].data(); }
    self(e)->process(in, tmp, frames, e->numInputs);
    for (int c = 0; c < NCH; c++) for (int i = 0; i < frames; i++) out[c][i] += tmp[c][i];
}
static void VST_CALL setParam(AEffect* e, int32_t i, float v) {
    if (i >= 0 && i < P_COUNT && std::isfinite(v)) self(e)->params[i] = std::max(0.f, std::min(1.f, v));
}
static float VST_CALL getParam(AEffect* e, int32_t i) { return i >= 0 && i < P_COUNT ? self(e)->params[i] : 0.f; }

extern "C" __declspec(dllexport) AEffect* VSTPluginMain(audioMasterCallback cb) {
    if (cb && cb(nullptr, audioMasterVersion, 0, 0, nullptr, 0) == 0) { /* very old host: still fine */ }
    Roomfill* r = new Roomfill();
    r->host = cb;
    AEffect& e = r->fx;
    e.magic = kEffectMagic;
    e.dispatcher = dispatcher; e.process = processAcc; e.processReplacing = processRep;
    e.setParameter = setParam; e.getParameter = getParam;
    e.numPrograms = 0; e.numParams = P_COUNT; e.numInputs = NCH; e.numOutputs = NCH;
    e.flags = effFlagsCanReplacing;
    e.initialDelay = N;
    e.object = r; e.uniqueID = VSTFOURCC('R', 'f', 'U', 'm'); e.version = 100;
    return &e;
}
#ifndef RF_TEST_HOST
#pragma comment(linker, "/EXPORT:main=main_plugin")
#endif
extern "C" __declspec(dllexport) AEffect* main_plugin(audioMasterCallback cb) { return VSTPluginMain(cb); }
