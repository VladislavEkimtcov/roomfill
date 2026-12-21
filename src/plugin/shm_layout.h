// Shared-memory layout between Roomfill.dll (inside audiodg.exe) and the
// AI sidecar (roomfill_ai.py). Fixed byte offsets: the sidecar mirrors them
// in sidecar/shm.py. Bump RF_VERSION on any change.
//
// The plugin creates the section; the sidecar only opens it. The plugin
// never waits on anything here: it reads the newest mask, and if none is
// fresh it simply upmixes without AI.
#pragma once
#include <cstdint>
#include <cstddef>

#define RF_SHM_NAME L"Global\\RoomfillUpmix-v3"
#define RF_MAGIC   0x31464D52u   /* "RMF1" */
#define RF_VERSION 3u
#define RF_HOP     480
#define RF_FFT     960
#define RF_BINS    481
#define RF_RING    64
#define RF_NPARAMS 12

// plugin modes
#define RF_MODE_OFF       0   // plugin disabled by parameter
#define RF_MODE_UPMIX     1   // stereo content, upmixing (and publishing to the sidecar)
#define RF_MODE_DISCRETE  2   // real multichannel content, passing through
#define RF_MODE_SILENT    3   // nothing playing
#define RF_MODE_NARROW    4   // fewer than 6 channels: nothing to upmix into

// sidecar states
#define RF_SIDE_NONE     0
#define RF_SIDE_ACTIVE   1
#define RF_SIDE_YIELDING 2
#define RF_SIDE_IDLE     3

#pragma pack(push, 4)
struct RfHeader {
    uint32_t magic;            // 0
    uint32_t version;          // 4
    uint32_t sampleRate;       // 8
    uint32_t hop;              // 12
    uint32_t bins;             // 16
    uint32_t ring;             // 20
    volatile uint32_t ownerPid;      // 24  owning plugin instance: (pid << 4) | instance
    volatile uint32_t pluginMode;    // 28
    volatile int64_t  writerFrame;   // 32  newest input frame published (-1: none)
    volatile uint64_t pluginBeatMs;  // 40  GetTickCount64 at last plugin hop
    volatile int64_t  maskFrame;     // 48  newest frame with a mask (-1: none)
    volatile uint64_t sidecarBeatMs; // 56
    volatile uint32_t sidecarState;  // 64
    volatile float    nnWeight;      // 68  how much the plugin is using the AI mask (0..1)
    volatile float    sidecarInferMs;// 72
    volatile float    limiterDb;     // 76  current limiter gain reduction (dB, <= 0)
    volatile uint32_t sidecarPid;    // 80
    volatile float    maskAgeFrames; // 84
    volatile uint64_t hopsUpmixed;   // 88
    volatile uint32_t channels;      // 96  5.1 -> 6, 7.1 -> 8
    volatile uint32_t reserved;      // 100
    volatile float    params[RF_NPARAMS]; // 104..151
    volatile float    sceneDelta[3];      // 152  Center, Rear, DialogLock shifts from the scene classifier
    volatile uint32_t sceneId;            // 164  0 none, 1 speech, 2 music, 3 crowd, 4 nature
    volatile float    sceneScore[4];      // 168  smoothed category scores (speech, music, crowd, nature)
    volatile float    sceneApplied[3];    // 184  shifts the plugin is applying right now
};
#pragma pack(pop)

// Bytes 196..255 belong to the sidecar (the plugin never touches them): load telemetry
// for the dashboard (Roomfill.ps1), written about twice a second.
//   196 f32 other-process CPU %      200 f32 GPU busy % (-1 unknown)   204 f32 sidecar CPU % (of the machine)
//   208 f32 sidecar RAM MB           212 u32 flags (1 VLC playing, 2 Steam game, 4 D3D fullscreen,
//                                                   8 dialogue model on GPU, 16 scene model on GPU)
//   216 f32 VRAM used MB             220 f32 VRAM total MB             224 f32 GPU temperature C
//   228 f32 inference duty %         232 u64 telemetry beat (GetTickCount64)
//   240 char[16] yield reason (ASCII, NUL-padded)
#define RF_OFF_TELEMETRY 196

// Bytes 256..511: live meters from the plugin (owner instance, every hop, any mode), for the dashboard.
// Levels are linear amplitudes; RMS smoothed ~300 ms, peaks fall ~9 dB/s.
struct RfMeters {
    float inRms[2];        // 256  L R as the mixer delivers them
    float inPeak[2];       // 264
    float outRms[8];       // 272  FL FR C LFE BL BR SL SR (5.1: SL SR are slots 4,5)
    float outPeak[8];      // 304
    float corr;            // 336  L/R correlation of the input (1 mono .. 0 unrelated .. -1 anti-phase)
    float centreShare;     // 340  share of output energy in C
    float rearShare;       // 344  share of output energy in the surrounds
    float dialogue;        // 348  energy-weighted AI dialogue probability, 150 Hz..4 kHz
    uint32_t inChannels;   // 352  channels of the mix the plugin is handed
    float mixW;            // 356  0 dry .. 1 upmixed (50 ms crossfade)
    uint64_t beatMs;       // 360
    float voiceDb;         // 368  dialogue boost: gain on the dialogue right now (dB)
    float restDb;          // 372  ... and on everything else (<= 0)
    float nightDb;         // 376  night mode: gain on what is too loud (<= 0)
    float anchorDb;        // 380  ... the dialogue level it measures against (dBFS)
};
#define RF_OFF_METERS 256

#define RF_OFF_INIDX    512
#define RF_OFF_MASKIDX  (RF_OFF_INIDX + 8 * RF_RING)                  
#define RF_OFF_INDATA   (RF_OFF_MASKIDX + 8 * RF_RING)                
#define RF_OFF_MASKDATA (RF_OFF_INDATA + 4 * RF_RING * 2 * RF_HOP)    
#define RF_SHM_SIZE     (RF_OFF_MASKDATA + 4 * RF_RING * RF_BINS)     

static_assert(sizeof(RfHeader) <= RF_OFF_TELEMETRY, "header too big");
static_assert(RF_OFF_METERS + sizeof(RfMeters) <= RF_OFF_INIDX, "meters too big");
static_assert(offsetof(RfHeader, params) == 104, "params offset");
static_assert(offsetof(RfHeader, sceneDelta) == 152 && offsetof(RfHeader, sceneApplied) == 184, "scene offsets");
