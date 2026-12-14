/*
 * tools/surround_audio_probe.c
 *
 * Discrete 5.1 (6ch) / 7.1 (8ch) AudioUnit surround test tone generator for MachBox Stage 01.
 * Outputs independent 220..660 Hz sine waves at -24 dBFS RMS across:
 *   ch0 FL, ch1 FR, ch2 C, ch3 LFE, ch4 BL (Ls), ch5 BR (Rs), ch6 SL (Rls), ch7 SR (Rrs)
 *
 * Standalone build (macOS):
 *   clang -Wall -Wextra -O2 tools/surround_audio_probe.c \
 *         -framework AudioToolbox -framework CoreFoundation -o build/surround_audio_probe
 *
 * Usage:
 *   ./build/surround_audio_probe --channels 6 --seconds 10
 *   ./build/surround_audio_probe --channels 8 --seconds 10
 */

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define PROBE_MAX_CHANNELS 8u
#define PROBE_SAMPLE_RATE  48000.0

/* Distinct musical frequencies in 220..660 Hz for FL, FR, C, LFE, BL, BR, SL, SR */
static const double kProbeChannelFreqHz[PROBE_MAX_CHANNELS] = {
    220.00, /* FL  */
    261.63, /* FR  */
    329.63, /* C   */
    246.94, /* LFE (kept >=220 Hz per probe spec so laptop/earbud drivers & RMS meter register cleanly) */
    392.00, /* BL  */
    440.00, /* BR  */
    523.25, /* SL  */
    659.25  /* SR  */
};

static const char * const kProbeChannelNames[PROBE_MAX_CHANNELS] = {
    "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR"
};

typedef struct {
    uint32_t channels;
    double sampleRate;
    float amplitudePeak; /* -24 dBFS RMS -> peak = 10^(-24/20) * sqrt(2) */
    double phases[PROBE_MAX_CHANNELS];
    uint64_t renderedFrames;
} SurroundProbeState;

typedef AudioComponent (*ProbeFindNextFn)(AudioComponent, const AudioComponentDescription *);
typedef OSStatus (*ProbeNewInstFn)(AudioComponent, AudioComponentInstance *);
typedef OSStatus (*ProbeDisposeInstFn)(AudioComponentInstance);
typedef OSStatus (*ProbeSetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
typedef OSStatus (*ProbeInitFn)(AudioUnit);
typedef OSStatus (*ProbeUninitFn)(AudioUnit);
typedef OSStatus (*ProbeStartFn)(AudioUnit);
typedef OSStatus (*ProbeStopFn)(AudioUnit);

typedef struct {
    ProbeFindNextFn findNext;
    ProbeNewInstFn newInstance;
    ProbeDisposeInstFn disposeInstance;
    ProbeSetPropFn setProperty;
    ProbeInitFn initialize;
    ProbeUninitFn uninitialize;
    ProbeStartFn start;
    ProbeStopFn stop;
} SurroundProbeApi;

static OSStatus SurroundProbeRenderProc(void *inRefCon,
                                        AudioUnitRenderActionFlags *ioActionFlags,
                                        const AudioTimeStamp *inTimeStamp,
                                        UInt32 inBusNumber,
                                        UInt32 inNumberFrames,
                                        AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;
    SurroundProbeState *st = (SurroundProbeState *)inRefCon;
    if (!st || !ioData || ioData->mNumberBuffers == 0u) return noErr;

    const uint32_t ch = st->channels;
    const double sr = (st->sampleRate > 100.0) ? st->sampleRate : PROBE_SAMPLE_RATE;
    const float amp = st->amplitudePeak;
    const double twoPi = 2.0 * M_PI;

    if (ioData->mNumberBuffers >= ch) {
        /* Non-interleaved float32 buffers */
        for (uint32_t c = 0u; c < ch; c++) {
            float *dst = (float *)ioData->mBuffers[c].mData;
            if (!dst) continue;
            double ph = st->phases[c];
            const double step = twoPi * kProbeChannelFreqHz[c] / sr;
            for (UInt32 i = 0u; i < inNumberFrames; i++) {
                dst[i] = (float)(sin(ph) * (double)amp);
                ph += step;
                if (ph >= twoPi) ph -= twoPi;
            }
            st->phases[c] = ph;
        }
    } else {
        /* Interleaved float32 single buffer */
        float *dst = (float *)ioData->mBuffers[0].mData;
        if (!dst) return noErr;
        double localPh[PROBE_MAX_CHANNELS];
        double steps[PROBE_MAX_CHANNELS];
        for (uint32_t c = 0u; c < ch; c++) {
            localPh[c] = st->phases[c];
            steps[c] = twoPi * kProbeChannelFreqHz[c] / sr;
        }
        for (UInt32 i = 0u; i < inNumberFrames; i++) {
            float *frame = dst + (size_t)i * ch;
            for (uint32_t c = 0u; c < ch; c++) {
                frame[c] = (float)(sin(localPh[c]) * (double)amp);
                localPh[c] += steps[c];
                if (localPh[c] >= twoPi) localPh[c] -= twoPi;
            }
        }
        for (uint32_t c = 0u; c < ch; c++) {
            st->phases[c] = localPh[c];
        }
    }

    st->renderedFrames += (uint64_t)inNumberFrames;
    return noErr;
}

static int SurroundProbeExecuteWithApi(const SurroundProbeApi *api,
                                       uint32_t channels,
                                       double seconds,
                                       int dryRun) {
    if (channels != 6u && channels != 8u) {
        fprintf(stderr, "[surround_audio_probe] invalid --channels %u (expected 6 or 8)\n", channels);
        return 2;
    }
    if (!(seconds > 0.0) || seconds > 300.0) {
        fprintf(stderr, "[surround_audio_probe] invalid --seconds %.2f (expected 0 < seconds <= 300)\n", seconds);
        return 2;
    }

    SurroundProbeState st;
    memset(&st, 0, sizeof(st));
    st.channels = channels;
    st.sampleRate = PROBE_SAMPLE_RATE;
    /* -24 dBFS RMS sine wave: Vrms = 10^(-24/20) = 0.06309573, Vpeak = Vrms * sqrt(2) = 0.0892308 */
    st.amplitudePeak = (float)(pow(10.0, -24.0 / 20.0) * sqrt(2.0));

    fprintf(stdout,
            "SHIM SURROUND_PROBE start channels=%u expected_mask=0x%02X seconds=%.1f level_dbfs=-24.0 freqs=[",
            channels, (channels == 8u) ? 0xFFu : 0x3Fu, seconds);
    for (uint32_t c = 0u; c < channels; c++) {
        fprintf(stdout, "%s%s:%.2f", (c == 0u) ? "" : " ", kProbeChannelNames[c], kProbeChannelFreqHz[c]);
    }
    fprintf(stdout, "]\n");
    fflush(stdout);

    if (dryRun) {
        float scratch[8 * 480];
        AudioBufferList abl;
        abl.mNumberBuffers = 1u;
        abl.mBuffers[0].mNumberChannels = channels;
        abl.mBuffers[0].mDataByteSize = (UInt32)sizeof(scratch);
        abl.mBuffers[0].mData = scratch;
        AudioUnitRenderActionFlags flags = 0;
        AudioTimeStamp ts;
        memset(&ts, 0, sizeof(ts));
        SurroundProbeRenderProc(&st, &flags, &ts, 0u, 480u, &abl);
        fprintf(stdout, "SHIM SURROUND_PROBE dry_run_ok rendered_frames=%llu\n",
                (unsigned long long)st.renderedFrames);
        return 0;
    }

    if (!api || !api->findNext || !api->newInstance || !api->setProperty ||
        !api->initialize || !api->start || !api->stop || !api->uninitialize || !api->disposeInstance) {
        fprintf(stderr, "[surround_audio_probe] missing AudioUnit API bindings\n");
        return 3;
    }

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType = kAudioUnitType_Output;
#if TARGET_OS_IPHONE
    desc.componentSubType = 'def '; /* intercepted by AudioUnit.m as macOS DefaultOutput -> shimmed RemoteIO */
#else
    desc.componentSubType = kAudioUnitSubType_DefaultOutput;
#endif
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = api->findNext(NULL, &desc);
#if TARGET_OS_IPHONE
    if (!comp) {
        desc.componentSubType = kAudioUnitSubType_RemoteIO;
        comp = api->findNext(NULL, &desc);
    }
#endif
    if (!comp) {
        fprintf(stderr, "[surround_audio_probe] AudioComponentFindNext returned NULL\n");
        return 4;
    }

    AudioComponentInstance unit = NULL;
    OSStatus err = api->newInstance(comp, &unit);
    if (err != noErr || !unit) {
        fprintf(stderr, "[surround_audio_probe] AudioComponentInstanceNew failed: %d\n", (int)err);
        return 5;
    }

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = PROBE_SAMPLE_RATE;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = (UInt32)(sizeof(float) * channels);
    asbd.mFramesPerPacket = 1u;
    asbd.mBytesPerFrame = (UInt32)(sizeof(float) * channels);
    asbd.mChannelsPerFrame = channels;
    asbd.mBitsPerChannel = 32u;

    err = api->setProperty(unit, kAudioUnitProperty_StreamFormat,
                           kAudioUnitScope_Input, 0u, &asbd, (UInt32)sizeof(asbd));
    if (err != noErr) {
        fprintf(stderr, "[surround_audio_probe] StreamFormat(%uch) failed: %d\n", channels, (int)err);
        api->disposeInstance(unit);
        return 6;
    }

    AudioChannelLayout acl;
    memset(&acl, 0, sizeof(acl));
    acl.mChannelLayoutTag = (channels == 8u) ? kAudioChannelLayoutTag_MPEG_7_1_C
                                             : kAudioChannelLayoutTag_MPEG_5_1_A;
    (void)api->setProperty(unit, kAudioUnitProperty_AudioChannelLayout,
                           kAudioUnitScope_Input, 0u, &acl, (UInt32)sizeof(acl));

    AURenderCallbackStruct cb;
    memset(&cb, 0, sizeof(cb));
    cb.inputProc = SurroundProbeRenderProc;
    cb.inputProcRefCon = &st;
    err = api->setProperty(unit, kAudioUnitProperty_SetRenderCallback,
                           kAudioUnitScope_Input, 0u, &cb, (UInt32)sizeof(cb));
    if (err != noErr) {
        fprintf(stderr, "[surround_audio_probe] SetRenderCallback failed: %d\n", (int)err);
        api->disposeInstance(unit);
        return 7;
    }

    err = api->initialize(unit);
    if (err != noErr) {
        fprintf(stderr, "[surround_audio_probe] AudioUnitInitialize failed: %d\n", (int)err);
        api->disposeInstance(unit);
        return 8;
    }

    err = api->start(unit);
    if (err != noErr) {
        fprintf(stderr, "[surround_audio_probe] AudioOutputUnitStart failed: %d\n", (int)err);
        api->uninitialize(unit);
        api->disposeInstance(unit);
        return 9;
    }

    const int totalSteps = (int)ceil(seconds * 20.0);
    for (int i = 0; i < totalSteps; i++) {
        usleep(50000);
    }

    (void)api->stop(unit);
    (void)api->uninitialize(unit);
    (void)api->disposeInstance(unit);

    fprintf(stdout,
            "SHIM SURROUND_PROBE done channels=%u expected_mask=0x%02X rendered_frames=%llu\n",
            channels, (channels == 8u) ? 0xFFu : 0x3Fu,
            (unsigned long long)st.renderedFrames);
    fflush(stdout);
    return 0;
}

int surround_audio_probe_run_with_handle(void *dlHandle, uint32_t channels, double seconds) {
    void *h = dlHandle ? dlHandle : RTLD_DEFAULT;
    SurroundProbeApi api;
    memset(&api, 0, sizeof(api));
    api.findNext = (ProbeFindNextFn)dlsym(h, "AudioComponentFindNext");
    api.newInstance = (ProbeNewInstFn)dlsym(h, "AudioComponentInstanceNew");
    api.disposeInstance = (ProbeDisposeInstFn)dlsym(h, "AudioComponentInstanceDispose");
    api.setProperty = (ProbeSetPropFn)dlsym(h, "AudioUnitSetProperty");
    api.initialize = (ProbeInitFn)dlsym(h, "AudioUnitInitialize");
    api.uninitialize = (ProbeUninitFn)dlsym(h, "AudioUnitUninitialize");
    api.start = (ProbeStartFn)dlsym(h, "AudioOutputUnitStart");
    api.stop = (ProbeStopFn)dlsym(h, "AudioOutputUnitStop");
    return SurroundProbeExecuteWithApi(&api, channels, seconds, 0);
}

#ifndef SURROUND_AUDIO_PROBE_EMBEDDED
static void PrintUsage(const char *prog) {
    fprintf(stdout,
            "Usage: %s [--channels 6|8] [--seconds 10] [--dry-run] [--help]\n"
            "\n"
            "Outputs discrete FL, FR, C, LFE, BL, BR[, SL, SR] 220..660 Hz -24 dBFS\n"
            "sine waves through AudioUnit / CoreAudio to verify 5.1 (0x3F) and 7.1 (0xFF)\n"
            "active channel masks and AUSpatialMixer bed routing.\n",
            prog);
}

int main(int argc, char **argv) {
    uint32_t channels = 6u;
    double seconds = 10.0;
    int dryRun = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            PrintUsage(argv[0]);
            return 0;
        } else if (strcmp(argv[i], "--channels") == 0 && i + 1 < argc) {
            channels = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--seconds") == 0 && i + 1 < argc) {
            seconds = strtod(argv[++i], NULL);
        } else if (strcmp(argv[i], "--dry-run") == 0) {
            dryRun = 1;
        } else {
            fprintf(stderr, "Unknown argument: %s\n", argv[i]);
            PrintUsage(argv[0]);
            return 2;
        }
    }

    SurroundProbeApi api = {
        .findNext = AudioComponentFindNext,
        .newInstance = AudioComponentInstanceNew,
        .disposeInstance = AudioComponentInstanceDispose,
        .setProperty = AudioUnitSetProperty,
        .initialize = AudioUnitInitialize,
        .uninitialize = AudioUnitUninitialize,
        .start = AudioOutputUnitStart,
        .stop = AudioOutputUnitStop,
    };
    return SurroundProbeExecuteWithApi(&api, channels, seconds, dryRun);
}
#endif
