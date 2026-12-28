# Third-Party Notices

This project includes or builds against the following third-party open-source components:

- **`jkcoxson/idevice`** (MIT License) — Vendored under `core/vendor/idevice/` with local extensions (`XCUITestService::run_with_rsd` and `XCUITestService::authorize_pid_rsd`) for optional RemotePairing / RSD fallback and syslog streaming.
- **Rust crate ecosystem** (`tokio`, `tokio-tungstenite`, `axum`, `rustls`, `ring`, `ciborium`, `p256`, `serde`, `serde_json`, `base64`, `libc`) — Used under their respective MIT / Apache-2.0 / ISC licenses as declared in `core/Cargo.toml` and `gateway/Cargo.toml`.

All network interface enumeration (`getifaddrs` / `IPV6_BOUND_IF`) and in-process `XCTRunnerDaemonSession` / `XCUIDevice.automationModeInterface` bindings in `core/` and `ios/` are implemented clean-room against documented POSIX APIs and public Apple runtime introspection. No AGPL-licensed source code is included.
