// Native macOS audio, on-device Speech STT, AVSpeechSynthesizer TTS, PCM playback,
// and Keychain/file secret bridge for t3-phone-agent.
// Zero third-party dependencies: uses only Apple system frameworks.

#import "input_route.h"
#import "bridge_output.h"
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>
#import <CoreAudio/CoreAudio.h>
#import <Security/Security.h>
#import <LocalAuthentication/LocalAuthentication.h>
#include <math.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#include <fcntl.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <spawn.h>
#include <sys/wait.h>
#include <errno.h>
#include <string.h>
#include <stdatomic.h>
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

static NSString *const phonePath = @"/System/Applications/Phone.app";
static NSDictionary<NSNumber *, NSString *> *tapProcesses(void) API_AVAILABLE(macos(14.2));

uint64_t t3pa_sys_doctor(void) {
    @autoreleasepool {
        SFSpeechRecognizerAuthorizationStatus sAuth = [SFSpeechRecognizer authorizationStatus];
        AVAuthorizationStatus mAuth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        NSLocale *loc = [NSLocale localeWithLocaleIdentifier:@"en-US"];
        SFSpeechRecognizer *rec = [[SFSpeechRecognizer alloc] initWithLocale:loc];
        BOOL onDev = rec ? rec.supportsOnDeviceRecognition : NO;
        BOOL avail = rec ? rec.isAvailable : NO;
        BOOL tapAvailable = NO;
        NSArray *targets = @[];
        if (@available(macOS 14.2, *)) {
            tapAvailable = YES;
            targets = [[NSSet setWithArray:tapProcesses().allValues ?: @[]].allObjects
                       sortedArrayUsingSelector:@selector(compare:)];
        }
        NSDictionary *out = @{
            @"speechAuth": t3pa_speech_auth_str(sAuth),
            @"micAuth": t3pa_mic_auth_str(mAuth),
            @"speechAvailable": @(avail),
            @"onDeviceSttAvailable": @(onDev),
            @"locale": @"en-US",
            @"virtualBridgeAvailable": t3pa_sys_virtual_bridge_available() ? @YES : @NO,
            @"processTapAPI": @(tapAvailable),
            @"tapTargets": targets,
            @"axTrusted": AXIsProcessTrusted() ? @YES : @NO,
            @"phoneAppAvailable": @([NSFileManager.defaultManager fileExistsAtPath:phonePath]),
        };
        return t3pa_buf_from_json_obj(out);
    }
}

// ============================================================================
// Streaming On-Device Speech Recognition (SFSpeechRecognizer + AVAudioEngine)
// ============================================================================

// Only sample copies and cursor updates hold the lock. Neither allocation
// nor Speech runs under the lock, and the consumer never sees a torn frame.
#define RING_SIZE (1u << 18)
typedef struct {
    os_unfair_lock lock;
    uint64_t head, tail, overflow_drops;
    float data[RING_SIZE];
} AudioRing;
static AudioRing ring;
static unsigned analysisFrames;
static AVAudioEngine *engine;
static AVAudioFormat *format;
static SFSpeechRecognizer *recognizer;
static SFSpeechAudioBufferRecognitionRequest *request;
static SFSpeechRecognitionTask *task;
static NSString *transcript;
static uint64_t generation;
static BOOL failed, rollover;
static AudioObjectID tap, aggregate;
static NSDictionary<NSNumber *, NSString *> *attached;
static NSUUID *tapUUID;
static BOOL tapRequired, continuity, speakerOptIn;
static AudioDeviceID bridgeDevice;
static AudioDeviceIOProcID proc;
static int64_t suppressUntil, nextTapCheck;
static AVSpeechSynthesizer *synth;

static int64_t nowMs(void) {
    return (int64_t)(NSProcessInfo.processInfo.systemUptime * 1000);
}

static void capture(AudioRing *r, const float *p, unsigned n, unsigned stride) {
    if (!p || !stride) return;
    os_unfair_lock_lock(&r->lock);
    uint64_t end = r->head + n;
    if (end - r->tail > RING_SIZE) {
        r->overflow_drops += end - r->tail - RING_SIZE;
        r->tail = end - RING_SIZE;
    }
    for (unsigned i = n > RING_SIZE ? n - RING_SIZE : 0; i < n; ++i)
        r->data[(r->head + i) % RING_SIZE] = p[i * stride];
    r->head = end;
    os_unfair_lock_unlock(&r->lock);
}

static BOOL drain(AudioRing *r, float *p, unsigned n) {
    os_unfair_lock_lock(&r->lock);
    BOOL ready = r->head - r->tail >= n;
    if (ready) {
        for (unsigned i = 0; i < n; ++i) p[i] = r->data[(r->tail + i) % RING_SIZE];
        r->tail += n;
    }
    os_unfair_lock_unlock(&r->lock);
    return ready;
}

static void discardAudio(void) {
    os_unfair_lock_lock(&ring.lock);
    ring.tail = ring.head;
    os_unfair_lock_unlock(&ring.lock);
    analysisFrames = 0;
}

uint64_t t3pa_sys_overflow_drops(void) {
    os_unfair_lock_lock(&ring.lock);
    uint64_t n = ring.overflow_drops;
    os_unfair_lock_unlock(&ring.lock);
    return n;
}

int32_t t3pa_sys_ring_test(void) {
    AudioRing *r = calloc(1, sizeof(*r));
    if (!r) return 0;
    float input[512], output[512];
    for (unsigned i = 0; i < 512; ++i) input[i] = i;
    for (unsigned i = 0; i < RING_SIZE / 512; ++i) capture(r, input, 512, 1);
    capture(r, input, 123, 1);
    BOOL ok = r->overflow_drops == 123 && drain(r, output, 512)
        && output[0] == 123 && output[511] == 122;
    while (drain(r, output, 512)) {}
    capture(r, input, 512, 1);
    ok &= drain(r, output, 512) && !memcmp(input, output, sizeof(input));
    free(r);
    // A speech reset discards queued samples and a partial analysis frame.
    if (tap || engine || recognizer) return 0;
    capture(&ring, input, 512, 1);
    analysisFrames = 3;
    discardAudio();
    ok &= !analysisFrames && !drain(&ring, output, 1);
    capture(&ring, input + 1, 1, 1);
    ok &= drain(&ring, output, 1) && output[0] == input[1];
    return ok;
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
    attached = nil;
    tapUUID = nil;
}

static BOOL property(AudioObjectID obj, AudioObjectPropertySelector key, void *dst, UInt32 size) {
    AudioObjectPropertyAddress addr = {key, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, dst) == noErr;
}

API_AVAILABLE(macos(14.2))
static NSDictionary<NSNumber *, NSString *> *tapProcesses(void) {
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyProcessObjectList,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) || !size) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, data.mutableBytes)) return nil;
    const AudioObjectID *objects = data.bytes;
    NSArray *allowed = @[@"com.apple.avconferenced", @"com.apple.TelephonyUtilities", @"com.apple.mobilephone",
                         @"com.apple.FaceTime", @"com.apple.ScreenContinuity", @"com.apple.callservicesd"];
    NSMutableDictionary *targets = [NSMutableDictionary dictionary];
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); ++i) {
        CFStringRef bundle = NULL;
        if (!property(objects[i], kAudioProcessPropertyBundleID, &bundle, sizeof(bundle)) || !bundle) continue;
        NSString *name = CFBridgingRelease(bundle);
        if ([allowed containsObject:name]) targets[@(objects[i])] = name;
    }
    return targets;
}

API_AVAILABLE(macos(14.2))
static CATapDescription *tapDescription(NSDictionary *targets) {
    CATapDescription *desc = [[CATapDescription alloc] initMonoMixdownOfProcesses:targets.allKeys];
    desc.privateTap = YES;
    if (continuity && ![NSProcessInfo.processInfo.environment[@"T3_PHONE_MUTE_CALL"] isEqual:@"0"])
        desc.muteBehavior = CATapMutedWhenTapped;
    desc.UUID = tapUUID;
    return desc;
}

// Update the existing mono tap without dropping buffered audio or changing
// the aggregate UID. Compare object IDs too, as renderers may relaunch.
int32_t t3pa_sys_refresh_tap(void) {
    @autoreleasepool {
        if (@available(macOS 14.2, *)) {
            if (!tap) return 0;
            NSDictionary *targets = tapProcesses();
            if (!targets.count) return 0;
            if ([targets isEqual:attached]) return 1;
            CATapDescription *desc = tapDescription(targets);
            AudioObjectPropertyAddress addr = { kAudioTapPropertyDescription,
                kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            if (AudioObjectSetPropertyData(tap, &addr, 0, NULL, sizeof(desc), &desc)) return 0;
            attached = targets;
            return 1;
        }
        return 0;
    }
}

API_AVAILABLE(macos(14.2))
static BOOL startTap(void) {
    attached = tapProcesses();
    if (!attached.count) return NO;
    tapUUID = NSUUID.UUID;
    CATapDescription *desc = tapDescription(attached);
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
                capture(&ring, in->mBuffers[0].mData, in->mBuffers[0].mDataByteSize / sizeof(float), 1);
        });
    return !status && AudioDeviceStart(aggregate, proc) == noErr;
}

static BOOL startMic(void) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) return NO;
    engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    [input setVoiceProcessingEnabled:YES error:NULL];
    // Explicit mic capture must not follow the later default-input switch
    // and feed the virtual mic back into recognition.
    if (continuity && t3pa_sys_virtual_bridge_available()) {
        AudioDeviceID mic = 0;
        if (!property(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice, &mic, sizeof(mic)) ||
            !mic || !input.audioUnit || AudioUnitSetProperty(input.audioUnit, kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global, 0, &mic, sizeof(mic))) {
            engine = nil;
            return NO;
        }
    }
    AVAudioFormat *fmt = [input outputFormatForBus:0];
    if (!fmt.channelCount || fmt.sampleRate < 8000 || fmt.commonFormat != AVAudioPCMFormatFloat32) {
        engine = nil;
        return NO;
    }
    format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:fmt.sampleRate channels:1];
    [input installTapOnBus:0 bufferSize:512 format:fmt block:^(AVAudioPCMBuffer *buf, AVAudioTime *when) {
        if (buf.floatChannelData)
            capture(&ring, buf.floatChannelData[0], buf.frameLength, buf.format.interleaved ? buf.format.channelCount : 1);
    }];
    return [engine startAndReturnError:NULL];
}

static SFSpeechAudioBufferRecognitionRequest *newRequest(void) {
    SFSpeechAudioBufferRecognitionRequest *req = [SFSpeechAudioBufferRecognitionRequest new];
    req.requiresOnDeviceRecognition = YES;
    req.taskHint = SFSpeechRecognitionTaskHintSearch;
    req.addsPunctuation = NO;
    req.shouldReportPartialResults = YES;
    req.contextualStrings = @[@"English", @"press", @"security freeze", @"confirmation", @"reference",
        @"zip code", @"social security number", @"date of birth", @"PIN", @"confirm", @"zero", @"one",
        @"two", @"three", @"four", @"five", @"six", @"seven", @"eight", @"nine", @"double", @"triple"];
    return req;
}

static int64_t probe(SFSpeechRecognizer *rec, int mode);

static void recognize(void) {
    uint64_t epoch = ++generation;
    [task cancel];
    [request endAudio];
    rollover = NO;
    request = newRequest();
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

// Background Continuity control. Only the main call loop uses this snapshot.
// Keep actual button handles, never resolve an index by walking a changed tree.
static NSMutableDictionary<NSNumber *, NSArray *> *buttons;
// AX calls block on the target process. Scan different PIDs concurrently,
// with one shared node budget and a fresh range of handles per snapshot.
enum { AXBudget = 600 };
static uint64_t buttonBase;
static atomic_uint visited;
static int64_t snapshotTime;

static NSArray *attributes(AXUIElementRef node, NSArray *keys) {
    CFArrayRef result = NULL;
    AXUIElementSetMessagingTimeout(node, 0.5f);
    AXError err = AXUIElementCopyMultipleAttributeValues(node, (__bridge CFArrayRef)keys, 0, &result);
    NSArray *values = CFBridgingRelease(result);
    return err == kAXErrorSuccess && values.count == keys.count ? values : nil;
}

static NSString *axText(id value) {
    return [value isKindOfClass:NSString.class] && [value length] <= 512 ? value : @"";
}

static NSArray *buttonKeys(void) {
    return @[NSAccessibilityRoleAttribute, NSAccessibilityTitleAttribute, NSAccessibilityDescriptionAttribute,
             NSAccessibilityIdentifierAttribute, NSAccessibilityEnabledAttribute];
}

static NSArray *identity(NSArray *fields) {
    return @[fields[0], axText(fields[1]), axText(fields[2]), axText(fields[3])];
}

static BOOL enabledButton(NSArray *fields) {
    return [fields[4] isEqual:@YES] && [@[@"AXButton", @"AXCheckBox", @"AXRadioButton"] containsObject:fields[0]];
}

static BOOL desktopWidget(NSString *bundle, NSArray *fields) {
    NSString *identifier = axText(fields[3]);
    if ([identifier isEqual:@"widgets-overlay-view"] || [identifier hasPrefix:@"widget-local:"]) return YES;
    if (![bundle isEqual:@"com.apple.notificationcenterui"] || ![fields[0] isEqual:@"AXWindow"] ||
        [axText(fields[1]) isEqual:@"Notification Center"] || ![fields[6] isKindOfClass:NSArray.class]) return NO;
    // Some desktop windows have no identifier of their own. Probe only
    // immediate children, never their (potentially large) widget contents.
    for (id child in fields[6]) {
        if (CFGetTypeID((__bridge CFTypeRef)child) != AXUIElementGetTypeID()) continue;
        NSArray *info = attributes((__bridge AXUIElementRef)child, @[NSAccessibilityIdentifierAttribute]);
        if ([axText(info[0]) hasPrefix:@"widget-local:"]) return YES;
    }
    return NO;
}

static void walkAX(AXUIElementRef node, pid_t pid, NSString *bundle, NSUInteger window,
                   NSUInteger depth, BOOL sceneChild, NSMutableArray *rows, NSMutableSet *seen, NSArray *keys) {
    if (depth > 16 || !node || CFGetTypeID(node) != AXUIElementGetTypeID()) return;
    if (atomic_load(&visited) >= AXBudget || [seen containsObject:(__bridge id)node]) return;
    [seen addObject:(__bridge id)node];
    NSArray *v = attributes(node, keys);
    if (!v || desktopWidget(bundle, v)) return;
    unsigned index = atomic_fetch_add(&visited, 1);
    if (index >= AXBudget) return;
    NSString *role = axText(v[0]);
    NSNumber *idx = @(buttonBase + index);
    if (enabledButton(v)) {
        @synchronized (buttons) { buttons[idx] = @[(__bridge id)node, identity(v)]; }
    }
    [rows addObject:@{@"idx":idx, @"pid":@(pid), @"bundleId":bundle, @"window":@(window),
                      @"role":role, @"title":axText(v[1]), @"desc":axText(v[2]), @"id":axText(v[3]),
                      @"enabled":@([v[4] isEqual:@YES]), @"value":axText(v[5])}];
    // Skip contact/history tables. They can contain hundreds of unrelated
    // Call buttons, and must not crowd a later call banner out of the budget.
    if ((sceneChild && [role isEqual:@"AXGroup"]) || [role isEqual:@"AXMenu"] ||
        [role isEqual:@"AXTable"] || [role isEqual:@"AXOutline"] || ![v[6] isKindOfClass:NSArray.class]) return;
    BOOL scene = [bundle isEqual:@"com.apple.mobilephone"] && [axText(v[3]) isEqual:@"SceneWindow"];
    for (id child in v[6]) {
        if (atomic_load(&visited) >= AXBudget) break;
        walkAX((__bridge AXUIElementRef)child, pid, bundle, window, depth+1, scene, rows, seen, keys);
    }
}

void t3pa_sys_continuity_clear(void) {
    buttons = nil;
}

uint64_t t3pa_sys_continuity_elements(void) {
    @autoreleasepool {
        t3pa_sys_continuity_clear();
        if (!AXIsProcessTrusted()) return 0;
        buttons = [NSMutableDictionary dictionary];
        NSMutableArray *rows = [NSMutableArray array];
        buttonBase += AXBudget;
        atomic_store(&visited, 0);
        NSArray *keys = [buttonKeys() arrayByAddingObjectsFromArray:@[NSAccessibilityValueAttribute,
                                                                      NSAccessibilityChildrenAttribute]];
        NSArray *bundles = @[@"com.apple.mobilephone", @"com.apple.FaceTime",
                             @"com.apple.NotificationCenter", @"com.apple.notificationcenterui",
                             @"com.apple.TelephonyUtilities"];
        NSMutableArray<NSRunningApplication *> *apps = [NSMutableArray array];
        for (NSString *bundle in bundles)
            [apps addObjectsFromArray:[NSRunningApplication runningApplicationsWithBundleIdentifier:bundle]];
        dispatch_apply(apps.count, DISPATCH_APPLY_AUTO, ^(size_t n) {
            @autoreleasepool {
                NSRunningApplication *app = apps[n];
                pid_t pid = app.processIdentifier;
                NSString *bundle = app.bundleIdentifier;
                if (pid <= 0 || app.terminated || ![bundles containsObject:bundle]) return;
                AXUIElementRef root = AXUIElementCreateApplication(pid);
                if (!root) return;
                NSMutableSet *seen = [NSMutableSet set];
                NSMutableArray *local = [NSMutableArray array];
                NSUInteger window = 0;
                // A busy Notification Center can time out on menu attributes
                // even when its windows and call controls are available.
                NSArray *windows = attributes(root, @[(__bridge NSString *)kAXWindowsAttribute]);
                if ([windows[0] isKindOfClass:NSArray.class]) {
                    for (id item in windows[0]) {
                        if (atomic_load(&visited) >= AXBudget) break;
                        walkAX((__bridge AXUIElementRef)item, pid, bundle, ++window, 0, NO, local, seen, keys);
                    }
                }
                // Some banners are direct application children. Ignore the
                // ordinary menu bar but retain menu extras when available.
                NSArray *groups = attributes(root, @[(__bridge NSString *)kAXExtrasMenuBarAttribute,
                    (__bridge NSString *)kAXChildrenAttribute, (__bridge NSString *)kAXMenuBarAttribute]);
                CFRelease(root);
                if (groups) {
                    [seen addObject:groups[2]];
                    for (NSUInteger i = 0; i < 2; i++) {
                        id group = groups[i];
                        for (id item in [group isKindOfClass:NSArray.class] ? group : @[group]) {
                            if (atomic_load(&visited) >= AXBudget) break;
                            walkAX((__bridge AXUIElementRef)item, pid, bundle, ++window, 0, NO, local, seen, keys);
                        }
                    }
                }
                @synchronized (rows) { [rows addObjectsFromArray:local]; }
            }
        });
        snapshotTime = nowMs();
        NSData *data = [NSJSONSerialization dataWithJSONObject:rows options:0 error:NULL];
        return data ? t3pa_buf_alloc_bytes(data.bytes, data.length, 1) : 0;
    }
}

int32_t t3pa_sys_continuity_press(uint64_t idx) {
    @autoreleasepool {
        NSArray *saved = buttons[@(idx)];
        t3pa_sys_continuity_clear();
        if (!saved || !AXIsProcessTrusted() || nowMs()-snapshotTime > 1000) return 0;
        AXUIElementRef node = (__bridge AXUIElementRef)saved[0];
        NSArray *current = attributes(node, buttonKeys());
        if (!current || !enabledButton(current) || ![identity(current) isEqual:saved[1]]) return 0;
        return AXUIElementPerformAction(node, kAXPressAction) == kAXErrorSuccess;
    }
}

int32_t t3pa_sys_continuity_dial(const uint8_t *digits, uint64_t len) {
    @autoreleasepool {
        if (!digits || len < 7 || len > 15 || !AXIsProcessTrusted() ||
            ![NSFileManager.defaultManager fileExistsAtPath:phonePath]) return 0;
        for (uint64_t i = 0; i < len; ++i) if (digits[i] < '0' || digits[i] > '9') return 0;
        NSURL *url = [NSURL URLWithString:[@"tel://" stringByAppendingString:t3pa_nsstring(digits, len)]];
        NSWorkspaceOpenConfiguration *cfg = NSWorkspaceOpenConfiguration.configuration;
        cfg.activates = NO;
        cfg.hides = NO;
        __block BOOL ok = NO;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [NSWorkspace.sharedWorkspace openURLs:@[url] withApplicationAtURL:[NSURL fileURLWithPath:phonePath]
            configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *error) {
                ok = !error && [app.bundleIdentifier isEqual:@"com.apple.mobilephone"];
                dispatch_semaphore_signal(done);
            }];
        int64_t deadline = nowMs()+5000;
        while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW)) {
            if (nowMs() >= deadline) return 0;
            pump();
        }
        return ok;
    }
}

// Called after the idle/banner checks and immediately before dialing.
// 0 = listen/keypad only, 1 = speech ready, -1 = installed route failed.
int32_t t3pa_sys_continuity_route(void) {
    if (!continuity) return -1;
    AudioDeviceID id = t3paBridgeDevice();
    if (!id) {
        speakerOptIn = [NSProcessInfo.processInfo.environment[@"T3_PHONE_ALLOW_SPEAKER_TTS"] isEqual:@"1"];
        return speakerOptIn;
    }
    if (!bridgeOpen(id) || !t3paAcquireInput(id)) {
        bridgeClose();
        return -1;
    }
    bridgeDevice = id;
    return 1;
}

int32_t t3pa_sys_continuity_speech_ready(void) {
    return continuity && (bridgeDevice ? t3paInputMatches(bridgeDevice) : speakerOptIn);
}

void t3pa_sys_tts_stop(void) {
    if (bridgeDevice) bridgeStop();
    [synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    synth = nil;
    suppressUntil = nowMs() + 180;
    if (!tap) discardAudio();
}

void t3pa_sys_stt_stop(void) {
    @autoreleasepool {
        ++generation;
        t3pa_sys_tts_stop();
        bridgeClose();
        t3paReleaseInput();
        bridgeDevice = kAudioObjectUnknown;
        continuity = speakerOptIn = tapRequired = NO;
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
        memset_s(ring.data, sizeof(ring.data), 0, sizeof(ring.data));
    }
}

// 1 = gateway with authorized mic fallback, 2 = RTP, 3 = Continuity tap, 4 = explicit Continuity mic.
int32_t t3pa_sys_stt_start(int32_t onDevice) {
    @autoreleasepool {
        if (!onDevice || [SFSpeechRecognizer authorizationStatus] != SFSpeechRecognizerAuthorizationStatusAuthorized) return 0;
        recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
        recognizer.queue = NSOperationQueue.mainQueue;
        if (!recognizer.isAvailable || !recognizer.supportsOnDeviceRecognition) {
            recognizer = nil;
            return 0;
        }
        // Warm the actual recognizer with public, non-played speech before
        // opening the audio device or initiating an outbound call.
        if (probe(recognizer, 0) < 0) { recognizer = nil; return 0; }
        discardAudio();
        ring.overflow_drops = 0;
        failed = NO;
        transcript = @"";
        tapRequired = onDevice == 3;
        continuity = tapRequired || onDevice == 4;
        if (onDevice == 2) {
            format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:8000 channels:1];
            recognize();
            if (!format || failed) { t3pa_sys_stt_stop(); return 0; }
            return 1;
        }
        BOOL ok = NO;
        if (![[NSProcessInfo.processInfo.environment objectForKey:@"T3_PHONE_AUDIO_MODE"] isEqual:@"mic"]) {
            if (@available(macOS 14.2, *)) ok = startTap();
        }
        if (!ok) {
            endTap();
            if (tapRequired || !startMic()) {
                t3pa_sys_stt_stop();
                return 0;
            }
        }
        recognize();
        if (failed) { t3pa_sys_stt_stop(); return 0; }
        return 1;
    }
}

void t3pa_sys_stt_reset_text(void) {
    @autoreleasepool {
        transcript = @"";
        discardAudio();
        if (recognizer) recognize();
    }
}

int32_t t3pa_sys_audio_source(void) { return tap ? 1 : engine ? 2 : 0; }

// Deliver 10 ms to Speech as soon as available. Keep four blocks for DSP.
int32_t t3pa_sys_frame(uint8_t *dst, uint64_t len) {
    static int16_t analysis[320];
    @autoreleasepool {
        pump();
        if (!format || len < sizeof(analysis) || failed) return -1;
        // A silent stream is healthy. Change routes only on an explicit
        // HAL device-liveness error, never on an energy or elapsed threshold.
        if (tap && nowMs() >= nextTapCheck) {
            nextTapCheck = nowMs() + 1000;
            UInt32 alive = 0;
            BOOL known = property(aggregate, kAudioDevicePropertyDeviceIsAlive, &alive, sizeof(alive));
            if (tapRequired && (!known || !alive)) return -1;
            // A banner can precede the call renderer registering with HAL.
            if (tapRequired && !t3pa_sys_refresh_tap()) return -1;
            if (known && !alive) {
                endTap();
                discardAudio();
                if (!startMic()) return -1;
                recognize();
                return 0;
            }
        }
        if (rollover) recognize();
        while (analysisFrames < 4) {
            unsigned n = (unsigned)llround(format.sampleRate / 100);
            AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:n];
            if (!buf) return -1;
            buf.frameLength = n;
            float *p = buf.floatChannelData[0];
            if (!drain(&ring, p, n)) return 0;
            if (tap || (!synth && nowMs() >= suppressUntil)) [request appendAudioPCMBuffer:buf];
            for (unsigned i = 0; i < 80; ++i) {
                unsigned a = i*n/80, b = (i+1)*n/80;
                float sum = 0;
                for (unsigned j = a; j < b; ++j) sum += p[j];
                analysis[analysisFrames*80+i] = (int16_t)(fminf(1, fmaxf(-1, sum/(b-a))) * 32767);
            }
            ++analysisFrames;
        }
        memcpy(dst, analysis, sizeof(analysis));
        analysisFrames = 0;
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
        if (!text.length || synth || (continuity && !t3pa_sys_continuity_speech_ready())) return 0;
        synth = [AVSpeechSynthesizer new];
        AVSpeechUtterance *utt = [AVSpeechUtterance speechUtteranceWithString:text];
        utt.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
        utt.rate = 0.48f;
        if (bridgeDevice) return bridgeSpeak(synth, utt);
        [synth speakUtterance:utt];
        return synth != nil;
    }
}

int32_t t3pa_sys_tts_busy(void) {
    @autoreleasepool {
        pump();
        if (!synth) return 0;
        if (bridgeDevice) {
            int busy = bridgeBusy();
            if (busy <= 0) t3pa_sys_tts_stop();
            return busy;
        }
        if (synth.speaking) return 1;
        t3pa_sys_tts_stop();
        return 0;
    }
}

int32_t t3pa_sys_tts_speak(const uint8_t *ptr, uint64_t len, int64_t maxWait) {
    @autoreleasepool {
        if (!t3pa_sys_tts_begin(ptr, len)) return 0;
        int64_t deadline = nowMs() + maxWait;
        int busy;
        while ((busy = t3pa_sys_tts_busy()) > 0) {
            if (nowMs() >= deadline) { t3pa_sys_tts_stop(); return 0; }
        }
        return busy == 0;
    }
}
int32_t t3pa_sys_play_pcm_i16(const uint8_t *pcm_bytes, uint64_t byte_len, int32_t sample_rate) {
    @autoreleasepool {
        if (!pcm_bytes || byte_len < 2 || sample_rate <= 0) return 0;
        if (continuity && (!t3pa_sys_continuity_speech_ready() || synth)) return 0;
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
        if (bridgeDevice) {
            BOOL ok = bridgePCM(buf);
            memset_s(dst, frames * sizeof(float), 0, frames * sizeof(float));
            int64_t deadline = nowMs() + 1500 + (int64_t)frames * 1000 / sample_rate;
            while (ok && bridgeBusy() > 0 && nowMs() < deadline) pump();
            ok &= bridgeBusy() == 0;
            bridgeStop();
            return ok;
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
        discardAudio();
        suppressUntil = nowMs() + 180;
        return !timedOut;
    }
}

// ============================================================================
// Zero-Leak Secret Vault (macOS Keychain + 0600 File, memset_s wipe)
// ============================================================================

// No shell, inherited environment, temporary files or diagnostic output.
// Keep the input below pipe capacity and bound both output and child lifetime.
static uint64_t runPrivate(char *argv[], const uint8_t *input, size_t len, BOOL keychain) {
    if (len > 4096) return 0;
    int in[2], out[2];
    if (pipe(in)) return 0;
    if (pipe(out)) { close(in[0]); close(in[1]); return 0; }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    pid_t pid = -1;
    char *env[] = {"PATH=/usr/bin:/bin", NULL};
    int64_t deadline = nowMs() + 2500;
    if (!posix_spawn_file_actions_init(&actions)) {
        if (!posix_spawnattr_init(&attr)) {
            if (!posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP) &&
                !posix_spawnattr_setpgroup(&attr, 0) &&
                !posix_spawn_file_actions_adddup2(&actions, in[0], STDIN_FILENO) &&
                !posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO) &&
                !posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) &&
                posix_spawn(&pid, argv[0], &actions, &attr, argv, env)) pid = -1;
            posix_spawnattr_destroy(&attr);
        }
        posix_spawn_file_actions_destroy(&actions);
    }
    close(in[0]);
    close(out[1]);
    BOOL valid = pid > 0 && (!len || write(in[1], input, len) == (ssize_t)len);
    close(in[1]);
    uint8_t buf[65538];
    size_t used = 0, limit = keychain ? sizeof(buf) : 4097;
    BOOL eof = NO;
    while (valid && used < limit) {
        int64_t remaining = deadline - nowMs();
        struct pollfd fd = {out[0], POLLIN, 0};
        if (remaining <= 0 || poll(&fd, 1, (int)remaining) <= 0) break;
        ssize_t n = read(out[0], buf+used, limit-used);
        if (!n) { eof = YES; break; }
        if (n < 0) break;
        used += n;
    }
    close(out[0]);
    int status = 0;
    BOOL done = NO;
    if (pid > 0) {
        while (eof && nowMs() < deadline) {
            pid_t rc = waitpid(pid, &status, WNOHANG);
            if (rc == pid) { done = YES; break; }
            if (rc < 0 && errno != EINTR) break;
            usleep(1000);
        }
        if (!done) {
            kill(-pid, SIGKILL);
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        }
    }
    if (used && buf[used-1] == '\n') --used;
    uint64_t result = done && WIFEXITED(status) && !WEXITSTATUS(status) && used && used <= 65536
        ? t3pa_buf_alloc_bytes(buf, used, 1) : 0;
    memset_s(buf, sizeof(buf), 0, sizeof(buf));
    return result;
}

uint64_t t3pa_sys_hook(const uint8_t *path, uint64_t n, const uint8_t *input, uint64_t len) {
    @autoreleasepool {
        if (!n || path[0] != '/' || memchr(path, 0, n)) return 0;
        NSString *cmd = t3pa_nsstring(path, n);
        char *argv[] = {(char *)cmd.fileSystemRepresentation, NULL};
        return runPrivate(argv, input, len, NO);
    }
}

uint64_t t3pa_sys_secret_read_keychain(
    const uint8_t *svc_ptr, uint64_t svc_len,
    const uint8_t *acct_ptr, uint64_t acct_len
) {
    @autoreleasepool {
        NSString *svc = t3pa_nsstring(svc_ptr, svc_len);
        NSString *acct = t3pa_nsstring(acct_ptr, acct_len);
        if (!svc.length || !acct.length || memchr(svc_ptr, 0, svc_len) || memchr(acct_ptr, 0, acct_len)) return 0;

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
        if (st == errSecAuthFailed || st == errSecInteractionNotAllowed || st == errSecItemNotFound) {
            char *argv[] = {"/usr/bin/security", "find-generic-password", "-s", (char *)svc.UTF8String,
                "-a", (char *)acct.UTF8String, "-w", NULL};
            return runPrivate(argv, NULL, 0, YES);
        }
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

extern int64_t t3pa_analyze(const float *pcm, intptr_t count, double rate, bool warm);

static NSMutableData *render(NSString *text, double *sampleRate) {
    AVSpeechSynthesizer *renderer = [AVSpeechSynthesizer new];
    AVSpeechUtterance *line = [AVSpeechUtterance speechUtteranceWithString:text];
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
        if (nowMs() > deadline) return nil;
        pump();
    }
    if (rate < 8000 || !samples.length) return nil;
    *sampleRate = rate;
    return samples;
}

// One writer (AVSpeechSynthesizer) and one 20 ms RTP consumer. Retain
// fractional resampling phase across chunks, including at 22.05 kHz.
#define TTS_FRAME 160
#define TTS_CAPACITY (TTS_FRAME * 500)
static struct {
    pthread_mutex_t lock;
    pthread_cond_t space;
    uint64_t epoch, head, tail;
    double phase, sum;
    unsigned count;
    BOOL active, done, error;
    int64_t lastProgress;
    int16_t pcm[TTS_CAPACITY];
} speech = { .lock = PTHREAD_MUTEX_INITIALIZER, .space = PTHREAD_COND_INITIALIZER };
static AVSpeechSynthesizer *writer;

void t3pa_sys_tts_stream_stop(void) {
    @autoreleasepool {
        pthread_mutex_lock(&speech.lock);
        ++speech.epoch;
        speech.active = NO;
        speech.head = speech.tail = speech.count = 0;
        speech.phase = speech.sum = 0;
        memset_s(speech.pcm, sizeof(speech.pcm), 0, sizeof(speech.pcm));
        pthread_cond_broadcast(&speech.space);
        pthread_mutex_unlock(&speech.lock);
        // Never hold the ring lock across AVFoundation calls. A late
        // callback from this utterance cannot write into its successor.
        [writer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        writer = nil;
    }
}

static void appendSpeech(AVAudioPCMBuffer *b, uint64_t epoch) {
    const float *p = b.floatChannelData ? b.floatChannelData[0] : NULL;
    double rate = b.format.sampleRate;
    unsigned n = b.frameLength;
    BOOL valid = p && b.format.channelCount == 1 && rate >= 8000;
    pthread_mutex_lock(&speech.lock);
    if (speech.epoch == epoch && !speech.done && !speech.error) {
        if (!n) {
            speech.done = YES;
            speech.error = !speech.head;
        } else if (!valid) {
            speech.error = YES;
        } else {
            for (unsigned i = 0; i < n; ++i) {
                // Backpressure only the producer. The RTP clock never
                // waits for synthesis, even when the ring runs dry.
                while (speech.head - speech.tail == TTS_CAPACITY && speech.epoch == epoch) {
                    if (pthread_main_np()) { speech.error = YES; break; }
                    pthread_cond_wait(&speech.space, &speech.lock);
                }
                if (speech.epoch != epoch || speech.error) break;
                speech.sum += p[i];
                ++speech.count;
                speech.phase += 8000;
                if (speech.phase < rate) continue;
                speech.phase -= rate;
                double sample = speech.sum / speech.count;
                speech.pcm[speech.head++ % TTS_CAPACITY] = (int16_t)(fmin(1, fmax(-1, sample)) * 32767);
                speech.sum = 0;
                speech.count = 0;
            }
        }
    }
    pthread_mutex_unlock(&speech.lock);
}

int32_t t3pa_sys_tts_stream_start(const uint8_t *ptr, uint64_t len) {
    @autoreleasepool {
        NSString *text = t3pa_nsstring(ptr, len);
        if (!text.length || writer) return 0;
        writer = [AVSpeechSynthesizer new];
        if (!writer) return 0;
        AVSpeechUtterance *line = [AVSpeechUtterance speechUtteranceWithString:text];
        line.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
        pthread_mutex_lock(&speech.lock);
        uint64_t epoch = ++speech.epoch;
        speech.active = YES;
        speech.done = speech.error = NO;
        speech.lastProgress = nowMs();
        pthread_mutex_unlock(&speech.lock);
        [writer writeUtterance:line toBufferCallback:^(AVAudioBuffer *audio) {
            appendSpeech((AVAudioPCMBuffer *)audio, epoch);
        }];
        return 1;
    }
}

// 320 bytes, 0 while priming, -1 for EOF, -2 for failure. The final
// short frame alone is padded. Never expose a partial frame on underrun.
int32_t t3pa_sys_tts_stream_pop(uint8_t *dst, uint64_t len) {
    @autoreleasepool {
        if (!dst || len != TTS_FRAME * sizeof(int16_t)) return -2;
        pump();
        int64_t now = nowMs();
        int32_t result = 0;
        pthread_mutex_lock(&speech.lock);
        size_t available = speech.head - speech.tail;
        if (speech.error || !speech.active) result = -2;
        else if (!available && speech.done) result = -1;
        else if (available >= TTS_FRAME || speech.done) {
            // Both capacity and all non-final reads are frame aligned.
            size_t count = MIN(available, TTS_FRAME);
            int16_t *src = speech.pcm + speech.tail % TTS_CAPACITY;
            size_t bytes = count * sizeof(*src);
            memcpy(dst, src, bytes);
            memset(dst + bytes, 0, len - bytes);
            memset_s(src, bytes, 0, bytes);
            speech.tail += count;
            speech.lastProgress = now;
            pthread_cond_signal(&speech.space);
            result = (int32_t)len;
        } else if (now - speech.lastProgress > 6000) result = -2;
        pthread_mutex_unlock(&speech.lock);
        return result;
    }
}

// Test the actual callback and consumer without depending on selected
// system voices. Split a frame across chunks and across the ring boundary.
int32_t t3pa_sys_tts_stream_test(void) {
    @autoreleasepool {
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:22050 channels:1];
        AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:441];
        if (!b || writer) return 0;
        b.frameLength = 441;
        for (unsigned i = 0; i < 441; ++i) b.floatChannelData[0][i] = 0.5f;
        pthread_mutex_lock(&speech.lock);
        uint64_t epoch = ++speech.epoch;
        speech.head = speech.tail = TTS_CAPACITY - TTS_FRAME;
        speech.active = YES;
        speech.error = speech.done = NO;
        speech.lastProgress = nowMs();
        pthread_mutex_unlock(&speech.lock);
        int16_t frame[TTS_FRAME];
        b.frameLength = 220;
        appendSpeech(b, epoch);
        BOOL ok = t3pa_sys_tts_stream_pop((uint8_t *)frame, sizeof(frame)) == 0;
        b.frameLength = 224;
        appendSpeech(b, epoch);
        ok &= t3pa_sys_tts_stream_pop((uint8_t *)frame, sizeof(frame)) == sizeof(frame);
        for (unsigned i = 0; i < TTS_FRAME; ++i) ok &= frame[i] == 16383;
        b.frameLength = 0;
        appendSpeech(b, epoch);
        ok &= t3pa_sys_tts_stream_pop((uint8_t *)frame, sizeof(frame)) == sizeof(frame);
        ok &= frame[0] == 16383;
        for (unsigned i = 1; i < TTS_FRAME; ++i) ok &= !frame[i];
        ok &= t3pa_sys_tts_stream_pop((uint8_t *)frame, sizeof(frame)) == -1;
        pthread_mutex_lock(&speech.lock);
        speech.done = NO;
        pthread_mutex_unlock(&speech.lock);
        b.frameLength = 441;
        appendSpeech(b, epoch);
        t3pa_sys_tts_stream_stop();
        appendSpeech(b, epoch);
        pthread_mutex_lock(&speech.lock);
        ok &= !speech.head && !speech.tail && !speech.count && !speech.phase && !speech.sum;
        for (unsigned i = 0; i < TTS_CAPACITY; ++i) ok &= !speech.pcm[i];
        pthread_mutex_unlock(&speech.lock);
        return ok;
    }
}

int32_t t3pa_sys_rtp_input(const uint8_t *ptr, uint64_t len) {
    @autoreleasepool {
        pump();
        if (!format || format.sampleRate != 8000 || failed || len != 320) return 0;
        if (rollover) recognize();
        AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:160];
        if (!b) return 0;
        b.frameLength = 160;
        for (unsigned i = 0; i < 160; ++i) {
            int16_t sample;
            memcpy(&sample, ptr+2*i, 2);
            b.floatChannelData[0][i] = sample/32768.0f;
        }
        [request appendAudioPCMBuffer:b];
        return 1;
    }
}

static int64_t probe(SFSpeechRecognizer *rec, int mode) {
    @autoreleasepool {
        double rate = 0;
        NSData *samples = render(@"Please press one for English.", &rate);
        if (!samples) return -1;
        if (mode == 2 || mode == 3) return t3pa_analyze(samples.bytes, samples.length/sizeof(float), rate, mode == 3);
        SFSpeechAudioBufferRecognitionRequest *req = newRequest();
        if (mode == 1) req.taskHint = SFSpeechRecognitionTaskHintDictation;
        if (mode == 4) req.taskHint = SFSpeechRecognitionTaskHintConfirmation;
        __block int64_t first = 0;
        SFSpeechRecognitionTask *probe = [rec recognitionTaskWithRequest:req resultHandler:^(SFSpeechRecognitionResult *r, NSError *error) {
            if (!first && !r.isFinal && r.bestTranscription.formattedString.length) first = nowMs();
            if (!first && error) first = -1;
        }];
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:1];
        const float *p = samples.bytes;
        unsigned count = (unsigned)(samples.length/sizeof(float));
        int64_t base = nowMs(), onset = 0;
        unsigned i = 0;
        while (i < count && !first) {
            unsigned n = MIN(count-i, (unsigned)(rate/100));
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

int64_t t3pa_sys_speech_probe(int32_t mode) {
    @autoreleasepool {
        static SFSpeechRecognizer *rec;
        if ([SFSpeechRecognizer authorizationStatus] != SFSpeechRecognizerAuthorizationStatusAuthorized) return -1;
        if (!rec) {
            rec = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
            rec.queue = NSOperationQueue.mainQueue;
        }
        if (!rec.isAvailable || !rec.supportsOnDeviceRecognition) return -1;
        return probe(rec, mode);
    }
}
