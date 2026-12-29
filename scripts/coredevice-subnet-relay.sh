#!/usr/bin/env zsh
# Thin wrapper for the pure-Blood `t3-coredevice-relay` native binary.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BLOOD_PKG="${SCRIPT_DIR}/../blood/coredevice-relay"
BIN="${T3_COREDEVICE_RELAY_BIN:-${HOME}/.local/bin/t3-coredevice-relay}"

if [[ "${1:-}" == "--compile-only" ]]; then
  command -v blood >/dev/null 2>&1 || { echo "error: blood compiler not found in PATH" >&2; exit 1; }
  mkdir -p "$(dirname "$BIN")"
  TMP_BIN="${BIN}.tmp.$$"
  (cd "$BLOOD_PKG" && blood build --release -o "$TMP_BIN")
  mv -f "$TMP_BIN" "$BIN"
  echo "Compiled and installed pure-Blood relay: $BIN"
  exit 0
fi

if [[ ! -x "$BIN" ]]; then
  if command -v t3-coredevice-relay >/dev/null 2>&1; then
    BIN="$(command -v t3-coredevice-relay)"
  elif command -v blood >/dev/null 2>&1 && [[ -d "$BLOOD_PKG" ]]; then
    mkdir -p "$(dirname "$BIN")"
    TMP_BIN="${BIN}.tmp.$$"
    (cd "$BLOOD_PKG" && blood build --release -o "$TMP_BIN")
    mv -f "$TMP_BIN" "$BIN"
  else
    echo "error: t3-coredevice-relay not found and blood compiler unavailable" >&2
    exit 1
  fi
fi

exec "$BIN" "$@"
