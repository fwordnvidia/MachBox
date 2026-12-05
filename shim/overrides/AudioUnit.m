// AudioUnit macOS output unit shim on iOS: map HALOutput / DefaultOutput / SystemOutput
// to iOS RemoteIO and activate AVAudioSession for game playback (e.g., FMOD).
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>

static void *RealAT(const char *name) {
    static void *h;
    if (!h) h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
    return dlsym(h, name);
}

static void ShimEnsureAudioSession(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AVAudioSession *s = AVAudioSession.sharedInstance;
        NSError *err = nil;
        [s setCategory:AVAudioSessionCategoryPlayback
           withOptions:AVAudioSessionCategoryOptionMixWithOthers
                 error:&err];
        if (err) NSLog(@"SHIM AVAudioSession setCategory error: %@", err);
        err = nil;
        [s setPreferredSampleRate:48000.0 error:&err];
        err = nil;
        [s setActive:YES error:&err];
        if (err) NSLog(@"SHIM AVAudioSession setActive error: %@", err);
        else NSLog(@"SHIM AVAudioSession active (rate=%.0f)", s.sampleRate);
    });
}

#define EXPORT __attribute__((visibility("default")))

EXPORT AudioComponent AudioComponentFindNext(AudioComponent inComponent, const AudioComponentDescription *inDesc) {
    AudioComponent (*real)(AudioComponent, const AudioComponentDescription *) = RealAT("AudioComponentFindNext");
    if (inDesc && inDesc->componentType == kAudioUnitType_Output &&
        (inDesc->componentSubType == 0x6168616C /* 'ahal' */ ||
         inDesc->componentSubType == 0x64656620 /* 'def ' */ ||
         inDesc->componentSubType == 0x73797320 /* 'sys ' */)) {
        AudioComponentDescription mapped = *inDesc;
        mapped.componentSubType = kAudioUnitSubType_RemoteIO;
        ShimEnsureAudioSession();
        return real(inComponent, &mapped);
    }
    return real(inComponent, inDesc);
}

EXPORT OSStatus AudioUnitGetProperty(AudioUnit inUnit,
                                     AudioUnitPropertyID inID,
                                     AudioUnitScope inScope,
                                     AudioUnitElement inElement,
                                     void *outData,
                                     UInt32 *ioDataSize) {
    if (inID == kAudioOutputUnitProperty_CurrentDevice) {
        if (outData && ioDataSize && *ioDataSize >= sizeof(UInt32)) *(UInt32 *)outData = 2;
        if (ioDataSize) *ioDataSize = sizeof(UInt32);
        return noErr;
    }
    OSStatus (*real)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *) = RealAT("AudioUnitGetProperty");
    return real(inUnit, inID, inScope, inElement, outData, ioDataSize);
}

EXPORT OSStatus AudioUnitSetProperty(AudioUnit inUnit,
                                     AudioUnitPropertyID inID,
                                     AudioUnitScope inScope,
                                     AudioUnitElement inElement,
                                     const void *inData,
                                     UInt32 inDataSize) {
    if (inID == kAudioOutputUnitProperty_CurrentDevice) return noErr;
    OSStatus (*real)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32) = RealAT("AudioUnitSetProperty");
    OSStatus st = real(inUnit, inID, inScope, inElement, inData, inDataSize);
    if (st != noErr) {
        if (inID == kAudioOutputUnitProperty_EnableIO && inScope == kAudioUnitScope_Input &&
            inElement == 1 && inData && inDataSize >= sizeof(UInt32) && *(const UInt32 *)inData == 0) {
            return noErr;
        }
        static NSMutableSet *seen;
        NSString *k = [NSString stringWithFormat:@"%u:%u:%u:%d", (unsigned)inID, (unsigned)inScope, (unsigned)inElement, (int)st];
        BOOL log = NO;
        @synchronized (NSNull.null) {
            if (!seen) seen = [NSMutableSet new];
            if (![seen containsObject:k]) { [seen addObject:k]; log = YES; }
        }
        if (log) NSLog(@"SHIM AudioUnitSetProperty id=%u scope=%u elem=%u -> %d", (unsigned)inID, (unsigned)inScope, (unsigned)inElement, (int)st);
    }
    return st;
}

EXPORT OSStatus AudioOutputUnitStart(AudioUnit ci) {
    ShimEnsureAudioSession();
    OSStatus (*real)(AudioUnit) = RealAT("AudioOutputUnitStart");
    return real(ci);
}
