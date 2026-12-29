# T3 Phone Bridge

Remote live screen + full UI automation for a **stock, non-jailbroken iPhone (iOS 18+)** from any Windows PC or Mac over **any network** (5G, LTE, Wi-Fi, NAT, CGNAT, Bluetooth ON/OFF) — **1 single app**, **zero VPN**, **zero Clash Mi**, **zero Personal Hotspot**, **zero pairing file**, **zero paid Apple Developer entitlements**, gated by **WebAuthn Passkey + 7-day sliding refresh**, with **Dynamic Island live agent status** and **0% idle battery drain**.

## How It Works (Clean-Room In-Process Architecture)

1. On iOS 18 with **Developer Mode** + **Enable UI Automation** ON and a mounted Developer Disk Image (`/System/Developer`), `T3PhoneBridge` embeds Xcode's runtime frameworks (`lib_TestingInterop.dylib`, `Testing.framework`, `XCTestCore.framework`, `XCUIAutomation.framework`) and loads `/System/Developer` `XCTAutomationSupport` & `XCTestSupport`.
2. It binds `XCTestSessionIdentifier`, opens an in-process `XCTRunnerDaemonSession` (`com.apple.testmanagerd`), calls Apple's official `[[XCUIDevice sharedDevice] automationModeInterface] enableAutomationModeWithError:`, and auto-heals `XCTDaemonErrorDomain(41)` automatically.
3. `InProcessWDAServer` serves a keep-alive HTTP/1.1 WDA API on `127.0.0.1:8100` (`/status`, `/session`, `/window/size`, `/screenshot`, `/source`, `/actions`, `/wda/tap/0`, `/wda/dragfromtoforduration`, `/wda/homescreen`, `/wda/pressButton`, `/wda/keys`, `/wda/apps/launch`, `/wda/apps/activate`, `/wda/authorize`, `/wda/heal`).
4. `libt3bridge_core.a` attaches via a persistent `TCP_NODELAY` HTTP/1.1 pool to `127.0.0.1:8100`, multiplexes WDA HTTP + adaptive ReplayKit frames (`127.0.0.1:18101`) with 3-tier biased preemption (`ctrl` > `syslog` > 1-slot video) over an authenticated outbound WSS tunnel (instant 450ms handoff probe across Wi-Fi ↔ 5G, 6s zero-drop gateway hold, 401 pause until token refresh) to `t3-bridge-gateway` behind any public HTTPS proxy (Tailscale Funnel, Cloudflare Tunnel, Caddy, Nginx).
5. **Cross-app Live Feedback:** `T3BridgeLiveActivity` (Dynamic Island & Lock Screen, strictly session-scoped with 0 APNs pushes and 0% idle drain) + debounced local handback banners + haptics tell you at a glance over *any* app whether the agent is **Cooking** (hands off), **Acting**, waiting for **Check T3** / **Your turn**, or **Reconnecting**.

## Network Compatibility Matrix

| Wi-Fi | Hotspot | Cellular | Bluetooth | Local Automation | Live Screen + WSS |
|---|---|---|---|---|---|
| ON | OFF | ON/OFF | ON/OFF | In-process `127.0.0.1:8100` | Outbound WSS |
| OFF | ON | ON | ON/OFF | In-process `127.0.0.1:8100` | Outbound WSS |
| OFF | OFF | ON | ON/OFF | In-process `127.0.0.1:8100` | Outbound WSS |
| ON | ON | ON/OFF | ON/OFF | In-process `127.0.0.1:8100` | Outbound WSS |

## Components

| Component | Path | Stack | Role |
|---|---|---|---|
| **Core Library** | `core/` | Rust (`libt3bridge_core.a` + `t3bridge_core.h`) | `TCP_NODELAY` HTTP/1.1 keep-alive WDA client, local ReplayKit ingest (`127.0.0.1:18101`) with adaptive backpressure headers (`X-Bridge-*`), instant-handoff WSS client, live `agent_state` receiver, and 401 auth pause. |
| **Gateway Daemon** | `gateway/` | Rust (`t3-bridge-gateway` / `.exe`) | ES256 WebAuthn Passkey auth + 7-day sliding refresh (`/auth/passkey`, `/auth/refresh`, `/auth/setup`), 6s zero-drop WDA proxy (`127.0.0.1:8100`), live viewer/vision/syslog/agent-state/heal (`127.0.0.1:8101`), automatic WDA activity inference, and `install-service` / `uninstall-service`. |
| **iOS App + Extensions** | `ios/` | SwiftUI + ObjC + `ActivityKit` + `ReplayKit` | `T3PhoneBridge.app` (`InProcessWDAServer`, `T3InProcessAutomation`, `FeedbackCoordinator`, route/reset-resilient `SilentAudioKeepAlive`, Keychain 7-day refresh) + `T3ScreenBroadcast.appex` + `T3BridgeLiveActivity.appex`. |
| **Zero-Mac Cloud OTA** | `.github/workflows/build-release.yml` | GitHub Actions (`macos-15` + `windows-latest`) | Compiles `T3PhoneBridge.ipa`, SideStore/AltStore `apps.json` feed, and macOS/Windows gateway binaries automatically on every push to `main` — update directly on-device over 5G with SideStore without needing a Mac. |

## Setup & Build

### 1. Gateway (`gateway/`)
```sh
cd gateway
cargo test
cargo build --release                                  # macOS / Linux
cargo build --release --target x86_64-pc-windows-gnu   # Windows x86_64

t3-bridge-gateway \
  --public-addr 127.0.0.1:8443 \
  --wda-addr 127.0.0.1:8100 \
  --ctl-addr 127.0.0.1:8101 \
  --public-url https://your-gateway.example \
  --rp-id your-gateway.example \
  --data-dir ./data

# Optional reboot persistence (Windows Scheduled Task / macOS LaunchAgent):
t3-bridge-gateway install-service
```

### 2. Core Static Library (`core/`)
```sh
cd core
cargo test --lib
IPHONEOS_DEPLOYMENT_TARGET=18.0 cargo build --release --lib --target aarch64-apple-ios
```

### 3. iOS App (`ios/`) — Local Xcode OR Zero-Mac SideStore OTA
* **Zero-Mac OTA (SideStore):** Add `https://github.com/<owner>/<repo>/releases/download/latest/apps.json` as a SideStore source once for 1-tap on-device updates and automatic 7-day re-signing over 5G/Wi-Fi.
* **Local Xcode:**
```sh
cp ios/Config/Local.xcconfig.example ios/Config/Local.xcconfig
# Edit ios/Config/Local.xcconfig with your DEVELOPMENT_TEAM, APP_BUNDLE_PREFIX,
# and optional T3_DEFAULT_GATEWAY_URL (use https:/$()/ so Xcode preserves //).

cd ios
./scripts/link_core.sh
xcodebuild -project T3PhoneBridge.xcodeproj \
  -target T3PhoneBridge \
  -sdk iphoneos \
  -configuration Debug \
  -allowProvisioningUpdates \
  build
```

## Control & Live Feedback Endpoints (`127.0.0.1:8101` & `:8100`)

* **WDA API (`:8100`):** `/{status,screenshot,source,actions,wda/tap/0,wda/dragfromtoforduration,wda/homescreen,wda/keys,wda/apps/launch,wda/authorize,wda/heal}`
* **Live Agent State (`:8101`):**
  * `POST /agent-state` `{"state":"cooking|acting|needs_user|done|idle","summary":"Check T3 Code","action":"tap","targetApp":"T3 Code"}`
  * `GET /agent-state` — current state snapshot (also mirrored in `GET /status`).
  * Automatic inference: every WDA action automatically pulses `acting` → `cooking` (15s decay to `idle`) even when callers don't post `/agent-state` explicitly.
* **Runtime Self-Heal (`:8101`):** `POST /heal` — re-authorizes Automation Mode, restarts audio keepalive, and returns live health.
* **Live Screen & Session (`:8101`):** `GET /frame.jpg`, `GET /stream.mjpg`, `GET /view`, `GET /status`, `POST /stop`.

## Security & Open-Source Hygiene

- Deep-link `t3bridge://auth` rejects gateway hosts not already configured in the app's trusted profiles.
- Never commit `ios/Config/Local.xcconfig`, `*.mobiledevicepairing`, `*.key`, `*.pem`, `data/`, `target/`, or `build/` (enforced via `.gitignore`).
- Licensed under the [MIT License](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
