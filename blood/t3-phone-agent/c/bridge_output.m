// The agent's output queue is separate from the audio-server loopback.
// A single utterance is bounded by the live loop's 15 second deadline.
#import "bridge_output.h"
#include <os/lock.h>
#include <stdatomic.h>

enum { Rate = 48000, MaxFrames = Rate * 16 };
static struct {
    os_unfair_lock producer, consumer;
    uint64_t epoch;
    atomic_uint published, consumed;
    atomic_bool ended, error;
    float pcm[MaxFrames];
} queue;
static AudioDeviceIOProcID io;
static AudioDeviceID device;

// No allocation, blocking, Objective-C or format conversion on the IO thread.
// Only cancellation takes the consumer lock. During a wipe, emit silence.
static OSStatus output(AudioDeviceID id, const AudioTimeStamp *now, const AudioBufferList *input,
                       const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime,
                       void *context) {
    if (!out) return noErr;
    for (UInt32 i = 0; i < out->mNumberBuffers; ++i) {
        AudioBuffer b = out->mBuffers[i];
        if (b.mData) memset(b.mData, 0, b.mDataByteSize);
    }
    if (out->mNumberBuffers != 1 || !out->mBuffers[0].mData || out->mBuffers[0].mNumberChannels != 1 ||
        !os_unfair_lock_trylock(&queue.consumer)) return noErr;
    unsigned start = atomic_load(&queue.consumed);
    unsigned count = atomic_load(&queue.published) - start;
    count = MIN(count, out->mBuffers[0].mDataByteSize / sizeof(float));
    if (count) {
        float *src = queue.pcm + start;
        size_t bytes = count * sizeof(float);
        memcpy(out->mBuffers[0].mData, src, bytes);
        memset_s(src, bytes, 0, bytes);
        atomic_store(&queue.consumed, start + count);
    }
    os_unfair_lock_unlock(&queue.consumer);
    return noErr;
}

BOOL bridgeOpen(AudioDeviceID id) {
    if (io || !id) return NO;
    AudioObjectPropertyAddress address = { kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput, 0 };
    AudioStreamBasicDescription fmt;
    UInt32 size = sizeof(fmt);
    if (AudioObjectGetPropertyData(id, &address, 0, NULL, &size, &fmt) ||
        fmt.mSampleRate != Rate || fmt.mChannelsPerFrame != 1 || fmt.mBytesPerFrame != sizeof(float) ||
        fmt.mFormatID != kAudioFormatLinearPCM || !(fmt.mFormatFlags & kAudioFormatFlagIsFloat)) return NO;
    if (AudioDeviceCreateIOProcID(id, output, NULL, &io)) return NO;
    device = id;
    // This IOProc only writes. The call service owns the microphone side.
    AudioHardwareIOProcStreamUsage usage = { .mIOProc = io, .mNumberStreams = 1, .mStreamIsOn = {0} };
    address.mSelector = kAudioDevicePropertyIOProcStreamUsage;
    address.mScope = kAudioObjectPropertyScopeInput;
    if (!AudioObjectSetPropertyData(id, &address, 0, NULL, sizeof(usage), &usage) &&
        AudioDeviceStart(device, io) == noErr) return YES;
    bridgeClose();
    return NO;
}

void bridgeStop(void) {
    os_unfair_lock_lock(&queue.producer);
    os_unfair_lock_lock(&queue.consumer);
    ++queue.epoch;
    atomic_store(&queue.published, 0);
    atomic_store(&queue.consumed, 0);
    atomic_store(&queue.ended, true);
    atomic_store(&queue.error, false);
    memset_s(queue.pcm, sizeof(queue.pcm), 0, sizeof(queue.pcm));
    os_unfair_lock_unlock(&queue.consumer);
    os_unfair_lock_unlock(&queue.producer);
}

void bridgeClose(void) {
    if (!io) return;
    bridgeStop();
    AudioDeviceStop(device, io);
    AudioDeviceDestroyIOProcID(device, io);
    device = kAudioObjectUnknown;
    io = NULL;
}

int bridgeBusy(void) {
    if (!atomic_load(&queue.ended)) return 1;
    if (atomic_load(&queue.error)) return -1;
    return atomic_load(&queue.published) != atomic_load(&queue.consumed);
}

static uint64_t begin(void) {
    bridgeStop();
    atomic_store(&queue.ended, false);
    return queue.epoch;
}

// Cancellation invalidates callbacks already inside AVAudioConverter as well
// as callbacks that arrive after stopSpeakingAtBoundary.
static BOOL publish(uint64_t epoch, const float *pcm, unsigned n, BOOL end, BOOL error) {
    os_unfair_lock_lock(&queue.producer);
    BOOL current = epoch == queue.epoch && !atomic_load(&queue.ended);
    if (current) {
        unsigned offset = atomic_load(&queue.published);
        error |= n > MaxFrames - offset || (end && !offset && !n);
        if (error) atomic_store(&queue.error, true);
        else if (n) {
            memcpy(queue.pcm + offset, pcm, n * sizeof(float));
            atomic_store(&queue.published, offset + n);
        }
        if (end || error) atomic_store(&queue.ended, true);
    }
    os_unfair_lock_unlock(&queue.producer);
    return current && !error;
}

static AVAudioConverter *converter(AVAudioFormat *source) {
    AVAudioFormat *target = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:Rate channels:1];
    return [[AVAudioConverter alloc] initFromFormat:source toFormat:target];
}

// One converter per utterance preserves the filter state and fractional
// phase across synthesis callbacks. Flush the tail only at end of stream.
static BOOL convert(AVAudioConverter *src, AVAudioPCMBuffer *buffer, uint64_t epoch) {
    AVAudioPCMBuffer *chunk = src ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:src.outputFormat frameCapacity:2048] : nil;
    if (!chunk) return publish(epoch, NULL, 0, YES, YES);
    __block BOOL supplied = NO;
    for (;;) {
        chunk.frameLength = 0;
        AVAudioConverterOutputStatus status = [src convertToBuffer:chunk error:NULL
            withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount requested, AVAudioConverterInputStatus *state) {
                if (buffer && !supplied) {
                    supplied = YES;
                    *state = AVAudioConverterInputStatus_HaveData;
                    return buffer;
                }
                *state = buffer ? AVAudioConverterInputStatus_NoDataNow : AVAudioConverterInputStatus_EndOfStream;
                return nil;
            }];
        BOOL end = status == AVAudioConverterOutputStatus_EndOfStream;
        BOOL error = status == AVAudioConverterOutputStatus_Error ||
            (!chunk.frameLength && status == AVAudioConverterOutputStatus_HaveData);
        float *p = chunk.floatChannelData[0];
        BOOL ok = publish(epoch, p, chunk.frameLength, end, error);
        size_t bytes = chunk.frameLength * sizeof(float);
        if (bytes) memset_s(p, bytes, 0, bytes);
        if (!ok || end || status == AVAudioConverterOutputStatus_InputRanDry) return ok;
    }
}

BOOL bridgeSpeak(AVSpeechSynthesizer *synth, AVSpeechUtterance *utterance) {
    uint64_t epoch = begin();
    __block AVAudioConverter *src = nil;
    [synth writeUtterance:utterance toBufferCallback:^(AVAudioBuffer *audio) {
        @autoreleasepool {
            AVAudioPCMBuffer *pcm = (AVAudioPCMBuffer *)audio;
            if (!src && pcm.frameLength) src = converter(pcm.format);
            convert(src, pcm.frameLength ? pcm : nil, epoch);
        }
    }];
    return synth != nil;
}

BOOL bridgePCM(AVAudioPCMBuffer *pcm) {
    uint64_t epoch = begin();
    AVAudioConverter *src = converter(pcm.format);
    return convert(src, pcm, epoch) && convert(src, nil, epoch);
}

// Drive the actual converter and output callback without a device or speakers.
int32_t t3pa_sys_bridge_output_test(void) {
    @autoreleasepool {
        if (io) return 0;
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:22050 channels:1];
        AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:441];
        b.frameLength = 441;
        for (unsigned i = 0; i < 441; ++i) b.floatChannelData[0][i] = 0.5f;
        AVAudioConverter *src = converter(fmt);
        uint64_t epoch = begin();
        BOOL ok = convert(src, b, epoch) && convert(src, b, epoch) && convert(src, nil, epoch);
        float frames[2048];
        AudioBufferList out = {1, {{1, sizeof(frames), frames}}};
        output(0, NULL, NULL, NULL, &out, NULL, NULL);
        ok &= bridgeBusy() == 0 && atomic_load(&queue.consumed) == 1920;
        for (unsigned i = 128; i < 1792; ++i) ok &= fabsf(frames[i] - 0.5f) < 0.001f;
        for (unsigned i = 1920; i < 2048; ++i) ok &= !frames[i];
        ok &= bridgePCM(b) && bridgeBusy() == 1;
        epoch = queue.epoch;
        double start = NSProcessInfo.processInfo.systemUptime;
        bridgeStop();
        ok &= NSProcessInfo.processInfo.systemUptime - start < 0.060;
        ok &= !publish(epoch, b.floatChannelData[0], b.frameLength, NO, NO);
        output(0, NULL, NULL, NULL, &out, NULL, NULL);
        for (unsigned i = 0; i < 2048; ++i) ok &= !frames[i];
        for (unsigned i = 0; i < MaxFrames; ++i) ok &= !queue.pcm[i];
        // An empty synthesis callback sequence must surface as a failure.
        ok &= !publish(begin(), NULL, 0, YES, NO) && bridgeBusy() == -1;
        bridgeStop();
        ok &= bridgeBusy() == 0;
        return ok;
    }
}

// Bench runs without a device. Render real system speech into the same IOProc
// in memory and measure cancellation from the stop request through the first
// zeroed block. This excludes VAD acquisition and any hardware buffering.
int64_t t3pa_sys_bridge_barge_in_us(void) {
    @autoreleasepool {
        if (io) return -1;
        AVSpeechSynthesizer *voice = [AVSpeechSynthesizer new];
        AVSpeechUtterance *line = [AVSpeechUtterance speechUtteranceWithString:@"Please hold while I check your appointment."];
        line.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
        if (!bridgeSpeak(voice, line)) return -1;
        double deadline = NSProcessInfo.processInfo.systemUptime + 6;
        float samples[480];
        AudioBufferList out = {1, {{1, sizeof(samples), samples}}};
        BOOL voiced = NO;
        while (!voiced && bridgeBusy() > 0 && NSProcessInfo.processInfo.systemUptime < deadline) {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            output(0, NULL, NULL, NULL, &out, NULL, NULL);
            for (unsigned i = 0; i < 480; ++i) voiced |= fabsf(samples[i]) > 0.01f;
        }
        double start = NSProcessInfo.processInfo.systemUptime;
        bridgeStop();
        [voice stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        output(0, NULL, NULL, NULL, &out, NULL, NULL);
        double elapsed = NSProcessInfo.processInfo.systemUptime - start;
        if (!voiced) return -1;
        for (unsigned i = 0; i < 480; ++i) if (samples[i]) return -1;
        return (int64_t)(elapsed * 1e6);
    }
}
