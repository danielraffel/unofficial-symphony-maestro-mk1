#!/bin/bash
# Host-side tests for the ThunderBridge driver. No hardware, no install.
#
# Part 1: Scripts/test-*.sh that compile a driver header with clang++ or check
# driver source text (optical format, mixer route/pan, timing profile,
# lifecycle, channel names, driver build report), and
# test-thunderbolt-meter-map.sh, which checks app source text (the meter and
# health code in AppState.swift) and runs here so that it runs somewhere. The
# other Scripts/test-*.sh that check app sources (control tab scroll, dext
# upgrade activation) or a built package are not run here.
#
# Part 2: the register-trace test.
#
# What it proves: single-port and shipped two-port-at-32 behaviour remains
# byte-identical to its recorded baseline and the requested base driver source.
# The installer writes SymphonyPortCount=2 from Tools/versions.json; the source
# Info.plist remains a template without the key.
#
# How: Tests/RegisterTrace compiles the real Source/SymphonyThunderbridge.cpp on
# the host against small stand-ins for DriverKit (Tests/RegisterTrace/shim) and
# runs Start, StartDevice, interrupts, six rate changes, a failed rate change,
# app commands, the link watch, sleep/wake with and without an FPGA reset, link
# recovery and Stop against a simulated card that records every access.
#
#   1. The single-port traces (p1-*) are compared with golden/, recorded from
#      the release driver source (option-card parity, 0.10.17 build 123).
#   2. If git and the base ref are available, the base ref's driver source is
#      compiled with the same harness and its traces are compared directly with
#      the working tree's. This is the before/after check. The default base is
#      the first of fix/card-parity and main that exists: the release driver
#      this branch is built on (option-card parity) until it is on main.
#      p2-32-* pins the shipped personality at 32 channels through the same
#      Symphony lifecycle and idle/streaming retire flows. It is also compared
#      byte-for-byte against the base, with no XLink-traffic exceptions.
#   3. The two-port traces (p2-*) are compared with golden/ so a change to the
#      port-2 sequence is always a visible diff, and the harness asserts the
#      Stage 1 limits (no port-2 DMA, no channel-count or routing change).
#      p2-rate-change also asserts that a device rate change reaches port 2 in
#      the original's order (port 2 told first, port 1 changed and verified,
#      then port 2 again and verified), that a port-2 failure does not fail the
#      change, and that port 2 is put back when port 1 could not be told.
#   4. Stage 2 (p2-audio-*): the port selector and audio on port 2. The traces
#      pin, and the harness asserts: switching 32 <-> 64 (buffer registers,
#      routing entries 32..63, unmute, the engines started port 2 first, the
#      64-channel stream formats, the IO handler splitting each frame between
#      the two ports); the phase alignment; a request refused with nothing on
#      port 2 leaving every register as it was; rate changes at 64; and the
#      port-2 chain disappearing in mid-stream, after which port 1 must be
#      running alone again and Core Audio asked to go back to 32 channels.
#      p2-audio-sleep-mid-select: a switch abandoned because the Mac went to
#      sleep during it leaves port 2 enabled; the first link-watch tick after
#      a wake that kept the card's registers disables it again.
#      Until 64 is selected a two-port build writes exactly what stage 1 wrote.
#
#   dext 143, VBus (assertions only; VBus writes no register, so it has no
#      trace, and every golden above is produced with VBus off): each size on
#      a one-port and a two-port build, converters and the PCIe card; formats,
#      buffers, names; the loopback in the IO handler; size changes, Ports
#      32 <-> 64, a card reset, sleep/wake and Stop with VBus on; selector 16
#      through the user client's ExternalMethod (RunVBusChecks).
#
# Usage:
#   Drivers/Thunderbolt/run-tests.sh                 # all checks, default base ref
#   Drivers/Thunderbolt/run-tests.sh --against REF   # use another base ref
#   Drivers/Thunderbolt/run-tests.sh --no-ref        # golden files only
#   Drivers/Thunderbolt/run-tests.sh --record-p2-32  # rewrite only golden/p2-32-*.trace
#   Drivers/Thunderbolt/run-tests.sh --record-p2     # rewrite golden/p2-*.trace
#   Drivers/Thunderbolt/run-tests.sh --record-p1     # rewrite golden/p1-*.trace
#                                                    # (only when the default
#                                                    # path is MEANT to change)
#   Drivers/Thunderbolt/run-tests.sh --verbose       # driver log + raw accesses
#   Drivers/Thunderbolt/run-tests.sh --traces-only   # skip part 1
#
# No hardware is touched and nothing is installed.
set -euo pipefail

TB_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_DIR="$TB_DIR/Tests/RegisterTrace"
GOLDEN="$TEST_DIR/golden"
BASE_REF=""
RUN_HOST_TESTS=true
USE_REF=true
RECORD_P1=false
RECORD_P2=false
RECORD_P2_32=false
XLINK_TIMING_ONLY=false
VERBOSE=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --against)   BASE_REF="$2"; shift ;;
        --no-ref)    USE_REF=false ;;
        --record-p1) RECORD_P1=true ;;
        --record-p2) RECORD_P2=true ;;
        --record-p2-32) RECORD_P2_32=true ;;
        --verbose)   VERBOSE=(--verbose) ;;
        --traces-only) RUN_HOST_TESTS=false ;;
        --xlink-timing-only) XLINK_TIMING_ONLY=true; RUN_HOST_TESTS=false; USE_REF=false ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

# ── Part 1: host tests of driver headers and sources ────────────────────────
HOST_TESTS=(
    test-optical-format.sh
    test-micpre-slot.sh
    test-mixer-route.sh
    test-mixer-coef.sh
    test-timing-profile.sh
    test-thunderbolt-lifecycle.sh
    test-channel-names.sh
    test-converters.sh
    test-xlink-timing.sh
    test-driver-build.sh
    test-retire-for-upgrade.sh
    test-thunderbolt-meter-map.sh
)
if $RUN_HOST_TESTS; then
    for t in "${HOST_TESTS[@]}"; do
        echo "[tb] $t"
        bash "$TB_DIR/Scripts/$t"
    done
    echo "[ok] ThunderBridge driver host tests passed (${#HOST_TESTS[@]})"
    echo
fi

# ── Part 2: register traces ─────────────────────────────────────────────────
if [[ -z "$BASE_REF" ]]; then
    for candidate in fix/card-parity main; do
        if git -C "$TB_DIR" rev-parse --verify --quiet "$candidate^{commit}" > /dev/null 2>&1; then
            BASE_REF="$candidate"; break
        fi
    done
    BASE_REF="${BASE_REF:-main}"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# build_and_run <source dir> <output dir> <label>
build_and_run() {
    local src="$1" out="$2" label="$3"
    local defs=()
    if grep -q 'ReadPort2State' "$src/SymphonyThunderbridge.cpp"; then
        defs=(-DTRACE_HAVE_PORT2)
    fi
    if grep -q 'PerformPortModeChange' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_PORT2_AUDIO)
    fi
    if grep -q 'CardMixerUnitBActive' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_UNITB_MIXER)
    fi
    if grep -q 'SymphonyMicGainControl::HandleChangeScalarValue' "$src/SymphonyMicGainControl.cpp"; then
        defs+=(-DTRACE_HAVE_MIC_GAIN_SCALAR)
    fi
    if grep -q 'RequestPhaseInvert' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_MIC_PRE_DAW)
    fi
    # Retire for upgrade (selector 7, release driver 123). It refuses an
    # unstamped build, so the harness stamps one; nothing else reads it.
    # The Symphony 64 PCIe card's own receive order. The check that
    # a Symphony I/O is recognised on that card only holds for a driver with it.
    if grep -q 'pcieOrder' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_PCIE_RX)
    fi
    if grep -q 'ClassifyVolumeTarget' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_CONVERTER_VOLUME)
    fi
    # dext 131: the older XLink converters as the original ran them.
    if grep -q 'ReadConverterState' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_CONVERTER_PARITY)
    fi
    if grep -q 'ConfigureUnitB' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_UNITB_CONFIG)
    fi
    if grep -q 'RetireForUpgrade' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_RETIRE -DSYMPHONY_DEXT_BUILD=1000)
    fi
    if grep -q 'ReadUnitBState' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_UNITB)
    fi
    if grep -q 'SymphonyTestModifyRegister' "$src/SymphonyThunderbridge.cpp"; then
        defs+=(-DTRACE_HAVE_LATCH_TEST)
    fi
    if $XLINK_TIMING_ONLY && [[ "$label" == working* ]]; then
        defs+=(-DTRACE_XLINK_TIMING_TEST)
    fi
    # The MicPre DAW controls' own sources, where the ref has them, so their
    # HandleChange paths run in the harness rather than as stubs.
    local controls=()
    for control in SymphonyPhaseControl SymphonyHighPassControl SymphonyInputTypeControl; do
        if [[ -f "$src/$control.cpp" ]]; then controls+=("$src/$control.cpp"); fi
    done
    # dext 142: the user client's own source, so selector 15 is called through
    # ExternalMethod (its size and magic checks) rather than the driver alone.
    if grep -q 'kSelectorSetMonitorOutput' "$src/SymphonyUserClient.cpp" 2>/dev/null; then
        defs+=(-DTRACE_HAVE_USERCLIENT)
        controls+=("$src/SymphonyUserClient.cpp")
    fi
    mkdir -p "$out"
    echo "[trace] compiling the driver source ($label) for the host..."
    clang++ -std=c++17 -fblocks -O1 -Wall -Wno-unused-function -Wno-unused-variable \
        -Wno-unused-parameter -Wno-unused-but-set-variable \
        ${defs[@]+"${defs[@]}"} \
        -I "$TEST_DIR/shim" -I "$src" \
        "$TEST_DIR/RegisterTrace.cpp" "$src/SymphonyThunderbridge.cpp" \
        "$src/SymphonyMicGainControl.cpp" ${controls[@]+"${controls[@]}"} \
        -o "$out/register-trace"
    # A failed check inside the harness is reported with the trace comparisons
    # below rather than instead of them.
    # The base ref's driver is run through this harness only for its traces:
    # checks added for newer behaviour are expected to fail there.
    if [[ "$label" == working* ]]; then
        if $XLINK_TIMING_ONLY; then
            "$out/register-trace" --xlink-timing-only || status=1
        else
            "$out/register-trace" --out "$out" ${VERBOSE[@]+"${VERBOSE[@]}"} || status=1
        fi
    else
        "$out/register-trace" --out "$out" ${VERBOSE[@]+"${VERBOSE[@]}"} > "$out/checks.txt" 2>&1 || true
        echo "[trace] base ref harness checks: $(grep -c '^FAIL' "$out/checks.txt" || true) failing (expected for newer checks; traces compared below)"
        grep "^FAIL: B10:" "$out/checks.txt" || true
    fi
}

compare_dir() {
    local pattern="$1" want="$2" got="$3" what="$4" failed=0 n=0
    for f in "$want"/$pattern; do
        [[ -e "$f" ]] || continue
        local name; name="$(basename "$f")"
        n=$((n + 1))
        if [[ ! -e "$got/$name" ]]; then
            echo "[trace] FAIL $name: not produced ($what)"; failed=1; continue
        fi
        # dext 154: 8MicPre inputs in Mic or Instrument are named by type, so
        # this trace differs from a base driver older than 154 in its host
        # element-name events only (no register or XLink traffic; B12 asserts
        # the names and counts). The golden is compared exactly.
        if [[ "$name" == "p1-symphony-micpre.trace" && "$what" == "driver source at "* && "$BASE_REF" != origin/dev ]]; then
            if ! diff -u <(grep -v '^H element-name ' "$f") \
                    <(grep -v '^H element-name ' "$got/$name") > "$TMP/diff.txt"; then
                echo "[trace] FAIL $name differs from $what:"
                head -60 "$TMP/diff.txt"
                failed=1
            else
                echo "[trace] ok   $name == $what ($(wc -l < "$f" | tr -d ' ') lines; hardware accesses exact)"
            fi
            continue
        fi
        if ! diff -u "$f" "$got/$name" > "$TMP/diff.txt"; then
            echo "[trace] FAIL $name differs from $what:"
            head -60 "$TMP/diff.txt"
            failed=1
        else
            echo "[trace] ok   $name == $what ($(wc -l < "$f" | tr -d ' ') lines)"
        fi
    done
    if [[ $n -eq 0 ]]; then
        echo "[trace] FAIL no $pattern traces in $want ($what)"; failed=1
    fi
    return $failed
}

# The installer supplies the port count from Tools/versions.json, rather than
# hard-coding it in the source Info.plist template.
if grep -q 'SymphonyPortCount' "$TB_DIR/Info.plist"; then
    echo "[FAIL] Drivers/Thunderbolt/Info.plist contains SymphonyPortCount; the key belongs" >&2
    echo "       in the installer-generated personality, not the source template." >&2
    exit 1
fi

# The driver latches a confirmed endpoint loss in one process-wide flag
# (sEndpointGone in Source/SymphonyThunderbridge.cpp), which is right only while
# each card gets its own dext process: without IOUserServerOneProcess "the
# system creates a separate process for each service" (IOKitPersonalities).
# Setting that key would let one card's loss stop another card's BAR access.
if grep -q 'IOUserServerOneProcess' "$TB_DIR/Info.plist"; then
    echo "[FAIL] Drivers/Thunderbolt/Info.plist sets IOUserServerOneProcess; the driver's" >&2
    echo "       process-wide endpoint-loss latch (sEndpointGone) assumes one card per process." >&2
    exit 1
fi

status=0
if $XLINK_TIMING_ONLY; then
    build_and_run "$TB_DIR/Source" "$TMP/work" "working tree"
    exit "$status"
fi
build_and_run "$TB_DIR/Source" "$TMP/work" "working tree"

if $RECORD_P1; then
    cp "$TMP/work"/p1-*.trace "$GOLDEN/"
    echo "[trace] recorded single-port golden traces from the working tree"
fi
if $RECORD_P2; then
    cp "$TMP/work"/p2-*.trace "$GOLDEN/"
    echo "[trace] recorded two-port golden traces from the working tree"
fi

if $RECORD_P2_32; then
    cp "$TMP/work"/p2-32-*.trace "$GOLDEN/"
    echo "[trace] recorded shipped two-port-at-32 golden traces from the working tree"
fi

compare_dir 'p1-*.trace' "$GOLDEN" "$TMP/work" "golden (release driver)" || status=1
compare_dir 'p2-32-*.trace' "$GOLDEN" "$TMP/work" "golden (shipped two-port at 32)" || status=1
for name in p2-32-symphony p2-32-retire-idle p2-32-retire-streaming; do
    if [[ ! -f "$GOLDEN/$name.trace" || ! -f "$TMP/work/$name.trace" ]]; then
        echo "[trace] FAIL $name: missing shipped-personality coverage"; status=1
    fi
done
# dext 130: the expansion register (0x2214) is written for the Symphony 64 PCIe
# card only, as Apogee's CMD_CONFIGURE does. A write in any ThunderBridge
# scenario would be a change to the ThunderBridge path.
for f in "$TMP"/work/*.trace; do
    name="$(basename "$f")"
    if grep -q '^W 0x002214 ' "$f"; then
        [[ "$name" == p1-legacy-2100*.trace ]] || { echo "[trace] FAIL $name writes the PCIe expansion register 0x2214"; status=1; }
    elif [[ "$name" == p1-legacy-2100*.trace ]]; then
        echo "[trace] FAIL $name does not write the expansion register 0x2214"; status=1
    fi
done
# The full PCIe flow resets the FPGA once: Start's write and the re-init's.
if [[ -f "$TMP/work/p1-legacy-2100-full.trace" ]] && (( $(grep -c '^W 0x002214 ' "$TMP/work/p1-legacy-2100-full.trace") < 2 )); then
    echo "[trace] FAIL p1-legacy-2100-full.trace: the card re-init does not write the expansion register"; status=1
fi

# A single-port trace the harness produced but nobody recorded is a hole.
for f in "$TMP/work"/p1-*.trace; do
    if [[ ! -e "$GOLDEN/$(basename "$f")" ]]; then
        echo "[trace] FAIL $(basename "$f") has no golden file"; status=1
    fi
done

if ls "$TMP/work"/p2-*.trace > /dev/null 2>&1; then
    compare_dir 'p2-*.trace' "$GOLDEN" "$TMP/work" "golden (two-port)" || status=1
fi

if $USE_REF; then
    REPO_ROOT="$(git -C "$TB_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
    if [[ -n "$REPO_ROOT" ]] && git -C "$REPO_ROOT" rev-parse --verify --quiet "$BASE_REF^{commit}" > /dev/null; then
        mkdir -p "$TMP/ref-src"
        git -C "$REPO_ROOT" archive "$BASE_REF" Drivers/Thunderbolt/Source | tar -x -C "$TMP/ref-src"
        build_and_run "$TMP/ref-src/Drivers/Thunderbolt/Source" "$TMP/ref" \
            "$BASE_REF @ $(git -C "$REPO_ROOT" rev-parse --short "$BASE_REF")"
        if [[ -f "$TMP/ref/one-converter-final.trace" ]]; then
            compare_dir 'G1-*.trace' "$TMP/ref" "$TMP/work" "driver source at $BASE_REF" || status=1
            compare_dir 'V1-*.trace' "$TMP/ref" "$TMP/work" "driver source at $BASE_REF" || status=1
            compare_dir 'G4-*.trace' "$TMP/ref" "$TMP/work" "driver source at $BASE_REF" || status=1
        fi
        compare_dir 'one-card-*.trace' "$TMP/ref" "$TMP/work" "driver source at $BASE_REF" || status=1
        if [[ -f "$TMP/ref/single-advanced.trace" ]]; then
            for fault in clock data; do
                cmp "$TMP/ref/single-advanced.trace" "$TMP/work/blip-$fault.trace" || status=1
            done
        fi
        # Build 160 adds one qualified reset and walk per link-up to the
        # single-converter fixture. Its settled register values still have to
        # match the reference driver, including whenever its trace differs.
        if [[ -f "$TMP/ref/one-converter-final.trace" ]]; then
            if cmp "$TMP/ref/one-converter-final.trace" "$TMP/work/one-converter-final.trace"; then
                echo "[trace] ok   one-converter final registers, unit state and names == $BASE_REF"
            else
                status=1
            fi
            if ! grep -q 'kSymphonyPort2SearchPending' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridgeShared.h"; then
                python3 "$TEST_DIR/compare-recovery.py" "$TMP/ref/p1-converter-chain-ends.trace" \
                    "$TMP/work/p1-converter-chain-ends.trace" || status=1
                rm -f "$TMP/ref/p1-converter-chain-ends.trace"
            fi
        fi
        # p1-legacy-2100 is the one single-port trace that is meant to differ
        # from a base without the PCIe card's receive order: there the driver
        # reads that card the ThunderBridge way and never gets a vendor reply.
        # Every ThunderBridge trace must still be identical.
        if ! grep -q 'pcieOrder' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridge.cpp"; then
            for t in p1-legacy-2100 p1-legacy-2100-full; do
                [[ -f "$TMP/work/$t.trace" ]] || continue
                if [[ -f "$TMP/ref/$t.trace" ]] && cmp -s "$TMP/ref/$t.trace" "$TMP/work/$t.trace"; then
                    echo "[trace] FAIL $t.trace is the same as the base, which lacks the PCIe receive order"
                    status=1
                else
                    echo "[trace] ok   $t.trace differs from $BASE_REF as intended (PCIe receive order)"
                fi
                rm -f "$TMP/ref/$t.trace"
            done
        fi
        # p1-converters is meant to differ from a base without the converter
        # volume keys: a key press on a cable of converters only trims card
        # mixer 1 (coefficient slots at 0x4400/0x4c08) instead of sending the
        # Symphony a SpeakerVolume/SpeakerMute message (XLink TX 0x38), so the
        # later messages carry lower sequence numbers. Any other changed line
        # fails. Every Symphony trace must still be identical.
        if ! grep -q 'ClassifyVolumeTarget' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridge.cpp"; then
            if cmp -s "$TMP/ref/p1-converters.trace" "$TMP/work/p1-converters.trace"; then
                echo "[trace] FAIL p1-converters.trace is the same as the base, which lacks the converter volume keys"
                status=1
            elif diff "$TMP/ref/p1-converters.trace" "$TMP/work/p1-converters.trace" \
                    | grep -E '^[<>]' \
                    | grep -v -E '^[<>] (W 0x004400 |W 0x004c08 |R 0x000038 0x00000000 \| W 0x000038 each of n=)' \
                    > "$TMP/conv-extra.txt"; then
                echo "[trace] FAIL p1-converters.trace differs from $BASE_REF beyond the volume-key writes:"
                head -20 "$TMP/conv-extra.txt"
                status=1
            else
                echo "[trace] ok   p1-converters.trace differs from $BASE_REF as intended (converter volume keys)"
            fi
            rm -f "$TMP/ref/p1-converters.trace"
        fi
        # dext 131: p1-converters is meant to differ from a base without the
        # converter parity (the original's per-unit sequence, authentication,
        # routing-layer placement, no Symphony I/O vendor traffic). Every
        # Symphony trace must still be identical.
        if [[ -f "$TMP/ref/p1-converters.trace" ]] && \
           ! grep -q 'ReadConverterState' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridge.cpp"; then
            if cmp -s "$TMP/ref/p1-converters.trace" "$TMP/work/p1-converters.trace"; then
                echo "[trace] FAIL p1-converters.trace is the same as the base, which lacks the converter parity"
                status=1
            else
                echo "[trace] ok   p1-converters.trace differs from $BASE_REF as intended (converter parity)"
            fi
            rm -f "$TMP/ref/p1-converters.trace"
        fi
        # Only these converter scenarios have intentional differences from
        # the base. Each is still compared byte-for-byte with its golden.
        if grep -q 'CardMixerPort2ConverterOccupiedMask' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridge.cpp"; then
            # Stage 1 already has all of the shipping converter fixtures.
            # Only the new command scenario differs from that driver.
            rm -f "$TMP/ref/p2-symphony-plus-converters-routing.trace"
        elif grep -q 'kConverterDownstreamProbeRetries' "$TB_DIR/Source/SymphonyThunderbridge.cpp"; then
            converter_traces=(
                p1-converter-chain-ends        # Port-1 converter enumeration ends through the bounded addressed fallback.
                p1-converter-earlier-address  # Port-1 converter enumeration keeps address 2 across the reset.
                p1-converter-late-chain        # Port-1 converter enumeration answers on retry, then the end fallback runs.
                p1-converters                  # Port-1 converter startup and reinitialisation differ from origin/dev.
                p2-audio-enable                # 64-channel switch with converters on port 2.
                p2-audio-late-chain            # Converters are plugged in on port 2 after startup.
                p2-audio-phase                 # Phase alignment with converters on both ports.
                p2-audio-port2-vanishes        # Port-2 converters disappear after starting audio.
                p2-audio-switch                # Port-2 converter bring-up at multiple rates.
                p2-converter-late-chain        # Port-2 converter answers on retry.
                p2-converters-both-ports       # Converter startup on both ports.
                p2-port1-empty                 # Converters on port 2 with port 1 empty.
                p2-port2-powered-on-late       # Converters on port 2 are powered on after startup.
                p2-rate-change                 # Port-2 converters are brought up before the rate changes.
                p2-symphony-plus-converters    # Symphony I/O on port 1, converters on port 2.
                p2-converter-earlier-address  # Port-2 converter enumeration keeps address 2 across the reset.
                p2-rosetta-ad-occupied-slots  # Port-2 Rosetta + AD chain exercises sparse mixer slots.
                p2-symphony-plus-converters-routing # Mixed converter routing commands and converter-only reset.
            )
            for t in "${converter_traces[@]}"; do
                rm -f "$TMP/ref/$t.trace"
            done
        fi
        # TEMPORARY (remove once the base ref contains MicPreChannelsForSlots,
        # i.e. after 0.9.9 is on dev): this exception accepts any XLink 1
        # message difference against an older base, because one removed read
        # shifts every later message's sequence number. The golden comparison
        # above stays exact and is the guard that matters.
        # dext 131: the Mic Pre slot fix (issue 29) drops the duplicate primary-
        # slot OptionBoardType (0xA1) read in Start(), so against a base without
        # it every Symphony trace is one vendor message shorter. Only XLink 1
        # message traffic (TX 0x38, RX 0x3c) may differ; any other register
        # access that changed still fails.
        if ! grep -q 'MicPreChannelsForSlots' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridge.cpp" 2>/dev/null \
           && grep -q 'MicPreChannelsForSlots' "$TB_DIR/Source/SymphonyThunderbridge.cpp"; then
            for f in "$TMP/ref"/p1-*.trace; do
                [[ -e "$f" ]] || continue
                t="$(basename "$f")"
                if cmp -s "$f" "$TMP/work/$t"; then rm -f "$f"; continue; fi
                if diff "$f" "$TMP/work/$t" | grep -E '^[<>]' \
                        | grep -v -E '^[<>] (R 0x00003c |W 0x00003c |R 0x000038 0x00000000 \| W 0x000038 each of n=)' \
                        > "$TMP/micpre-extra.txt"; then
                    echo "[trace] FAIL $t differs from $BASE_REF beyond XLink message traffic:"
                    head -20 "$TMP/micpre-extra.txt"
                    status=1
                else
                    echo "[trace] ok   $t differs from $BASE_REF only in XLink message traffic (Mic Pre slot fix)"
                fi
                rm -f "$f"
            done
        fi
        # Panic 2026-12-19: a resume from a BAR-access suspend (every wake)
        # needs a second config-space answer kResumeConfirmMs later. Against a
        # base without it, each resume is exactly "S 250", "CR32 0x00 ..",
        # "CR16 0x04 .." inserted between the base's own successful probe and
        # its IntStatus clear. Only such a group is dropped: the two lines
        # after "S 250" must repeat the two before it exactly, those must be a
        # successful probe (a ThunderBridge or Symphony 64 identity, and a
        # Command value other than 0xffff with Memory Space Enable set), and
        # the IntStatus clear must follow at once. A failed confirmation, or a
        # group anywhere else, stays in and fails the comparison. Everything
        # else stays exact; the goldens above are compared unfiltered.
        WORK_CMP="$TMP/work"
        if ! grep -q 'kResumeConfirmMs' "$TMP/ref-src/Drivers/Thunderbolt/Source/SymphonyThunderbridge.cpp" \
           && grep -q 'kResumeConfirmMs = 250' "$TB_DIR/Source/SymphonyThunderbridge.cpp"; then
            WORK_CMP="$TMP/work-resume-confirm"
            mkdir -p "$WORK_CMP"
            for f in "$TMP/work"/p1-*.trace "$TMP/work"/p2-*.trace; do
                # (macOS awk has no strtonum: the MSE test is on the last hex digit.)
                awk '{ l[NR] = $0 } END {
                    for (i = 1; i <= NR; i++) {
                        if (i >= 3 && i + 3 <= NR && l[i] == "S 250" &&
                            l[i-2] ~ /^CR32 0x00 0x2[12]0019c2$/ &&
                            l[i-1] ~ /^CR16 0x04 0x[0-9a-f][0-9a-f][0-9a-f][2367abef]$/ && l[i-1] != "CR16 0x04 0xffff" &&
                            l[i+1] == l[i-2] && l[i+2] == l[i-1] &&
                            l[i+3] == "W 0x000008 0xffffffff") { i += 2; continue }
                        print l[i]
                    } }' "$f" > "$WORK_CMP/$(basename "$f")"
            done
            echo "[trace] note: resume confirmation probes (S 250 + config read) removed for the $BASE_REF comparison"
        fi
        if compgen -G "$TMP/ref/p1-*.trace" > /dev/null; then
            compare_dir 'p1-*.trace' "$TMP/ref" "$WORK_CMP" "driver source at $BASE_REF" || status=1
        fi
        compare_dir 'p2-*.trace' "$TMP/ref" "$WORK_CMP" "driver source at $BASE_REF" || status=1
    else
        echo "[trace] note: base ref '$BASE_REF' not available; compared with golden files only"
    fi
fi

echo
if [[ $status -ne 0 ]]; then
    echo "[FAIL] the driver no longer programs the card the way the baseline does"
    exit 1
fi
echo "[ok] register traces match the goldens and any requested base comparisons"
