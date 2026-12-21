// Minimal VST 2.4 ABI, written from the public ABI layout (same as the
// FOSS "vestige" header). Only what Roomfill needs.
#pragma once
#include <cstdint>

#define VST_CALL __cdecl

struct AEffect;
typedef intptr_t (VST_CALL *audioMasterCallback)(AEffect*, int32_t opcode, int32_t index, intptr_t value, void* ptr, float opt);
typedef intptr_t (VST_CALL *AEffectDispatcherProc)(AEffect*, int32_t opcode, int32_t index, intptr_t value, void* ptr, float opt);
typedef void (VST_CALL *AEffectProcessProc)(AEffect*, float** inputs, float** outputs, int32_t frames);
typedef void (VST_CALL *AEffectProcessDoubleProc)(AEffect*, double** inputs, double** outputs, int32_t frames);
typedef void (VST_CALL *AEffectSetParameterProc)(AEffect*, int32_t index, float value);
typedef float (VST_CALL *AEffectGetParameterProc)(AEffect*, int32_t index);

struct AEffect {
    int32_t magic;                       // 'VstP'
    AEffectDispatcherProc dispatcher;
    AEffectProcessProc process;          // deprecated accumulating process
    AEffectSetParameterProc setParameter;
    AEffectGetParameterProc getParameter;
    int32_t numPrograms;
    int32_t numParams;
    int32_t numInputs;
    int32_t numOutputs;
    int32_t flags;
    intptr_t resvd1;
    intptr_t resvd2;
    int32_t initialDelay;
    int32_t realQualities;
    int32_t offQualities;
    float ioRatio;
    void* object;
    void* user;
    int32_t uniqueID;
    int32_t version;
    AEffectProcessProc processReplacing;
    AEffectProcessDoubleProc processDoubleReplacing;
    char future[56];
};

#define kEffectMagic 0x56737450 /* 'VstP' */
#define VSTFOURCC(a,b,c,d) ((int32_t)(((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (uint32_t)(d)))

enum {
    effFlagsCanReplacing = 1 << 4,
    effFlagsNoSoundInStop = 1 << 9,
};

enum {
    effOpen = 0, effClose = 1, effSetProgram = 2, effGetProgram = 3, effSetProgramName = 4,
    effGetProgramName = 5, effGetParamLabel = 6, effGetParamDisplay = 7, effGetParamName = 8,
    effSetSampleRate = 10, effSetBlockSize = 11, effMainsChanged = 12,
    effCanBeAutomated = 26, effGetPlugCategory = 35,
    effGetEffectName = 45, effGetVendorString = 47, effGetProductString = 48,
    effGetVendorVersion = 49, effCanDo = 51, effGetTailSize = 52, effGetVstVersion = 58,
};

enum { audioMasterVersion = 1 };
enum { kPlugCategEffect = 1 };
