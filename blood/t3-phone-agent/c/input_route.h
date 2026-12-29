#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>

int32_t t3pa_sys_virtual_bridge_available(void);
AudioDeviceID t3paBridgeDevice(void);
bool t3paInputMatches(AudioDeviceID device);
bool t3paAcquireInput(AudioDeviceID bridge);
void t3paReleaseInput(void);
int32_t t3pa_sys_input_guard(void);
