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
echo '{"sip_password":"test","pin":"262626"}' >"$dir/bundle"
wait_fixture() {
    for i in {1..100}; do
        sleep 0.15
        if grep -q "$1" "$dir/state"; then return; fi
        kill -0 "$server" 2>/dev/null || break
    done
    cat "$dir/state" >&2
    tail -2 "$dir/rpc" >&2
    return 1
}
{
    echo '{"jsonrpc":"2.0","id":0,"method":"tools/call","params":{"name":"call_send_dtmf","arguments":{"digits":"7"}}}'
    echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"call_start","arguments":{"playbook":"ivr-navigator","async":true}}}'
    echo '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"call_wait_prompt","arguments":{"afterCount":0}}}'
    wait_fixture heard-key
    echo '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"call_send_dtmf","arguments":{"digits":"7"}}}'
    echo '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"call_send_secret_dtmf","arguments":{"slot":"pin"}}}'
    echo '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"call_speak","arguments":{"text":"I would like to check the status of an appointment for tomorrow morning."}}}'
    echo '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"call_wait_prompt","arguments":{"afterCount":1}}}'
    wait_fixture heard-followup
    echo '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"call_status"}}'
    echo '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"call_hangup"}}'
    echo '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"call_wait_prompt","arguments":{"afterCount":100,"timeoutMs":5000}}}'
} | .build/t3-phone-agent mcp --sip --secrets-file "$dir/bundle" --dial 0000000 --timeout-sec 20 >"$dir/rpc"
grep -q no_active_call "$dir/rpc"
grep -q accepted "$dir/rpc"
# Both times are monotonic milliseconds since reservation. Measure from
# publication, independently of the time needed to synthesize and decode RTP.
prompt=$(grep -F '"id":8,' "$dir/rpc" | tr -d '\\')
[[ "$prompt" == *'"active":true'* && "$prompt" == *'"timedOut":false'* &&
   "$prompt" == *'"transcriptCount":1,'* && "$prompt" == *'"audioSource":"rtp"'* &&
   "$prompt" == *'"transcript":["'* ]] || exit 1
settled=$(echo "$prompt" | sed -E 's/.*"lastPromptMs":([0-9]+),.*/\1/')
woke=$(echo "$prompt" | sed -E 's/.*"elapsedMs":([0-9]+),.*/\1/')
[[ "$settled" == <-> && "$woke" == <-> && $settled -gt 0 && $woke -ge $settled ]] || exit 1
echo "promptWakeMs $((woke-settled))"
(( woke-settled < 100 )) || exit 1
grep -F 'active\":true' "$dir/rpc" | grep -q 'rtp'
for id in 3 4 5; do
    grep -F "\"id\":$id," "$dir/rpc" | grep -Fq '{\"ok\":true,\"status\":\"queued\"}'
done
for event in heard-key heard-manual heard-secret wireStopMs heard-followup; do
    grep -q "$event" "$dir/state"
done
grep -F 'active\":true' "$dir/rpc" | grep -Fq 'bargeIns\":1,'
grep -q hangup_requested "$dir/rpc"
tail -1 "$dir/rpc" | grep -F 'active\":false' | grep -F 'bargeIns\":1,' | grep -q hung_up
tail -1 "$dir/rpc" | grep -Fq '\"manual_dtmf\",\"manual_dtmf_secret\",\"manual_speak\"'
! grep -qE '262626|appointment' "$dir/rpc" || exit 1
wait "$server"
server=''
grep wireStopMs "$dir/state"
echo "ok: Digest REGISTER, async RTP, queued keypad, secret and speech, barge-in, recognized interruption, status and hangup"
