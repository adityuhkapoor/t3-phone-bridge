#!/usr/bin/env bash
# Regression tests for scripts/t3-phone-doctor.sh (no real SSH/launchd/phone needed).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DOCTOR="${SCRIPT_DIR}/../t3-phone-doctor.sh"

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/test-t3-phone-doctor.XXXXXX")"
chmod 700 "$TMPD"
trap 'rm -rf "$TMPD"' EXIT

FAIL_COUNT=0
PASS_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS: %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    if [[ "$expected" == "$actual" ]]; then
        pass "$label"
    else
        fail "$label (expected '$expected', got '$actual')"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" label="$3"
    if printf '%s' "$haystack" | grep -qF -- "$needle"; then
        pass "$label"
    else
        fail "$label (missing substring: '$needle')"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    if printf '%s' "$haystack" | grep -qF -- "$needle"; then
        fail "$label (unexpected substring: '$needle')"
    else
        pass "$label"
    fi
}

assert_nonzero() {
    local label="$1"
    shift
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        pass "$label (rc=$rc)"
    else
        fail "$label (expected non-zero exit, got 0)"
    fi
}

# Helper: start a short-lived Python HTTP /status server, print PID and port.
start_status_server() {
    local body="$1"
    local port_file="$TMPD/srv.port"
    rm -f "$port_file"
    python3 - "$body" "$port_file" <<'PY' &
import http.server, sys

body = sys.argv[1].encode("utf-8")
port_file = sys.argv[2]

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")
    def log_message(self, *_):
        pass

srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
    SERVER_PID=$!
    local i
    for ((i = 0; i < 50; i++)); do
        if [[ -s "$port_file" ]]; then
            SERVER_PORT="$(cat "$port_file")"
            return 0
        fi
        sleep 0.05
    done
    fail "status server failed to start"
    return 1
}

stop_status_server() {
    if [[ -n "${SERVER_PID:-}" ]]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
        SERVER_PID=""
    fi
}

EMPTY_CFG="$TMPD/empty.xcconfig"
: > "$EMPTY_CFG"
ISOLATED_HOME="$TMPD/home"
mkdir -p "$ISOLATED_HOME"

# 1. Syntax & --help
bash -n "$DOCTOR" && pass "bash -n syntax check"
help_out="$(NO_COLOR=1 "$DOCTOR" --help)"
assert_contains "$help_out" "--install-tunnel" "--help documents --install-tunnel"
assert_contains "$help_out" "--uninstall-tunnel" "--help documents --uninstall-tunnel"
assert_contains "$help_out" "--wda-port" "--help documents --wda-port"
assert_contains "$help_out" "--ctl-port" "--help documents --ctl-port"
assert_contains "$help_out" "--remote-wda-port" "--help documents --remote-wda-port"
assert_contains "$help_out" "--remote-ctl-port" "--help documents --remote-ctl-port"
assert_contains "$help_out" "--dry-run" "--help documents --dry-run"
assert_contains "$help_out" "gateway-host.example" "--help uses generic placeholder host"

# 2. Mutually exclusive flags
assert_nonzero "rejects --install-tunnel with --uninstall-tunnel" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --uninstall-tunnel

# 3. Invalid hostnames rejected
assert_nonzero "rejects -oProxyCommand=bad" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel -oProxyCommand=bad --dry-run
assert_nonzero "rejects semicolon injection foo;rm" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel 'foo;rm' --dry-run
assert_nonzero "rejects empty explicit host" \
    env HOME="$ISOLATED_HOME" T3_PHONE_TUNNEL_HOST="gateway-host.example" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel "" --dry-run
assert_nonzero "rejects host with whitespace" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel "bad host.example" --dry-run
assert_nonzero "rejects leading @ host" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel "@gateway-host.example" --dry-run
assert_nonzero "rejects trailing @ host" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel "user@" --dry-run
assert_nonzero "rejects multiple @ host a@b@c" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel "a@b@c" --dry-run
assert_nonzero "rejects user@-host" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel "user@-host" --dry-run
assert_nonzero "rejects missing host with empty env and xcconfig" \
    env HOME="$ISOLATED_HOME" T3_PHONE_TUNNEL_HOST="" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel --dry-run

# 4. Invalid ports rejected
assert_nonzero "rejects --wda-port 0" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --wda-port 0 --dry-run
assert_nonzero "rejects --ctl-port 65536" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --ctl-port 65536 --dry-run
assert_nonzero "rejects --remote-wda-port abc" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --remote-wda-port abc --dry-run
assert_nonzero "rejects --wda-port 08100 (leading zero)" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --wda-port 08100 --dry-run
assert_nonzero "rejects --ctl-port 18446744073709551617 (uint64 overflow)" \
    env HOME="$ISOLATED_HOME" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --ctl-port 18446744073709551617 --dry-run

# 5. Darwin --install-tunnel --dry-run generates valid XML plist with expected keys & args
plist_file="$TMPD/tunnel.plist"
HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Darwin T3_PHONE_XCCONFIG="$EMPTY_CFG" \
    "$DOCTOR" --install-tunnel gateway-host.example --dry-run > "$plist_file"

if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$plist_file" >/dev/null && pass "plutil -lint passes for generated plist"
fi

python3 - "$plist_file" "$ISOLATED_HOME" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
home = sys.argv[2]
assert p["Label"] == "com.t3bridge.gateway-tunnel", p["Label"]
assert p["KeepAlive"] is True, p["KeepAlive"]
assert p["RunAtLoad"] is True, p["RunAtLoad"]
assert p["ThrottleInterval"] == 5, p["ThrottleInterval"]
expected_log = f"{home}/Library/Logs/t3-phone-bridge/gateway-tunnel.log"
assert p["StandardOutPath"] == expected_log, p["StandardOutPath"]
assert p["StandardErrorPath"] == expected_log, p["StandardErrorPath"]
args = p["ProgramArguments"]
expected_args = [
    "/usr/bin/ssh", "-N",
    "-o", "BatchMode=yes",
    "-o", "ControlMaster=no",
    "-o", "ControlPath=none",
    "-o", "ExitOnForwardFailure=yes",
    "-o", "ServerAliveInterval=15",
    "-o", "ServerAliveCountMax=3",
    "-L", "127.0.0.1:8100:127.0.0.1:8100",
    "-L", "127.0.0.1:8101:127.0.0.1:8101",
    "gateway-host.example",
]
assert args == expected_args, f"unexpected ProgramArguments: {args}"
PY
pass "Darwin plist contains KeepAlive, ServerAliveInterval=15, both port forwards, and log paths"

# 6. Custom asymmetric port forwards
asym_plist="$TMPD/asym.plist"
HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Darwin T3_PHONE_XCCONFIG="$EMPTY_CFG" \
    "$DOCTOR" --install-tunnel user@gateway-host.example --wda-port 18100 --ctl-port 18101 --remote-wda-port 8100 --remote-ctl-port 8101 --dry-run > "$asym_plist"
python3 - "$asym_plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
args = p["ProgramArguments"]
assert "127.0.0.1:18100:127.0.0.1:8100" in args, args
assert "127.0.0.1:18101:127.0.0.1:8101" in args, args
assert args[-1] == "user@gateway-host.example", args
PY
pass "Darwin plist supports custom asymmetric ports and user@host"

# 7. XML escaping (special chars in HOME log path)
XML_HOME="$TMPD/home&dir<1>'2'"
mkdir -p "$XML_HOME"
esc_plist="$TMPD/escaped.plist"
HOME="$XML_HOME" T3_PHONE_OS_OVERRIDE=Darwin T3_PHONE_XCCONFIG="$EMPTY_CFG" \
    "$DOCTOR" --install-tunnel gateway-host.example --dry-run > "$esc_plist"
if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$esc_plist" >/dev/null && pass "plutil -lint passes with XML-special chars in HOME"
fi
esc_raw="$(cat "$esc_plist")"
assert_contains "$esc_raw" "&amp;" "XML escapes ampersand"
assert_contains "$esc_raw" "&lt;" "XML escapes less-than"
assert_contains "$esc_raw" "&apos;" "XML escapes apostrophe"
python3 - "$esc_plist" "$XML_HOME" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
assert p["StandardOutPath"] == f"{sys.argv[2]}/Library/Logs/t3-phone-bridge/gateway-tunnel.log"
PY
pass "XML-escaped plist round-trips exact log path"

# 8. Linux --dry-run generates systemd --user unit
linux_unit="$(HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Linux T3_PHONE_XCCONFIG="$EMPTY_CFG" \
    "$DOCTOR" --install-tunnel gateway-host.example --dry-run)"
assert_contains "$linux_unit" "Restart=always" "Linux unit sets Restart=always"
assert_contains "$linux_unit" "RestartSec=5" "Linux unit sets RestartSec=5"
assert_contains "$linux_unit" "ServerAliveInterval=15" "Linux unit sets ServerAliveInterval=15"
assert_contains "$linux_unit" "-L 127.0.0.1:8100:127.0.0.1:8100" "Linux unit forwards WDA port"
assert_contains "$linux_unit" "-L 127.0.0.1:8101:127.0.0.1:8101" "Linux unit forwards control port"
assert_contains "$linux_unit" "gateway-host.example" "Linux unit targets gateway-host.example"
assert_contains "$linux_unit" "WantedBy=default.target" "Linux unit uses WantedBy=default.target"

# 9. Local.xcconfig host extraction (Xcode /$()/ comment-escape syntax)
CFG_REMOTE="$TMPD/Local.xcconfig"
cat > "$CFG_REMOTE" <<'EOF'
DEVELOPMENT_TEAM = TEST_TEAM
// T3_DEFAULT_GATEWAY_URL = https:/$()/commented-out.example:9999
T3_DEFAULT_GATEWAY_URL = https:/$()/remote-box.example:10000
EOF
xcc_plist="$TMPD/xcc.plist"
HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Darwin T3_PHONE_TUNNEL_HOST="" T3_PHONE_XCCONFIG="$CFG_REMOTE" \
    "$DOCTOR" --install-tunnel --dry-run > "$xcc_plist"
python3 - "$xcc_plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
assert p["ProgramArguments"][-1] == "remote-box.example", p["ProgramArguments"]
PY
pass "Local.xcconfig parses https:/\$()/remote-box.example:10000 -> remote-box.example"

CFG_QUOTED="$TMPD/Local-quoted.xcconfig"
cat > "$CFG_QUOTED" <<'EOF'
T3_DEFAULT_GATEWAY_URL = "http:/$()/quoted-box.example:8101/ws"
EOF
quoted_unit="$(HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Linux T3_PHONE_TUNNEL_HOST="" T3_PHONE_XCCONFIG="$CFG_QUOTED" \
    "$DOCTOR" --install-tunnel --dry-run)"
assert_contains "$quoted_unit" "quoted-box.example" "Local.xcconfig handles quoted URL with path"

CFG_LOCAL="$TMPD/Local-localhost.xcconfig"
cat > "$CFG_LOCAL" <<'EOF'
T3_DEFAULT_GATEWAY_URL = https:/$()/localhost:10000
EOF
assert_nonzero "Local.xcconfig ignores localhost for auto-tunnel" \
    env HOME="$ISOLATED_HOME" T3_PHONE_TUNNEL_HOST="" T3_PHONE_XCCONFIG="$CFG_LOCAL" "$DOCTOR" --install-tunnel --dry-run

# 10. T3_PHONE_TUNNEL_HOST resolution & explicit override
env_unit="$(HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Linux T3_PHONE_TUNNEL_HOST="env-host.example" T3_PHONE_XCCONFIG="$CFG_REMOTE" \
    "$DOCTOR" --install-tunnel --dry-run)"
assert_contains "$env_unit" "env-host.example" "T3_PHONE_TUNNEL_HOST takes precedence over Local.xcconfig"
override_unit="$(HOME="$ISOLATED_HOME" T3_PHONE_OS_OVERRIDE=Linux T3_PHONE_TUNNEL_HOST="env-host.example" T3_PHONE_XCCONFIG="$CFG_REMOTE" \
    "$DOCTOR" --install-tunnel explicit-host.example --dry-run)"
assert_contains "$override_unit" "explicit-host.example" "explicit arg takes precedence over T3_PHONE_TUNNEL_HOST"

# 11. Mock launchctl: install, diagnostics (active & stopped), --fix restart, uninstall
MOCK_BIN="$TMPD/mockbin"
mkdir -p "$MOCK_BIN"
LC_LOG="$TMPD/launchctl.log"
LC_STATE="$TMPD/launchctl.state"
cat > "$MOCK_BIN/launchctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$LC_LOG"
cmd="\${1:-}"
case "\$cmd" in
    bootout)
        echo "stopped" > "$LC_STATE"
        exit 0
        ;;
    bootstrap)
        echo "running" > "$LC_STATE"
        exit 0
        ;;
    print)
        if [[ -f "$LC_STATE" && "\$(cat "$LC_STATE")" == "running" ]]; then
            echo "    state = running"
            echo "    pid = 4242"
            exit 0
        fi
        exit 113
        ;;
esac
exit 0
EOF
chmod +x "$MOCK_BIN/launchctl"

# Use an unreachable port on 127.0.0.1 for doctor unreachable tests
UNREACHABLE_URL="http://127.0.0.1:1"

# 11a. Unreachable + no tunnel + remote Local.xcconfig -> suggests --install-tunnel
unreach_hint="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_CTL_URL="$UNREACHABLE_URL" T3_PHONE_TUNNEL_HOST="" T3_PHONE_XCCONFIG="$CFG_REMOTE" "$DOCTOR")"
assert_contains "$unreach_hint" "t3-phone-doctor --install-tunnel remote-box.example" \
    "suggests --install-tunnel <detected-host> when unreachable and no tunnel installed"

# 11b. Install tunnel (use start_status_server so wait_for_gateway succeeds immediately)
start_status_server '{"bridgeConnected":true,"wdaAuthorized":true,"wdaReady":true,"locked":false,"paused":false}'
HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --install-tunnel gateway-host.example --ctl-port "$SERVER_PORT" >/dev/null
stop_status_server
PLIST_INSTALLED="$ISOLATED_HOME/Library/LaunchAgents/com.t3bridge.gateway-tunnel.plist"
[[ -f "$PLIST_INSTALLED" ]] && pass "install creates LaunchAgent plist" || fail "install did not create LaunchAgent plist"
assert_contains "$(cat "$LC_LOG")" "bootout" "install calls launchctl bootout"
assert_contains "$(cat "$LC_LOG")" "bootstrap" "install calls launchctl bootstrap"

# 11c. Doctor reports active tunnel
active_out="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_CTL_URL="$UNREACHABLE_URL" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR")"
assert_contains "$active_out" "active (com.t3bridge.gateway-tunnel)" "reports active tunnel"

# 11d. Doctor reports stopped tunnel & suggests --fix
echo "stopped" > "$LC_STATE"
stopped_out="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_CTL_URL="$UNREACHABLE_URL" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR")"
assert_contains "$stopped_out" "installed but not running (com.t3bridge.gateway-tunnel)" "reports stopped tunnel"
assert_contains "$stopped_out" "t3-phone-doctor --fix" "suggests --fix for stopped tunnel"

# 11e. --fix --yes restarts stopped tunnel
: > "$LC_LOG"
# Note: sudo may fail if stealth/awdl0 needed on host; only assert launchctl bootstrap was invoked.
fix_out="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_CTL_URL="$UNREACHABLE_URL" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --fix --yes 2>&1 || true)"
assert_contains "$(cat "$LC_LOG")" "bootstrap" "--fix bootstraps stopped tunnel"
assert_contains "$fix_out" "bootstrapped com.t3bridge.gateway-tunnel" "--fix reports bootstrapped tunnel"

# 11f. Uninstall removes LaunchAgent
HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    "$DOCTOR" --uninstall-tunnel >/dev/null
[[ ! -f "$PLIST_INSTALLED" ]] && pass "uninstall removes LaunchAgent plist" || fail "uninstall left plist behind"

# 12. needsUserAuth / wdaAuthorized status handling
start_status_server '{"bridgeConnected":true,"wdaAuthorized":false,"wdaReady":false,"needsUserAuth":true,"locked":false,"paused":false,"rttMs":12}'
auth_out="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_CTL_URL="http://127.0.0.1:${SERVER_PORT}" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR")"
stop_status_server
assert_contains "$auth_out" "Open T3 Bridge on iPhone and tap Authorize Control (Face ID)" \
    "prints Face ID action when needsUserAuth is true"
assert_contains "$auth_out" "RTT" "prints RTT"
assert_contains "$auth_out" "12 ms" "prints RTT value"

# 12b. --fix skips automatic POST /heal when needsUserAuth is true
HEAL_LOG="$TMPD/heal.log"
rm -f "$HEAL_LOG"
HEAL_PORT_FILE="$TMPD/heal.port"
rm -f "$HEAL_PORT_FILE"
python3 - '{"bridgeConnected":true,"wdaAuthorized":false,"wdaReady":false,"needsUserAuth":true,"locked":false,"paused":false}' "$HEAL_PORT_FILE" "$HEAL_LOG" <<'PY' &
import http.server, sys

body = sys.argv[1].encode("utf-8")
port_file = sys.argv[2]
heal_log = sys.argv[3]

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        with open(heal_log, "a") as f:
            f.write(f"POST {self.path}\n")
        self.send_response(503)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")
    def log_message(self, *_):
        pass

srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
SERVER_PID=$!
for ((i = 0; i < 50; i++)); do
    if [[ -s "$HEAL_PORT_FILE" ]]; then
        SERVER_PORT="$(cat "$HEAL_PORT_FILE")"
        break
    fi
    sleep 0.05
done
fix_auth_out="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Linux \
    T3_PHONE_CTL_URL="http://127.0.0.1:${SERVER_PORT}" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR" --fix --yes 2>&1)"
stop_status_server
assert_contains "$fix_auth_out" "Skipping automatic /heal — open T3 Bridge on iPhone and tap Authorize Control (Face ID)" \
    "--fix prints skip message when needsUserAuth is true"
if [[ -s "$HEAL_LOG" ]]; then
    fail "--fix should not POST /heal when needsUserAuth is true (got: $(cat "$HEAL_LOG"))"
else
    pass "--fix does not POST /heal when needsUserAuth is true"
fi

# 13. Healthy status check
start_status_server '{"bridgeConnected":true,"wdaAuthorized":true,"wdaReady":true,"needsUserAuth":false,"locked":false,"paused":false,"stealth":true,"batteryPct":85}'
ok_out="$(NO_COLOR=1 HOME="$ISOLATED_HOME" PATH="$MOCK_BIN:$PATH" T3_PHONE_OS_OVERRIDE=Darwin \
    T3_PHONE_CTL_URL="http://127.0.0.1:${SERVER_PORT}" T3_PHONE_XCCONFIG="$EMPTY_CFG" "$DOCTOR")"
stop_status_server
assert_contains "$ok_out" "authorized & ready" "reports WDA authorized & ready"
assert_contains "$ok_out" "connected" "reports bridge connected"
assert_contains "$ok_out" "unlocked & active" "reports unlocked & active"
assert_contains "$ok_out" "on (OLED dimmed)" "reports stealth mode"
assert_contains "$ok_out" "85%" "reports battery percentage"
assert_not_contains "$ok_out" "Authorize Control (Face ID)" "no Face ID prompt when healthy"

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
    exit 1
fi
