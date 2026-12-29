// Load the signed bundle in this process, without registering a HAL device.
#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static AudioServerPlugInDriverRef driver;
#define API (*driver)
#define GLOBAL kAudioObjectPropertyScopeGlobal
#define IN kAudioObjectPropertyScopeInput
#define OUT kAudioObjectPropertyScopeOutput

static void readProperty(AudioObjectID id, UInt32 key, UInt32 scope, void *value, UInt32 size) {
    AudioObjectPropertyAddress a = {key, scope, kAudioObjectPropertyElementMain};
    UInt32 n;
    assert(API->HasProperty(driver, id, 0, &a));
    assert(!API->GetPropertyDataSize(driver, id, 0, &a, 0, NULL, &n) && n == size);
    assert(!API->GetPropertyData(driver, id, 0, &a, 0, NULL, size, &n, value) && n == size);
}

static UInt32 number(AudioObjectID id, UInt32 key, UInt32 scope) {
    UInt32 value;
    readProperty(id, key, scope, &value, sizeof(value));
    return value;
}

static void checkIO(AudioObjectID device, AudioObjectID input, AudioObjectID output) {
    assert(!API->StartIO(driver, device, 1));
    assert(!API->StartIO(driver, device, 2));
    assert(number(device, kAudioDevicePropertyDeviceIsRunning, GLOBAL));
    UInt64 t, next, seed, epoch;
    Float64 sample, later;
    assert(!API->GetZeroTimeStamp(driver, device, 1, &sample, &t, &seed));
    usleep(25000);
    assert(!API->GetZeroTimeStamp(driver, device, 1, &later, &next, &epoch));
    assert(later > sample && next > t && epoch == seed);
    assert(!fmod(later - sample, number(device, kAudioDevicePropertyZeroTimeStampPeriod, GLOBAL)));

    UInt32 write = kAudioServerPlugInIOOperationWriteMix, read = kAudioServerPlugInIOOperationReadInput;
    Boolean perform, inPlace;
    assert(!API->WillDoIOOperation(driver, device, 1, write, &perform, &inPlace) && perform && inPlace);
    assert(!API->WillDoIOOperation(driver, device, 2, read, &perform, &inPlace) && perform && inPlace);
    AudioServerPlugInIOCycleInfo cycle = {0};
    float sine[480], result[480], silence[480] = {0};
    for (int i = 0; i < 480; ++i) sine[i] = sinf(2 * M_PI * 440 * i / 48000);
    cycle.mOutputTime.mSampleTime = 32760;
    cycle.mInputTime.mSampleTime = -8;
    assert(!API->BeginIOOperation(driver, device, 1, write, 480, &cycle));
    assert(!API->DoIOOperation(driver, device, output, 1, write, 480, &cycle, sine, NULL));
    assert(!API->EndIOOperation(driver, device, 1, write, 480, &cycle));
    assert(!API->DoIOOperation(driver, device, input, 2, read, 480, &cycle, result, NULL));
    assert(!memcmp(result, silence, sizeof(result)));
    cycle.mInputTime = cycle.mOutputTime;
    assert(!API->DoIOOperation(driver, device, input, 2, read, 480, &cycle, result, NULL));
    assert(!memcmp(result, sine, sizeof(result)));
    assert(!API->DoIOOperation(driver, device, input, 2, read, 480, &cycle, result, NULL));
    assert(!memcmp(result, silence, sizeof(result)));
    assert(!API->DoIOOperation(driver, device, output, 1, write, 480, &cycle, sine, NULL));
    assert(!API->StopIO(driver, device, 1));
    assert(number(device, kAudioDevicePropertyDeviceIsRunning, GLOBAL));
    assert(!API->StopIO(driver, device, 2));
    assert(!number(device, kAudioDevicePropertyDeviceIsRunning, GLOBAL));
    assert(!API->StartIO(driver, device, 3));
    assert(!API->DoIOOperation(driver, device, input, 3, read, 480, &cycle, result, NULL));
    assert(!memcmp(result, silence, sizeof(result)));
    assert(!API->StopIO(driver, device, 3));
}

int32_t t3pa_sys_hal_test(void) {
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, CFSTR(".build/hal/T3PhoneBridge.driver"), kCFURLPOSIXPathStyle, true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    assert(plugin);
    CFUUIDRef factory = CFUUIDCreateFromString(NULL, CFSTR("CA857D2B-3B50-4D27-A4BB-4603EAA4F13C"));
    driver = CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    assert(driver && API);
    void *queried;
    assert(API->QueryInterface(driver, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &queried) == S_OK);
    assert(queried == driver && API->Release(driver) == 1);
    AudioServerPlugInHostInterface host = {0};
    assert(!API->Initialize(driver, &host));
    AudioObjectID device = number(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, GLOBAL);
    CFStringRef uid;
    readProperty(device, kAudioDevicePropertyDeviceUID, GLOBAL, &uid, sizeof(uid));
    assert(CFEqual(uid, CFSTR("org.t3-phone.virtual-bridge")));
    AudioObjectPropertyAddress translate = {kAudioPlugInPropertyTranslateUIDToDevice, GLOBAL, 0};
    UInt32 found, size;
    assert(!API->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &translate, sizeof(uid), &uid,
                                 sizeof(found), &size, &found) && found == device);
    CFRelease(uid);
    assert(!number(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, OUT));
    assert(!number(device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, OUT));
    assert(number(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, IN));
    Float64 rate;
    readProperty(device, kAudioDevicePropertyNominalSampleRate, GLOBAL, &rate, sizeof(rate));
    assert(rate == 48000);
    AudioObjectID streams[2];
    readProperty(device, kAudioDevicePropertyStreams, GLOBAL, streams, sizeof(streams));
    for (unsigned i = 0; i < 2; ++i) {
        assert(streams[i] == number(device, kAudioDevicePropertyStreams, i ? OUT : IN));
        assert(number(streams[i], kAudioStreamPropertyDirection, GLOBAL) == !i);
        AudioStreamBasicDescription fmt;
        readProperty(streams[i], kAudioStreamPropertyPhysicalFormat, GLOBAL, &fmt, sizeof(fmt));
        assert(fmt.mSampleRate == rate && fmt.mChannelsPerFrame == 1 && fmt.mBitsPerChannel == 32 &&
               fmt.mFormatID == kAudioFormatLinearPCM && fmt.mFormatFlags == kAudioFormatFlagsNativeFloatPacked);
    }
    checkIO(device, streams[0], streams[1]);
    assert(!API->Release(driver));
    CFRelease(factory);
    CFRelease(plugin);
    CFRelease(url);
    return 1;
}

#ifdef HAL_STANDALONE
int main(void) {
    assert(t3pa_sys_hal_test());
    puts("ok: signed HAL factory, device, streams, clock, bit-exact mono loopback and idle silence");
}
#endif
