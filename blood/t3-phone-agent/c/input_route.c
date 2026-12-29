// Agent side only. No code in this file runs in the audio server.
#include "input_route.h"
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

static const AudioObjectPropertyAddress input = {
    kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};

AudioDeviceID t3paBridgeDevice(void) {
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    CFStringRef uid = CFSTR("org.t3-phone.virtual-bridge");
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(uid), &uid, &size, &device))
        return kAudioObjectUnknown;
    return device;
}

int32_t t3pa_sys_virtual_bridge_available(void) { return t3paBridgeDevice() != kAudioObjectUnknown; }

static AudioDeviceID defaultInput(void) {
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &input, 0, NULL, &size, &device))
        return kAudioObjectUnknown;
    return device;
}

bool t3paInputMatches(AudioDeviceID device) { return device && device == defaultInput(); }

static bool selectInput(AudioDeviceID device) {
    if (AudioObjectSetPropertyData(kAudioObjectSystemObject, &input, 0, NULL, sizeof(device), &device)) return false;
    for (unsigned i = 0; i < 100; ++i) {
        if (t3paInputMatches(device)) return true;
        usleep(5000);
    }
    return false;
}

static bool restore(AudioDeviceID bridge, AudioDeviceID previous) {
    // Preserve a user's explicit mid-call choice. Retry transient HAL errors.
    for (unsigned i = 0; i < 5; ++i) {
        AudioDeviceID current = defaultInput();
        if (current && current != bridge) return true;
        if (current == bridge && selectInput(previous)) return true;
        usleep(20000);
    }
    return false;
}

// A separate process group survives terminal signals and fatal agent crashes.
// EOF is the cleanup signal, including SIGKILL. Never call HAL in a signal
// handler. The child gets no command line, environment or vault from the call.
int32_t t3pa_sys_input_guard(void) {
    signal(SIGPIPE, SIG_IGN); // Parent can disappear before the ready acknowledgement.
    AudioDeviceID bridge = t3paBridgeDevice(), previous = defaultInput(), expected = 0;
    if (!bridge || !previous || previous == bridge ||
        read(STDIN_FILENO, &expected, sizeof(expected)) != sizeof(expected) || expected != previous) return 0;
    bool ok = selectInput(bridge);
    if (ok && write(STDOUT_FILENO, &bridge, sizeof(bridge)) == sizeof(bridge)) {
        char byte;
        while (read(STDIN_FILENO, &byte, 1) < 0 && errno == EINTR) {}
    }
    return restore(bridge, previous) && ok;
}

static pid_t guard;
static int lease = -1;
static AudioDeviceID saved, selected;

void t3paReleaseInput(void) {
    if (lease < 0) return;
    close(lease);
    lease = -1;
    int status;
    pid_t rc;
    do { rc = waitpid(guard, &status, 0); } while (rc < 0 && errno == EINTR);
    if (rc < 0 || !WIFEXITED(status) || WEXITSTATUS(status)) (void)restore(selected, saved);
    guard = 0;
    saved = selected = 0;
}

bool t3paAcquireInput(AudioDeviceID bridge) {
    static bool registered;
    if (lease >= 0 || !bridge) return false;
    if (!registered && atexit(t3paReleaseInput)) return false;
    registered = true;
    saved = defaultInput();
    if (!saved || saved == bridge) return false;
    selected = bridge;
    char path[PATH_MAX];
    uint32_t length = sizeof(path);
    if (_NSGetExecutablePath(path, &length)) return false;
    char *argv[] = {path, "--input-guard", NULL};
    char *env[] = {"PATH=/usr/bin:/bin", NULL};
    int control[2], ready[2];
    if (pipe(control)) return false;
    if (pipe(ready)) { close(control[0]); close(control[1]); return false; }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    bool launched = false;
    if (fcntl(control[1], F_SETFD, FD_CLOEXEC) == 0 && !posix_spawn_file_actions_init(&actions)) {
        if (!posix_spawnattr_init(&attr)) {
            launched = !posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP) &&
                !posix_spawnattr_setpgroup(&attr, 0) &&
                !posix_spawn_file_actions_adddup2(&actions, control[0], STDIN_FILENO) &&
                !posix_spawn_file_actions_adddup2(&actions, ready[1], STDOUT_FILENO) &&
                !posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) &&
                !posix_spawn(&guard, path, &actions, &attr, argv, env);
            posix_spawnattr_destroy(&attr);
        }
        posix_spawn_file_actions_destroy(&actions);
    }
    close(control[0]);
    close(ready[1]);
    if (!launched) { close(control[1]); close(ready[0]); return false; }
    lease = control[1];
    struct pollfd pollReady = { ready[0], POLLIN, 0 };
    AudioDeviceID result = 0;
    bool ok = write(lease, &saved, sizeof(saved)) == sizeof(saved) &&
        poll(&pollReady, 1, 3000) > 0 && read(ready[0], &result, sizeof(result)) == sizeof(result) &&
        result == bridge && t3paInputMatches(bridge);
    close(ready[0]);
    if (!ok) t3paReleaseInput();
    return ok;
}
