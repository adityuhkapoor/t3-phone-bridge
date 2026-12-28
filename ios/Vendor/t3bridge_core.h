#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Frees any heap-allocated C string returned by t3bridge_*.
void t3bridge_free_string(char *s);

// Gate 0 probe: tests AF_INET6 dual-stack IPV6_BOUND_IF=lo0 -> ::ffff:172.20.10.1:{49152,62078},
// IPv4 10.7.0.1:{49152,62078}, and local WDA 127.0.0.1:8100.
// Returns malloc'd JSON string (free with t3bridge_free_string).
char *t3bridge_probe_bridge100(void);

// Universal on-device diagnostic probe: enumerates every IFF_UP interface via getifaddrs()
// and probes direct IPv4, AF_INET6 IPV6_BOUND_IF=lo0 (::ffff:<ip>), and scoped fe80::%if
// on ports 49152 & 62078 in parallel, plus 10.7.0.1 and 127.0.0.1:8100.
// Returns malloc'd JSON string (free with t3bridge_free_string).
char *t3bridge_probe_all_interfaces(void);

// Starts a full T3 Phone Bridge session on a background Tokio runtime (non-blocking).
//   pairing_path:     path to .mobiledevicepairing / RPPairing plist (nullable for screen-only mode)
//   ddi_dir:          path to cached Personalized DDI folder (nullable)
//   runner_bundle_id: XCTest runner bundle ID (nullable for screen-only mode)
//   gateway_wss_url:  e.g. "wss://host/ws/bridge"
//   jwt_token:        short-lived Passkey-minted JWT
// Returns 0 on success, <0 on invalid args or if already running.
int32_t t3bridge_start_session(
    const char *pairing_path,
    const char *ddi_dir,
    const char *runner_bundle_id,
    const char *gateway_wss_url,
    const char *jwt_token
);

// Wakes the WSS reconnect loop and L0-L4 WDA transport hot-promoter immediately
// (call from NWPathMonitor on Wi-Fi/5G/Hotspot/VPN path transitions).
void t3bridge_notify_network_change(void);

// Hot-swaps a refreshed JWT token for subsequent WSS reconnects without tearing down
// WDA, ReplayKit ingest, or syslog_relay. Returns 0 on success, <0 on invalid arg / no session.
int32_t t3bridge_update_jwt(const char *jwt_token);

// Stops any active session cleanly (closes WSS, cancels testmanagerd/syslog/ingest).
// Returns 0 on success.
int32_t t3bridge_stop_session(void);

// Directly pushes a compressed ReplayKit JPEG frame into the 1-slot latest-frame queue.
// Returns 0 if queued, <0 if no active session or invalid args.
int32_t t3bridge_push_frame(
    const uint8_t *jpeg,
    size_t len,
    uint32_t width,
    uint32_t height,
    uint64_t ts_ms
);

// Returns malloc'd JSON snapshot of current session state (free with t3bridge_free_string).
char *t3bridge_status_json(void);

#ifdef __cplusplus
}
#endif
