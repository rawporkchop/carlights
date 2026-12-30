#!/bin/sh
# Build the CarLights firmware with the Bluetooth PIN from firmware/.env.
#   firmware/build.sh                     compile
#   firmware/build.sh /dev/cu.usbmodemXXX compile and flash to that port
set -eu
here=$(cd "$(dirname "$0")" && pwd)
env="$here/.env"
[ -f "$env" ] || { echo "No $env: copy .env.example to .env and set BLE_PIN" >&2; exit 1; }
pin=$(sed -n 's/^[[:space:]]*BLE_PIN[[:space:]]*=[[:space:]]*\([0-9]*\)[[:space:]]*$/\1/p' "$env" | tail -1)
case "$pin" in
  [0-9][0-9][0-9][0-9][0-9][0-9]) ;;
  *) echo "BLE_PIN in $env must be exactly 6 digits" >&2; exit 1 ;;
esac
pin=$(echo "$pin" | sed 's/^0*//')  # no leading zeros: C would read them as octal
[ -n "$pin" ] || pin=0
cli=${ARDUINO_CLI:-arduino-cli}
command -v "$cli" >/dev/null 2>&1 || cli="/Applications/Arduino IDE.app/Contents/Resources/app/lib/backend/resources/arduino-cli"
fqbn=esp32:esp32:esp32c3:CDCOnBoot=cdc
# --clean: a changed PIN only changes a -D flag, which the build cache can miss
out="$here/build"
"$cli" compile --clean --fqbn "$fqbn" --build-property "compiler.cpp.extra_flags=-DBLE_PIN=$pin" \
  --output-dir "$out" "$here/carlights"

# Hand the app image to the iOS app for Bluetooth updates. It contains the
# PIN, so the copy is gitignored like .env.
fw="$here/../ios/CarLights/Firmware"
mkdir -p "$fw"
cp "$out/carlights.ino.bin" "$fw/carlights.bin"
ver=$(sed -n 's/^#define FW_VERSION "\(.*\)"/\1/p' "$here/carlights/carlights.ino")
printf '{"version":"%s"}\n' "$ver" > "$fw/firmware.json"
echo "firmware $ver copied to ios/CarLights/Firmware (run xcodegen generate the first time)"
if [ $# -ge 1 ]; then
  "$cli" upload -p "$1" --fqbn "$fqbn" "$here/carlights"
fi
