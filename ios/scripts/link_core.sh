#!/bin/sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CORE_DIR="$(cd "$IOS_DIR/../core" && pwd)"

LIB_SRC="$CORE_DIR/target/aarch64-apple-ios/release/libt3bridge_core.a"
HDR_SRC="$CORE_DIR/t3bridge_core.h"

if [ ! -f "$LIB_SRC" ]; then
  echo "Missing $LIB_SRC — run: (cd ../core && cargo build --release --target aarch64-apple-ios)" >&2
  exit 1
fi

mkdir -p "$IOS_DIR/Vendor"
cp "$LIB_SRC" "$IOS_DIR/Vendor/libt3bridge_core.a.tmp"
mv -f "$IOS_DIR/Vendor/libt3bridge_core.a.tmp" "$IOS_DIR/Vendor/libt3bridge_core.a"
cp "$HDR_SRC" "$IOS_DIR/Vendor/t3bridge_core.h.tmp"
mv -f "$IOS_DIR/Vendor/t3bridge_core.h.tmp" "$IOS_DIR/Vendor/t3bridge_core.h"

echo "Synced libt3bridge_core.a and t3bridge_core.h into ios/Vendor/"
ls -lh "$IOS_DIR/Vendor/libt3bridge_core.a" "$IOS_DIR/Vendor/t3bridge_core.h"
