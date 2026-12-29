#!/usr/bin/env bash
set -euo pipefail

# t3-phone-doctor.sh — Fast, read-only health check and guided fixer for
# t3-phone-bridge, gateway, and macOS iPhone Mirroring readiness.
# Zero third-party dependencies (standard macOS/POSIX tools, curl, python3).

FIX_MODE=0
ASSUME_YES=0

usage() {
    cat <<'EOF'
Usage: t3-phone-doctor.sh [OPTIONS]

Checks t3-phone-bridge gateway health, local CLI binaries, and macOS
iPhone Mirroring / AWDL readiness in under a second.

Options:
  --fix         Run guided fixes (auto-heals WDA if unlocked, disables
                macOS Firewall Stealth Mode, brings up awdl0).
  --yes, -y     Skip confirmation prompts for safe --fix actions.
  --help, -h    Show this help message and exit.

Environment:
  T3_PHONE_CTL_URL  Gateway control URL override
                    (default: probes http://127.0.0.1:8101, then :18101).
  NO_COLOR          Disable ANSI color output when set.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --fix)
            FIX_MODE=1
            shift
            ;;
        --yes|-y)
            ASSUME_YES=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

# Color setup (disabled when non-TTY or NO_COLOR is set)
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_GREEN=$'\033[32m'
    C_AMBER=$'\033[33m'
    C_RED=$'\033[31m'
else
    C_RESET=""
    C_BOLD=""
    C_DIM=""
    C_GREEN=""
    C_AMBER=""
    C_RED=""
fi

ok()   { printf '  %s●%s %-22s %s\n' "$C_GREEN" "$C_RESET" "$1" "$2"; }
warn() { printf '  %s▲%s %-22s %s\n' "$C_AMBER" "$C_RESET" "$1" "$2"; }
fail() { printf '  %s✖%s %-22s %s\n' "$C_RED"   "$C_RESET" "$1" "$2"; }
info() { printf '  %s·%s %-22s %s\n' "$C_DIM"   "$C_RESET" "$1" "$2"; }
hdr()  { printf '\n%s%s%s\n' "$C_BOLD" "$1" "$C_RESET"; }

confirm() {
    local prompt="$1"
    if [[ "$ASSUME_YES" -eq 1 ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        printf '  %s(non-interactive stdin; re-run with --yes to apply)%s\n' "$C_DIM" "$C_RESET"
        return 1
    fi
    local reply=""
    read -r -p "  ${prompt} [y/N] " reply
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

NEXT_STEPS=()
add_step() {
    NEXT_STEPS+=("$1")
}

# ============================================================================
# Section 1: Phone Bridge & Gateway
# ============================================================================
hdr "Phone Bridge & Gateway"

CTL_URL=""
STATUS_JSON=""

candidates=()
if [[ -n "${T3_PHONE_CTL_URL:-}" ]]; then
    candidates+=("${T3_PHONE_CTL_URL%/}")
else
    candidates+=("http://127.0.0.1:8101" "http://127.0.0.1:18101")
fi

for url in "${candidates[@]}"; do
    if resp="$(curl -fsS --max-time 2 "${url}/status" 2>/dev/null)"; then
        CTL_URL="$url"
        STATUS_JSON="$resp"
        break
    fi
done

BRIDGE_CONNECTED="false"
WDA_AUTH="false"
WDA_READY="false"
LOCKED="false"
PAUSED="false"

if [[ -n "$CTL_URL" && -n "$STATUS_JSON" ]]; then
    ok "Gateway" "reachable (${CTL_URL})"

    if ! command -v python3 >/dev/null 2>&1; then
        parsed="NO_PYTHON"
    else
        parsed="$(printf '%s' "$STATUS_JSON" | python3 -c '
import json, sys

try:
    d = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR")
    sys.exit(0)

if not isinstance(d, dict):
    print("PARSE_ERROR")
    sys.exit(0)

def as_bool(v):
    return "true" if bool(v) else "false"

def clean(v):
    return str(v).replace("\t", " ").replace("\n", " ").strip()

bridge = as_bool(d.get("bridgeConnected", False))
wda_auth = as_bool(d.get("wdaAuthorized", False))
wda_ready = as_bool(d.get("wdaReady", False))
locked = as_bool(d.get("locked", False))
paused = as_bool(d.get("paused", False))

stealth_val = None
for k in ("stealth", "stealthMode", "oledStealth"):
    if k in d and d[k] is not None:
        stealth_val = d[k]
        break
if stealth_val is None:
    stealth = "unreported"
elif isinstance(stealth_val, bool):
    stealth = "on" if stealth_val else "off"
else:
    stealth = clean(stealth_val)

batt_val = None
for k in ("batteryPct", "batteryPercent", "battery", "batteryLevel"):
    if k in d and d[k] is not None:
        batt_val = d[k]
        break
if batt_val is None:
    battery = "unreported"
elif isinstance(batt_val, (int, float)) and not isinstance(batt_val, bool):
    pct = batt_val * 100.0 if (0.0 <= batt_val <= 1.0 and isinstance(batt_val, float)) else float(batt_val)
    battery = f"{round(pct)}%"
else:
    battery = clean(batt_val)

rtt_val = d.get("rttMs")
if isinstance(rtt_val, (int, float)) and not isinstance(rtt_val, bool):
    rtt = f"{int(round(rtt_val))} ms"
else:
    rtt = "n/a"

print("\t".join([bridge, wda_auth, wda_ready, locked, paused, stealth, battery, rtt]))
')" || parsed="PARSE_ERROR"
    fi

    if [[ "$parsed" == "NO_PYTHON" ]]; then
        warn "Status JSON" "python3 not found on PATH; cannot parse /status response"
    elif [[ "$parsed" == "PARSE_ERROR" || -z "$parsed" ]]; then
        warn "Status JSON" "could not parse /status response"
    else
        IFS=$'\t' read -r BRIDGE_CONNECTED WDA_AUTH WDA_READY LOCKED PAUSED STEALTH BATTERY RTT <<< "$parsed"

        if [[ "$BRIDGE_CONNECTED" == "true" ]]; then
            ok "Bridge" "connected"
        else
            fail "Bridge" "disconnected"
            add_step "Open the bridge app on the iPhone to reconnect."
        fi

        if [[ "$WDA_AUTH" == "true" && "$WDA_READY" == "true" ]]; then
            ok "WDA" "authorized & ready"
        elif [[ "$WDA_AUTH" == "true" ]]; then
            warn "WDA" "authorized, not ready yet"
        else
            warn "WDA" "unauthorized (needs heal/auth)"
            if [[ "$BRIDGE_CONNECTED" == "true" && "$LOCKED" == "false" && "$PAUSED" == "false" ]]; then
                add_step "Run with --fix to trigger POST ${CTL_URL}/heal."
            fi
        fi

        if [[ "$LOCKED" == "true" && "$PAUSED" == "true" ]]; then
            warn "State" "locked & paused"
            add_step "Unlock the iPhone and resume the bridge session."
        elif [[ "$LOCKED" == "true" ]]; then
            warn "State" "locked"
            add_step "Unlock the iPhone."
        elif [[ "$PAUSED" == "true" ]]; then
            warn "State" "paused by user"
            add_step "Resume the bridge session on the iPhone."
        else
            ok "State" "unlocked & active"
        fi

        if [[ "$STEALTH" == "unreported" ]]; then
            info "Stealth mode" "not reported by gateway"
        elif [[ "$STEALTH" == "on" ]]; then
            info "Stealth mode" "on (OLED dimmed)"
        else
            info "Stealth mode" "${STEALTH}"
        fi

        if [[ "$BATTERY" == "unreported" ]]; then
            info "Battery" "not reported by gateway"
        else
            info "Battery" "${BATTERY}"
        fi

        info "RTT" "${RTT}"
    fi
else
    fail "Gateway" "unreachable (tried: ${candidates[*]})"
    add_step "Start the t3-phone-bridge gateway or set T3_PHONE_CTL_URL."
fi

if command -v t3-phone-mcp >/dev/null 2>&1; then
    ok "t3-phone-mcp" "found on PATH"
else
    warn "t3-phone-mcp" "not found on PATH"
fi

if command -v bgcua >/dev/null 2>&1; then
    ok "bgcua" "found on PATH"
else
    warn "bgcua" "not found on PATH"
fi

# ============================================================================
# Section 2: macOS Dark-Phone / iPhone Mirroring Readiness
# ============================================================================
OS_NAME="$(uname -s)"
STEALTH_MODE_ON=0
AWDL_DOWN=0
AWDL_ACTIVE=0
MIRRORING_RUNNING=0

if [[ "$OS_NAME" == "Darwin" ]]; then
    hdr "macOS iPhone Mirroring Readiness"

    # en0 Wi-Fi link status (fast check, no slow system_profiler)
    en0_out="$(ifconfig en0 2>/dev/null || true)"
    if [[ -n "$en0_out" ]] && printf '%s\n' "$en0_out" | grep -q 'status: active'; then
        ok "Wi-Fi (en0)" "active"
    else
        warn "Wi-Fi (en0)" "inactive or unavailable"
        add_step "Enable Wi-Fi on this Mac for iPhone Mirroring AWDL handshakes."
    fi

    # awdl0 status
    awdl_out="$(ifconfig awdl0 2>/dev/null || true)"
    if [[ -z "$awdl_out" ]]; then
        warn "AWDL (awdl0)" "interface not present"
    else
        awdl_flags="$(printf '%s\n' "$awdl_out" | head -n 1)"
        awdl_is_up=0
        if printf '%s\n' "$awdl_flags" | grep -qE '[<,]UP[,>]'; then
            awdl_is_up=1
        fi
        if printf '%s\n' "$awdl_out" | grep -q 'status: active'; then
            AWDL_ACTIVE=1
        fi

        if [[ "$awdl_is_up" -eq 1 && "$AWDL_ACTIVE" -eq 1 ]]; then
            ok "AWDL (awdl0)" "UP & active"
        elif [[ "$awdl_is_up" -eq 1 ]]; then
            warn "AWDL (awdl0)" "UP, status inactive (idle until Continuity starts)"
        else
            AWDL_DOWN=1
            fail "AWDL (awdl0)" "DOWN (interface disabled)"
            add_step "Run with --fix (or: sudo ifconfig awdl0 up)."
        fi
    fi

    # Application Firewall Stealth Mode
    fw_bin="/usr/libexec/ApplicationFirewall/socketfilterfw"
    if [[ -x "$fw_bin" ]]; then
        fw_out="$("$fw_bin" --getstealthmode 2>/dev/null || true)"
        if printf '%s\n' "$fw_out" | grep -qiE 'stealth mode is on|stealth mode.*enabled'; then
            STEALTH_MODE_ON=1
            fail "Firewall Stealth" "ON — Firewall Stealth Mode blocks iPhone Mirroring AWDL handshakes"
            add_step "Run with --fix (or: sudo ${fw_bin} --setstealthmode off)."
        elif printf '%s\n' "$fw_out" | grep -qiE 'stealth mode is off|stealth mode.*disabled'; then
            STEALTH_MODE_ON=0
            ok "Firewall Stealth" "off"
        else
            warn "Firewall Stealth" "unknown (${fw_out:-no output})"
        fi
    else
        info "Firewall Stealth" "socketfilterfw not available"
    fi

    # iPhone Mirroring app + Continuity defaults (no sensitive values printed)
    if pgrep -x "iPhone Mirroring" >/dev/null 2>&1; then
        MIRRORING_RUNNING=1
        ok "iPhone Mirroring" "running"
    elif [[ -d "/System/Applications/iPhone Mirroring.app" ]]; then
        info "iPhone Mirroring" "installed, not running"
    else
        warn "iPhone Mirroring" "app not found in /System/Applications"
    fi

    if defaults read com.apple.ScreenContinuity >/dev/null 2>&1; then
        ok "ScreenContinuity" "paired / configured"
    else
        info "ScreenContinuity" "no defaults found (pair once in iPhone Mirroring)"
    fi

    # Advisory: active VPN when AWDL is inactive
    if [[ "$AWDL_ACTIVE" -eq 0 ]]; then
        if scutil --nc list 2>/dev/null | grep -q '(Connected)'; then
            warn "VPN" "active while awdl0 is inactive (some VPNs disrupt AWDL handshakes)"
        fi
    fi
fi

# ============================================================================
# Optional Guided Fix Mode (--fix)
# ============================================================================
if [[ "$FIX_MODE" -eq 1 ]]; then
    hdr "Guided Fixes"
    did_anything=0
    fix_failed=0

    # 1. Auto-heal WDA when bridge is connected, unlocked, not paused, and unauthorized (no sudo)
    if [[ -n "$CTL_URL" && "$BRIDGE_CONNECTED" == "true" && "$LOCKED" == "false" && "$PAUSED" == "false" && "$WDA_AUTH" == "false" ]]; then
        did_anything=1
        printf '  %s→%s Calling POST %s/heal (no sudo required)...\n' "$C_DIM" "$C_RESET" "$CTL_URL"
        heal_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -X POST "${CTL_URL}/heal" || true)"
        if [[ "$heal_code" =~ ^2[0-9][0-9]$ ]]; then
            ok "WDA Heal" "succeeded (HTTP ${heal_code})"
        else
            fail "WDA Heal" "failed (HTTP ${heal_code:-err})"
            fix_failed=1
        fi
    fi

    # 2. macOS Firewall Stealth Mode & awdl0
    if [[ "$OS_NAME" == "Darwin" ]]; then
        fw_bin="/usr/libexec/ApplicationFirewall/socketfilterfw"
        mac_fixed=0

        if [[ "$STEALTH_MODE_ON" -eq 1 ]]; then
            did_anything=1
            printf '  %sCommand:%s sudo %s --setstealthmode off\n' "$C_BOLD" "$C_RESET" "$fw_bin"
            if confirm "Disable macOS Firewall Stealth Mode?"; then
                if sudo "$fw_bin" --setstealthmode off; then
                    ok "Firewall Stealth" "turned off"
                    mac_fixed=1
                else
                    fail "Firewall Stealth" "command failed"
                    fix_failed=1
                fi
            else
                info "Firewall Stealth" "skipped"
            fi
        fi

        if [[ "$AWDL_DOWN" -eq 1 ]]; then
            did_anything=1
            printf '  %sCommand:%s sudo ifconfig awdl0 up\n' "$C_BOLD" "$C_RESET"
            if confirm "Bring up awdl0 interface?"; then
                if sudo ifconfig awdl0 up; then
                    ok "AWDL (awdl0)" "brought up"
                    mac_fixed=1
                else
                    fail "AWDL (awdl0)" "command failed"
                    fix_failed=1
                fi
            else
                info "AWDL (awdl0)" "skipped"
            fi
        fi

        if [[ "$mac_fixed" -eq 1 && "$MIRRORING_RUNNING" -eq 0 && -d "/System/Applications/iPhone Mirroring.app" ]]; then
            if [[ "$ASSUME_YES" -eq 1 ]]; then
                info "iPhone Mirroring" "run: open -a \"iPhone Mirroring\""
            elif confirm "Open iPhone Mirroring.app now?"; then
                open -a "iPhone Mirroring"
                ok "iPhone Mirroring" "launched"
            fi
        fi
    fi

    if [[ "$did_anything" -eq 0 ]]; then
        ok "Fixes" "nothing actionable needed"
    fi

    exit "$fix_failed"
fi

# ============================================================================
# Next Steps Summary (Read-Only Mode)
# ============================================================================
hdr "Next Steps"
if [[ "${#NEXT_STEPS[@]}" -eq 0 ]]; then
    ok "Ready" "all checked systems look healthy"
else
    for step in "${NEXT_STEPS[@]}"; do
        printf '  %s→%s %s\n' "$C_AMBER" "$C_RESET" "$step"
    done
fi
printf '\n'
