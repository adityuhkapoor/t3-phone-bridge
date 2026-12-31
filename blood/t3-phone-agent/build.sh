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

hal=.build/hal/T3PhoneBridge.driver
mkdir -p "$hal/Contents/MacOS"
cp hal/Info.plist "$hal/Contents/"
hal_flags=(-O2 -Wall -Werror -Wextra -mmacosx-version-min=14.0)
clang "${hal_flags[@]}" -bundle hal/T3PhoneBridge.c -framework CoreFoundation -framework CoreAudio \
  -o "$hal/Contents/MacOS/T3PhoneBridge"
codesign --force --sign - "$hal"
codesign --verify --strict "$hal"
clang "${hal_flags[@]}" -DHAL_STANDALONE hal/test_hal.c -framework CoreFoundation -framework CoreAudio -o .build/hal/test_hal
.build/hal/test_hal
clang "${hal_flags[@]}" -c hal/test_hal.c -o .build/lib/test_hal.o

clang "${hal_flags[@]}" -c c/input_route.c -o .build/lib/input_route.o
clang "${hal_flags[@]}" c/test_input_route.c .build/lib/input_route.o -framework CoreFoundation -o .build/test_input_route
.build/test_input_route
for unit in bridge_output macos_audio_bridge; do
  clang "${hal_flags[@]}" -fobjc-arc -Wno-unused-parameter -c "c/$unit.m" -o ".build/lib/$unit.o"
done
# Build only. Running this test requires the installed, idle HAL device.
clang "${hal_flags[@]}" -fobjc-arc -Wno-unused-parameter -x objective-c hal/test_live_bridge.c -x none \
  .build/lib/bridge_output.o .build/lib/input_route.o -framework AVFoundation -framework Foundation \
  -framework CoreAudio -framework CoreFoundation -o .build/hal/test_live_bridge
swiftc -warnings-as-errors -parse-as-library -O -target "$(uname -m)-apple-macos14.0" -c c/analyzer.swift -o .build/lib/analyzer.o
mkdir -p .build/lib/swift
cp "$(xcrun --show-sdk-path)"/usr/lib/swift/*.tbd .build/lib/swift/
ar rcs .build/lib/libt3pa_macos.a .build/lib/test_hal.o .build/lib/input_route.o .build/lib/bridge_output.o \
  .build/lib/macos_audio_bridge.o .build/lib/analyzer.o

# Blood links AppKit and ApplicationServices via package.blood.
"$BLOOD_BIN" build --release -o "$OUT"
chmod +x "$OUT"
echo "Built $OUT"
