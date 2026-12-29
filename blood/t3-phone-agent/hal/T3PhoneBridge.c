// Fixed-format, in-process loopback. No client HAL calls, storage or IPC.
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <string.h>

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectID ID;
typedef AudioObjectPropertyAddress Address;
typedef AudioServerPlugInIOCycleInfo Cycle;
enum { Plugin = kAudioObjectPlugInObject, Device, Input, Output };
enum { Rate = 48000, Period = 512, Capacity = 32768 };
#define UID CFSTR("org.t3-phone.virtual-bridge")
#define UNUSED __attribute__((unused))
#define BAD kAudioHardwareBadObjectError
#define SIZE_ERROR kAudioHardwareBadPropertySizeError
#define UNKNOWN kAudioHardwareUnknownPropertyError

static AudioServerPlugInDriverInterface methods;
static AudioServerPlugInDriverInterface *interface = &methods;
static Driver const driver = &interface;
static atomic_uint refs, clients;
static pthread_mutex_t lifecycle = PTHREAD_MUTEX_INITIALIZER;
static double ticksPerFrame;
static _Atomic UInt64 anchor;
// Each slot atomically publishes the sample time tag and all 32 float bits.
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "requires lock-free 64-bit atomics");
static _Atomic UInt64 ring[Capacity];

static ULONG addRef(void *d) {
    return d == driver ? atomic_fetch_add(&refs, 1) + 1 : 0;
}

static ULONG release(void *d) {
    if (d != driver) return 0;
    unsigned n = atomic_load(&refs);
    while (n && !atomic_compare_exchange_weak(&refs, &n, n - 1)) {}
    return n ? n - 1 : 0;
}

static HRESULT query(void *d, REFIID iid, LPVOID *out) {
    if (!out) return E_POINTER;
    *out = NULL;
    CFUUIDBytes base = CFUUIDGetUUIDBytes(IUnknownUUID);
    CFUUIDBytes api = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    if (d != driver || (memcmp(&iid, &base, sizeof(iid)) && memcmp(&iid, &api, sizeof(iid))))
        return E_NOINTERFACE;
    addRef(d);
    *out = d;
    return S_OK;
}

void *T3PhoneBridgeFactory(CFAllocatorRef allocator UNUSED, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(driver);
    return driver;
}

static OSStatus initialize(Driver d, AudioServerPlugInHostRef host UNUSED) {
    if (d != driver) return BAD;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    ticksPerFrame = 1e9 * timebase.denom / timebase.numer / Rate;
    anchor = mach_absolute_time();
    return noErr;
}

static OSStatus create(Driver d UNUSED, CFDictionaryRef spec UNUSED,
                       const AudioServerPlugInClientInfo *client UNUSED, ID *out UNUSED) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroy(Driver d UNUSED, ID id UNUSED) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus clientChange(Driver d, ID id, const AudioServerPlugInClientInfo *client UNUSED) {
    return d == driver && id == Device ? noErr : BAD;
}

static OSStatus configuration(Driver d, ID id, UInt64 action UNUSED, void *info UNUSED) {
    return d == driver && id == Device ? noErr : BAD;
}

static const AudioStreamBasicDescription format = {
    .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
    .mChannelsPerFrame = 1, .mBitsPerChannel = 32
};

// Share property discovery, size and value so the HAL always sees the same
// object graph. A null destination is a size query. CF results are +1.
typedef struct { UInt32 capacity, *size; void *data; } Result;

static OSStatus put(Result r, const void *value, UInt32 size) {
    if (r.data && size > r.capacity) return SIZE_ERROR;
    if (r.data && size) memcpy(r.data, value, size);
    *r.size = size;
    return noErr;
}

static OSStatus number(Result r, UInt32 n) { return put(r, &n, sizeof(n)); }
static OSStatus string(Result r, CFStringRef s) {
    OSStatus err = put(r, &s, sizeof(s));
    if (!err && r.data) CFRetain(s);
    return err;
}

static OSStatus properties(Driver d, ID id, const Address *a, UInt32 qSize, const void *q, Result r) {
    if (d != driver || id < Plugin || id > Output) return BAD;
    if (!a || !r.size || a->mElement != kAudioObjectPropertyElementMain) return UNKNOWN;
    bool input = a->mScope == kAudioObjectPropertyScopeInput;
    bool output = a->mScope == kAudioObjectPropertyScopeOutput;
    if (a->mScope != kAudioObjectPropertyScopeGlobal && !(id == Device && (input || output))) return UNKNOWN;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: return number(r, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return number(r, id == Plugin ? kAudioPlugInClassID : id == Device ? kAudioDeviceClassID : kAudioStreamClassID);
        case kAudioObjectPropertyOwner: return number(r, id == Plugin ? kAudioObjectUnknown : id == Device ? Plugin : Device);
        case kAudioObjectPropertyName:
            return string(r, id == Input ? CFSTR("Bridge Input") : id == Output ? CFSTR("Bridge Output") : CFSTR("T3 Phone Agent Bridge"));
        case kAudioObjectPropertyManufacturer: return string(r, CFSTR("t3-phone"));
        case kAudioObjectPropertyOwnedObjects:
            if (id == Plugin) return number(r, Device);
            if (id != Device) return put(r, NULL, 0);
            break;
    }
    if (id == Plugin) {
        switch (a->mSelector) {
            case kAudioPlugInPropertyBundleID: return string(r, UID);
            case kAudioPlugInPropertyResourceBundle: return string(r, CFSTR(""));
            case kAudioPlugInPropertyDeviceList: return number(r, Device);
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList: return put(r, NULL, 0);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                if (!r.data) return number(r, 0);
                CFStringRef uid;
                if (!q || qSize != sizeof(uid)) return SIZE_ERROR;
                memcpy(&uid, q, sizeof(uid));
                return number(r, uid && CFEqual(uid, UID) ? Device : kAudioObjectUnknown);
            }
            default: return UNKNOWN;
        }
    }
    if (id == Device) {
        switch (a->mSelector) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams: {
                if (input || output) return number(r, input ? Input : Output);
                const ID streams[] = { Input, Output };
                return put(r, streams, sizeof(streams));
            }
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID: return string(r, UID);
            case kAudioDevicePropertyRelatedDevices: return number(r, Device);
            case kAudioDevicePropertyTransportType: return number(r, kAudioDeviceTransportTypeVirtual);
            case kAudioObjectPropertyControlList: return put(r, NULL, 0);
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return number(r, 0);
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: return number(r, input);
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyClockIsStable: return number(r, 1);
            case kAudioDevicePropertyDeviceIsRunning: return number(r, atomic_load(&clients) != 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: return number(r, Period);
            case kAudioDevicePropertyClockAlgorithm: return number(r, kAudioDeviceClockAlgorithmRaw);
            case kAudioDevicePropertyNominalSampleRate: return put(r, &format.mSampleRate, sizeof(Float64));
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                const AudioValueRange range = { Rate, Rate };
                return put(r, &range, sizeof(range));
            }
            default: return UNKNOWN;
        }
    }
    switch (a->mSelector) {
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyStartingChannel: return number(r, 1);
        case kAudioStreamPropertyDirection: return number(r, id == Input);
        case kAudioStreamPropertyTerminalType: return number(r, id == Input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
        case kAudioStreamPropertyLatency: return number(r, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return put(r, &format, sizeof(format));
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            const AudioStreamRangedDescription range = { format, { Rate, Rate } };
            return put(r, &range, sizeof(range));
        }
        default: return UNKNOWN;
    }
}

static OSStatus dataSize(Driver d, ID id, pid_t pid UNUSED, const Address *a, UInt32 n, const void *q, UInt32 *size) {
    return properties(d, id, a, n, q, (Result){0, size, NULL});
}

static Boolean has(Driver d, ID id, pid_t pid, const Address *a) {
    UInt32 size;
    return dataSize(d, id, pid, a, 0, NULL, &size) == noErr;
}

static OSStatus settable(Driver d, ID id, pid_t pid, const Address *a, Boolean *out) {
    if (!out) return kAudioHardwareIllegalOperationError;
    *out = false;
    UInt32 size;
    return dataSize(d, id, pid, a, 0, NULL, &size);
}

static OSStatus get(Driver d, ID id, pid_t pid UNUSED, const Address *a, UInt32 n, const void *q,
                    UInt32 capacity, UInt32 *size, void *out) {
    if (!out && capacity) return SIZE_ERROR;
    return properties(d, id, a, n, q, (Result){capacity, size, out});
}

static OSStatus set(Driver d, ID id, pid_t pid, const Address *a, UInt32 n UNUSED, const void *q UNUSED,
                    UInt32 size UNUSED, const void *data UNUSED) {
    return has(d, id, pid, a) ? kAudioHardwareUnsupportedOperationError : UNKNOWN;
}

static void clearRing(void) {
    for (unsigned i = 0; i < Capacity; ++i) atomic_store_explicit(&ring[i], 0, memory_order_relaxed);
}

static OSStatus start(Driver d, ID id, UInt32 client UNUSED) {
    if (d != driver || id != Device) return BAD;
    pthread_mutex_lock(&lifecycle);
    if (!clients) {
        clearRing();
        anchor = mach_absolute_time();
    }
    ++clients;
    pthread_mutex_unlock(&lifecycle);
    return noErr;
}

static OSStatus stop(Driver d, ID id, UInt32 client UNUSED) {
    if (d != driver || id != Device) return BAD;
    pthread_mutex_lock(&lifecycle);
    OSStatus err = clients ? noErr : kAudioHardwareNotRunningError;
    if (!err && --clients == 0) clearRing();
    pthread_mutex_unlock(&lifecycle);
    return err;
}

static OSStatus timestamp(Driver d, ID id, UInt32 client UNUSED, Float64 *sample, UInt64 *host, UInt64 *seed) {
    if (d != driver || id != Device) return BAD;
    if (!sample || !host || !seed) return kAudioHardwareIllegalOperationError;
    UInt64 base = atomic_load(&anchor);
    UInt64 periods = (mach_absolute_time() - base) / (Period * ticksPerFrame);
    *sample = (Float64)(periods * Period);
    *host = base + (UInt64)(*sample * ticksPerFrame);
    *seed = base;
    return noErr;
}

static OSStatus will(Driver d, ID id, UInt32 client UNUSED, UInt32 op, Boolean *perform, Boolean *inPlace) {
    if (d != driver || id != Device) return BAD;
    if (!perform || !inPlace) return kAudioHardwareIllegalOperationError;
    *perform = op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return noErr;
}

static OSStatus boundary(Driver d, ID id, UInt32 client UNUSED, UInt32 op UNUSED, UInt32 n UNUSED, const Cycle *cycle UNUSED) {
    return d == driver && id == Device ? noErr : BAD;
}

// HAL schedules output ahead of input. Index by device sample time, not by
// callback order, so an input-only cycle or a gap never replays stale speech.
static OSStatus process(Driver d, ID id, ID stream, UInt32 client UNUSED, UInt32 op, UInt32 n,
                        const Cycle *cycle, void *buffer, void *secondary UNUSED) {
    if (d != driver || id != Device) return BAD;
    bool writing = op == kAudioServerPlugInIOOperationWriteMix;
    if (!writing && op != kAudioServerPlugInIOOperationReadInput) return kAudioHardwareUnsupportedOperationError;
    if (stream != (writing ? Output : Input)) return BAD;
    if (!buffer || !cycle || n > Capacity) return kAudioHardwareIllegalOperationError;
    if (!atomic_load(&clients)) return kAudioHardwareNotRunningError;
    UInt64 frame = (SInt64)(writing ? cycle->mOutputTime.mSampleTime : cycle->mInputTime.mSampleTime);
    float *pcm = buffer;
    for (UInt32 i = 0; i < n; ++i, ++frame) {
        _Atomic UInt64 *slot = &ring[frame % Capacity];
        UInt64 tag = (frame / Capacity) << 32;
        UInt32 bits;
        if (writing) {
            memcpy(&bits, pcm + i, sizeof(bits));
            atomic_store_explicit(slot, tag | bits, memory_order_relaxed);
        } else {
            UInt64 sample = atomic_load_explicit(slot, memory_order_relaxed);
            bits = 0;
            if ((sample >> 32) == (tag >> 32) &&
                atomic_compare_exchange_strong_explicit(slot, &sample, 0, memory_order_relaxed, memory_order_relaxed))
                bits = (UInt32)sample;
            memcpy(pcm + i, &bits, sizeof(bits));
        }
    }
    return noErr;
}

static AudioServerPlugInDriverInterface methods = {
    .QueryInterface = query, .AddRef = addRef, .Release = release, .Initialize = initialize,
    .CreateDevice = create, .DestroyDevice = destroy, .AddDeviceClient = clientChange, .RemoveDeviceClient = clientChange,
    .PerformDeviceConfigurationChange = configuration, .AbortDeviceConfigurationChange = configuration,
    .HasProperty = has, .IsPropertySettable = settable, .GetPropertyDataSize = dataSize, .GetPropertyData = get,
    .SetPropertyData = set, .StartIO = start, .StopIO = stop, .GetZeroTimeStamp = timestamp,
    .WillDoIOOperation = will, .BeginIOOperation = boundary, .DoIOOperation = process, .EndIOOperation = boundary
};
