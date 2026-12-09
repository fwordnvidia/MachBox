// CoreAudio macOS HAL shims on iOS: report an adaptive virtual 7.1 ("MachBox 7.1 Audio")
// or stereo ("iPad Speakers") output device so engines like FMOD / SDL2 / Wwise initialize cleanly.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudioTypes.h>
#if __has_include(<CoreAudio/AudioHardwareBase.h>)
#import <CoreAudio/AudioHardwareBase.h>
#else
typedef UInt32 AudioObjectID;
typedef struct AudioObjectPropertyAddress {
    UInt32 mSelector;
    UInt32 mScope;
    UInt32 mElement;
} AudioObjectPropertyAddress;
#endif

enum {
    kShimSystemObject = 1,     // kAudioObjectSystemObject
    kShimOutputDevice = 2,
    kShimOutputStream = 3,
    kShimUnknownObj   = 0,
    kShimUnknownProp  = 0x77686F3F,  // 'who?'
    kShimScopeInput   = 0x696E7074,  // 'inpt'
};

static BOOL ShimCoreAudioSpatialOff(void) {
    const char *env = getenv("SHIM_SPATIAL_AUDIO_MODE");
    NSString *mode = nil;
    if (env && env[0]) {
        mode = [[NSString stringWithUTF8String:env] lowercaseString];
    } else {
        NSString *udVal = [NSUserDefaults.standardUserDefaults stringForKey:@"MCSpatialAudioMode"];
        NSString *relCh = [[NSBundle.mainBundle.infoDictionary[@"MCReleaseChannel"] ?: @"beta" description] lowercaseString];
        NSString *defMode = [relCh isEqualToString:@"stable"] ? @"off" : @"auto";
        mode = udVal ? [udVal lowercaseString] : defMode;
    }
    return ([mode isEqualToString:@"off"] || [mode isEqualToString:@"0"] || [mode isEqualToString:@"false"]);
}

static uint32_t ShimCoreAudioTargetChannels(void) {
    return ShimCoreAudioSpatialOff() ? 2u : 8u;
}

static double ShimSampleRate(void) {
    double sr = AVAudioSession.sharedInstance.sampleRate;
    return sr > 0 ? sr : 48000.0;
}

static uint32_t ShimBufferFrameSize(void) {
    double dur = AVAudioSession.sharedInstance.IOBufferDuration;
    if (dur <= 0.0) return 512u;
    double frames = dur * ShimSampleRate() + 0.5;
    if (frames < 256.0) return 256u;
    if (frames > 2048.0) return 2048u;
    return (uint32_t)frames;
}

static uint32_t ShimStreamFormatSize(void) { return sizeof(AudioStreamBasicDescription); }

static void LogUnhandled(const char *fn, uint32_t obj, const AudioObjectPropertyAddress *addr) {
    static NSMutableSet *seen;
    if (!addr) return;
    uint32_t s = addr->mSelector, sc = addr->mScope;
    NSString *k = [NSString stringWithFormat:@"%u:%c%c%c%c:%c%c%c%c", obj,
                   (char)(s >> 24), (char)(s >> 16), (char)(s >> 8), (char)s,
                   (char)(sc >> 24), (char)(sc >> 16), (char)(sc >> 8), (char)sc];
    @synchronized (NSNull.null) {
        if (!seen) seen = [NSMutableSet new];
        if ([seen containsObject:k]) return;
        [seen addObject:k];
    }
    NSLog(@"SHIM CoreAudio %s unhandled %@", fn, k);
}

#define EXPORT __attribute__((visibility("default")))

EXPORT Boolean AudioObjectHasProperty(AudioObjectID inObjectID, const AudioObjectPropertyAddress *inAddress) {
    if (!inAddress) return false;
    switch (inAddress->mSelector) {
        case 0x64657623: // 'dev#' kAudioHardwarePropertyDevices
        case 0x644F7574: // 'dOut' kAudioHardwarePropertyDefaultOutputDevice
        case 0x734F7574: // 'sOut' kAudioHardwarePropertyDefaultSystemOutputDevice
        case 0x64496E20: // 'dIn ' kAudioHardwarePropertyDefaultInputDevice
        case 0x6C6E616D: // 'lnam' kAudioObjectPropertyName
        case 0x6C6D616B: // 'lmak' kAudioObjectPropertyManufacturer
        case 0x6E616D65: // 'name' kAudioDevicePropertyDeviceName
        case 0x75696420: // 'uid ' kAudioDevicePropertyDeviceUID
        case 0x736C6179: // 'slay' kAudioDevicePropertyStreamConfiguration
        case 0x6E737274: // 'nsrt' kAudioDevicePropertyNominalSampleRate
        case 0x6E737223: // 'nsr#' kAudioDevicePropertyAvailableNominalSampleRates
        case 0x6673697A: // 'fsiz' kAudioDevicePropertyBufferFrameSize
        case 0x66737A23: // 'fsz#' kAudioDevicePropertyBufferFrameSizeRange
        case 0x64636832: // 'dch2' kAudioDevicePropertyPreferredChannelsForStereo
        case 0x73666D74: // 'sfmt' kAudioDevicePropertyStreamFormat / VirtualFormat
        case 0x70667420: // 'pft ' kAudioStreamPropertyPhysicalFormat
        case 0x73746D73: // 'stms' kAudioDevicePropertyStreams
        case 0x6C69766E: // 'livn' kAudioDevicePropertyDeviceIsAlive
        case 0x676F696E: // 'goin' kAudioDevicePropertyDeviceIsRunningSomewhere
        case 0x6C746E63: // 'ltnc' kAudioDevicePropertyLatency
        case 0x73616674: // 'saft' kAudioDevicePropertySafetyOffset
        case 0x73726E64: // 'srnd' kAudioDevicePropertyPreferredChannelLayout
            return true;
        default:
            return false;
    }
}

EXPORT OSStatus AudioObjectIsPropertySettable(AudioObjectID inObjectID,
                                              const AudioObjectPropertyAddress *inAddress,
                                              Boolean *outIsSettable) {
    if (outIsSettable) *outIsSettable = false;
    return 0;
}

EXPORT OSStatus AudioObjectGetPropertyDataSize(AudioObjectID inObjectID,
                                               const AudioObjectPropertyAddress *inAddress,
                                               UInt32 inQualifierDataSize,
                                               const void *inQualifierData,
                                               UInt32 *outDataSize) {
    if (!inAddress || !outDataSize) return -50;
    BOOL isInput = (inAddress->mScope == kShimScopeInput);
    switch (inAddress->mSelector) {
        case 0x64657623: // 'dev#'
        case 0x644F7574: // 'dOut'
        case 0x734F7574: // 'sOut'
        case 0x64496E20: // 'dIn '
        case 0x6673697A: // 'fsiz'
        case 0x6C69766E: // 'livn'
        case 0x676F696E: // 'goin'
        case 0x6C746E63: // 'ltnc'
        case 0x73616674: // 'saft'
            *outDataSize = sizeof(UInt32);
            return 0;
        case 0x73746D73: // 'stms'
            *outDataSize = isInput ? 0 : sizeof(UInt32);
            return 0;
        case 0x6C6E616D: // 'lnam'
        case 0x6C6D616B: // 'lmak'
        case 0x75696420: // 'uid '
            *outDataSize = sizeof(CFStringRef);
            return 0;
        case 0x6E616D65: // 'name'
            *outDataSize = 64;
            return 0;
        case 0x736C6179: // 'slay'
            *outDataSize = isInput ? sizeof(UInt32) : sizeof(AudioBufferList);
            return 0;
        case 0x6E737274: // 'nsrt'
            *outDataSize = sizeof(Float64);
            return 0;
        case 0x6E737223: // 'nsr#'
        case 0x66737A23: // 'fsz#'
            *outDataSize = sizeof(AudioValueRange);
            return 0;
        case 0x64636832: // 'dch2'
            *outDataSize = 2 * sizeof(UInt32);
            return 0;
        case 0x73666D74: // 'sfmt'
        case 0x70667420: // 'pft '
            *outDataSize = ShimStreamFormatSize();
            return 0;
        case 0x73726E64: // 'srnd'
            *outDataSize = sizeof(AudioChannelLayout);
            return 0;
        default:
            LogUnhandled("GetPropertyDataSize", inObjectID, inAddress);
            *outDataSize = 0;
            return kShimUnknownProp;
    }
}

EXPORT OSStatus AudioObjectGetPropertyData(AudioObjectID inObjectID,
                                           const AudioObjectPropertyAddress *inAddress,
                                           UInt32 inQualifierDataSize,
                                           const void *inQualifierData,
                                           UInt32 *ioDataSize,
                                           void *outData) {
    if (!inAddress || !ioDataSize) return -50;
    BOOL isInput = (inAddress->mScope == kShimScopeInput);
    switch (inAddress->mSelector) {
        case 0x64657623: // 'dev#'
        case 0x644F7574: // 'dOut'
        case 0x734F7574: // 'sOut'
            if (outData && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = kShimOutputDevice;
            *ioDataSize = sizeof(UInt32);
            return 0;
        case 0x64496E20: // 'dIn '
            if (outData && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = kShimUnknownObj;
            *ioDataSize = sizeof(UInt32);
            return 0;
        case 0x73746D73: // 'stms'
            if (isInput) { *ioDataSize = 0; return 0; }
            if (outData && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = kShimOutputStream;
            *ioDataSize = sizeof(UInt32);
            return 0;
        case 0x6C6E616D: // 'lnam'
            if (outData && *ioDataSize >= sizeof(CFStringRef)) {
                NSString *nm = (ShimCoreAudioTargetChannels() >= 6u) ? @"MachBox 7.1 Audio" : @"iPad Speakers";
                *(CFStringRef *)outData = (CFStringRef)CFBridgingRetain(nm);
            }
            *ioDataSize = sizeof(CFStringRef);
            return 0;
        case 0x6C6D616B: // 'lmak'
            if (outData && *ioDataSize >= sizeof(CFStringRef))
                *(CFStringRef *)outData = (CFStringRef)CFBridgingRetain(@"Apple");
            *ioDataSize = sizeof(CFStringRef);
            return 0;
        case 0x75696420: // 'uid '
            if (outData && *ioDataSize >= sizeof(CFStringRef)) {
                NSString *uid = (ShimCoreAudioTargetChannels() >= 6u) ? @"machbox-audio-71" : @"ipad-speaker-0";
                *(CFStringRef *)outData = (CFStringRef)CFBridgingRetain(uid);
            }
            *ioDataSize = sizeof(CFStringRef);
            return 0;
        case 0x6E616D65: // 'name'
            if (outData && *ioDataSize > 0) {
                const char *nm = (ShimCoreAudioTargetChannels() >= 6u) ? "MachBox 7.1 Audio" : "iPad Speakers";
                strlcpy((char *)outData, nm, *ioDataSize);
            }
            return 0;
        case 0x736C6179: // 'slay'
            if (isInput) {
                if (outData && *ioDataSize >= sizeof(UInt32)) ((AudioBufferList *)outData)->mNumberBuffers = 0;
                *ioDataSize = sizeof(UInt32);
                return 0;
            }
            if (outData && *ioDataSize >= sizeof(AudioBufferList)) {
                AudioBufferList *abl = (AudioBufferList *)outData;
                abl->mNumberBuffers = 1;
                abl->mBuffers[0].mNumberChannels = ShimCoreAudioTargetChannels();
                abl->mBuffers[0].mDataByteSize = 0;
                abl->mBuffers[0].mData = NULL;
            }
            *ioDataSize = sizeof(AudioBufferList);
            return 0;
        case 0x6E737274: // 'nsrt'
            if (outData && *ioDataSize >= sizeof(Float64)) *(Float64 *)outData = ShimSampleRate();
            *ioDataSize = sizeof(Float64);
            return 0;
        case 0x6E737223: // 'nsr#'
            if (outData && *ioDataSize >= sizeof(AudioValueRange)) {
                double sr = ShimSampleRate();
                *(AudioValueRange *)outData = (AudioValueRange){ sr, sr };
            }
            *ioDataSize = sizeof(AudioValueRange);
            return 0;
        case 0x6673697A: // 'fsiz'
            if (outData && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = ShimBufferFrameSize();
            *ioDataSize = sizeof(UInt32);
            return 0;
        case 0x66737A23: // 'fsz#'
            if (outData && *ioDataSize >= sizeof(AudioValueRange))
                *(AudioValueRange *)outData = (AudioValueRange){ 64.0, 4096.0 };
            *ioDataSize = sizeof(AudioValueRange);
            return 0;
        case 0x64636832: // 'dch2'
            if (outData && *ioDataSize >= 2 * sizeof(UInt32)) {
                ((UInt32 *)outData)[0] = 1;
                ((UInt32 *)outData)[1] = 2;
            }
            *ioDataSize = 2 * sizeof(UInt32);
            return 0;
        case 0x73666D74: // 'sfmt'
        case 0x70667420: // 'pft '
            if (outData && *ioDataSize >= sizeof(AudioStreamBasicDescription)) {
                AudioStreamBasicDescription *asbd = (AudioStreamBasicDescription *)outData;
                memset(asbd, 0, sizeof(*asbd));
                asbd->mSampleRate = ShimSampleRate();
                asbd->mFormatID = kAudioFormatLinearPCM;
                asbd->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
                asbd->mBytesPerPacket = 4;
                asbd->mFramesPerPacket = 1;
                asbd->mBytesPerFrame = 4;
                asbd->mChannelsPerFrame = ShimCoreAudioTargetChannels();
                asbd->mBitsPerChannel = 32;
            }
            *ioDataSize = sizeof(AudioStreamBasicDescription);
            return 0;
        case 0x6C69766E: // 'livn'
        case 0x676F696E: // 'goin'
            if (outData && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = 1;
            *ioDataSize = sizeof(UInt32);
            return 0;
        case 0x6C746E63: // 'ltnc'
        case 0x73616674: // 'saft'
            if (outData && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = 0;
            *ioDataSize = sizeof(UInt32);
            return 0;
        case 0x73726E64: // 'srnd'
            if (outData && *ioDataSize >= sizeof(AudioChannelLayout)) {
                AudioChannelLayout *cl = (AudioChannelLayout *)outData;
                memset(cl, 0, sizeof(*cl));
                uint32_t ch = ShimCoreAudioTargetChannels();
                cl->mChannelLayoutTag = (ch == 8u)
                    ? kAudioChannelLayoutTag_AudioUnit_7_1
                    : ((ch == 6u) ? kAudioChannelLayoutTag_AudioUnit_5_1 : kAudioChannelLayoutTag_Stereo);
            }
            *ioDataSize = sizeof(AudioChannelLayout);
            return 0;
        default:
            LogUnhandled("GetPropertyData", inObjectID, inAddress);
            return kShimUnknownProp;
    }
}

EXPORT OSStatus AudioObjectSetPropertyData(AudioObjectID inObjectID,
                                           const AudioObjectPropertyAddress *inAddress,
                                           UInt32 inQualifierDataSize,
                                           const void *inQualifierData,
                                           UInt32 inDataSize,
                                           const void *inData) {
    return 0;
}

EXPORT OSStatus AudioObjectAddPropertyListener(AudioObjectID inObjectID,
                                               const AudioObjectPropertyAddress *inAddress,
                                               void *inListener,
                                               void *inClientData) {
    return 0;
}

EXPORT OSStatus AudioObjectRemovePropertyListener(AudioObjectID inObjectID,
                                                  const AudioObjectPropertyAddress *inAddress,
                                                  void *inListener,
                                                  void *inClientData) {
    return 0;
}

EXPORT OSStatus AudioObjectAddPropertyListenerBlock(AudioObjectID inObjectID,
                                                    const AudioObjectPropertyAddress *inAddress,
                                                    dispatch_queue_t inDispatchQueue,
                                                    id inListener) {
    return 0;
}

EXPORT OSStatus AudioObjectRemovePropertyListenerBlock(AudioObjectID inObjectID,
                                                       const AudioObjectPropertyAddress *inAddress,
                                                       dispatch_queue_t inDispatchQueue,
                                                       id inListener) {
    return 0;
}

// Legacy macOS 10.5 CoreAudio HAL APIs still imported by Unity 2020 FMOD.
enum {
    kShimScopeGlobal = 0x676C6F62,  // 'glob'
    kShimScopeOutput = 0x6F757470,  // 'outp'
};

EXPORT OSStatus AudioHardwareGetPropertyInfo(UInt32 inPropertyID, UInt32 *outSize, Boolean *outWritable) {
    if (outWritable) *outWritable = false;
    UInt32 dummySize = 0;
    UInt32 *sizePtr = outSize ? outSize : &dummySize;
    AudioObjectPropertyAddress addr = { inPropertyID, kShimScopeGlobal, 0 };
    return AudioObjectGetPropertyDataSize(kShimSystemObject, &addr, 0, NULL, sizePtr);
}

EXPORT OSStatus AudioHardwareGetProperty(UInt32 inPropertyID, UInt32 *ioPropertyDataSize, void *outPropertyData) {
    AudioObjectPropertyAddress addr = { inPropertyID, kShimScopeGlobal, 0 };
    return AudioObjectGetPropertyData(kShimSystemObject, &addr, 0, NULL, ioPropertyDataSize, outPropertyData);
}

EXPORT OSStatus AudioHardwareAddPropertyListener(UInt32 inPropertyID, void *inProc, void *inClientData) {
    (void)inPropertyID; (void)inProc; (void)inClientData;
    return 0;
}

EXPORT OSStatus AudioHardwareRemovePropertyListener(UInt32 inPropertyID, void *inProc) {
    (void)inPropertyID; (void)inProc;
    return 0;
}

EXPORT OSStatus AudioDeviceGetPropertyInfo(AudioObjectID inDevice, UInt32 inChannel, Boolean isInput,
                                           UInt32 inPropertyID, UInt32 *outSize, Boolean *outWritable) {
    if (outWritable) *outWritable = false;
    UInt32 dummySize = 0;
    UInt32 *sizePtr = outSize ? outSize : &dummySize;
    AudioObjectPropertyAddress addr = { inPropertyID, isInput ? kShimScopeInput : kShimScopeOutput, inChannel };
    return AudioObjectGetPropertyDataSize(inDevice, &addr, 0, NULL, sizePtr);
}

EXPORT OSStatus AudioDeviceGetProperty(AudioObjectID inDevice, UInt32 inChannel, Boolean isInput,
                                       UInt32 inPropertyID, UInt32 *ioPropertyDataSize, void *outPropertyData) {
    AudioObjectPropertyAddress addr = { inPropertyID, isInput ? kShimScopeInput : kShimScopeOutput, inChannel };
    return AudioObjectGetPropertyData(inDevice, &addr, 0, NULL, ioPropertyDataSize, outPropertyData);
}

EXPORT OSStatus AudioDeviceSetProperty(AudioObjectID inDevice, const void *inWhen, UInt32 inChannel, Boolean isInput,
                                       UInt32 inPropertyID, UInt32 inPropertyDataSize, const void *inPropertyData) {
    (void)inDevice; (void)inWhen; (void)inChannel; (void)isInput;
    (void)inPropertyID; (void)inPropertyDataSize; (void)inPropertyData;
    return 0;
}
