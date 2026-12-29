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
| **Core Library** | `blood/core/` | Blood (`libt3bridge_core.a` + `t3bridge_core.h`) | `TCP_NODELAY` HTTP/1.1 keep-alive WDA client, local ReplayKit ingest (`127.0.0.1:18101`) with adaptive backpressure headers (`X-Bridge-*`), single-loop `kqueue` TLS 1.3 WSS client (45s idle ping, instant 450ms handoff probe), live `agent_state` callback push, diff-only health + pause/lock sync, and 401 auth pause. |
| **Gateway Daemon** | `blood/gateway/` | Blood (`t3-bridge-gateway` / `.exe`) | ES256 WebAuthn Passkey auth + 7-day sliding refresh (`/auth/passkey`, `/auth/refresh`, `/auth/setup`), zero-drop WDA proxy (`127.0.0.1:8100`), pause/lock `423 Locked` privacy shield, live viewer/vision/syslog/agent-state/heal (`127.0.0.1:8101`), automatic WDA activity inference, and `install-service` / `uninstall-service`. |
| **MCP Server** | `blood/t3-phone-mcp/` | Blood (`t3-phone-mcp` / `.exe`) | Compact 5-tool MCP server (`phone_observe`, `phone_act`, `phone_batch`, `phone_status`, `phone_heal`) with keep-alive HTTP/1.1, native JPEG + `/elements` + `/wda/batch`, and fail-fast `423 Locked` privacy handling. |
| **iOS App + Extensions** | `ios/` | SwiftUI + ObjC + `ActivityKit` + `ReplayKit` | `T3PhoneBridge.app` (`InProcessWDAServer`, `T3InProcessAutomation`, `FeedbackCoordinator`, 8 kHz `AVAudioPlayer` keep-alive, Live / Paused / Sleeping cruise-control + `423 Locked` privacy shield, Keychain 7-day refresh) + `T3ScreenBroadcast.appex` + interactive `T3BridgeLiveActivity.appex`. |
| **Zero-Mac Cloud OTA** | `.github/workflows/build-release.yml` | GitHub Actions (`macos-15` + `windows-latest`) | Compiles thinned arm64 `T3PhoneBridge.ipa`, `icon.png`, AltStore/SideStore v2 `apps.json` feed, and pure-Blood macOS/Windows gateway & MCP binaries automatically on every push to `main`. |
| **Cross-Subnet Relay** | `blood/coredevice-relay/` | Blood (`t3-coredevice-relay`) | Bridges Wi-Fi CoreDevice (`devicectl` / Xcode) across separate L3 subnets/VLANs via unicast mDNS, local Bonjour proxy, and dynamic tunnel TCP forwarding. |

## Setup & Build

### 1. Gateway (`blood/gateway/`) & MCP (`blood/t3-phone-mcp/`)
```sh
cd blood/gateway
blood test
blood build --release -o t3-bridge-gateway

cd ../t3-phone-mcp
blood test
blood build --release -o t3-phone-mcp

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

### 2. Core Static Library (`blood/core/`)
```sh
cd blood/core
blood test
cd ../../ios
./scripts/link_core.sh
```

### 3. iOS App (`ios/`) — Local Xcode OR SideStore OTA

#### Option A — SideStore OTA (No Mac Needed After Initial Setup)
1. **One-time pairing file (Mac or Windows PC):** SideStore requires a one-time `.mobiledevicepairing` file generated over USB from any Mac or Windows PC (via `idevice_pair` / SideServer). Once imported into SideStore, no computer is needed for future updates or 7-day refreshes.
2. **Add the source feed:** In SideStore, add `https://github.com/<owner>/<repo>/releases/download/latest/apps.json` (AltStore/SideStore v2 schema with `iconURL`, `buildVersion`, and `sha256`).
3. **Install & refresh with `StosVPN`:** Enable **StosVPN** (local loopback VPN) whenever installing an update or running SideStore's 7-day re-sign refresh. Turn StosVPN off afterward — T3 Bridge itself streams and automates directly over 5G/LTE/Wi-Fi with **zero VPN**.
4. **Optional pure-5G refresh:** SideStore refreshes over Wi-Fi by default; for unattended refreshes on pure cellular/5G, you can optionally wire up an iOS Shortcuts automation such as **CellularRefreshManager** to toggle StosVPN and trigger SideStore refresh automatically.

#### Option B — Local Xcode Build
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

#### Cross-Subnet Wi-Fi `devicectl` / Xcode Deploy (Multi-Subnet Home Networks)
If your Mac and iPhone are on different L3 subnets or VLANs (for example, Mac on Ethernet and iPhone on a separate Wi-Fi subnet/mesh), mDNS multicast (`224.0.0.251:5353`) cannot cross the router and `xcrun devicectl list devices` will not discover the iPhone. Run the zero-dependency macOS relay script with your iPhone's Wi-Fi IP:
```sh
./scripts/coredevice-subnet-relay.sh <iphone-ip> --iface en0
```
In another terminal, run `xcrun devicectl list devices` (or deploy from Xcode). The script queries `<iphone-ip>:5353` via unicast mDNS for `_remotepairing._tcp`, registers a local Bonjour proxy (`dns-sd -P`) on your Mac's interface IP to satisfy `CUNetLinkManager`'s on-link ARP check, relays the control port (`49152`), and watches `remotepairingd` logs (`Got tunnel endpoint`) to forward dynamic data tunnel ports automatically.

#### Wireless `xctrace record` (Cold RemotePairing Tunnel Workaround)
On macOS/Xcode, `CoreDeviceService` tears down idle wireless RemotePairing tunnels after ~10 seconds with no active usage assertions. Unlike `devicectl` and Xcode, `xcrun xctrace` does not invoke `AcquireDeviceUsageAssertionAction` on a cold wireless device: `xctrace list devices` reports it under `== Devices Offline ==`, and `xctrace record` prints `Waiting for device to boot` before exiting `13` (`Timed out waiting for device to boot`) with an empty `.trace`. Use the read-only warm-up wrapper instead:
```sh
./scripts/xctrace-wifi-record.sh --device "<device-name-or-UDID>" \
  --template 'Logging' --all-processes --time-limit 20s --output out.trace --no-prompt
```
The wrapper runs `xcrun devicectl device info lockState` immediately before `xctrace record` so the tunnel is up inside CoreDevice's 10s grace window and `xctrace` acquires its own `DTServiceHub` usage assertion, with automatic retry on cold-tunnel races. On separate L3 subnets, start `./scripts/coredevice-subnet-relay.sh` first. To export `os-log` rows from the trace, redirect stdout (Xcode's `xctrace export` can intermittently SIGSEGV with exit `139` when using `--output`):
```sh
xcrun xctrace export --input out.trace \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-log"]' > oslog.xml
```
Run unit tests with `./scripts/test_xctrace_wifi_record.sh`.

## Control & Live Feedback Endpoints (`127.0.0.1:8101` & `:8100`)

* **WDA API (`:8100`):** `/{status,screenshot,source,actions,wda/tap/0,wda/dragfromtoforduration,wda/homescreen,wda/keys,wda/apps/launch,wda/authorize,wda/heal}`
* **Live Agent State (`:8101`):**
  * `POST /agent-state` `{"state":"cooking|acting|needs_user|done|idle","summary":"Check T3 Code","action":"tap","targetApp":"T3 Code"}`
  * `GET /agent-state` — current state snapshot (also mirrored in `GET /status`).
  * Automatic inference: every WDA action automatically pulses `acting` → `cooking` (15s decay to `idle`) even when callers don't post `/agent-state` explicitly.
* **Runtime Self-Heal (`:8101`):** `POST /heal` — re-authorizes Automation Mode, restarts audio keepalive, and returns live health.
* **Live Screen & Session (`:8101`):** `GET /frame.jpg`, `GET /stream.mjpg`, `GET /view`, `GET /status`, `POST /stop`.
* **Agent-driven session restart (from the paired Mac):** `scripts/restart-bridge-session.sh --device "<iPhone name>"` relaunches the app over CoreDevice with `t3bridge://start` and waits for the new session. Use it when `POST /heal` succeeds but calls still hang.
  * It refuses while the phone is paused or locked, and when no session is running, so it never undoes a deliberate Pause or Stop. `--check` runs only those checks.
  * iOS may still ask for Face ID or the passcode (always, if a pairing file is stored). The script reports that and does not try to get around it.

## Known iOS 18 Limitations

* **No automated non-iCloud shortcut import (`t3-shortcut-import --import`):** On iOS 18, `shortcuts://import-shortcut?url=` rejects non-iCloud HTTPS URLs with `"Import Failed: The shortcut URL provided was invalid."` even for valid signed `.shortcut` files (gateway returns `"importUrl":""`). `t3-shortcut-import --import` opens the staged HTTPS `publicUrl` (`/dl/<token>.shortcut`) via `POST /wda/url` instead and outputs `"imported":false,"opened":true,"requiresManualTaps":true,"verifiedOnDevice":false`. Completing the download and **Add Shortcut** flow requires manual taps on the phone (for example, Safari Download -> Files/Downloads -> Share -> Shortcuts -> Add Shortcut) and direct HTTPS opening via `/wda/url` has **not** been verified on a device.
* **No `App-prefs:` / `prefs:root=` Settings pane deep links:** On iOS 18, `POST /wda/url` with `App-prefs:` URLs (such as `App-prefs:ACCESSIBILITY`) returns success, but Settings discards the route (`Route provider ApplicationPrefsURLRoute.Type discarded url`) and reopens its last screen. `prefs:root=...` fails with `"Operation not permitted"`. Navigate Settings through UI actions instead.

## Security & Open-Source Hygiene

- Deep-link `t3bridge://auth` rejects gateway hosts not already configured in the app's trusted profiles.
- Never commit `ios/Config/Local.xcconfig`, `*.mobiledevicepairing`, `*.key`, `*.pem`, `data/`, `target/`, or `build/` (enforced via `.gitignore`).
- Licensed under the [MIT License](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
