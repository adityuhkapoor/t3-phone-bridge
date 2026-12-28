# T3 Phone Bridge

Remote live screen + full UI automation for a **stock, non-jailbroken iPhone (iOS 18+)** from any Windows PC or Mac over **any network** (5G, LTE, Wi-Fi, NAT, CGNAT) — **1 single app**, **zero VPN**, **zero Clash Mi**, **zero Personal Hotspot**, **zero pairing file**, **zero paid Apple Developer entitlements**, gated by **WebAuthn Passkey + Face ID**, with **0% idle battery drain**.

## How It Works (Clean-Room In-Process Architecture)

1. On iOS 18 with **Developer Mode** + **Enable UI Automation** ON and a mounted Developer Disk Image (`/System/Developer`), `T3PhoneBridge` embeds Xcode's runtime frameworks (`lib_TestingInterop.dylib`, `Testing.framework`, `XCTestCore.framework`, `XCUIAutomation.framework`) and loads `/System/Developer` `XCTAutomationSupport` & `XCTestSupport`.
2. It binds `XCTestSessionIdentifier`, opens an in-process `XCTRunnerDaemonSession` (`com.apple.testmanagerd`), and calls Apple's official `[[XCUIDevice sharedDevice] automationModeInterface] enableAutomationModeWithError:`.
3. `InProcessWDAServer` serves a WDA-compatible HTTP/1.1 API on `127.0.0.1:8100` (`/status`, `/session`, `/window/size`, `/screenshot`, `/source`, `/actions`, `/wda/tap/0`, `/wda/dragfromtoforduration`, `/wda/homescreen`, `/wda/pressButton`, `/wda/keys`, `/wda/apps/launch`, `/wda/apps/activate`).
4. `libt3bridge_core.a` attaches directly to `127.0.0.1:8100` (`transport: "inproc_wda"`), multiplexes WDA HTTP + adaptive ReplayKit frames (`127.0.0.1:18101`) over an authenticated outbound WSS tunnel (with exponential reconnect, 10s ping/pong zombie detection, control-plane preemption, and 1-slot frame drop queue) to `t3-bridge-gateway` running behind any public HTTPS proxy (Tailscale Funnel, Cloudflare Tunnel, Caddy, Nginx).

## Network Compatibility Matrix

| Wi-Fi | Hotspot | Cellular | Local Automation | Live Screen + WSS |
|---|---|---|---|---|
| ON | OFF | ON/OFF | In-process `127.0.0.1:8100` | Outbound WSS |
| OFF | ON | ON | In-process `127.0.0.1:8100` | Outbound WSS |
| OFF | OFF | ON | In-process `127.0.0.1:8100` | Outbound WSS |
| ON | ON | ON/OFF | In-process `127.0.0.1:8100` | Outbound WSS |

*(Legacy RSD `10.7.0.1:49152` + `.mobiledevicepairing` fallback remains available in `core/` for devices without in-process Automation Mode.)*

## Components

| Component | Path | Stack | Role |
|---|---|---|---|
| **Core Library** | `core/` | Rust (`libt3bridge_core.a` + `t3bridge_core.h`) | Attaches to in-process `127.0.0.1:8100`, runs local ReplayKit ingest (`127.0.0.1:18101`) with adaptive backpressure headers (`X-Bridge-*`), manages resilient outbound WSS tunnel, and retains optional RSD fallback. |
| **Gateway Daemon** | `gateway/` | Rust (`t3-bridge-gateway` / `.exe`) | ES256 WebAuthn Passkey auth (`/auth/passkey`, `/auth/refresh`, `/auth/setup`), authenticated `/ws/bridge` (3s pre-dispatch hold, 10s RTT ping, `ReplaceClose` handover), local WDA proxy (`127.0.0.1:8100`), live viewer/vision/syslog (`127.0.0.1:8101`), and `install-service` / `uninstall-service`. |
| **iOS App + Extension** | `ios/` | SwiftUI + ObjC + `RPBroadcastUploadExtension` | `T3PhoneBridge.app` (`InProcessWDAServer`, `T3InProcessAutomation`, `ASWebAuthenticationSession` Passkey, `NWPathMonitor`, multi-gateway profiles, session-scoped silent audio keepalive, Action Button `AppIntent`) + `T3ScreenBroadcast.appex` (adaptive 1–15 fps frame-diff JPEG encoder). |

## Setup & Build

### 1. Gateway (`gateway/`)
```sh
cd gateway
cargo test
cargo build --release                                  # macOS / Linux
cargo build --release --target x86_64-pc-windows-gnu   # Windows x86_64

# Example behind any HTTPS reverse proxy (Tailscale Funnel, Cloudflare Tunnel, Caddy):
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
cargo test
IPHONEOS_DEPLOYMENT_TARGET=18.0 cargo build --release --target aarch64-apple-ios
```

### 3. iOS App (`ios/`)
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

## Usage

1. Launch **T3 Bridge** → tap **Sign In** (Safari WebAuthn Passkey / Face ID) → tap **Start Session**.
2. Approve Automation Mode if prompted.
3. Optional: tap the Broadcast icon next to **Start Session** to stream live ReplayKit frames (adaptive 1–15 fps, 0 bytes when static).
4. Drive your phone from the gateway host:
   - WDA API: `http://127.0.0.1:8100/{status,screenshot,source,actions,wda/homescreen,...}`
   - Vision frame: `http://127.0.0.1:8101/frame.jpg`
   - Live viewer: `http://127.0.0.1:8101/view`
   - Status / Stop: `GET http://127.0.0.1:8101/status`, `POST http://127.0.0.1:8101/stop`
5. Tap **Stop Session** when done → tears down WSS, local WDA server, ReplayKit ingest, and silent audio for **0% idle battery drain**.

## Security & Open-Source Hygiene

- Never commit `ios/Config/Local.xcconfig`, `*.mobiledevicepairing`, `*.key`, `*.pem`, `data/`, `target/`, or `build/` (enforced via `.gitignore`).
- Licensed under the [MIT License](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
