#pragma once
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>

BOOL bridgeOpen(AudioDeviceID device);
void bridgeClose(void);
void bridgeStop(void);
int bridgeBusy(void);
BOOL bridgeSpeak(AVSpeechSynthesizer *synth, AVSpeechUtterance *utterance);
BOOL bridgePCM(AVAudioPCMBuffer *pcm);
