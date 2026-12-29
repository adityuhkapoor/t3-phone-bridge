#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

OUT="${OUT_BIN:-.build/t3-phone-agent}"
mkdir -p "$(dirname "$OUT")" .build/lib

BLOOD_BIN="${BLOOD:-blood}"
if ! command -v "$BLOOD_BIN" >/dev/null 2>&1; then
  if [[ -x "$HOME/.blood/bin/blood" ]]; then
    BLOOD_BIN="$HOME/.blood/bin/blood"
  else
    echo "error: blood compiler not found on PATH (or ~/.blood/bin/blood)" >&2
    exit 1
  fi
fi

clang -O2 -fobjc-arc -Wall -Werror -Wextra -Wno-unused-parameter -mmacosx-version-min=14.0 \
  -c c/macos_audio_bridge.m -o .build/lib/macos_audio_bridge.o
swiftc -warnings-as-errors -parse-as-library -O -target "$(uname -m)-apple-macos14.0" -c c/analyzer.swift -o .build/lib/analyzer.o
mkdir -p .build/lib/swift
cp "$(xcrun --show-sdk-path)"/usr/lib/swift/*.tbd .build/lib/swift/
ar rcs .build/lib/libt3pa_macos.a .build/lib/macos_audio_bridge.o .build/lib/analyzer.o

# Blood links AppKit and ApplicationServices via package.blood.
"$BLOOD_BIN" build --release -o "$OUT"
chmod +x "$OUT"
echo "Built $OUT"
