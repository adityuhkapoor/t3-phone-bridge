#!/bin/zsh
# Run manually as root after reviewing the build. Reboot to load the driver.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID == 0 ]] || { echo 'Installation requires root.' >&2; exit 1; }
src=.build/hal/T3PhoneBridge.driver
dest=/Library/Audio/Plug-Ins/HAL
/usr/bin/codesign --verify --strict "$src"
stage=$(/usr/bin/mktemp -d "$dest/.t3-install.XXXXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
bundle=$stage/T3PhoneBridge.driver
/usr/bin/install -d -o root -g wheel -m 755 "$bundle/Contents/MacOS"
/usr/bin/install -o root -g wheel -m 755 "$src/Contents/MacOS/T3PhoneBridge" "$bundle/Contents/MacOS/"
/usr/bin/install -o root -g wheel -m 644 "$src/Contents/Info.plist" "$bundle/Contents/"
/bin/cp -R "$src/Contents/_CodeSignature" "$bundle/Contents/"
/usr/sbin/chown -R root:wheel "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
if [[ -e "$dest/T3PhoneBridge.driver" ]]; then
    /bin/mv "$dest/T3PhoneBridge.driver" "$stage/previous"
fi
if ! /bin/mv "$bundle" "$dest/"; then
    if [[ -d "$stage/previous" ]]; then /bin/mv "$stage/previous" "$dest/T3PhoneBridge.driver"; fi
    exit 1
fi
echo 'Installed T3 Phone Agent Bridge. Reboot before starting a call.'
