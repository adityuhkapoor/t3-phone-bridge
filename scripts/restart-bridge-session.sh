#!/usr/bin/env bash
# Relaunch T3 Bridge on a paired iPhone from its Mac and start a fresh session, with no taps.
#
# A wedged testmanagerd session cannot be re-opened in-process, so the app has to be relaunched.
# This never overrides the person holding the phone: it refuses while they have paused the agent,
# while the phone is locked, and when no session is running (they may have pressed Stop).
set -euo pipefail

CTL="${T3_PHONE_CTL_URL:-http://127.0.0.1:8101}"
XCRUN="${T3_XCRUN:-/usr/bin/xcrun}"
DEVICE="${T3_PHONE_DEVICE:-}"
BUNDLE="${T3_BRIDGE_BUNDLE_ID:-}"
WAIT_SECS="${T3_RESTART_WAIT_SECS:-45}"
CHECK=0
COLD_START=0

usage() {
  cat <<'USAGE'
Usage: scripts/restart-bridge-session.sh --device <name|udid> [--bundle-id <id>] [--check] [--start]

  --device     iPhone name or identifier (or T3_PHONE_DEVICE)
  --bundle-id  App id (or T3_BRIDGE_BUNDLE_ID; default: APP_BUNDLE_PREFIX in ios/Config/Local.xcconfig)
  --check      Run every safety check, then stop before touching the phone
  --start      Also allow starting when no session is running. Only pass this when the person asked
               for it: the gateway cannot tell a crash from a deliberate Stop.

Exit codes: 0 session is back and authorized   2 bad usage or configuration
            3 gateway unreachable              4 paused or locked: leave the phone alone
            5 no session running (see --start) 6 back, but iOS wants Face ID / passcode
            7 not back in time                 8 could not launch the app
Env: T3_PHONE_CTL_URL (default http://127.0.0.1:8101), T3_RESTART_WAIT_SECS (default 45)
USAGE
}

fail() { local code="$1"; shift; echo "error: $*" >&2; exit "$code"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device|--bundle-id)
      [[ $# -ge 2 ]] || fail 2 "missing value for $1"
      if [[ "$1" == "--device" ]]; then DEVICE="$2"; else BUNDLE="$2"; fi
      shift 2 ;;
    --check) CHECK=1; shift ;;
    --start) COLD_START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; fail 2 "unknown argument: $1" ;;
  esac
done

if [[ -z "$BUNDLE" ]]; then
  CONFIG="$(cd "$(dirname "$0")/.." && pwd)/ios/Config/Local.xcconfig"
  if [[ -f "$CONFIG" ]]; then
    PREFIX="$(sed -nE 's/^[[:space:]]*APP_BUNDLE_PREFIX[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p' "$CONFIG" | tail -1)"
    if [[ -n "$PREFIX" ]]; then BUNDLE="${PREFIX}.app"; fi
  fi
fi
[[ -n "$DEVICE" ]] || fail 2 "pass --device or set T3_PHONE_DEVICE"
[[ -n "$BUNDLE" ]] || fail 2 "pass --bundle-id or set T3_BRIDGE_BUNDLE_ID"
[[ "$WAIT_SECS" =~ ^[0-9]+$ ]] || fail 2 "T3_RESTART_WAIT_SECS must be a whole number"

STATUS=""
fetch_status() { STATUS="$(curl -fsS -m 3 "${CTL}/status" 2>/dev/null)"; }
# Prints a top-level field, or nothing when it is missing or the body is not JSON.
field() { plutil -extract "$1" raw -o - - 2>/dev/null <<<"$STATUS" || true; }

fetch_status || fail 3 "gateway unreachable at ${CTL}"
CONNECTED="$(field bridgeConnected)"
BEFORE="$(field wsConnects)"
[[ -n "$CONNECTED" && "$BEFORE" =~ ^[0-9]+$ ]] || fail 3 "unexpected /status reply from ${CTL}"
[[ "$(field paused)" != "true" ]] || fail 4 "the agent is paused on the phone"
[[ "$(field locked)" != "true" ]] || fail 4 "the phone is locked"
if [[ "$CONNECTED" != "true" && "$COLD_START" -eq 0 ]]; then
  fail 5 "no session is running; it may have been stopped on purpose"
fi

if [[ "$CHECK" -eq 1 ]]; then
  echo "ok: safe to restart the session"
  exit 0
fi

"$XCRUN" devicectl device process launch --device "$DEVICE" --terminate-existing \
  --payload-url "t3bridge://start" "$BUNDLE" >/dev/null || fail 8 "devicectl could not launch the app"

# The gateway holds the old socket briefly, so only a new connection counts as the restarted session.
DEADLINE=$((SECONDS + WAIT_SECS))
BACK=0
while [[ "$SECONDS" -lt "$DEADLINE" ]]; do
  sleep 1
  fetch_status || continue
  NOW_CONNECTS="$(field wsConnects)"
  [[ "$NOW_CONNECTS" =~ ^[0-9]+$ ]] || continue
  if [[ "$NOW_CONNECTS" -gt "$BEFORE" && "$(field bridgeConnected)" == "true" ]]; then
    BACK=1
    if [[ "$(field wdaReady)" == "true" && "$(field wdaAuthorized)" == "true" ]]; then
      echo "ok: session restarted"
      exit 0
    fi
  fi
done

if [[ "$BACK" -eq 1 ]]; then
  fail 6 "session is back but automation needs Face ID or the passcode on the phone"
fi
fail 7 "no new session after ${WAIT_SECS}s; the phone is probably waiting for Face ID"
