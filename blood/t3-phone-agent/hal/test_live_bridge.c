// Opt-in test against coreaudiod. Compile as Objective-C for the production
// AVFoundation writers. Never select a default device or open a physical mic.
#import "../c/bridge_output.h"
#import "../c/input_route.h"
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>

__attribute__((used, section("__TEXT,__info_plist")))
static const char usageInfo[] =
    "<plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>org.t3-phone.test-live-bridge</string>"
    "<key>NSMicrophoneUsageDescription</key><string>Verify the virtual microphone loopback.</string>"
    "</dict></plist>";

enum { Rate = 48000, Limit = 15 * Rate, Window = Rate / 25 };
static float samples[Limit];
static atomic_uint frames;

static OSStatus capture(AudioDeviceID device, const AudioTimeStamp *now, const AudioBufferList *in,
                        const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime,
                        void *context) {
    if (!in || in->mNumberBuffers != 1 || !in->mBuffers[0].mData || in->mBuffers[0].mNumberChannels != 1)
        return noErr;
    unsigned start = atomic_load(&frames);
    unsigned n = MIN(Limit - start, in->mBuffers[0].mDataByteSize / sizeof(float));
    memcpy(samples + start, in->mBuffers[0].mData, n * sizeof(float));
    atomic_store(&frames, start + n);
    return noErr;
}

static void pump(double seconds) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static bool finish(void) {
    double deadline = NSProcessInfo.processInfo.systemUptime + 6;
    while (bridgeBusy() > 0 && NSProcessInfo.processInfo.systemUptime < deadline) pump(0.01);
    if (bridgeBusy() != 0) {
        fprintf(stderr, "bridge playback failed or timed out (busy=%d)\n", bridgeBusy());
        return false;
    }
    pump(0.25); // Allow the last output buffer to reach the input client.
    return atomic_load(&frames) < Limit;
}

static double rms(unsigned start, unsigned count) {
    double sum = 0;
    for (unsigned i = start; i < start + count; ++i) sum += samples[i] * samples[i];
    return sqrt(sum / count);
}

static bool tone(void) {
    // Span multiple wraps of the driver's 32768-frame ring. Check a full
    // second inside the tone, excluding startup latency and converter edges.
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:24000 channels:1];
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:30000];
    buf.frameLength = buf.frameCapacity;
    for (unsigned i = 0; i < buf.frameLength; ++i)
        buf.floatChannelData[0][i] = 0.5 * sin(2 * M_PI * 1000 * i / fmt.sampleRate);
    if (!bridgePCM(buf) || !finish()) return false;
    unsigned start = 0, end = atomic_load(&frames);
    while (start < end && fabs(samples[start]) < 0.01) ++start;
    start += Rate / 10;
    if (start + Rate > end) {
        fprintf(stderr, "missing tone or short input (%u frames, RMS %.6f)\n", end, end ? rms(0, end) : 0);
        return false;
    }
    double level = rms(start, Rate), re = 0, im = 0;
    unsigned crossings = 0;
    for (unsigned i = 0; i < Rate; ++i) {
        double x = samples[start + i], phase = 2 * M_PI * 1000 * i / Rate;
        re += x * cos(phase);
        im += x * sin(phase);
        if (samples[start + i - 1] <= 0 && x > 0) ++crossings;
    }
    double fraction = 2 * (re * re + im * im) / (Rate * level * Rate * level);
    printf("tone: RMS %.6f, %u Hz, %.4f%% power at 1000 Hz\n", level, crossings, 100 * fraction);
    return level > 0.10 && crossings >= 999 && crossings <= 1001 && fraction > 0.98;
}

static bool speech(void) {
    AVSpeechSynthesizer * __attribute__((objc_precise_lifetime)) synth = [AVSpeechSynthesizer new];
    AVSpeechUtterance *line = [AVSpeechUtterance speechUtteranceWithString:@"Please check the appointment time."];
    line.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
    line.rate = 0.48f;
    unsigned start = atomic_load(&frames);
    if (start < Window || rms(start - Window, Window) > 0.001) {
        fprintf(stderr, "Expected silence between tone and speech.\n");
        return false;
    }
    if (!bridgeSpeak(synth, line) || !finish()) return false;
    unsigned end = atomic_load(&frames), active = 0;
    double peak = 0;
    for (unsigned i = start; i + Window <= end; i += Window) {
        double level = rms(i, Window);
        peak = fmax(peak, level);
        if (level > 0.01) ++active;
    }
    printf("speech: peak 40 ms RMS %.6f, %u ms active\n", peak, active * 40);
    return peak > 0.10 && active >= 10;
}

int main(void) {
    @autoreleasepool {
        AudioDeviceID dev = t3paBridgeDevice();
        UInt32 running = 0, size = sizeof(running);
        AudioObjectPropertyAddress addr = { kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, 0 };
        if (!dev || AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &running) || running) {
            fprintf(stderr, "An installed, idle T3 Phone Agent Bridge is required.\n");
            return 1;
        }
        // CoreAudio can return successful IO with all-zero input when the
        // launching process lacks microphone permission.
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) {
            fprintf(stderr, "Run from a terminal with microphone access for virtual input.\n");
            return 1;
        }
        AudioStreamBasicDescription fmt;
        size = sizeof(fmt);
        addr = (AudioObjectPropertyAddress){ kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput, 0 };
        if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &fmt) || fmt.mSampleRate != Rate ||
            fmt.mChannelsPerFrame != 1 || fmt.mBytesPerFrame != sizeof(float) ||
            fmt.mFormatID != kAudioFormatLinearPCM || !(fmt.mFormatFlags & kAudioFormatFlagIsFloat)) {
            fprintf(stderr, "Expected mono Float32 virtual input at 48000 Hz.\n");
            return 1;
        }
        if (!bridgeOpen(dev)) { fprintf(stderr, "bridgeOpen failed\n"); return 1; }
        AudioDeviceIOProcID input = NULL;
        OSStatus err = AudioDeviceCreateIOProcID(dev, capture, NULL, &input);
        if (!err) {
            AudioHardwareIOProcStreamUsage usage = { .mIOProc = input, .mNumberStreams = 1, .mStreamIsOn = {0} };
            addr.mSelector = kAudioDevicePropertyIOProcStreamUsage;
            addr.mScope = kAudioObjectPropertyScopeOutput;
            err = AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(usage), &usage);
        }
        if (!err) err = AudioDeviceStart(dev, input);
        bool ok = false;
        if (!err) {
            pump(0.25);
            ok = tone() && speech();
            AudioDeviceStop(dev, input);
        } else fprintf(stderr, "input IOProc failed (%d)\n", (int)err);
        if (input) AudioDeviceDestroyIOProcID(dev, input);
        bridgeClose();
        memset_s(samples, sizeof(samples), 0, sizeof(samples));
        puts(ok ? "ok: live virtual microphone loopback" : "FAILED: live virtual microphone loopback");
        return ok ? 0 : 1;
    }
}
