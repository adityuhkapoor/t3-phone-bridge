#!/bin/zsh
# Exercise stdio and fail-closed routing against a loopback-only Blood stub.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
bin=.build/t3-phone-agent
test -x "$bin"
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
RPC
[[ $(wc -l <"$dir/rpc") -eq 5 ]]
[[ $(grep -o '"name":"call_[a-z_]*"' "$dir/rpc" | wc -l) -eq 8 ]]
grep -q human_handoff "$dir/rpc"
grep -q invalid_arguments "$dir/rpc"
grep -q missing_secret "$dir/rpc"
! grep -qE '1010|PRIVATE_MARKER' "$dir/rpc" || exit 1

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
        while i < 5u64 {
            let fd = std.sys.Net.accept(listener)?
            defer std.sys.Net.close_quiet(move fd)
            let raw = std.bytes.Bytes.with_capacity(4096u64)
            let _ = std.sys.Net.recv_upto(fd,mut raw,4096u64)?
            let req = raw.to_str()?
            let code = if i == 4u64 { "423 Locked" } else { "200 OK" }
            let body = if i == 4u64 { "{\"error\":\"PRIVATE_MARKER\"}" }
                else if req.starts_with("GET /status ") { "{\"bridgeConnected\":true,\"locked\":false,\"paused\":false}" }
                else if req.starts_with("GET /observe") { r#"{"elements":[{"t":"Btn","l":"1","c":[10,20]},{"t":"Btn","l":"0","c":[30,40]},{"t":"Btn","l":"End","c":[50,60]}]}"# }
                else if req.starts_with("POST /wda/tap/0 ") && i == 3u64 { "{\"ok\":true}" }
                else { std.sys.Stdio.eprintln("unexpected route"); break }
            let resp = "HTTP/1.1 ${code}\r\nContent-Length: ${body.len()}\r\nConnection: keep-alive\r\n\r\n${body}"
            std.sys.Net.send(fd,resp)?
            i = i + 1u64
        }
    }
}
MOCK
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
out=$(echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_send_secret_dtmf","arguments":{"slot":"pin"}}}' | "$bin" mcp --secrets-file "$dir/bundle")
[[ "$out" != *PRIVATE_MARKER* && "$out" != *1010* && "$out" == *device_locked* ]] || exit 1
wait "$mock"
mock=''
echo "ok: file validation, external playbook, MCP tools, secret binding, mid-sequence 423"
