#!/bin/sh
set -euo pipefail

# Only embed XCTest frameworks missing from /System/Developer on device builds.
# (XCTAutomationSupport & XCTestSupport are loaded from /System/Developer to avoid duplicate ObjC classes.)
if [ "${PLATFORM_NAME:-}" != "iphoneos" ]; then
  exit 0
fi

DEV_LIB="${PLATFORM_DIR}/Developer/Library"
DEV_USR_LIB="${PLATFORM_DIR}/Developer/usr/lib"
DST="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
mkdir -p "$DST"

# Clean any previously embedded duplicate frameworks.
rm -rf "$DST/XCTAutomationSupport.framework" "$DST/XCTestSupport.framework"

copy_and_sign_fw() {
  SRC="$1"
  NAME="$(basename "$SRC")"
  rm -rf "$DST/$NAME"
  ditto "$SRC" "$DST/$NAME"
  rm -rf "$DST/$NAME/Headers" "$DST/$NAME/PrivateHeaders" "$DST/$NAME/Modules"
  if [ "${CODE_SIGNING_ALLOWED:-NO}" = "YES" ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none --preserve-metadata=identifier,entitlements "$DST/$NAME"
  fi
}

copy_and_sign_dylib() {
  SRC="$1"
  NAME="$(basename "$SRC")"
  rm -f "$DST/$NAME"
  cp -f "$SRC" "$DST/$NAME"
  if [ "${CODE_SIGNING_ALLOWED:-NO}" = "YES" ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$DST/$NAME"
  fi
}

# Xcode 26+ splits Swift Testing interop into lib_TestingInterop.dylib; Xcode 16.x does not ship it.
if [ -f "$DEV_USR_LIB/lib_TestingInterop.dylib" ]; then
  copy_and_sign_dylib "$DEV_USR_LIB/lib_TestingInterop.dylib"
fi
if [ -d "$DEV_LIB/Frameworks/Testing.framework" ]; then
  copy_and_sign_fw "$DEV_LIB/Frameworks/Testing.framework"
fi
copy_and_sign_fw "$DEV_LIB/PrivateFrameworks/XCTestCore.framework"
copy_and_sign_fw "$DEV_LIB/Frameworks/XCUIAutomation.framework"
