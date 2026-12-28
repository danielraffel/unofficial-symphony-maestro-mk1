#!/bin/bash
# tb-meter-check.sh: DEV TOOL. Test a ThunderBridge / PCIe driver build on real
# hardware: meter frame rate and delay, audio clock, overloads, that Input
# Routing changes what is recorded and, with a loopback, the sound itself. See Tools/tb-meter-check/main.swift for how.
#
#   MAESTRO_ENV_FILE=/path/to/build.env Tools/tb-meter-check.sh --out before.json
#   (install the driver to test)
#   MAESTRO_ENV_FILE=... Tools/tb-meter-check.sh --out after.json --baseline before.json
#
# Before: Symphony on the ThunderBridge, in Symphony mode. Quiet clicks and a
# tone (-30 dBFS) play on outputs 31-32, where nothing usually listens;
# --output N picks another pair. No cable is needed: for the sound check the
# Symphony's own routing sends the first output to record channel 32 and is
# then put back. --cable looks for a real cable instead (and for converters,
# which have no such routing), from the --output pair to any input.
#
# --routes only prints which input each record channel is recorded from, to
# compare before and after a test or an update. It plays and changes nothing.
#
# Exit status: 0 passed, 1 failed, 2 could not run. "Not checked" is printed
# for anything that could not be tested, and is not a pass.
#
# The driver lets in only programs with Maestro's driver permission, so the tool
# is signed with the same external inputs as the installer (docs/BUILDING.md)
# and carries Maestro's bundle ID. It is built outside the installer and is
# never packaged.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="" BASELINE="" TICKS=30 TONE=20 OUTPUT=31 LOOP=unit BUFFER=0
usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        --baseline) BASELINE="$2"; shift 2 ;;
        --ticks) TICKS="$2"; shift 2 ;;
        --tone) TONE="$2"; shift 2 ;;
        --output) OUTPUT="$2"; shift 2 ;;
        --buffer) BUFFER="$2"; shift 2 ;;  # samples, 15 or more; the default is the device's
        --cable) LOOP=cable; shift ;;
        --routes) OUT="--routes"; shift ;; # print the unit's recording table; plays and changes nothing
        --compare) # judge two saved results; no hardware needed
            exec python3 "$ROOT/Tools/tb-meter-check/judge.py" "$2" ${3:+"$3"} ;;
        --help|-h) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$OUT" ] || { echo "--out FILE.json is needed" >&2; exit 2; }

if [ -n "${MAESTRO_ENV_FILE:-}" ]; then set -a; . "$MAESTRO_ENV_FILE"; set +a; fi
: "${SIGNING_IDENTITY:?Set SIGNING_IDENTITY or MAESTRO_ENV_FILE}"
: "${MAESTRO_APP_PROFILE:?Set MAESTRO_APP_PROFILE or MAESTRO_ENV_FILE}"
. "$ROOT/Tools/lib/signing-keychain.sh"
maestro_signing_keychain_guard

BUILD="$ROOT/Tools/tb-meter-check/build"
APP="$BUILD/MeterCheck.app"
mkdir -p "$APP/Contents/MacOS"
SOURCE="$ROOT/Tools/tb-meter-check/main.swift" BINARY="$APP/Contents/MacOS/MeterCheck"
if [ ! -x "$BINARY" ] || [ "$SOURCE" -nt "$BINARY" ]; then
    xcrun swiftc -swift-version 5 -O "$SOURCE" -o "$BINARY" </dev/null
fi
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.danielraffel.maestro</string>
    <key>CFBundleExecutable</key><string>MeterCheck</string>
    <key>CFBundleName</key><string>MeterCheck</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Checks sound looped back into the Symphony I/O.</string>
</dict></plist>
PLIST
cp "$MAESTRO_APP_PROFILE" "$APP/Contents/embedded.provisionprofile"
TEAM="${TEAM_ID:-95CX6P84C4}"
cat > "$BUILD/MeterCheck.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>com.apple.application-identifier</key><string>$TEAM.com.danielraffel.maestro</string>
    <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
    <key>com.apple.developer.driverkit.userclient-access</key>
    <array><string>com.danielraffel.maestro.thunderbridge</string></array>
    <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
PLIST
codesign --sign "$SIGNING_IDENTITY" --force --options runtime \
    --entitlements "$BUILD/MeterCheck.entitlements" --generate-entitlement-der "$APP"

[ "$OUT" != "--routes" ] || exec "$APP/Contents/MacOS/MeterCheck" --routes
"$APP/Contents/MacOS/MeterCheck" "$OUT" "$TICKS" "$TONE" "$OUTPUT" "$LOOP" "$BUFFER" || exit 2
python3 "$ROOT/Tools/tb-meter-check/judge.py" "$OUT" ${BASELINE:+"$BASELINE"}
