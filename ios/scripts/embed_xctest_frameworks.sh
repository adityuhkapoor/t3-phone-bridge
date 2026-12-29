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

# Thin fat/universal Mach-O binaries in-place to arm64 so the IPA drops unused
# arm64e slices (~40-50% smaller) and avoids fat-binary re-signing quirks in SideSign/zsign.
thin_arm64() {
  BIN="$1"
  if [ ! -f "$BIN" ]; then
    return 0
  fi
  ARCHS="$(/usr/bin/lipo -archs "$BIN" 2>/dev/null || true)"
  case " $ARCHS " in
    *" arm64 "*)
      if [ "$ARCHS" != "arm64" ]; then
        /usr/bin/lipo -thin arm64 "$BIN" -output "${BIN}.arm64"
        mv -f "${BIN}.arm64" "$BIN"
      fi
      ;;
  esac
}

copy_and_sign_fw() {
  SRC="$1"
  NAME="$(basename "$SRC")"
  FW_DST="$DST/$NAME"
  rm -rf "$FW_DST"
  ditto "$SRC" "$FW_DST"
  rm -rf "$FW_DST/Headers" "$FW_DST/PrivateHeaders" "$FW_DST/Modules"

  EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$FW_DST/Info.plist" 2>/dev/null || echo "${NAME%.framework}")"
  BIN="$FW_DST/$EXEC_NAME"
  thin_arm64 "$BIN"

  if [ "${CODE_SIGNING_ALLOWED:-NO}" = "YES" ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none --preserve-metadata=identifier,entitlements "$FW_DST"
  else
    # Unsigned (CI IPA) build: strip stale Apple _CodeSignature and embedded signature
    # so SideStore/SideSign signs every embedded Mach-O cleanly from scratch.
    rm -rf "$FW_DST/_CodeSignature"
    if [ -f "$BIN" ]; then
      /usr/bin/codesign --remove-signature "$BIN" 2>/dev/null || true
    fi
  fi
}

copy_and_sign_dylib() {
  SRC="$1"
  NAME="$(basename "$SRC")"
  DYLIB_DST="$DST/$NAME"
  rm -f "$DYLIB_DST"
  cp -f "$SRC" "$DYLIB_DST"
  thin_arm64 "$DYLIB_DST"

  if [ "${CODE_SIGNING_ALLOWED:-NO}" = "YES" ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$DYLIB_DST"
  else
    /usr/bin/codesign --remove-signature "$DYLIB_DST" 2>/dev/null || true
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
