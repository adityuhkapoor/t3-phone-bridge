#!/usr/bin/env zsh
# Unit tests for scripts/xctrace-wifi-record.sh using mock devicectl/xctrace binaries.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HELPER="${SCRIPT_DIR}/xctrace-wifi-record.sh"

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/test-xctrace-wifi.XXXXXX")"
chmod 700 "$TMPD"
trap 'rm -rf "$TMPD"' EXIT

STATE_FILE="$TMPD/state"
CALL_LOG="$TMPD/calls.log"
MOCK_DEVICECTL="$TMPD/mock-devicectl"
MOCK_XCTRACE="$TMPD/mock-xctrace"

cat >"$MOCK_DEVICECTL" <<EOF
#!/usr/bin/env zsh
set -euo pipefail
echo "devicectl \$*" >>"$CALL_LOG"
if [[ "\${MOCK_DEVICECTL_FAIL:-0}" == "1" ]]; then
  echo "ERROR: device unreachable" >&2
  exit 1
fi
echo "warm" >"$STATE_FILE"
echo "Current device lock state: unlocked"
EOF
chmod +x "$MOCK_DEVICECTL"

cat >"$MOCK_XCTRACE" <<EOF
#!/usr/bin/env zsh
set -euo pipefail
echo "xctrace \$*" >>"$CALL_LOG"
if [[ "\${1:-}" == "list" && "\${2:-}" == "devices" ]]; then
  if [[ -f "$STATE_FILE" && "\${MOCK_LIST_OFFLINE:-0}" != "1" ]]; then
    print -r -- "== Devices =="
    print -r -- "Test Host (HOST-ID)"
    print -r -- "Test Phone (18.0) (TEST-UDID-0001)"
    print -r -- ""
    print -r -- "== Devices Offline =="
  else
    print -r -- "== Devices =="
    print -r -- "Test Host (HOST-ID)"
    print -r -- ""
    print -r -- "== Devices Offline =="
    print -r -- "Test Phone (18.0) (TEST-UDID-0001)"
  fi
  exit 0
fi

# record mode
out=""
prev=""
for a in "\$@"; do
  if [[ "\$prev" == "--output" ]]; then
    out="\$a"
  elif [[ "\$a" == --output=* ]]; then
    out="\${a#--output=}"
  fi
  prev="\$a"
done

count_file="$TMPD/rec_count"
n=0
if [[ -f "\$count_file" ]]; then
  n=\$(cat "\$count_file")
fi
n=\$(( n + 1 ))
echo "\$n" >"\$count_file"

mode="\${MOCK_XCTRACE_MODE:-ok}"
if [[ "\$mode" == "fail_once_boot_timeout" && "\$n" -eq 1 ]]; then
  mkdir -p "\$out"
  echo "Waiting for device to boot"
  echo "Timed out waiting for device to boot: Test Phone (18.0)"
  exit 13
elif [[ "\$mode" == "fail_once_disconnected" && "\$n" -eq 1 ]]; then
  mkdir -p "\$out"
  echo "Cannot record until the device is connected."
  exit 2
elif [[ "\$mode" == "fail_cli_error" ]]; then
  echo "Command Parser error: unrecognized option '--bad-flag'" >&2
  exit 2
fi

if [[ -n "\$out" ]]; then
  mkdir -p "\$out"
  echo "trace-data" >"\$out/data.bin"
fi
echo "Output file saved as: \$out"
exit 0
EOF
chmod +x "$MOCK_XCTRACE"

reset_state() {
  rm -f "$STATE_FILE" "$CALL_LOG" "$TMPD/rec_count"
  rm -rf "$TMPD/out.trace" "$TMPD/existing.trace"
}

assert_eq() {
  local expected="$1" actual="$2" label="$3"
  if [[ "$expected" != "$actual" ]]; then
    print -u2 -- "FAIL: $label (expected '$expected', got '$actual')"
    exit 1
  fi
}

# 1. Missing --device fails with exit 2
rc=0
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" "$HELPER" --template Logging >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "missing --device exits 2"

# 2. --warm-only warms tunnel and verifies device is listed online
reset_state
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" "$HELPER" --warm-only --device TEST-UDID-0001
assert_eq "2" "$(wc -l <"$CALL_LOG" | tr -d ' ')" "warm-only invokes devicectl then xctrace list"
grep -q '^devicectl device info lockState --device TEST-UDID-0001 --timeout 15$' "$CALL_LOG"
grep -q '^xctrace list devices$' "$CALL_LOG"

# 3. --warm-only fails when xctrace still lists device offline
reset_state
rc=0
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" MOCK_LIST_OFFLINE=1 "$HELPER" --warm-only --device TEST-UDID-0001 >/dev/null 2>&1 || rc=$?
assert_eq "1" "$rc" "warm-only exits 1 when xctrace stays offline"

# 4. Normal recording warms tunnel first and forwards args verbatim including --launch -- ...
reset_state
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" \
  "$HELPER" --device TEST-UDID-0001 --template Logging --all-processes --time-limit 5s --output "$TMPD/out.trace" --no-prompt --launch -- /bin/echo --device ignored >/dev/null
assert_eq "2" "$(wc -l <"$CALL_LOG" | tr -d ' ')" "normal record calls devicectl then xctrace"
[[ "$(sed -n '1p' "$CALL_LOG")" == devicectl\ device\ info\ lockState* ]]
[[ "$(sed -n '2p' "$CALL_LOG")" == xctrace\ record\ --device\ TEST-UDID-0001*--launch\ --\ /bin/echo\ --device\ ignored ]]
[[ -f "$TMPD/out.trace/data.bin" ]]

# 5. Retries once on exit 13 boot timeout and removes failed empty .trace
reset_state
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" MOCK_XCTRACE_MODE=fail_once_boot_timeout \
  "$HELPER" --device TEST-UDID-0001 --template Logging --output "$TMPD/out.trace" >/dev/null
assert_eq "2" "$(cat "$TMPD/rec_count")" "boot timeout retries once"
assert_eq "4" "$(wc -l <"$CALL_LOG" | tr -d ' ')" "retry re-warms tunnel before second xctrace call"
[[ -f "$TMPD/out.trace/data.bin" ]]

# 6. Retries once on exit 2 disconnect race
reset_state
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" MOCK_XCTRACE_MODE=fail_once_disconnected \
  "$HELPER" --device=TEST-UDID-0001 --template Logging --output="$TMPD/out.trace" >/dev/null
assert_eq "2" "$(cat "$TMPD/rec_count")" "disconnect race retries once"
[[ -f "$TMPD/out.trace/data.bin" ]]

# 7. Does NOT retry on unrelated CLI parser errors (exit 2)
reset_state
rc=0
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" MOCK_XCTRACE_MODE=fail_cli_error \
  "$HELPER" --device TEST-UDID-0001 --bad-flag >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "cli error preserves exit 2"
assert_eq "1" "$(cat "$TMPD/rec_count")" "cli error does not retry"

# 8. Does NOT retry or remove output when --append-run is passed
reset_state
mkdir -p "$TMPD/existing.trace"
echo "keep" >"$TMPD/existing.trace/keep.bin"
rc=0
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" MOCK_XCTRACE_MODE=fail_once_boot_timeout \
  "$HELPER" --device TEST-UDID-0001 --append-run --output "$TMPD/existing.trace" >/dev/null 2>&1 || rc=$?
assert_eq "13" "$rc" "append-run disables implicit retry"
assert_eq "1" "$(cat "$TMPD/rec_count")" "append-run runs once"
[[ -f "$TMPD/existing.trace/keep.bin" ]]

# 9. Fails fast if devicectl cannot reach device
reset_state
rc=0
DEVICECTL_BIN="$MOCK_DEVICECTL" XCTRACE_BIN="$MOCK_XCTRACE" MOCK_DEVICECTL_FAIL=1 \
  "$HELPER" --device TEST-UDID-0001 --template Logging >/dev/null 2>&1 || rc=$?
assert_eq "1" "$rc" "devicectl failure exits 1"
assert_eq "1" "$(wc -l <"$CALL_LOG" | tr -d ' ')" "xctrace is not called when warm-up fails"

print -r -- "PASS: all 9 xctrace-wifi-record tests passed"
