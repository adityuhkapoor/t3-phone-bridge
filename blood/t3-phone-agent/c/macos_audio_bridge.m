// Native macOS audio, on-device Speech STT, AVSpeechSynthesizer TTS, PCM playback,
// and Keychain/file secret bridge for t3-phone-agent.
// Zero third-party dependencies: uses only Apple system frameworks.

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>
#import <CoreAudio/CoreAudio.h>
#import <Security/Security.h>
#import <LocalAuthentication/LocalAuthentication.h>
#include <math.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Embed the privacy purpose strings in the command-line executable too.
__attribute__((used, section("__TEXT,__info_plist")))
static const char usageInfo[] =
    "<plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>org.t3-phone.agent</string>"
    "<key>NSAudioCaptureUsageDescription</key><string>Listen to call audio for local IVR navigation.</string>"
    "<key>NSMicrophoneUsageDescription</key><string>Listen for phone prompts when call capture is unavailable.</string>"
    "<key>NSSpeechRecognitionUsageDescription</key><string>Recognize phone prompts on this Mac.</string>"
    "</dict></plist>";

// ============================================================================
// Secure Result Buffer Slab (zero-wiped via memset_s on free)
// ============================================================================

typedef struct {
    uint8_t *data;
    size_t len;
    int sensitive;
} T3paBuf;

static uint64_t t3pa_buf_alloc_bytes(const void *src, size_t len, int sensitive) {
    T3paBuf *b = (T3paBuf *)calloc(1, sizeof(T3paBuf));
    if (!b) return 0;
    if (len > 0) {
        b->data = (uint8_t *)malloc(len);
        if (!b->data) {
            free(b);
            return 0;
        }
        memcpy(b->data, src, len);
        b->len = len;
    }
    b->sensitive = sensitive;
    return (uint64_t)(uintptr_t)b;
}


static uint64_t t3pa_buf_from_json_obj(id obj) {
    if (!obj) return 0;
    NSError *err = nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (!d || err) return 0;
    return t3pa_buf_alloc_bytes(d.bytes, d.length, 0);
}

static NSString *t3pa_nsstring(const uint8_t *ptr, uint64_t len) {
    if (!ptr || len == 0) return @"";
    return [[NSString alloc] initWithBytes:ptr length:(NSUInteger)len encoding:NSUTF8StringEncoding] ?: @"";
}

uint64_t t3pa_sys_buf_len(uint64_t handle) {
    if (!handle) return 0;
    T3paBuf *b = (T3paBuf *)(uintptr_t)handle;
    return (uint64_t)b->len;
}

void t3pa_sys_buf_copy(uint64_t handle, uint8_t *dst, uint64_t dst_len) {
    if (!handle || !dst) return;
    T3paBuf *b = (T3paBuf *)(uintptr_t)handle;
    size_t n = b->len < (size_t)dst_len ? b->len : (size_t)dst_len;
    if (n > 0 && b->data) memcpy(dst, b->data, n);
}

void t3pa_sys_buf_free(uint64_t handle) {
    if (!handle) return;
    T3paBuf *b = (T3paBuf *)(uintptr_t)handle;
    if (b->data) {
        if (b->sensitive && b->len > 0) {
            memset_s(b->data, b->len, 0, b->len);
        }
        free(b->data);
    }
    free(b);
}

// ============================================================================
// CoreAudio Device Info & Doctor Diagnostics
// ============================================================================


static NSString *t3pa_speech_auth_str(SFSpeechRecognizerAuthorizationStatus st) {
    switch (st) {
        case SFSpeechRecognizerAuthorizationStatusAuthorized: return @"authorized";
        case SFSpeechRecognizerAuthorizationStatusDenied: return @"denied";
        case SFSpeechRecognizerAuthorizationStatusRestricted: return @"restricted";
        case SFSpeechRecognizerAuthorizationStatusNotDetermined: return @"not_determined";
    }
    return @"unknown";
}

static NSString *t3pa_mic_auth_str(AVAuthorizationStatus st) {
    switch (st) {
        case AVAuthorizationStatusAuthorized: return @"authorized";
        case AVAuthorizationStatusDenied: return @"denied";
        case AVAuthorizationStatusRestricted: return @"restricted";
        case AVAuthorizationStatusNotDetermined: return @"not_determined";
    }
    return @"unknown";
}

uint64_t t3pa_sys_doctor(void) {
    @autoreleasepool {
        SFSpeechRecognizerAuthorizationStatus sAuth = [SFSpeechRecognizer authorizationStatus];
        AVAuthorizationStatus mAuth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        NSLocale *loc = [NSLocale localeWithLocaleIdentifier:@"en-US"];
        SFSpeechRecognizer *rec = [[SFSpeechRecognizer alloc] initWithLocale:loc];
        BOOL onDev = rec ? rec.supportsOnDeviceRecognition : NO;
        BOOL avail = rec ? rec.isAvailable : NO;
        BOOL tapAvailable = NO;
        if (@available(macOS 14.2, *)) tapAvailable = YES;
        NSDictionary *out = @{
            @"speechAuth": t3pa_speech_auth_str(sAuth),
            @"micAuth": t3pa_mic_auth_str(mAuth),
            @"speechAvailable": @(avail),
            @"onDeviceSttAvailable": @(onDev),
            @"locale": @"en-US",
            @"processTapAPI": @(tapAvailable),
        };
        return t3pa_buf_from_json_obj(out);
    }
}

// ============================================================================
// Streaming On-Device Speech Recognition (SFSpeechRecognizer + AVAudioEngine)
// ============================================================================

// One audio producer, one polling consumer. No allocation, lock or Speech
// calls on the HAL IO thread. The consumer gates recognition during mic
// playback while retaining frame energy for barge-in.
#define RING_SIZE (1u << 18)
static float ring[RING_SIZE];
static atomic_uint head, tail;
static atomic_bool overflow;
static AVAudioEngine *engine;
static AVAudioFormat *format;
static SFSpeechRecognizer *recognizer;
static SFSpeechAudioBufferRecognitionRequest *request;
static SFSpeechRecognitionTask *task;
static NSString *transcript;
static uint64_t generation;
static BOOL failed, rollover;
static AudioObjectID tap, aggregate;
static AudioDeviceIOProcID proc;
static int64_t started, suppressUntil;
static BOOL gotAudio;
static AVSpeechSynthesizer *synth;

static int64_t nowMs(void) {
    return (int64_t)(NSProcessInfo.processInfo.systemUptime * 1000);
}

static void capture(const float *p, unsigned n, unsigned stride) {
    if (!p || !stride) return;
    unsigned h = atomic_load(&head);
    if (n > RING_SIZE - (h - atomic_load(&tail))) {
        atomic_store(&overflow, true);
        return;
    }
    for (unsigned i = 0; i < n; ++i) ring[(h + i) % RING_SIZE] = p[i * stride];
    atomic_store(&head, h + n);
}

static void endTap(void) {
    if (proc) {
        AudioDeviceStop(aggregate, proc);
        AudioDeviceDestroyIOProcID(aggregate, proc);
        proc = NULL;
    }
    if (aggregate) AudioHardwareDestroyAggregateDevice(aggregate);
    if (@available(macOS 14.2, *)) {
        if (tap) AudioHardwareDestroyProcessTap(tap);
    }
    tap = aggregate = 0;
}

static BOOL property(AudioObjectID obj, AudioObjectPropertySelector key, void *dst, UInt32 size) {
    AudioObjectPropertyAddress addr = {key, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, dst) == noErr;
}

API_AVAILABLE(macos(14.2))
static BOOL startTap(void) {
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyProcessObjectList,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) || !size) return NO;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, data.mutableBytes)) return NO;
    const AudioObjectID *objects = data.bytes;
    NSArray *allowed = @[@"com.apple.FaceTime", @"com.apple.ScreenContinuity", @"com.apple.callservicesd"];
    NSMutableArray *targets = [NSMutableArray array];
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); ++i) {
        CFStringRef bundle = NULL;
        if (!property(objects[i], kAudioProcessPropertyBundleID, &bundle, sizeof(bundle)) || !bundle) continue;
        if ([allowed containsObject:CFBridgingRelease(bundle)]) [targets addObject:@(objects[i])];
    }
    if (!targets.count) return NO;
    CATapDescription *desc = [[CATapDescription alloc] initMonoMixdownOfProcesses:targets];
    desc.privateTap = YES;
    desc.UUID = NSUUID.UUID;
    if (AudioHardwareCreateProcessTap(desc, &tap) || !tap) return NO;
    AudioStreamBasicDescription asbd = {0};
    if (!property(tap, kAudioTapPropertyFormat, &asbd, sizeof(asbd)) ||
        asbd.mFormatID != kAudioFormatLinearPCM || !(asbd.mFormatFlags & kAudioFormatFlagIsFloat) ||
        asbd.mBitsPerChannel != 32 || asbd.mChannelsPerFrame != 1 || asbd.mSampleRate < 8000) return NO;
    format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:asbd.mSampleRate channels:1];
    NSDictionary *spec = @{
        @kAudioAggregateDeviceNameKey: @"Phone agent input",
        @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceTapListKey: @[@{ @kAudioSubTapUIDKey: desc.UUID.UUIDString,
            @kAudioSubTapDriftCompensationKey: @YES }]
    };
    if (!format || AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)spec, &aggregate)) return NO;
    OSStatus status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, NULL,
        ^(const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inputTime,
          AudioBufferList *out, const AudioTimeStamp *outputTime) {
            if (in && in->mNumberBuffers == 1 && in->mBuffers[0].mNumberChannels == 1)
                capture(in->mBuffers[0].mData, in->mBuffers[0].mDataByteSize / sizeof(float), 1);
        });
    return !status && AudioDeviceStart(aggregate, proc) == noErr;
}

static BOOL startMic(void) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) return NO;
    engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    [input setVoiceProcessingEnabled:YES error:NULL];
    AVAudioFormat *fmt = [input outputFormatForBus:0];
    if (!fmt.channelCount || fmt.sampleRate < 8000 || fmt.commonFormat != AVAudioPCMFormatFloat32) {
        engine = nil;
        return NO;
    }
    format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:fmt.sampleRate channels:1];
    [input installTapOnBus:0 bufferSize:512 format:fmt block:^(AVAudioPCMBuffer *buf, AVAudioTime *when) {
        if (buf.floatChannelData)
            capture(buf.floatChannelData[0], buf.frameLength, buf.format.interleaved ? buf.format.channelCount : 1);
    }];
    return [engine startAndReturnError:NULL];
}

static void recognize(void) {
    uint64_t epoch = ++generation;
    [task cancel];
    [request endAudio];
    rollover = NO;
    request = [SFSpeechAudioBufferRecognitionRequest new];
    request.requiresOnDeviceRecognition = YES;
    request.shouldReportPartialResults = YES;
    request.contextualStrings = @[@"English", @"press", @"security freeze", @"confirmation", @"reference", @"zip code"];
    task = [recognizer recognitionTaskWithRequest:request resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
        // Speech is delivered on the main operation queue. Ignore canceled generations.
        if (epoch != generation) return;
        if (result) transcript = [result.bestTranscription.formattedString copy];
        if (error && error.code != 1110 && error.code != 203) failed = YES;
        else if (result.isFinal || error) rollover = YES;
    }];
    if (!task) failed = YES;
}

static void pump(void) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
}

void t3pa_sys_tts_stop(void) {
    [synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    synth = nil;
    suppressUntil = nowMs() + 180;
    if (!tap) atomic_store(&tail, atomic_load(&head));
}

void t3pa_sys_stt_stop(void) {
    @autoreleasepool {
        ++generation;
        t3pa_sys_tts_stop();
        endTap();
        if (engine) {
            [engine.inputNode removeTapOnBus:0];
            [engine stop];
            engine = nil;
        }
        [task cancel];
        [request endAudio];
        task = nil;
        request = nil;
        recognizer = nil;
        transcript = nil;
        format = nil;
        memset_s(ring, sizeof(ring), 0, sizeof(ring));
    }
}

int32_t t3pa_sys_stt_start(int32_t onDevice) {
    @autoreleasepool {
        if (!onDevice || [SFSpeechRecognizer authorizationStatus] != SFSpeechRecognizerAuthorizationStatusAuthorized) return 0;
        recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
        recognizer.queue = NSOperationQueue.mainQueue;
        if (!recognizer.isAvailable || !recognizer.supportsOnDeviceRecognition) {
            recognizer = nil;
            return 0;
        }
        atomic_store(&head, 0);
        atomic_store(&tail, 0);
        atomic_store(&overflow, false);
        failed = gotAudio = NO;
        transcript = @"";
        BOOL ok = NO;
        if (@available(macOS 14.2, *)) ok = startTap();
        if (!ok) {
            endTap();
            if (!startMic()) {
                t3pa_sys_stt_stop();
                return 0;
            }
        }
        started = nowMs();
        recognize();
        if (failed) { t3pa_sys_stt_stop(); return 0; }
        return 1;
    }
}

void t3pa_sys_stt_reset_text(void) {
    @autoreleasepool {
        transcript = @"";
        atomic_store(&tail, atomic_load(&head));
        atomic_store(&overflow, false);
        if (!gotAudio) started = nowMs();
        if (recognizer) recognize();
    }
}

// Drain 40 ms at native rate into Speech; return an 8 kHz PCM16 analysis frame.
int32_t t3pa_sys_frame(uint8_t *dst, uint64_t len) {
    @autoreleasepool {
        pump();
        if (!format || len < 640 || failed || atomic_load(&overflow)) return -1;
        if (tap && !gotAudio && nowMs() - started > 4000) {
            endTap();
            atomic_store(&tail, atomic_load(&head));
            if (!startMic()) return -1;
            recognize();
        }
        if (rollover) recognize();
        unsigned n = (unsigned)llround(format.sampleRate / 25);
        unsigned t = atomic_load(&tail);
        if (atomic_load(&head) - t < n) return 0;
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:n];
        if (!buf) return -1;
        buf.frameLength = n;
        float *p = buf.floatChannelData[0];
        for (unsigned i = 0; i < n; ++i) {
            p[i] = ring[(t + i) % RING_SIZE];
            if (fabsf(p[i]) > 0.0005f) gotAudio = YES;
        }
        atomic_store(&tail, t + n);
        if (tap || (!synth && nowMs() >= suppressUntil)) [request appendAudioPCMBuffer:buf];
        for (unsigned i = 0; i < 320; ++i) {
            unsigned a = i*n/320, b = (i+1)*n/320;
            float sum = 0;
            for (unsigned j = a; j < b; ++j) sum += p[j];
            int16_t s = (int16_t)(fminf(1, fmaxf(-1, sum/(b-a))) * 32767);
            memcpy(dst + i*2, &s, 2);
        }
        return 1;
    }
}

uint64_t t3pa_sys_stt_poll(void) {
    @autoreleasepool {
        NSData *d = [transcript dataUsingEncoding:NSUTF8StringEncoding];
        return t3pa_buf_alloc_bytes(d.bytes, d.length, 1);
    }
}

int32_t t3pa_sys_tts_begin(const uint8_t *ptr, uint64_t len) {
    @autoreleasepool {
        NSString *text = t3pa_nsstring(ptr, len);
        if (!text.length || synth) return 0;
        synth = [AVSpeechSynthesizer new];
        AVSpeechUtterance *utt = [AVSpeechUtterance speechUtteranceWithString:text];
        utt.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
        utt.rate = 0.48f;
        [synth speakUtterance:utt];
        return synth != nil;
    }
}

int32_t t3pa_sys_tts_busy(void) {
    @autoreleasepool {
        pump();
        if (!synth) return 0;
        if (synth.speaking) return 1;
        t3pa_sys_tts_stop();
        return 0;
    }
}

int32_t t3pa_sys_tts_speak(const uint8_t *ptr, uint64_t len, int64_t maxWait) {
    @autoreleasepool {
        if (!t3pa_sys_tts_begin(ptr, len)) return 0;
        int64_t deadline = nowMs() + maxWait;
        while (t3pa_sys_tts_busy()) {
            if (nowMs() >= deadline) { t3pa_sys_tts_stop(); return 0; }
        }
        return 1;
    }
}
int32_t t3pa_sys_play_pcm_i16(const uint8_t *pcm_bytes, uint64_t byte_len, int32_t sample_rate) {
    @autoreleasepool {
        if (!pcm_bytes || byte_len < 2 || sample_rate <= 0) return 0;
        AVAudioFrameCount frames = (AVAudioFrameCount)(byte_len / 2);
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:(double)sample_rate channels:1];
        if (!fmt) return 0;
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:frames];
        if (!buf) return 0;
        buf.frameLength = frames;
        float *dst = buf.floatChannelData[0];
        const int16_t *src = (const int16_t *)pcm_bytes;
        for (AVAudioFrameCount i = 0; i < frames; i++) {
            dst[i] = (float)src[i] / 32768.0f;
        }
        AVAudioEngine *engine = [[AVAudioEngine alloc] init];
        AVAudioPlayerNode *player = [[AVAudioPlayerNode alloc] init];
        [engine attachNode:player];
        [engine connect:player to:engine.mainMixerNode format:fmt];
        NSError *err = nil;
        if (![engine startAndReturnError:&err]) return 0;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [player scheduleBuffer:buf completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
            dispatch_semaphore_signal(done);
        }];
        [player play];
        int64_t durMs = (int64_t)(((double)frames / (double)sample_rate) * 1000.0) + 1500;
        long timedOut = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, durMs * NSEC_PER_MSEC));
        [player stop];
        [engine stop];
        atomic_store(&tail, atomic_load(&head));
        suppressUntil = nowMs() + 180;
        return !timedOut;
    }
}

// ============================================================================
// Zero-Leak Secret Vault (macOS Keychain + 0600 File, memset_s wipe)
// ============================================================================

uint64_t t3pa_sys_secret_read_keychain(
    const uint8_t *svc_ptr, uint64_t svc_len,
    const uint8_t *acct_ptr, uint64_t acct_len
) {
    @autoreleasepool {
        NSString *svc = t3pa_nsstring(svc_ptr, svc_len);
        NSString *acct = t3pa_nsstring(acct_ptr, acct_len);
        if (svc.length == 0 || acct.length == 0) return 0;

        LAContext *la = [[LAContext alloc] init];
        la.interactionNotAllowed = YES;
        NSMutableDictionary *q = [NSMutableDictionary dictionaryWithDictionary:@{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: svc,
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
            (__bridge id)kSecUseAuthenticationContext: la,
        }];
        q[(__bridge id)kSecAttrAccount] = acct;
        CFTypeRef result = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &result);
        if (st == errSecSuccess && result && CFGetTypeID(result) == CFDataGetTypeID()) {
            NSData *d = CFBridgingRelease(result);
            if (d.length == 0 || d.length > 65536) return 0;
            return t3pa_buf_alloc_bytes(d.bytes, d.length, 1);
        }
        if (result) CFRelease(result);
        return 0;
    }
}

uint64_t t3pa_sys_secret_read_file(const uint8_t *ptr, uint64_t len) {
    @autoreleasepool {
        if (!ptr || !len || memchr(ptr, 0, len)) return 0;
        NSString *path = t3pa_nsstring(ptr, len);
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) return 0;
        struct stat st;
        uint64_t result = 0;
        if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
            (st.st_mode & 07777) == 0600 && st.st_nlink == 1 && st.st_size > 0 && st.st_size <= 65536) {
            size_t n = (size_t)st.st_size;
            uint8_t *bytes = malloc(n + 1);
            if (bytes) {
                if (read(fd, bytes, n + 1) == (ssize_t)n) result = t3pa_buf_alloc_bytes(bytes, n, 1);
                memset_s(bytes, n + 1, 0, n + 1);
                free(bytes);
            }
        }
        close(fd);
        return result;
    }
}

// Optional offline probe. Render a public fixture into memory (no player,
// microphone or phone), then pace the samples into an on-device request.
// Measure first partial from first non-silent input, including speech time.
int64_t t3pa_sys_speech_probe(void) {
    @autoreleasepool {
        if ([SFSpeechRecognizer authorizationStatus] != SFSpeechRecognizerAuthorizationStatusAuthorized) return -1;
        SFSpeechRecognizer *rec = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
        if (!rec.isAvailable || !rec.supportsOnDeviceRecognition) return -1;
        rec.queue = NSOperationQueue.mainQueue;
        AVSpeechSynthesizer *renderer = [AVSpeechSynthesizer new];
        AVSpeechUtterance *line = [AVSpeechUtterance speechUtteranceWithString:@"Please press one for English."];
        line.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
        NSMutableData *samples = [NSMutableData data];
        __block double rate = 0;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        [renderer writeUtterance:line toBufferCallback:^(AVAudioBuffer *audio) {
            AVAudioPCMBuffer *b = (AVAudioPCMBuffer *)audio;
            if (!b.frameLength) { dispatch_semaphore_signal(ready); return; }
            if (b.floatChannelData && b.format.channelCount == 1) {
                rate = b.format.sampleRate;
                [samples appendBytes:b.floatChannelData[0] length:b.frameLength*sizeof(float)];
            }
        }];
        int64_t deadline = nowMs() + 6000;
        while (dispatch_semaphore_wait(ready, DISPATCH_TIME_NOW)) {
            if (nowMs() > deadline) return -1;
            pump();
        }
        if (rate < 8000 || !samples.length) return -1;
        SFSpeechAudioBufferRecognitionRequest *req = [SFSpeechAudioBufferRecognitionRequest new];
        req.requiresOnDeviceRecognition = YES;
        req.shouldReportPartialResults = YES;
        req.contextualStrings = @[@"English", @"press", @"security freeze", @"confirmation", @"reference", @"zip code"];
        __block int64_t first = 0;
        SFSpeechRecognitionTask *probe = [rec recognitionTaskWithRequest:req resultHandler:^(SFSpeechRecognitionResult *r, NSError *error) {
            if (!first && r.bestTranscription.formattedString.length) first = nowMs();
            if (!first && error) first = -1;
        }];
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:1];
        const float *p = samples.bytes;
        unsigned count = (unsigned)(samples.length/sizeof(float));
        int64_t base = nowMs(), onset = 0;
        unsigned i = 0;
        while (i < count && !first) {
            unsigned n = MIN(count-i, (unsigned)(rate/50));
            AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:n];
            b.frameLength = n;
            memcpy(b.floatChannelData[0], p+i, n*sizeof(float));
            for (unsigned j = i; !onset && j < i+n; ++j) if (fabsf(p[j]) > 0.005f) onset = nowMs();
            [req appendAudioPCMBuffer:b];
            i += n;
            while (!first && nowMs() < base + (int64_t)(1000.0*i/rate)) pump();
        }
        [req endAudio];
        while (!first && nowMs() < base + 6000) pump();
        [probe cancel];
        return first > 0 && onset ? first-onset : -1;
    }
}
