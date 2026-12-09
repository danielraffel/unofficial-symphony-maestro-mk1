#!/bin/bash
# Runs production render code against synthetic buffers; never starts the daemon.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
clang -std=c11 -arch arm64 -mmacosx-version-min=15.0 \
    -I "$DIR/../Shared" "$DIR/MaestroVolumeProxyTests.c" \
    -framework Security -framework Foundation -framework CoreAudio -framework AudioToolbox -framework IOKit \
    -Wall -Wextra -O2 -o "$TMP/proxy-tests"
codesign --force --sign - --identifier maestro.pairs.fixture "$TMP/proxy-tests"
MAESTRO_TEST_PLANS="$DIR/USBReplayPlans.fixture" "$TMP/proxy-tests"

# The default fixture has the app identifier and an ad-hoc signature. A
# signing host can also exercise the production team's positive case.
clang -std=c11 -arch arm64 -mmacosx-version-min=15.0 \
    "$DIR/USBProtectionAuthorityTests.c" -framework Security -framework CoreFoundation \
    -Wall -Wextra -O2 -o "$TMP/sender"
codesign --force --sign "${MAESTRO_AUTHORITY_TEST_IDENTITY:--}" --identifier com.danielraffel.maestro "$TMP/sender"
if [[ -n "${MAESTRO_AUTHORITY_TEST_IDENTITY:-}" ]]; then
    "$TMP/sender" --developer-signed
else
    "$TMP/sender"
fi
