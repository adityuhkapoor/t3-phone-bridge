# Third-Party Notices

This project builds with the following open-source components:

- **Blood standard library & official packages** (`std`, `http`, `tls`, `cbor`) — Used under their respective permissive open-source licenses as declared in `blood/*/package.blood`.
- **Mozilla / WebPKI Root CA bundle** (`blood/core/src/roots.blood`) — Standard public WebPKI root certificates embedded for sandboxed iOS TLS 1.3 verification.

All network interface enumeration (`getifaddrs` / `IPV6_BOUND_IF`), in-process `XCTRunnerDaemonSession` / `XCUIDevice.automationModeInterface` bindings, WebSocket/HTTP wire engines, and WebAuthn ES256 verification in `blood/` and `ios/` are implemented clean-room against documented POSIX/RFC/W3C APIs and public Apple runtime introspection. No AGPL-licensed source code is included.
