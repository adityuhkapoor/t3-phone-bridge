#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Frees any heap-allocated C string returned by t3bridge_*.
void t3bridge_free_string(char *s);

// Local WDA probe (legacy bridge100/loopback :49152 fields always report false).
// Returns malloc'd JSON string (free with t3bridge_free_string).
char *t3bridge_probe_bridge100(void);

// Local WDA diagnostic probe (returns JSON compatible with Swift Gate0ProbeReport).
// Returns malloc'd JSON string (free with t3bridge_free_string).
char *t3bridge_probe_all_interfaces(void);

// Starts a full T3 Phone Bridge session on background Blood threads (non-blocking).
//   pairing_path:     unused (kept for ABI compatibility, nullable)
//   ddi_dir:          unused (kept for ABI compatibility, nullable)
//   runner_bundle_id: unused (kept for ABI compatibility, nullable)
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

// Wakes the WSS reconnect loop and health poller immediately with an active 450ms probe
// (call from NWPathMonitor on Wi-Fi/5G/Hotspot/VPN path transitions).
void t3bridge_notify_network_change(void);

// Wakes the diff-only local WDA health poller immediately (without touching the WSS socket)
// so pause/lock/authorization transitions propagate in a diff-only `hello` within milliseconds.
void t3bridge_notify_health_change(void);

// Hot-swaps a refreshed JWT token for subsequent WSS reconnects and immediately wakes
// an auth_expired session. Returns 0 on success, <0 on invalid arg / no session.
int32_t t3bridge_update_jwt(const char *jwt_token);

// Stops any active session cleanly (closes WSS, joins background threads).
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

// Optional push notification callback fired immediately (lock-free, outside metrics mutex)
// whenever agent_state, connection state, auth_expired, or wda_ready/wda_authorized changes.
// Pass NULL to unregister. Safe to call t3bridge_status_json() inside the callback.
typedef void (*t3bridge_status_cb_t)(void *ctx);
void t3bridge_set_status_callback(t3bridge_status_cb_t cb, void *ctx);

#ifdef __cplusplus
}
#endif
