#!/usr/bin/env bash
set -euo pipefail

# t3-phone-doctor.sh — Fast, read-only health check, persistent SSH tunnel
# installer, and guided fixer for t3-phone-bridge, gateway, and macOS iPhone
# Mirroring readiness.
# Zero third-party dependencies (standard macOS/POSIX tools, curl, python3).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
XCCONFIG_PATH="${T3_PHONE_XCCONFIG:-${REPO_ROOT}/ios/Config/Local.xcconfig}"

TUNNEL_LABEL="com.t3bridge.gateway-tunnel"
TUNNEL_UNIT="t3bridge-gateway-tunnel.service"

FIX_MODE=0
ASSUME_YES=0
INSTALL_TUNNEL=0
UNINSTALL_TUNNEL=0
DRY_RUN=0
SSH_HOST_EXPLICIT=0
SSH_HOST_ARG=""
WDA_PORT=8100
CTL_PORT=8101
REMOTE_WDA_PORT=""
REMOTE_CTL_PORT=""

usage() {
    cat <<'EOF'
Usage: t3-phone-doctor.sh [OPTIONS]

Checks t3-phone-bridge gateway health, persistent SSH tunnel status, local
CLI binaries, and macOS iPhone Mirroring / AWDL readiness in under a second.

Options:
  --fix                     Run guided fixes (starts stopped tunnel service,
                            auto-heals WDA if unlocked, disables macOS
                            Firewall Stealth Mode, brings up awdl0).
  --yes, -y                 Skip confirmation prompts for safe --fix actions.
  --install-tunnel [HOST]   Install a persistent KeepAlive SSH tunnel service
                            (macOS LaunchAgent or Linux systemd --user unit)
                            forwarding local WDA & control ports to HOST.
                            Example: t3-phone-doctor.sh --install-tunnel gateway-host.example
                            If HOST is omitted, resolves T3_PHONE_TUNNEL_HOST
                            or T3_DEFAULT_GATEWAY_URL in ios/Config/Local.xcconfig.
  --uninstall-tunnel        Unload and remove the installed gateway tunnel
                            service.
  --wda-port PORT           Local WDA port to forward (default: 8100).
  --ctl-port PORT           Local control port to forward (default: 8101).
  --remote-wda-port PORT    Remote WDA port (default: same as --wda-port).
  --remote-ctl-port PORT    Remote control port (default: same as --ctl-port).
  --dry-run                 With --install-tunnel, print the generated service
                            definition to stdout without installing or loading.
  --help, -h                Show this help message and exit.

Environment:
  T3_PHONE_CTL_URL          Gateway control URL override
                            (default: probes http://127.0.0.1:8101, then :18101).
  T3_PHONE_TUNNEL_HOST      Default SSH host for --install-tunnel and hints.
  T3_PHONE_XCCONFIG         Override path to ios/Config/Local.xcconfig.
  NO_COLOR                  Disable ANSI color output when set.
EOF
}

is_known_flag() {
    case "$1" in
        --fix|--yes|-y|--help|-h|--install-tunnel|--install-tunnel=*|\
        --uninstall-tunnel|--wda-port|--wda-port=*|--ctl-port|--ctl-port=*|\
        --remote-wda-port|--remote-wda-port=*|--remote-ctl-port|--remote-ctl-port=*|\
        --dry-run|--)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

require_opt_arg() {
    local flag="$1"
    if [[ "$2" -lt 2 ]]; then
        printf 'Missing value for %s\n\n' "$flag" >&2
        usage >&2
        exit 2
    fi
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
        --install-tunnel)
            INSTALL_TUNNEL=1
            shift
            if [[ $# -gt 0 ]] && ! is_known_flag "$1"; then
                SSH_HOST_EXPLICIT=1
                SSH_HOST_ARG="$1"
                shift
            fi
            ;;
        --install-tunnel=*)
            INSTALL_TUNNEL=1
            SSH_HOST_EXPLICIT=1
            SSH_HOST_ARG="${1#*=}"
            shift
            ;;
        --uninstall-tunnel)
            UNINSTALL_TUNNEL=1
            shift
            ;;
        --wda-port)
            require_opt_arg "$1" "$#"
            WDA_PORT="$2"
            shift 2
            ;;
        --wda-port=*)
            WDA_PORT="${1#*=}"
            shift
            ;;
        --ctl-port)
            require_opt_arg "$1" "$#"
            CTL_PORT="$2"
            shift 2
            ;;
        --ctl-port=*)
            CTL_PORT="${1#*=}"
            shift
            ;;
        --remote-wda-port)
            require_opt_arg "$1" "$#"
            REMOTE_WDA_PORT="$2"
            shift 2
            ;;
        --remote-wda-port=*)
            REMOTE_WDA_PORT="${1#*=}"
            shift
            ;;
        --remote-ctl-port)
            require_opt_arg "$1" "$#"
            REMOTE_CTL_PORT="$2"
            shift 2
            ;;
        --remote-ctl-port=*)
            REMOTE_CTL_PORT="${1#*=}"
            shift
            ;;
        --dry-run)
            DRY_RUN=1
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

if [[ "$INSTALL_TUNNEL" -eq 1 && "$UNINSTALL_TUNNEL" -eq 1 ]]; then
    printf 'Cannot combine --install-tunnel and --uninstall-tunnel.\n' >&2
    exit 2
fi

if [[ -z "$REMOTE_WDA_PORT" ]]; then
    REMOTE_WDA_PORT="$WDA_PORT"
fi
if [[ -z "$REMOTE_CTL_PORT" ]]; then
    REMOTE_CTL_PORT="$CTL_PORT"
fi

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

# ============================================================================
# Tunnel Helpers (shared by --install-tunnel, --uninstall-tunnel, and doctor)
# ============================================================================
trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

xml_escape() {
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    s="${s//\"/&quot;}"
    s="${s//\'/&apos;}"
    printf '%s' "$s"
}

validate_ssh_host() {
    local host="$1"
    if [[ -z "$host" || "$host" == -* ]]; then
        return 1
    fi
    if [[ ! "$host" =~ ^([A-Za-z0-9._-]+@)?[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        return 1
    fi
    return 0
}

validate_port() {
    local port="$1"
    if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then
        return 1
    fi
    local p=$((10#$port))
    if [[ "$p" -gt 65535 ]]; then
        return 1
    fi
    return 0
}

is_local_host() {
    local raw="$1"
    local host="${raw#*@}"
    host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
    case "$host" in
        localhost|127.*|0.0.0.0|::1|\[::1\])
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

extract_host_from_xcconfig() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 1
    local line val
    line="$(grep -E '^[[:space:]]*T3_DEFAULT_GATEWAY_URL[[:space:]]*=' "$cfg" 2>/dev/null | tail -n 1 || true)"
    [[ -n "$line" ]] || return 1
    val="${line#*=}"
    # Handle Xcode .xcconfig comment-escape trick (https:/$()/host:port)
    val="${val//\$()/}"
    val="$(trim_ws "$val")"
    # Strip optional surrounding quotes
    if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then
        val="${val#\"}"
        val="${val%\"}"
    elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then
        val="${val#\'}"
        val="${val%\'}"
    fi
    val="$(trim_ws "$val")"
    [[ -n "$val" ]] || return 1
    # Strip URL scheme (e.g. https://, http://, wss://, ws://)
    if [[ "$val" == *"://"* ]]; then
        val="${val#*://}"
    fi
    # Strip path, query, fragment, and trailing // comments
    val="${val%%/*}"
    val="${val%%\?*}"
    val="${val%%#*}"
    val="$(trim_ws "$val")"
    # Strip trailing :port
    val="${val%%:*}"
    val="$(trim_ws "$val")"
    [[ -n "$val" ]] || return 1
    printf '%s' "$val"
}

resolve_tunnel_host() {
    if [[ "$SSH_HOST_EXPLICIT" -eq 1 ]]; then
        printf '%s' "$SSH_HOST_ARG"
        return 0
    fi
    if [[ -n "${T3_PHONE_TUNNEL_HOST:-}" ]]; then
        printf '%s' "$T3_PHONE_TUNNEL_HOST"
        return 0
    fi
    local extracted=""
    if extracted="$(extract_host_from_xcconfig "$XCCONFIG_PATH" 2>/dev/null)"; then
        if ! is_local_host "$extracted"; then
            printf '%s' "$extracted"
            return 0
        fi
    fi
    return 1
}

render_launchd_plist() {
    local label="$1"
    local ssh_bin="$2"
    local wda_p="$3"
    local rwda_p="$4"
    local ctl_p="$5"
    local rctl_p="$6"
    local host="$7"
    local log_path="$8"

    local e_label e_ssh e_fwd_wda e_fwd_ctl e_host e_log
    e_label="$(xml_escape "$label")"
    e_ssh="$(xml_escape "$ssh_bin")"
    e_fwd_wda="$(xml_escape "127.0.0.1:${wda_p}:127.0.0.1:${rwda_p}")"
    e_fwd_ctl="$(xml_escape "127.0.0.1:${ctl_p}:127.0.0.1:${rctl_p}")"
    e_host="$(xml_escape "$host")"
    e_log="$(xml_escape "$log_path")"

    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${e_label}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${e_ssh}</string>
        <string>-N</string>
        <string>-o</string>
        <string>BatchMode=yes</string>
        <string>-o</string>
        <string>ControlMaster=no</string>
        <string>-o</string>
        <string>ControlPath=none</string>
        <string>-o</string>
        <string>ExitOnForwardFailure=yes</string>
        <string>-o</string>
        <string>ServerAliveInterval=15</string>
        <string>-o</string>
        <string>ServerAliveCountMax=3</string>
        <string>-L</string>
        <string>${e_fwd_wda}</string>
        <string>-L</string>
        <string>${e_fwd_ctl}</string>
        <string>${e_host}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>StandardOutPath</key>
    <string>${e_log}</string>
    <key>StandardErrorPath</key>
    <string>${e_log}</string>
</dict>
</plist>
EOF
}

render_systemd_unit() {
    local ssh_bin="$1"
    local wda_p="$2"
    local rwda_p="$3"
    local ctl_p="$4"
    local rctl_p="$5"
    local host="$6"

    cat <<EOF
[Unit]
Description=T3 Phone Bridge Gateway SSH Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${ssh_bin} -N -o BatchMode=yes -o ControlMaster=no -o ControlPath=none -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -L 127.0.0.1:${wda_p}:127.0.0.1:${rwda_p} -L 127.0.0.1:${ctl_p}:127.0.0.1:${rctl_p} ${host}
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
}

wait_for_gateway() {
    local port="$1"
    local attempts=10
    local i
    for ((i = 1; i <= attempts; i++)); do
        if curl -fsS --max-time 1 "http://127.0.0.1:${port}/status" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

read_plist_label() {
    local plist="$1"
    local fallback
    fallback="$(basename "$plist" .plist)"
    if command -v plutil >/dev/null 2>&1; then
        local val
        val="$(plutil -extract Label raw -o - "$plist" 2>/dev/null || true)"
        if [[ -n "$val" ]]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    printf '%s' "$fallback"
}

OS_NAME="${T3_PHONE_OS_OVERRIDE:-$(uname -s)}"

# ============================================================================
# Subcommand: --install-tunnel
# ============================================================================
if [[ "$INSTALL_TUNNEL" -eq 1 ]]; then
    if ! validate_port "$WDA_PORT"; then
        printf 'Invalid --wda-port: %s (expected 1..65535)\n' "$WDA_PORT" >&2
        exit 2
    fi
    if ! validate_port "$CTL_PORT"; then
        printf 'Invalid --ctl-port: %s (expected 1..65535)\n' "$CTL_PORT" >&2
        exit 2
    fi
    if ! validate_port "$REMOTE_WDA_PORT"; then
        printf 'Invalid --remote-wda-port: %s (expected 1..65535)\n' "$REMOTE_WDA_PORT" >&2
        exit 2
    fi
    if ! validate_port "$REMOTE_CTL_PORT"; then
        printf 'Invalid --remote-ctl-port: %s (expected 1..65535)\n' "$REMOTE_CTL_PORT" >&2
        exit 2
    fi

    tunnel_host=""
    if ! tunnel_host="$(resolve_tunnel_host)"; then
        printf 'Could not determine SSH host.\n' >&2
        printf 'Pass an explicit host (e.g. --install-tunnel gateway-host.example), set T3_PHONE_TUNNEL_HOST, or configure a remote T3_DEFAULT_GATEWAY_URL in %s.\n' "$XCCONFIG_PATH" >&2
        exit 2
    fi

    if ! validate_ssh_host "$tunnel_host"; then
        printf 'Invalid SSH host: %s (allowed: letters, digits, ., _, @, -; must not be empty or start with - or start/end with @)\n' "$tunnel_host" >&2
        exit 2
    fi

    if [[ "$OS_NAME" == "Darwin" ]]; then
        ssh_bin="/usr/bin/ssh"
        log_dir="${HOME}/Library/Logs/t3-phone-bridge"
        log_path="${log_dir}/gateway-tunnel.log"
        agent_dir="${HOME}/Library/LaunchAgents"
        plist_path="${agent_dir}/${TUNNEL_LABEL}.plist"

        if [[ "$DRY_RUN" -eq 1 ]]; then
            render_launchd_plist "$TUNNEL_LABEL" "$ssh_bin" "$WDA_PORT" "$REMOTE_WDA_PORT" "$CTL_PORT" "$REMOTE_CTL_PORT" "$tunnel_host" "$log_path"
            exit 0
        fi

        hdr "Install Gateway Tunnel (macOS LaunchAgent)"
        mkdir -p "$agent_dir" "$log_dir"
        tmp_plist="${plist_path}.tmp.$$"
        render_launchd_plist "$TUNNEL_LABEL" "$ssh_bin" "$WDA_PORT" "$REMOTE_WDA_PORT" "$CTL_PORT" "$REMOTE_CTL_PORT" "$tunnel_host" "$log_path" > "$tmp_plist"
        mv -f "$tmp_plist" "$plist_path"
        ok "Plist" "wrote ${plist_path}"

        uid_num="$(id -u)"
        launchctl bootout "gui/${uid_num}/${TUNNEL_LABEL}" >/dev/null 2>&1 || true
        if launchctl bootstrap "gui/${uid_num}" "$plist_path"; then
            ok "LaunchAgent" "loaded ${TUNNEL_LABEL}"
        else
            fail "LaunchAgent" "launchctl bootstrap failed for ${plist_path}"
            exit 1
        fi

        if wait_for_gateway "$CTL_PORT"; then
            ok "Gateway" "reachable at http://127.0.0.1:${CTL_PORT}/status"
        else
            warn "Gateway" "not reachable on :${CTL_PORT} after 5s (check ${log_path})"
            info "SSH Hint" "verify passwordless SSH: ssh -o BatchMode=yes ${tunnel_host} true"
        fi
        exit 0
    elif [[ "$OS_NAME" == "Linux" ]]; then
        ssh_bin="$(command -v ssh 2>/dev/null || printf '/usr/bin/ssh')"
        unit_dir="${HOME}/.config/systemd/user"
        unit_path="${unit_dir}/${TUNNEL_UNIT}"

        if [[ "$DRY_RUN" -eq 1 ]]; then
            render_systemd_unit "$ssh_bin" "$WDA_PORT" "$REMOTE_WDA_PORT" "$CTL_PORT" "$REMOTE_CTL_PORT" "$tunnel_host"
            exit 0
        fi

        hdr "Install Gateway Tunnel (systemd --user)"
        mkdir -p "$unit_dir"
        tmp_unit="${unit_path}.tmp.$$"
        render_systemd_unit "$ssh_bin" "$WDA_PORT" "$REMOTE_WDA_PORT" "$CTL_PORT" "$REMOTE_CTL_PORT" "$tunnel_host" > "$tmp_unit"
        mv -f "$tmp_unit" "$unit_path"
        ok "Unit" "wrote ${unit_path}"

        if systemctl --user daemon-reload && systemctl --user enable --now "$TUNNEL_UNIT"; then
            ok "systemd" "enabled & started ${TUNNEL_UNIT}"
        else
            fail "systemd" "failed to enable/start ${TUNNEL_UNIT}"
            exit 1
        fi

        if wait_for_gateway "$CTL_PORT"; then
            ok "Gateway" "reachable at http://127.0.0.1:${CTL_PORT}/status"
        else
            warn "Gateway" "not reachable on :${CTL_PORT} after 5s (check: journalctl --user -u ${TUNNEL_UNIT})"
            info "SSH Hint" "verify passwordless SSH: ssh -o BatchMode=yes ${tunnel_host} true"
        fi
        exit 0
    else
        printf 'Unsupported OS for --install-tunnel: %s (supported: Darwin, Linux)\n' "$OS_NAME" >&2
        exit 1
    fi
fi

# ============================================================================
# Subcommand: --uninstall-tunnel
# ============================================================================
if [[ "$UNINSTALL_TUNNEL" -eq 1 ]]; then
    if [[ "$OS_NAME" == "Darwin" ]]; then
        hdr "Uninstall Gateway Tunnel (macOS LaunchAgent)"
        plist_path="${HOME}/Library/LaunchAgents/${TUNNEL_LABEL}.plist"
        uid_num="$(id -u)"
        launchctl bootout "gui/${uid_num}/${TUNNEL_LABEL}" >/dev/null 2>&1 || true
        if [[ -f "$plist_path" ]]; then
            rm -f "$plist_path"
            ok "Gateway Tunnel" "removed ${plist_path}"
        else
            info "Gateway Tunnel" "not installed (${plist_path})"
        fi
        exit 0
    elif [[ "$OS_NAME" == "Linux" ]]; then
        hdr "Uninstall Gateway Tunnel (systemd --user)"
        unit_path="${HOME}/.config/systemd/user/${TUNNEL_UNIT}"
        systemctl --user disable --now "$TUNNEL_UNIT" >/dev/null 2>&1 || true
        if [[ -f "$unit_path" ]]; then
            rm -f "$unit_path"
            systemctl --user daemon-reload >/dev/null 2>&1 || true
            ok "Gateway Tunnel" "removed ${unit_path}"
        else
            info "Gateway Tunnel" "not installed (${unit_path})"
        fi
        exit 0
    else
        printf 'Unsupported OS for --uninstall-tunnel: %s (supported: Darwin, Linux)\n' "$OS_NAME" >&2
        exit 1
    fi
fi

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

# Detect installed t3bridge tunnel service(s)
TUNNEL_INSTALLED_COUNT=0
STOPPED_TUNNEL_LABELS=()
STOPPED_TUNNEL_PATHS=()

if [[ "$OS_NAME" == "Darwin" ]]; then
    uid_num="$(id -u)"
    agent_dir="${HOME}/Library/LaunchAgents"
    if [[ -d "$agent_dir" ]]; then
        for plist in "$agent_dir"/com.t3bridge.*tunnel*.plist; do
            [[ -f "$plist" ]] || continue
            TUNNEL_INSTALLED_COUNT=$((TUNNEL_INSTALLED_COUNT + 1))
            label="$(read_plist_label "$plist")"
            lc_out="$(launchctl print "gui/${uid_num}/${label}" 2>/dev/null || true)"
            if [[ -n "$lc_out" ]] && printf '%s\n' "$lc_out" | grep -qE '^[[:space:]]*(state[[:space:]]*=[[:space:]]*running|pid[[:space:]]*=[[:space:]]*[0-9]+)'; then
                ok "Gateway Tunnel" "active (${label})"
            else
                warn "Gateway Tunnel" "installed but not running (${label})"
                STOPPED_TUNNEL_LABELS+=("$label")
                STOPPED_TUNNEL_PATHS+=("$plist")
            fi
        done
    fi
elif [[ "$OS_NAME" == "Linux" ]]; then
    unit_dir="${HOME}/.config/systemd/user"
    if [[ -d "$unit_dir" ]]; then
        for unit in "$unit_dir"/t3bridge-*tunnel*.service; do
            [[ -f "$unit" ]] || continue
            TUNNEL_INSTALLED_COUNT=$((TUNNEL_INSTALLED_COUNT + 1))
            unit_name="$(basename "$unit")"
            if command -v systemctl >/dev/null 2>&1 && systemctl --user is-active --quiet "$unit_name" 2>/dev/null; then
                ok "Gateway Tunnel" "active (${unit_name})"
            else
                warn "Gateway Tunnel" "installed but not running (${unit_name})"
                STOPPED_TUNNEL_LABELS+=("$unit_name")
                STOPPED_TUNNEL_PATHS+=("$unit")
            fi
        done
    fi
fi

BRIDGE_CONNECTED="false"
WDA_AUTH="false"
WDA_READY="false"
NEEDS_USER_AUTH="false"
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
needs_user_auth = as_bool(d.get("needsUserAuth", False))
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

print("\t".join([bridge, wda_auth, wda_ready, needs_user_auth, locked, paused, stealth, battery, rtt]))
')" || parsed="PARSE_ERROR"
    fi

    if [[ "$parsed" == "NO_PYTHON" ]]; then
        warn "Status JSON" "python3 not found on PATH; cannot parse /status response"
    elif [[ "$parsed" == "PARSE_ERROR" || -z "$parsed" ]]; then
        warn "Status JSON" "could not parse /status response"
    else
        IFS=$'\t' read -r BRIDGE_CONNECTED WDA_AUTH WDA_READY NEEDS_USER_AUTH LOCKED PAUSED STEALTH BATTERY RTT <<< "$parsed"

        if [[ "$BRIDGE_CONNECTED" == "true" ]]; then
            ok "Bridge" "connected"
        else
            fail "Bridge" "disconnected"
            add_step "Open the bridge app on the iPhone to reconnect."
        fi

        if [[ "$NEEDS_USER_AUTH" == "true" ]]; then
            warn "WDA" "needs authorization (Face ID)"
            add_step "Open T3 Bridge on iPhone and tap Authorize Control (Face ID)"
        elif [[ "$WDA_AUTH" == "true" && "$WDA_READY" == "true" ]]; then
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
    if [[ "${#STOPPED_TUNNEL_LABELS[@]}" -gt 0 ]]; then
        add_step "Run t3-phone-doctor --fix to restart the stopped gateway tunnel service."
    elif [[ "$TUNNEL_INSTALLED_COUNT" -eq 0 ]]; then
        detected_host=""
        if detected_host="$(resolve_tunnel_host 2>/dev/null)" && validate_ssh_host "$detected_host" && ! is_local_host "$detected_host"; then
            add_step "Run t3-phone-doctor --install-tunnel ${detected_host} to install a persistent SSH tunnel."
        else
            add_step "Start the t3-phone-bridge gateway or set T3_PHONE_CTL_URL."
        fi
    else
        add_step "Check the gateway tunnel log or start the t3-phone-bridge gateway."
    fi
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

    # 0. Start/restart stopped gateway tunnel services
    if [[ "${#STOPPED_TUNNEL_LABELS[@]}" -gt 0 ]]; then
        local_idx=0
        while [[ "$local_idx" -lt "${#STOPPED_TUNNEL_LABELS[@]}" ]]; do
            t_label="${STOPPED_TUNNEL_LABELS[$local_idx]}"
            t_path="${STOPPED_TUNNEL_PATHS[$local_idx]}"
            local_idx=$((local_idx + 1))
            did_anything=1

            if [[ "$OS_NAME" == "Darwin" ]]; then
                uid_num="$(id -u)"
                printf '  %sCommand:%s launchctl bootstrap gui/%s %s\n' "$C_BOLD" "$C_RESET" "$uid_num" "$t_path"
                if confirm "Start/restart gateway tunnel (${t_label})?"; then
                    launchctl bootout "gui/${uid_num}/${t_label}" >/dev/null 2>&1 || true
                    if launchctl bootstrap "gui/${uid_num}" "$t_path"; then
                        ok "Gateway Tunnel" "bootstrapped ${t_label}"
                    else
                        fail "Gateway Tunnel" "failed to bootstrap ${t_label}"
                        fix_failed=1
                    fi
                else
                    info "Gateway Tunnel" "skipped (${t_label})"
                fi
            elif [[ "$OS_NAME" == "Linux" ]]; then
                printf '  %sCommand:%s systemctl --user enable --now %s\n' "$C_BOLD" "$C_RESET" "$t_label"
                if confirm "Start/restart gateway tunnel (${t_label})?"; then
                    if systemctl --user daemon-reload && systemctl --user enable --now "$t_label"; then
                        ok "Gateway Tunnel" "started ${t_label}"
                    else
                        fail "Gateway Tunnel" "failed to start ${t_label}"
                        fix_failed=1
                    fi
                else
                    info "Gateway Tunnel" "skipped (${t_label})"
                fi
            fi
        done
    fi

    # 1. Auto-heal WDA when bridge is connected, unlocked, not paused, and unauthorized (no sudo)
    if [[ -n "$CTL_URL" && "$BRIDGE_CONNECTED" == "true" && "$LOCKED" == "false" && "$PAUSED" == "false" && "$WDA_AUTH" == "false" ]]; then
        did_anything=1
        if [[ "$NEEDS_USER_AUTH" == "true" ]]; then
            warn "WDA Heal" "Skipping automatic /heal — open T3 Bridge on iPhone and tap Authorize Control (Face ID)"
        else
            printf '  %s→%s Calling POST %s/heal (no sudo required)...\n' "$C_DIM" "$C_RESET" "$CTL_URL"
            heal_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -X POST "${CTL_URL}/heal" || true)"
            if [[ "$heal_code" =~ ^2[0-9][0-9]$ ]]; then
                ok "WDA Heal" "succeeded (HTTP ${heal_code})"
            else
                fail "WDA Heal" "failed (HTTP ${heal_code:-err})"
                fix_failed=1
            fi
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
