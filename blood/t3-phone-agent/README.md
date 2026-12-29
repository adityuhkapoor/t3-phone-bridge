# t3-phone-agent

Build with Blood 0.0.24 and Xcode 26 or later. Blood implements the iPhone, Continuity and SIP transports, IVR rules, DSP, redaction and the stdio MCP server. The native bridge uses Apple frameworks for device audio, on-device speech, speech synthesis and Keychain access. SpeechAnalyzer is Swift-only and runs in the benchmark on macOS 26 or later. No third-party runtime is required.

## Local verification

```sh
blood check
./build.sh
blood test
.build/t3-phone-agent doctor
.build/t3-phone-agent bench
.build/t3-phone-agent dry-run chexsystems
.build/t3-phone-agent dry-run transunion
.build/t3-phone-agent dry-run --playbook example.json
./smoke.sh
./keychain-test.sh
./sip-smoke.sh
```

Build before testing on a clean checkout to link the native ring-buffer regression. The Keychain test creates and deletes one random-service synthetic item. The SIP smoke test uses an independent Blood loopback responder and requires authorized English on-device recognition. It verifies the playbook response, queued keypad and secret events, and streamed speech on the wire. It sends an isolated voiced packet, checks that speech continues, then talks over the agent. The responder requires sustained silence to start in under 100 ms and checks that the agent follows the new spoken instruction before hangup. The phone smoke test uses a local mock gateway. Set `BASELINE_BIN` to the prior release binary to compare the nine-key Mirroring path. None of these tests dials a business or requires a paired phone.

The default benchmark measures processing time for 1,000 preassembled 40 ms frames. Combined p99 excludes acquisition, speech recognition, network and phone actions. Noise gain is normalized against measured signal RMS. The 128 deterministic negatives cover white noise, voiced harmonics, chords and distorted dual tones. Synthesized speech frames are checked separately. The G.711 check re-encodes every codeword and measures SNR across the PCM16 range. The UDP metric includes SIP setup, bidirectional G.711 and telephone events, validation and teardown, with no playout delays. Packetization averages 1,000 alternating μ-law and A-law frames.

`ttsTtfbMs` measures the first streaming synthesis in this process from the start call to the first complete 160-sample PCM16 frame. It includes any leading silence. `ttsWarmTtfbMs` repeats that measurement after a full utterance. Neither includes RTP scheduling or remote playout. `bargeInStopMs` measures from receipt of the first voiced RTP packet to completion of native cancellation, including the live jitter buffer, recognition input and two-frame voice check. A second UDP socket measures `bargeInWireMs` from sending the interruption to receiving the first packet of sustained silence. These are local single-run measurements.

The speech probe renders “Please press one for English” in memory. It paces 10 ms chunks to the audio sample clock and measures elapsed time from the first audible chunk to the first non-final text. Cold means the first request in this process. System caches may already be warm. The live search hint is measured cold and warm, followed by warm dictation and confirmation hints. The Swift probe compares fast volatile SpeechTranscriber results before and after preparation. The agent never requests a model download. A value of -1 means no partial was available. The `warmUnder150Ms` field records the latency goal separately from correctness.

## Playbooks

`dry-run` uses the same state machine as `call`. The built-ins are `chexsystems`, `transunion` and `ivr-navigator`. The first two model security-freeze prompts. Verify the current menu and destination before calling. Supply a trusted destination with `--dial` for a single CLI call. MCP uses independent local `T3_PHONE_CHEXSYSTEMS_DIAL` and `T3_PHONE_TRANSUNION_DIAL` settings for the freeze flows and reserves `--dial` for the navigator. Dry runs need no number. The freeze flows support spoken responses, keypad choices and waiting on the line. They await both placement and a non-vault confirmation code before hanging up.

Use `--playbook example.json` to load a trusted local definition. The included example deliberately omits a destination. A live external playbook needs its own `dial` field with 7 to 15 decimal digits. Keep personal data out of playbooks and fixtures.

* Set `name`, `initialState`, `rules`, an optional `maxActions` (default 32) and optional dry-run `prompts`. An empty prompt simulates 15 seconds of silence. Other prompts use 2 seconds of silence.
* Each rule needs a unique `id`, a `state` and an `action`. State-specific rules run before global `*` rules. Omit `nextState` to remain in the same state.
* Use pipe-separated phrases in `anyOf` and optional `allOf`. A rule without `anyOf` handles silence. Silence cannot dispatch secrets or keypad input. Defaults are 500 ms for `minSilenceMs`, 2,000 ms for `cooldownMs` and zero for `maxRetries`. Retries count additional executions of the same rule across the call.
* Actions are `dtmf` with `digits`, `speak` with `text`, `dtmf_secret` with `slot` and optional `suffix` of `#`, `speak_secret` with `slot` and optional `asDigits`, `hangup` or `handoff`.
* Human and voicemail cues preempt actions. Three successive beep frames trigger voicemail detection. Handoffs, errors and timeouts stop automation and leave the call for human control. On the iPhone, only a hangup action or operator hangup request ends a call. Direct SIP releases its dialog when automation stops. A privacy hold always stops actions.

## Privacy and audio routing

Bind one JSON object of string values at launch using either `--keychain-service` with `--keychain-account`, or `--secrets-file` pointing to an owner-only, single-link regular file with mode 0600. No raw string fallback is accepted. The freeze playbooks use `ssn`, `dob_mmddyyyy` and `zip`. Dry runs use synthetic bindings only when no bundle is supplied. The agent checks every required slot before dialing.

Reports contain action kinds, a redacted transcript and a newly detected confirmation code. Treat the report as sensitive. The agent masks case-insensitive vault text, numeric variants, spoken sequences and matching four-digit windows. A code overlapping a vault number is withheld. Transcription errors, split words and information absent from the vault can still expose personal information. Native secret buffers are wiped, but managed string copies may remain in memory. Keychain reads first use Security.framework. On authorization, interaction or item-not-found errors the bridge tries the system security tool through a private pipe with a 2.5 second deadline.

Speech recognition warms up before dialing. On macOS 14.2 and newer, the agent first tries a private mono tap restricted to Phone, FaceTime, iPhone Mirroring and their call services. The agent refreshes the process list on connection. A silent healthy tap stays open. On the iPhone gateway path, creation or device failure falls back to an authorized microphone. Set `T3_PHONE_AUDIO_MODE=mic` to explicitly select it. Microphone capture automatically selects Speaker on the phone, requests voice processing and gates recognition during playback. Local speech and in-band tones may be audible to bystanders. Delivery depends on the physical audio route. Ring overflow evicts the oldest samples and reports the count in `overflowDrops`.

The phone gateway accepts loopback HTTP through `T3_PHONE_CTL_URL` and `T3_PHONE_WDA_URL`. The keypad uses one layout and Mirroring geometry per batch, checks privacy before each digit and retries only explicit rejection. An HTTP 423 or ambiguous click stops dispatch. Override the optional Mirroring helper with `T3_PHONE_BGCUA_BIN`.

### macOS Continuity Calling

Use `--continuity` with `call` or `mcp` on macOS 26 with Phone configured for calls from your iPhone. The Mac needs Accessibility trust, on-device Speech recognition and permission to capture system audio. The transport opens the configured number in Phone with activation disabled. It checks the call UI and presses controls through Accessibility without moving the pointer. It uses English control labels. The Mac handles the call directly, independently of WDA and Mirroring.

Run `t3-phone-agent doctor` first. An empty WDA observation followed by a denial on the WDA status endpoint reports `callState` as `wda_auth_denied`. The independent `continuityReady` check covers Phone installation, Accessibility trust, local recognition availability and a candidate input route. The `audio.tapTargets` list shows the matching CoreAudio processes. Doctor does not open a tap, test carrier service or place a call.

Continuity requires a working process tap unless you explicitly set `T3_PHONE_AUDIO_MODE=mic`. A lost tap stops automation. Keypad actions use the in-call buttons and recheck the call before every key. Combining `--continuity` with `--sip` or `--inband-dtmf` is rejected. **The tap captures incoming audio only.** Speech synthesis still plays through the Mac output. A headset can prevent the other party from hearing it. Use keypad prompts when the physical route cannot carry speech.

### Unexpected prompts

Set `--unknown-hook` to an absolute path to a trusted local executable. The CLI dry run and live calls invoke it only on unmatched settled prompts. It receives a single JSON object with a `prompt` string on stdin. Vault values and numbers are redacted. Return one JSON object on stdout, for example `{"action":"dtmf","digits":"2"}`, `{"action":"speak","text":"Repeat the menu"}` or `{"action":"handoff"}`. Only single keypad keys and short public speech are accepted. The process inherits a minimal PATH, runs without a shell and has a 2.5 second budget and 4 KiB output limit. Invalid output stops automation. The hook is a local program running with your account permissions. Only use a program you trust.

## Direct SIP

Pass `--sip` to `call` or `mcp` and configure the following at launch.

| Setting | Meaning |
| --- | --- |
| `T3_PHONE_SIP_PEER` | Trusted numeric IPv4 address and UDP port separated by a colon |
| `T3_PHONE_SIP_LOCAL` | Local IPv4 address to bind and advertise |
| `T3_PHONE_SIP_USER` | Local SIP username |
| `sip_password` | Optional vault slot enabling REGISTER and MD5 Digest challenge handling |

This single-dialog profile uses RFC 3261 UDP signaling, 20 ms PCMU or PCMA frames, a bounded reorder buffer and telephone-event payload 101. Use `--inband-dtmf` for audio tones. The peer must advertise RTP on the signaling IP. The agent uses a direct peer without proxies, DNS routing, NAT traversal, TLS or SRTP. **Signaling, audio and digits are unencrypted.** Use only a protected network and a trusted endpoint. SIP handoff ends the session because no physical handset owns the call.

The synthesizer resamples each callback into a bounded PCM16 ring. The media loop consumes a frame every 20 ms and sends silence while waiting for audio. Incoming speech still reaches on-device recognition and voice activity detection during synthesis and playback. Two consecutive voiced frames cancel speech and wipe buffered samples. The recognition request stays open through the interruption. Keypad batches finish before the next operator action and cannot be interrupted by incoming speech.

## MCP

Run `t3-phone-agent mcp` with the same local binding options. A startup `--playbook` is exposed under the alias `external`. The transport is newline-delimited JSON-RPC 2.0. Use only with a trusted client authorized to control real calls. Use `{"playbook":"ivr-navigator","async":true}` for a non-blocking start. The default is synchronous. Only one automated call may run per server. During an asynchronous call all three transports accept manual speech and keypad commands. A `queued` response acknowledges admission to the eight-entry FIFO. The call loop checks for new actions each tick. A new action can replace speech. A digit batch, an in-progress gateway operation or a hook may delay dispatch. Secret keypad commands store only a validated numeric slot name and resolve its value at dispatch. The iPhone path rechecks call and privacy state, including between digits. Manual actions do not consume automatic playbook retries.

A full queue returns `call_busy`. Hangup takes priority at the next loop checkpoint. Pending actions are discarded at teardown. Without an automated call, the iPhone tools retain direct control of an existing handset call and Continuity and SIP controls return `no_active_call`.

| Tool | Arguments |
| --- | --- |
| `call_doctor`, `call_list_playbooks`, `call_hangup`, `call_status` | None |
| `call_dry_run` | `playbook` alias |
| `call_start` | `playbook` alias and optional `async` boolean |
| `call_send_dtmf` | Public `digits` |
| `call_send_secret_dtmf` | Local `slot` name |
| `call_speak` | Public `text` |

The in-memory `call_status` snapshot includes the selected transport, active state, elapsed time, audio source, overflow count, `bargeIns`, playbook state, outcome, the last eight action kinds, the last eight redacted lines and the captured code. Manual action kinds are `manual_dtmf`, `manual_dtmf_secret` and `manual_speak`. The snapshot omits pending actions and payloads. It is replaced on the next call and disappears on server exit.

Paths, credentials and raw slot bindings are rejected as tool arguments. The server cannot prevent a client from recording inputs it has already received. Keep sensitive values entirely out of tool messages.
