#!/usr/bin/env zsh
# Reliably attach `xcrun xctrace record` to a wireless CoreDevice iOS device.
#
# On macOS/Xcode, CoreDeviceService tears down an idle wireless RemotePairing
# tunnel after ~10 seconds with no active usage assertions. Unlike `devicectl`
# and Xcode, `xcrun xctrace` does not invoke AcquireDeviceUsageAssertionAction
# when the tunnel is down: `xctrace list devices` lists the phone under
# "Devices Offline" and `xctrace record` hangs on "Waiting for device to boot"
# for ~30s before exiting 13 with an empty .trace directory.
#
# This wrapper runs a read-only `devicectl device info lockState` warm-up
# immediately before invoking `xctrace record`, bringing up the tunnel inside
# CoreDeviceService's 10s grace window so `xctrace` acquires its own
# DTServiceHub usage assertion and records normally. No app, daemon, or UI
# state on the device is modified.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  xctrace-wifi-record.sh [options] --device <name|UDID> [xctrace record args...]

Options:
  --warm-only          Wake the wireless tunnel (and verify xctrace lists the
                       device online) without recording, then exit 0.
  --retries <N>        Number of retries if xctrace hits the cold-tunnel race
                       (default: 2; automatically 0 when --append-run is set).
  --warm-timeout <s>   Timeout for `devicectl device info lockState` (default: 15).
  --verbose            Log warm-up and retry diagnostics to stderr.
  -h, --help           Show this help and exit.

All other arguments (including anything after `--`, such as `--launch -- ...`)
are forwarded verbatim to `xcrun xctrace record`.

Environment overrides (optional, mainly for testing):
  DEVICECTL_BIN        Executable to use instead of `xcrun devicectl`.
  XCTRACE_BIN          Executable to use instead of `xcrun xctrace`.
EOF
}

warm_only=0
retries=2
retries_explicit=0
warm_timeout=15
verbose=0
device=""
output_path=""
append_run=0
after_ddash=0
typeset -a xctrace_args=()

while (( $# > 0 )); do
  arg="$1"
  if (( after_ddash )); then
    xctrace_args+=("$arg")
    shift
    continue
  fi
  case "$arg" in
    -h|--help)
      usage
      exit 0
      ;;
    --warm-only)
      warm_only=1
      shift
      ;;
    --verbose)
      verbose=1
      shift
      ;;
    --retries)
      (( $# >= 2 )) || { echo "error: --retries requires a value" >&2; exit 2; }
      [[ "$2" == <-> ]] || { echo "error: invalid --retries value: $2" >&2; exit 2; }
      retries="$2"
      retries_explicit=1
      shift 2
      ;;
    --retries=*)
      val="${arg#--retries=}"
      [[ "$val" == <-> ]] || { echo "error: invalid --retries value: $val" >&2; exit 2; }
      retries="$val"
      retries_explicit=1
      shift
      ;;
    --warm-timeout)
      (( $# >= 2 )) || { echo "error: --warm-timeout requires a value" >&2; exit 2; }
      [[ "$2" == <-> && "$2" -ge 1 ]] || { echo "error: invalid --warm-timeout value: $2" >&2; exit 2; }
      warm_timeout="$2"
      shift 2
      ;;
    --warm-timeout=*)
      val="${arg#--warm-timeout=}"
      [[ "$val" == <-> && "$val" -ge 1 ]] || { echo "error: invalid --warm-timeout value: $val" >&2; exit 2; }
      warm_timeout="$val"
      shift
      ;;
    --device)
      (( $# >= 2 )) || { echo "error: --device requires a value" >&2; exit 2; }
      device="$2"
      xctrace_args+=(--device "$2")
      shift 2
      ;;
    --device=*)
      device="${arg#--device=}"
      [[ -n "$device" ]] || { echo "error: --device requires a non-empty value" >&2; exit 2; }
      xctrace_args+=("$arg")
      shift
      ;;
    --output)
      (( $# >= 2 )) || { echo "error: --output requires a value" >&2; exit 2; }
      output_path="$2"
      xctrace_args+=(--output "$2")
      shift 2
      ;;
    --output=*)
      output_path="${arg#--output=}"
      xctrace_args+=("$arg")
      shift
      ;;
    --append-run)
      append_run=1
      xctrace_args+=("$arg")
      shift
      ;;
    --)
      after_ddash=1
      xctrace_args+=("$arg")
      shift
      ;;
    *)
      xctrace_args+=("$arg")
      shift
      ;;
  esac
done

if [[ -z "$device" ]]; then
  echo "error: --device <name|UDID> is required" >&2
  usage
  exit 2
fi

if (( append_run )) && (( ! retries_explicit )); then
  retries=0
fi

typeset -a devicectl_cmd=(xcrun devicectl)
if [[ -n "${DEVICECTL_BIN:-}" ]]; then
  devicectl_cmd=("$DEVICECTL_BIN")
fi

typeset -a xctrace_cmd=(xcrun xctrace)
if [[ -n "${XCTRACE_BIN:-}" ]]; then
  xctrace_cmd=("$XCTRACE_BIN")
fi

log_msg() {
  if (( verbose )); then
    print -u2 -- "[xctrace-wifi] $*"
  fi
}

warm_tunnel() {
  log_msg "warming RemotePairing tunnel via devicectl lockState (timeout=${warm_timeout}s)..."
  local rc=0
  if (( verbose )); then
    "${devicectl_cmd[@]}" device info lockState --device "$device" --timeout "$warm_timeout" >&2 || rc=$?
  else
    "${devicectl_cmd[@]}" device info lockState --device "$device" --timeout "$warm_timeout" >/dev/null 2>&1 || rc=$?
  fi
  if (( rc != 0 )); then
    print -u2 -- "error: devicectl failed to reach device (exit $rc)."
    print -u2 -- "hint: confirm the device is paired and reachable; on separate L3 subnets, run scripts/coredevice-subnet-relay.sh first."
    return "$rc"
  fi
  return 0
}

xctrace_lists_online() {
  local listing=""
  listing="$("${xctrace_cmd[@]}" list devices 2>/dev/null)" || return 1
  local section=""
  local line=""
  while IFS= read -r line; do
    if [[ "$line" == "== Devices ==" ]]; then
      section="online"
      continue
    elif [[ "$line" == "== "* ]]; then
      section="other"
      continue
    fi
    if [[ "$section" == "online" && "$line" == *"$device"* ]]; then
      return 0
    fi
  done <<< "$listing"
  return 1
}

if (( warm_only )); then
  warm_tunnel
  if xctrace_lists_online; then
    log_msg "xctrace lists device online."
    exit 0
  fi
  print -u2 -- "error: tunnel warmed, but xctrace still does not list device under '== Devices =='."
  exit 1
fi

output_existed_before=0
if [[ -n "$output_path" && -e "$output_path" ]]; then
  output_existed_before=1
fi

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/xctrace-wifi.XXXXXX")"
chmod 700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT

max_attempts=$(( retries + 1 ))
attempt=1
while (( attempt <= max_attempts )); do
  warm_tunnel

  log_file="$tmp_dir/attempt-${attempt}.log"
  log_msg "starting xctrace record (attempt ${attempt}/${max_attempts})..."

  rc=0
  if (( max_attempts == 1 )); then
    "${xctrace_cmd[@]}" record "${xctrace_args[@]}" || rc=$?
    exit "$rc"
  fi

  # Stream output live while also saving a copy to detect cold-tunnel races.
  # Wrap in a subshell so pipeline buffering completes before we inspect log_file.
  set +e
  (
    set -o pipefail
    "${xctrace_cmd[@]}" record "${xctrace_args[@]}" 2>&1 | tee "$log_file"
  )
  rc=$?
  set -e

  if (( rc == 0 )); then
    exit 0
  fi

  is_tunnel_race=0
  if (( rc == 13 || rc == 2 )); then
    if grep -qE "Timed out waiting for device to boot|Cannot record until the device is connected|Waiting for device to boot" "$log_file" 2>/dev/null; then
      is_tunnel_race=1
    fi
  fi

  if (( is_tunnel_race && attempt < max_attempts )); then
    log_msg "xctrace hit cold-tunnel race (exit ${rc}); re-warming and retrying..."
    if [[ -n "$output_path" && "$output_existed_before" -eq 0 && "$append_run" -eq 0 && -d "$output_path" ]]; then
      rm -rf "$output_path"
    fi
    attempt=$(( attempt + 1 ))
    continue
  fi

  exit "$rc"
done
