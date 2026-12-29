// Link the agent's guard with fake property accessors. This executable never
// links CoreAudio or changes the host input. The observer holds no lease.
#include "input_route.h"
#include <assert.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

enum { Original = 23, Bridge = 42 };
static AudioDeviceID current = Original;
static bool reportRestore, mockParent;
static unsigned inputQueries;

OSStatus AudioObjectGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 *size, void *value) {
    assert(object == kAudioObjectSystemObject && *size == sizeof(current));
    if (address->mSelector == kAudioHardwarePropertyTranslateUIDToDevice) {
        assert(qualifierSize == sizeof(CFStringRef) &&
            CFEqual(*(const CFStringRef *)qualifier, CFSTR("org.t3-phone.virtual-bridge")));
        *(AudioDeviceID *)value = Bridge;
    } else {
        assert(address->mSelector == kAudioHardwarePropertyDefaultInputDevice);
        // The separate helper has its own fake HAL state. Model the parent's
        // observation of the acknowledged change on its second query.
        if (mockParent && ++inputQueries == 2) current = Bridge;
        *(AudioDeviceID *)value = current;
    }
    return noErr;
}

OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 size, const void *value) {
    assert(object == kAudioObjectSystemObject && address->mSelector == kAudioHardwarePropertyDefaultInputDevice);
    assert(!qualifierSize && !qualifier && size == sizeof(current));
    current = *(const AudioDeviceID *)value;
    if (reportRestore && current == Original) assert(write(STDOUT_FILENO, &current, sizeof(current)) == sizeof(current));
    return noErr;
}

static AudioDeviceID observe(int fd) {
    struct pollfd p = { fd, POLLIN, 0 };
    AudioDeviceID id;
    assert(poll(&p, 1, 3000) > 0 && read(fd, &id, sizeof(id)) == sizeof(id));
    return id;
}

static void run(int signalNumber) {
    int lease[2], events[2];
    assert(!pipe(lease) && !pipe(events));
    pid_t owner = fork();
    assert(owner >= 0);
    if (!owner) {
        close(lease[0]);
        close(events[0]);
        close(events[1]);
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        assert(write(lease[1], &current, sizeof(current)) == sizeof(current));
        if (signalNumber) for (;;) pause();
        _exit(0);
    }
    close(lease[1]);
    pid_t guard = fork();
    assert(guard >= 0);
    if (!guard) {
        reportRestore = true;
        assert(!setpgid(0, 0));
        assert(dup2(lease[0], STDIN_FILENO) >= 0 && dup2(events[1], STDOUT_FILENO) >= 0);
        close(events[0]);
        _exit(t3pa_sys_input_guard() && current == Original ? 0 : 1);
    }
    close(events[1]);
    close(lease[0]);
    assert(observe(events[0]) == Bridge);
    if (signalNumber) assert(!kill(owner, signalNumber));
    int status;
    assert(waitpid(owner, &status, 0) == owner);
    if (signalNumber) assert(WIFSIGNALED(status) && WTERMSIG(status) == signalNumber);
    assert(observe(events[0]) == Original);
    close(events[0]);
    assert(waitpid(guard, &status, 0) == guard && WIFEXITED(status) && !WEXITSTATUS(status));
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--input-guard")) return t3pa_sys_input_guard() ? 0 : 1;
    run(0);
    run(SIGINT);
    run(SIGTERM);
    run(SIGKILL);
    mockParent = true;
    assert(t3paAcquireInput(Bridge));
    t3paReleaseInput();
    assert(inputQueries == 2); // Successful child exit, no fallback needed.
    puts("ok: mock microphone restored on EOF, SIGINT, SIGTERM and SIGKILL");
}
