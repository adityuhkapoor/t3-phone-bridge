#!/bin/sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CORE_DIR="$(cd "$IOS_DIR/../blood/core" && pwd)"

mkdir -p "$IOS_DIR/Vendor"

LIB_TMP="$IOS_DIR/Vendor/libt3bridge_core.a.tmp.$$"
HDR_SRC="$CORE_DIR/t3bridge_core.h"

(
  cd "$CORE_DIR"
  blood build t3bridge_core.c_status_json \
    --release \
    --emit staticlib \
    --target ios-arm64 \
    --rt-prefix t3blood \
    -o "$LIB_TMP"
)

mv -f "$LIB_TMP" "$IOS_DIR/Vendor/libt3bridge_core.a"
cp "$HDR_SRC" "$IOS_DIR/Vendor/t3bridge_core.h.tmp.$$"
mv -f "$IOS_DIR/Vendor/t3bridge_core.h.tmp.$$" "$IOS_DIR/Vendor/t3bridge_core.h"

echo "Built and synced pure-Blood libt3bridge_core.a and t3bridge_core.h into ios/Vendor/"
ls -lh "$IOS_DIR/Vendor/libt3bridge_core.a" "$IOS_DIR/Vendor/t3bridge_core.h"
