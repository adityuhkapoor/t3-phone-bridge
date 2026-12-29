#!/bin/zsh
# Exercise stdio and fail-closed routing against a loopback-only Blood stub.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
bin=.build/t3-phone-agent
test -x "$bin"
.build/hal/test_hal
dir=$(mktemp -d .build/smoke.XXXXXXXX)
mock=''
cleanup() {
  if [[ -n "$mock" ]]; then kill "$mock" 2>/dev/null || true; fi
  rm -rf "$dir"
}
trap cleanup EXIT

export T3_PHONE_CTL_URL="http://127.0.0.1:0" T3_PHONE_WDA_URL="http://127.0.0.1:0" T3_PHONE_BGCUA_BIN="$dir/disabled"
printf '%s\n' '{"pin":"1010"}' >"$dir/bundle"
ln -s bundle "$dir/link"
reject_bundle() {
  if "$bin" list-playbooks --secrets-file "$1" >"$dir/rejected" 2>&1; then
    echo "Unexpectedly accepted invalid secret bundle" >&2
    exit 1
  fi
  ! grep -qE '1010|PRIVATE_MARKER' "$dir/rejected" || exit 1
}
reject_bundle "$dir/link"
chmod 0644 "$dir/bundle"
reject_bundle "$dir/bundle"
chmod 0400 "$dir/bundle"
reject_bundle "$dir/bundle"
chmod 0600 "$dir/bundle"
printf '%s\n' 'PRIVATE_MARKER' >"$dir/malformed"
reject_bundle "$dir/malformed"
"$bin" dry-run --playbook example.json | grep -q human_handoff

"$bin" mcp --playbook example.json --secrets-file "$dir/bundle" >"$dir/rpc" <<'RPC'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":"dry","method":"tools/call","params":{"name":"call_dry_run","arguments":{"playbook":"external"}}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"call_send_secret_dtmf","arguments":{"slot":"pin","value":"PRIVATE_MARKER"}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"call_start","arguments":{"playbook":"transunion"}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"call_doctor"}}
{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"call_list_playbooks"}}
{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"call_status"}}
{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"call_send_dtmf","arguments":{"digits":"1"}}}
{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"call_speak","arguments":{"text":"test"}}}
{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"call_hangup"}}
RPC
[[ $(wc -l <"$dir/rpc") -eq 11 ]]
[[ $(grep -o '"name":"call_[a-z_]*"' "$dir/rpc" | wc -l) -eq 10 ]]
grep -q human_handoff "$dir/rpc"
grep -q invalid_arguments "$dir/rpc"
grep -q missing_secret "$dir/rpc"
grep -q audioSource "$dir/rpc"
grep -q speechAuth "$dir/rpc"
grep -Eq 'virtualBridgeAvailable\\":(true|false)' "$dir/rpc"
grep -q playbooks "$dir/rpc"
[[ $(grep -c gateway_failed "$dir/rpc") -eq 3 ]]
! grep -qE '1010|PRIVATE_MARKER' "$dir/rpc" || exit 1

# No gateway or live dial request. Idle Continuity controls cannot fall
# through to the handset, even with a locally bound numeric slot.
"$bin" mcp --continuity --secrets-file "$dir/bundle" >"$dir/continuity" <<'RPC'
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_status"}}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"call_send_dtmf","arguments":{"digits":"1"}}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"call_send_secret_dtmf","arguments":{"slot":"pin"}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"call_speak","arguments":{"text":"test"}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"call_hangup"}}
RPC
grep -Fq '\"transport\":\"continuity\"' "$dir/continuity"
[[ $(grep -c no_active_call "$dir/continuity") -eq 4 ]]
! grep -q 1010 "$dir/continuity" || exit 1
"$bin" dry-run chexsystems --continuity | grep -q freeze_confirmed
for conflict in --sip --inband-dtmf; do
    if "$bin" dry-run chexsystems --continuity "$conflict" >/dev/null 2>&1; then exit 1; fi
done

cat >"$dir/mock.blood" <<'MOCK'
namespace mock

pub fn main() fails { std.sys.IoError, std.Malformed } {
    provide { std.sys.Host } {
        let addr = std.sys.SocketAddr.parse_ip("127.0.0.1",0u16)?
        let listener = std.sys.Net.listen(addr,std.sys.ListenOptions {})?
        defer std.sys.Net.close_quiet(move listener)
        let port = std.sys.Net.local_port(listener)?
        std.sys.Stdio.write_out("${port}\n")?
        let i = 0u64
        let speed = std.sys.Env.var("KEYPAD_BENCH") ?? ""
        let count = if speed == "denied" { 3u64 } else if speed == "old" { 45u64 } else if speed == "new" { 11u64 } else { 5u64 }
        while i < count {
            let fd = std.sys.Net.accept(listener)?
            defer std.sys.Net.close_quiet(move fd)
            let raw = std.bytes.Bytes.with_capacity(4096u64)
            let _ = std.sys.Net.recv_upto(fd,mut raw,4096u64)?
            let req = raw.to_str()?
            let code = if i == 4u64 && speed.is_empty() { "423 Locked" } else { "200 OK" }
            let body = if i == 4u64 && speed.is_empty() { "{\"error\":\"PRIVATE_MARKER\"}" }
                else if speed == "denied" && i == 1u64 && req.starts_with("GET /observe?mode=elements ") { r#"{"elements":[]}"# }
                else if speed == "denied" && i == 2u64 && req.starts_with("GET /status ") { r#"{"value":{"detail":"auth=DENIED(41)","authError":"PRIVATE_MARKER"}}"# }
                else if req.starts_with("GET /status ") { "{\"bridgeConnected\":true,\"locked\":false,\"paused\":false}" }
                else if req.starts_with("GET /observe") { r#"{"pts":[402,874],"elements":[{"t":"Btn","l":"1","c":[10,20]},{"t":"Btn","l":"0","c":[30,40]},{"t":"Btn","l":"End","c":[50,60]}]}"# }
                else if req.starts_with("POST /wda/tap/0 ") && i == 3u64 { "{\"ok\":true}" }
                else { std.sys.Stdio.eprintln("unexpected route"); break }
            let resp = "HTTP/1.1 ${code}\r\nContent-Length: ${body.len()}\r\nConnection: keep-alive\r\n\r\n${body}"
            std.sys.Net.send(fd,resp)?
            i = i + 1u64
        }
    }
}
MOCK
unset KEYPAD_BENCH
start_mock() {
blood run "$dir/mock.blood" >"$dir/port" &
mock=$!
for i in {1..200}; do
  kill -0 "$mock" 2>/dev/null || exit 1
  if [[ -s "$dir/port" ]]; then break; fi
  sleep 0.1
done
port=$(head -1 "$dir/port")
[[ $port == <-> && $port -gt 0 ]] || exit 1
export T3_PHONE_CTL_URL="http://127.0.0.1:$port" T3_PHONE_WDA_URL="http://127.0.0.1:$port" T3_PHONE_BGCUA_BIN="$dir/disabled"
}
start_mock
out=$(echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_send_secret_dtmf","arguments":{"slot":"pin"}}}' | "$bin" mcp --secrets-file "$dir/bundle")
[[ "$out" != *PRIVATE_MARKER* && "$out" != *1010* && "$out" == *device_locked* ]] || exit 1
wait "$mock"
mock=''
echo "ok: file validation, external playbook, MCP tools, secret binding, mid-sequence 423"

export KEYPAD_BENCH=denied
: >"$dir/port"
start_mock
out=$("$bin" doctor)
[[ "$out" == *wda_auth_denied* && "$out" != *PRIVATE_MARKER* && "$out" == *continuityReady* ]] || exit 1
wait "$mock"
mock=''
echo "ok: Continuity isolation and empty WDA observation with denied authorization"

# Compare with the previous binary by passing BASELINE_BIN to this script.
cat >"$dir/bgcua" <<'BG'
#!/bin/zsh
echo "$1" >>"$BG_LOG"
case "$1" in
    windows) echo '[{"bundleId":"com.apple.ScreenContinuity","title":"iPhone Mirroring","w":416,"h":920,"wid":9}]' ;;
    tree) echo '{"nodes":[{"role":"AXWindow"}]}' ;;
    act) echo '{"ok":true}' ;;
    *) exit 1 ;;
esac
BG
chmod +x "$dir/bgcua"
zmodload zsh/datetime
measure_keys() {
    export KEYPAD_BENCH="$1" BG_LOG="$dir/ops"
    : >"$BG_LOG"
    : >"$dir/port"
    start_mock
    export T3_PHONE_BGCUA_BIN="$dir/bgcua"
    local start=$EPOCHREALTIME
    local reply=$(echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_send_dtmf","arguments":{"digits":"101010101"}}}' | "$2" mcp)
    local ms=$(( (EPOCHREALTIME-start)*1000 ))
    [[ "$reply" == *'"isError":false'* ]] || exit 1
    wait "$mock"
    mock=''
    [[ $(grep -c act "$BG_LOG") -eq 9 ]] || exit 1
    [[ $(grep -c windows "$BG_LOG") -eq "$3" && $(grep -c tree "$BG_LOG") -eq "$3" ]] || exit 1
    printf 'keypad %s: %d HTTP + %d processes, %.3f ms including 1920 ms interdigit delay\n' "$1" "$4" "$(wc -l <"$BG_LOG")" "$ms"
}
if [[ -n "${BASELINE_BIN:-}" ]]; then measure_keys old "$BASELINE_BIN" 9 45; fi
measure_keys new "$bin" 1 11

cat >"$dir/unknown.json" <<'JSON'
{"name":"fixture","initialState":"menu","rules":[{"id":"done","state":"menu","anyOf":"thank you","action":"hangup"}],"prompts":["Echo 1010, PRIVATE_MARKER. PIN 98421055. Unknown menu."]}
JSON
cat >"$dir/hook" <<'HOOK'
#!/bin/zsh
read -r prompt
[[ "$prompt" == *'Unknown menu'* && "$prompt" != *PRIVATE_MARKER* && "$prompt" != *1010* && "$prompt" != *98421055* ]] || exit 1
echo '{"action":"handoff"}'
HOOK
chmod +x "$dir/hook"
echo '{"pin":"1010","phrase":"private_marker"}' >"$dir/bundle"
"$bin" dry-run --playbook "$dir/unknown.json" --secrets-file "$dir/bundle" --unknown-hook "$PWD/$dir/hook" | grep -q human_handoff
echo "ok: unknown hook received only redacted input"
