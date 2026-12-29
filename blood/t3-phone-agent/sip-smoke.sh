#!/bin/zsh
# Exercises the release agent against an independent loopback Blood process.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
dir=$(mktemp -d .build/sip.XXXXXXXX)
server=''
cleanup() {
    if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; fi
    rm -rf "$dir"
}
trap cleanup EXIT
blood build t3_phone_agent.sip_fixture.main -o "$dir/fixture"
"$dir/fixture" >"$dir/state" &
server=$!
for i in {1..100}; do
    kill -0 "$server"
    if [[ -s "$dir/state" ]]; then break; fi
    sleep 0.1
done
port=$(head -1 "$dir/state")
[[ $port == <-> && $port -gt 0 ]] || exit 1
export T3_PHONE_SIP_PEER="127.0.0.1:$port" T3_PHONE_SIP_LOCAL=127.0.0.1 T3_PHONE_SIP_USER=fixture
echo '{"sip_password":"test"}' >"$dir/bundle"
{
    echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_start","arguments":{"playbook":"ivr-navigator","async":true}}}'
    for i in {1..75}; do
        sleep 0.2
        echo '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"call_status"}}'
        if grep -q heard-key "$dir/state"; then break; fi
        kill -0 "$server" 2>/dev/null || break
    done
    echo '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"call_hangup"}}'
    sleep 0.5
    echo '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"call_status"}}'
} | .build/t3-phone-agent mcp --sip --secrets-file "$dir/bundle" --dial 0000000 --timeout-sec 12 >"$dir/rpc"
grep -q accepted "$dir/rpc"
grep -q 'active\\"\:true' "$dir/rpc"
grep -q 'rtp' "$dir/rpc"
grep -q heard-key "$dir/state" || { tail -2 "$dir/rpc"; exit 1; }
grep -q hung_up "$dir/rpc" || { tail -2 "$dir/rpc"; exit 1; }
wait "$server"
server=''
echo "ok: Digest REGISTER, async call, local RTP speech recognition, keypad response, status and hangup"
