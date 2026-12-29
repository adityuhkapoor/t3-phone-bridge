# t3-phone-agent

This macOS CLI uses Blood 0.0.24 for the IVR engine, DSP, vault validation, HTTP client and stdio MCP server. The Objective-C bridge uses Apple system APIs for audio, on-device speech, Keychain and file access. Build with a macOS SDK that includes CoreAudio process taps.

## Local verification

```sh
blood check
blood test
./build.sh
./.build/t3-phone-agent doctor
./.build/t3-phone-agent bench
./.build/t3-phone-agent dry-run chexsystems
./.build/t3-phone-agent dry-run transunion
./.build/t3-phone-agent dry-run --playbook example.json
./smoke.sh
```

The default benchmark uses deterministic synthetic audio and scripts. It measures processing time for 1,000 preassembled 40 ms PCM frames. Timing excludes acquisition, Speech, networking and phone actions. Noise gain is normalized against signal RMS. The negative set covers 64 harmonic voice-like frames and 64 noise frames. The G.711 check re-encodes every codeword with canonical μ-law zero and measures SNR over the signed PCM16 range. The barge-in benchmark tests the detector decision. Hardware interruption, acoustic coupling, telephone networks and commercial services are outside this suite.

Run `bench --speech` separately on an authorized Mac with the English on-device model. It renders a fixed phrase in memory, feeds Speech at real-time speed and times the first partial result from the first audible frame. It neither plays the phrase aloud nor uses a microphone. A negative value indicates an unavailable probe. A missing result or latency of 150 ms or more makes this command exit unsuccessfully.

## Playbooks

`dry-run` uses the same state machine as `call`. The built-ins are `chexsystems`, `transunion` and `ivr-navigator`. The first two model security-freeze prompts. Their live menu order and business destinations must be verified before use. The navigator needs a local `--dial` argument for live use.

Use `--playbook example.json` to load a trusted local definition. The included example deliberately omits a destination. A live external playbook needs its own `dial` field with 7 to 15 decimal digits. Keep personal data out of playbooks and fixtures.

* Set `name`, `initialState`, `rules`, an optional `maxActions` (default 32) and optional dry-run `prompts`. An empty prompt simulates 15 seconds of silence. Other prompts use 2 seconds of silence.
* Each rule needs a unique `id`, a `state` and an `action`. State-specific rules run before global `*` rules. Omit `nextState` to remain in the same state.
* Use pipe-separated phrases in `anyOf` and optional `allOf`. A rule without `anyOf` handles silence. Silence cannot dispatch secrets or keypad input. Defaults are 500 ms for `minSilenceMs`, 2,000 ms for `cooldownMs` and zero for `maxRetries`. Retries count additional executions of the same rule across the call.
* Actions are `dtmf` with `digits`, `speak` with `text`, `dtmf_secret` with `slot` and optional `suffix` of `#`, `speak_secret` with `slot` and optional `asDigits`, `hangup` or `handoff`.
* Human and voicemail cues preempt actions. Three successive beep frames trigger voicemail detection. Handoffs, errors and timeouts stop automation and leave the call for human control. Only the hangup action ends a call. A privacy hold always stops actions.

## Privacy and audio routing

Bind one JSON object of string values at launch using either `--keychain-service` with `--keychain-account`, or `--secrets-file` pointing to an owner-only, single-link regular file with mode 0600. No raw string fallback is accepted. The freeze playbooks use `ssn`, `dob_mmddyyyy` and `zip`. Dry runs use synthetic bindings only when no bundle is supplied. The agent checks every required slot before dialing.

The agent emits action types and a confirmation-detected flag. It omits transcripts, slot values, dialed digits, confirmation codes, gateway payloads and raw errors. Native secret buffers are wiped. Managed string copies may remain in process memory. Sending tones or speech intentionally discloses the selected data to the call recipient, and local speakers can be audible to bystanders. Use `play-dtmf` and `speak` only with public test inputs.

Speech requires on-device recognition. On macOS 14.2 and newer the agent first tries a private mono tap restricted to FaceTime, iPhone Mirroring and the call service. Failure or a silent tap falls back to an authorized microphone. The microphone path requests voice processing and gates recognition during playback and its tail. Input energy still drives interruption. The tap captures incoming audio only. TTS and `--inband-dtmf` use local playback, so their delivery depends on the call's physical audio route. The default DTMF path uses the phone keypad. No virtual driver or audio injection is installed.

The gateway client accepts only loopback HTTP via `T3_PHONE_CTL_URL` and `T3_PHONE_WDA_URL`. It reconnects per request and never replays ambiguous actions. When the optional in-house `bgcua` executable is available, a connected Mirroring window can receive a mapped click after privacy and geometry checks. Override its location with `T3_PHONE_BGCUA_BIN`. The agent never unlocks or reconnects a mirror.

## MCP

Run `t3-phone-agent mcp` with the same local binding options. A startup `--playbook` is exposed under the alias `external`. The transport is newline-delimited JSON-RPC 2.0. Use only with a trusted client authorized to control real calls. Calls run synchronously, so another request on that stream waits until the playbook exits.

| Tool | Arguments |
| --- | --- |
| `call_doctor`, `call_list_playbooks`, `call_hangup` | None |
| `call_dry_run`, `call_start` | `playbook` alias |
| `call_send_dtmf` | Public `digits` |
| `call_send_secret_dtmf` | Local `slot` name |
| `call_speak` | Public `text` |

Paths, credentials and raw slot bindings are rejected as tool arguments. The server cannot prevent a client from recording inputs it has already received. Keep sensitive values entirely out of tool messages.
