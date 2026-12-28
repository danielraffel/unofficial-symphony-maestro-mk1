#!/bin/bash
set -euo pipefail

APP_STATE="$(cd "$(dirname "$0")/../../../Apps/Maestro/MaestroApp" && pwd)/AppState.swift"
test -f "$APP_STATE"

# The dext meter snapshot reserves two stereo master pairs: 128/129 for
# Mixer 1 and 130/131 for Mixer 2. Keep both logical UI meter pairs fed.
grep -q 'rawMixer\[4\] = dbW(128); rawMixer\[5\] = dbW(129)' "$APP_STATE"
grep -q 'rawMixer\[6\] = dbW(130); rawMixer\[7\] = dbW(131)' "$APP_STATE"
grep -q 'mixerMeterLevels.count >= 8' "$APP_STATE"

# A powered-down Symphony can remain enumerated on PCIe with its last meter
# frame still on the card. The health probe stops the read then; the read does
# not wait for Core Audio to run the device (0.9.33, CardMeterReadRule: the
# card meters with no audio client, as under the original driver), and the
# driver swap window alone still needs running audio.
RULE="$(dirname "$APP_STATE")/../MaestroCore/CardMeterReadRule.swift"
test -f "$RULE"
grep -q 'hardwareResponsive || (extensionSwapGrace && audioRunning)' "$RULE"
grep -q 'let tbAudioRunning = tbDev.isAudioRunning == true' "$APP_STATE"
grep -q 'let allowMeterRead = CardMeterReadRule.readsCard(' "$APP_STATE"
grep -q 'hardwareResponsive: self.thunderboltHardwareResponsive,' "$APP_STATE"
grep -q 'if allowMeterRead, tbAudioRunning,' "$APP_STATE"
grep -q 'thunderboltHardwareResponsive = false' "$APP_STATE"
grep -q 'self.mixerMeterLevels = \[Double\](repeating: -60.0' "$APP_STATE"
grep -q 'self.digitalInputPeakHold = \[Double\](repeating: -60.0' "$APP_STATE"

# Input meter words are host inputs (the capture table), not device-wide
# channels: each strip goes through ThunderboltInputMeterMap, for the FPGA
# words and the Core Audio fallback alike (tests: ThunderboltInputMeterMapTests).
grep -q 'ThunderboltInputMeterMap.stripLevels(' "$APP_STATE"
grep -q 'ThunderboltInputMeterMap.digitalLevels(host: hostInputs' "$APP_STATE"
if grep -q 'for i in 0..<inp.count { inp\[i\] = dbW(i) }' "$APP_STATE"; then
    echo "FAIL: ThunderBridge input strips read meter word i again" >&2; exit 1
fi

# The connect-time input routing replay records the driver's recovery count it
# was made against, read off the main thread, so a recovery that follows it is
# seen by the health loop as a change and replayed over.
grep -q 'tb.linkState()?.recoveryCount' "$APP_STATE"
grep -q 'defer { if let recoveryCountAtStart { thunderboltSeenRecoveryCount = recoveryCountAtStart } }' "$APP_STATE"

# Nothing is sent to a converter unprompted: no input routing replay or
# read-back, and no prefix read.
grep -A6 'func syncInputRoutingToHardware' "$APP_STATE" | grep -q 'guard connectedUnit == nil else {'
grep -B1 'device.getProperty(PropertyAddress(selector: .prefix))' "$APP_STATE" | grep -q 'if connectedUnit == nil,'

# A newly published ThunderBridge can need a few seconds before its FPGA/XLink
# probe is usable. Preserve the startup grace while retaining the shorter loss
# threshold after the first successful live probe.
grep -q 'thunderboltHealthFailureThreshold = 4' "$APP_STATE"
grep -q 'thunderboltHasHealthyProbe' "$APP_STATE"
# Three failed samples at the 2 s cadence once a healthy probe has been seen.
grep -A1 'let threshold = self.thunderboltHasHealthyProbe' "$APP_STATE" | grep -q '? 3$'

# A changed route empties the cached routes before the old and new ones are
# compared; otherwise the inputs left without a strip are never found.
grep -A8 'func thunderboltInputRoutingDidChange' "$(dirname "$APP_STATE")/AppState+CardMixerReplay.swift" \
    | grep -q '^        invalidateThunderboltInputMeterMap()$'

echo "ThunderBridge meter mapping and stopped-I/O gate: PASS"
