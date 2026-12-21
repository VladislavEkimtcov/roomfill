// Heights spike: can this PC reach the height speakers at all, and does Roomfill survive on the way?
//
//   heights.exe             silent: what the output accepts and what the spatial renderer offers
//   heights.exe --play      five quiet noise bursts: front pair, then each height speaker (needs spatial sound switched on)
//   heights.exe --name X    use the output whose name contains X (default: the Windows default output)
//
// Multichannel PCM over HDMI has no height channels here: they only travel as objects (Dolby MAT /
// DTS:X), which Windows builds from ISpatialAudioClient. This asks the driver and that API directly.
#define NOMINMAX
#include <windows.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <spatialaudioclient.h>
#include <functiondiscoverykeys_devpkey.h>
#include <ks.h>
#include <ksmedia.h>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#pragma comment(lib, "ole32.lib")

template <class T> struct Ptr { T* p = nullptr; ~Ptr() { if (p) p->Release(); } T* operator->() { return p; } T** operator&() { return &p; } };

struct Bed { AudioObjectType t; const char* n; };
static const Bed kBeds[] = {
    { AudioObjectType_FrontLeft, "FL" }, { AudioObjectType_FrontRight, "FR" }, { AudioObjectType_FrontCenter, "C" }, { AudioObjectType_LowFrequency, "LFE" },
    { AudioObjectType_SideLeft, "SL" }, { AudioObjectType_SideRight, "SR" }, { AudioObjectType_BackLeft, "BL" }, { AudioObjectType_BackRight, "BR" },
    { AudioObjectType_TopFrontLeft, "TopFL" }, { AudioObjectType_TopFrontRight, "TopFR" }, { AudioObjectType_TopBackLeft, "TopBL" }, { AudioObjectType_TopBackRight, "TopBR" } };
static const int kTops = AudioObjectType_TopFrontLeft | AudioObjectType_TopFrontRight | AudioObjectType_TopBackLeft | AudioObjectType_TopBackRight;

static WAVEFORMATEXTENSIBLE pcm(int ch, int rate, int bits, DWORD mask, const GUID& sub) {
    WAVEFORMATEXTENSIBLE w{}; w.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE; w.Format.nChannels = (WORD)ch; w.Format.nSamplesPerSec = rate; w.Format.wBitsPerSample = (WORD)bits;
    w.Format.nBlockAlign = (WORD)(ch * bits / 8); w.Format.nAvgBytesPerSec = rate * w.Format.nBlockAlign; w.Format.cbSize = 22;
    w.Samples.wValidBitsPerSample = (WORD)bits; w.dwChannelMask = mask; w.SubFormat = sub; return w;
}
static const char* why(HRESULT h) {
    switch (h) {
    case S_OK: return "YES"; case AUDCLNT_E_UNSUPPORTED_FORMAT: return "no"; case AUDCLNT_E_EXCLUSIVE_MODE_NOT_ALLOWED: return "exclusive mode is not allowed";
    case AUDCLNT_E_DEVICE_IN_USE: return "device in use"; case SPTLAUDCLNT_E_STREAM_NOT_AVAILABLE: return "no spatial format is switched on for this output";
    default: { static char b[24]; snprintf(b, sizeof b, "error 0x%08lX", (unsigned long)h); return b; } }
}

int main(int argc, char** argv) {
    bool play = false; std::wstring want;
    for (int i = 1; i < argc; i++) { if (!strcmp(argv[i], "--play")) play = true; else if (!strcmp(argv[i], "--name") && i + 1 < argc) { std::string s = argv[++i]; want.assign(s.begin(), s.end()); } }
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    Ptr<IMMDeviceEnumerator> en; HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en));
    if (FAILED(hr)) { printf("no audio service: %s\n", why(hr)); return 2; }
    Ptr<IMMDevice> dev;
    if (want.empty()) en->GetDefaultAudioEndpoint(eRender, eConsole, &dev);
    else {
        Ptr<IMMDeviceCollection> all; UINT n = 0; en->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, &all); if (all.p) all->GetCount(&n);
        for (UINT i = 0; i < n && !dev.p; i++) {
            Ptr<IMMDevice> d; all->Item(i, &d); Ptr<IPropertyStore> ps; PROPVARIANT v; PropVariantInit(&v);
            if (d.p && SUCCEEDED(d->OpenPropertyStore(STGM_READ, &ps)) && SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &v)) && v.vt == VT_LPWSTR && wcsstr(v.pwszVal, want.c_str())) { dev.p = d.p; d.p = nullptr; }
            PropVariantClear(&v);
        }
    }
    if (!dev.p) { printf("no such active output\n"); return 2; }
    { Ptr<IPropertyStore> ps; PROPVARIANT v; PropVariantInit(&v); dev->OpenPropertyStore(STGM_READ, &ps); if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &v)) && v.vt == VT_LPWSTR) printf("output: %ls\n", v.pwszVal); PropVariantClear(&v); }

    // 1. what the driver says the HDMI sink takes (IsFormatSupported opens nothing and plays nothing)
    printf("\nHDMI sink, exclusive mode:\n");
    Ptr<IAudioClient> ac; hr = dev->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, (void**)&ac);
    bool objects = false;
    if (FAILED(hr)) printf("  cannot open: %s\n", why(hr));
    else {
        struct F { const char* n; WAVEFORMATEXTENSIBLE w; bool obj; } fs[] = {
            { "PCM 5.1  48 kHz 16 bit", pcm(6, 48000, 16, 0x60F, KSDATAFORMAT_SUBTYPE_PCM), false },
            { "PCM 5.1  48 kHz 16 bit (0x3F)", pcm(6, 48000, 16, 0x3F, KSDATAFORMAT_SUBTYPE_PCM), false },
            { "PCM 7.1  48 kHz 16 bit", pcm(8, 48000, 16, 0x63F, KSDATAFORMAT_SUBTYPE_PCM), false },
            { "Dolby Digital", pcm(2, 48000, 16, 3, KSDATAFORMAT_SUBTYPE_IEC61937_DOLBY_DIGITAL), false },
            { "Dolby Digital Plus", pcm(2, 192000, 16, 3, KSDATAFORMAT_SUBTYPE_IEC61937_DOLBY_DIGITAL_PLUS), false },
            { "Dolby Digital Plus Atmos", pcm(2, 192000, 16, 3, KSDATAFORMAT_SUBTYPE_IEC61937_DOLBY_DIGITAL_PLUS_ATMOS), true },
            { "Dolby TrueHD (MAT 1.0)", pcm(8, 192000, 16, 0x63F, KSDATAFORMAT_SUBTYPE_IEC61937_DOLBY_MLP), false },
            { "Dolby MAT 2.0 (Atmos for home theater)", pcm(8, 192000, 16, 0x63F, KSDATAFORMAT_SUBTYPE_IEC61937_DOLBY_MAT20), true },
            { "Dolby MAT 2.1", pcm(8, 192000, 16, 0x63F, KSDATAFORMAT_SUBTYPE_IEC61937_DOLBY_MAT21), true } };
        for (auto& f : fs) { HRESULT h = ac->IsFormatSupported(AUDCLNT_SHAREMODE_EXCLUSIVE, &f.w.Format, nullptr); printf("  %-40s %s\n", f.n, why(h)); if (h == S_OK && f.obj) objects = true; }
        WAVEFORMATEX* mix = nullptr; if (SUCCEEDED(ac->GetMixFormat(&mix)) && mix) { printf("  shared mix: %d ch, %lu Hz\n", mix->nChannels, mix->nSamplesPerSec); CoTaskMemFree(mix); }
    }

    // 2. the spatial renderer
    printf("\nWindows spatial sound:\n");
    Ptr<ISpatialAudioClient> sc; hr = dev->Activate(__uuidof(ISpatialAudioClient), CLSCTX_INPROC_SERVER, nullptr, (void**)&sc);
    if (FAILED(hr)) { printf("  not available: %s\n", why(hr)); return 1; }
    AudioObjectType mask = AudioObjectType_None; UINT32 dyn = 0; sc->GetNativeStaticObjectTypeMask(&mask); sc->GetMaxDynamicObjectCount(&dyn);
    printf("  speakers the renderer has:"); for (auto& b : kBeds) if (mask & b.t) printf(" %s", b.n); printf(mask ? "\n" : " none\n");
    printf("  moving objects: %u\n", dyn);
    WAVEFORMATEX wf{}; wf.wFormatTag = WAVE_FORMAT_IEEE_FLOAT; wf.nChannels = 1; wf.nSamplesPerSec = 48000; wf.wBitsPerSample = 32; wf.nBlockAlign = 4; wf.nAvgBytesPerSec = 192000;
    HRESULT av = sc->IsSpatialAudioStreamAvailable(__uuidof(ISpatialAudioObjectRenderStream), nullptr);
    printf("  stream available: %s\n", why(av));
    // With no format switched on, Windows still offers all 12 speakers and "available", then folds them into the PCM mix:
    // moving objects are the giveaway, they need a real Atmos / DTS:X encoder.
    const bool tops = (mask & kTops) != 0, encoder = av == S_OK && dyn > 0;
    printf("\nVERDICT  driver takes Dolby objects: %s   Atmos/DTS:X switched on in Windows: %s\n", objects ? "yes" : "no", encoder ? "yes" : "no");
    printf("         %s\n", encoder && tops ? "heights are reachable: try --play" : "heights would be folded into the normal speakers");
    if (!play) return objects ? 0 : 1;
    if (av != S_OK) { printf("nothing played: switch spatial sound on for this output first\n"); return 1; }

    // 3. quiet bursts (-30 dBFS), one speaker at a time
    HANDLE ev = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    AudioObjectType need = (AudioObjectType)(AudioObjectType_FrontLeft | AudioObjectType_FrontRight | (mask & kTops));
    SpatialAudioObjectRenderStreamActivationParams pr{ &wf, need, 0, 0, AudioCategory_Other, ev, nullptr };
    PROPVARIANT pv; PropVariantInit(&pv); pv.vt = VT_BLOB; pv.blob.cbSize = sizeof pr; pv.blob.pBlobData = (BYTE*)&pr;
    Ptr<ISpatialAudioObjectRenderStream> st; hr = sc->ActivateSpatialAudioStream(&pv, __uuidof(ISpatialAudioObjectRenderStream), (void**)&st);
    if (FAILED(hr)) { printf("cannot start a spatial stream: %s\n", why(hr)); return 2; }
    ISpatialAudioObject* ob[12] = {}; for (int i = 0; i < 12; i++) if (need & kBeds[i].t) st->ActivateSpatialAudioObject(kBeds[i].t, &ob[i]);
    st->Start(); unsigned seed = 1; float lp = 0;
    for (int i = 0; i < 12; i++) {
        if (!ob[i]) continue;
        printf("  playing: %s\n", kBeds[i].n); fflush(stdout);
        for (long done = 0; done < 48000 * 3 / 2;) {
            if (WaitForSingleObject(ev, 500) != WAIT_OBJECT_0) { printf("stream stalled\n"); return 2; }
            UINT32 avail = 0, fr = 0; if (FAILED(st->BeginUpdatingAudioObjects(&avail, &fr))) { printf("stream lost\n"); return 2; }
            for (int j = 0; j < 12; j++) {
                if (!ob[j]) continue;
                BYTE* b = nullptr; UINT32 len = 0; if (FAILED(ob[j]->GetBuffer(&b, &len))) continue;
                float* x = (float*)b;
                for (UINT32 k = 0; k < len / 4; k++) {
                    float v = 0;
                    if (j == i) { seed = seed * 1664525u + 1013904223u; float w = (float)(int)seed / 2147483648.f; lp += 0.3f * (w - lp); long at = done + k; float env = std::min(1.f, std::min(at, 48000L - at) / 2400.f); v = env > 0 ? lp * 0.08f * env : 0; }
                    x[k] = v;
                }
            }
            st->EndUpdatingAudioObjects(); done += fr;
        }
    }
    st->Stop(); for (auto* o : ob) if (o) o->Release();
    return 0;
}
