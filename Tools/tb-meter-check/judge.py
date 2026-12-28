#!/usr/bin/env python3
"""Judge a tb-meter-check result, alone or against a baseline.

    judge.py result.json [baseline.json]

Exit status 1 if anything failed. "Not checked" is reported, not passed.
"""
import json
import sys

# A meter interrupt counted as an audio one adds 8192 samples to the clock, so
# a real fault is thousands of times over these limits.
CLOCK_PPM = 200
CLOCK_WANDER_SAMPLES = 256


def judge(result, baseline=None):
    """[(ok, text)]; ok is None for something that was not checked."""
    out = []

    def check(ok, text):
        out.append((ok, text))

    check(abs(result["clockErrorPpm"]) <= CLOCK_PPM,
          f"audio clock {result['clockErrorPpm']:+.1f} ppm from the Mac's (limit {CLOCK_PPM})")
    check(result["clockWanderSamples"] <= CLOCK_WANDER_SAMPLES,
          f"audio clock steady to {result['clockWanderSamples']:.1f} samples (limit {CLOCK_WANDER_SAMPLES})")
    check(result["overloads"] == 0, f"Core Audio overloads: {result['overloads']}")
    ticks, missed = result["ticks"], result["ticksMissed"]
    disturbed = result["ticksDisturbed"]
    if ticks < 10 and disturbed:
        check(None, f"the meter delay (another sound played on these outputs during {disturbed} clicks: stop it, or use --output)")
    else:
        check(ticks > 0 and missed == 0, f"clicks seen on the meters: {ticks} of {ticks + missed}"
              + (f" ({disturbed} left out: another sound was playing)" if disturbed else ""))
    check(abs(result["interruptsPerSecond"] - result["sampleRate"] / 8192) < 0.5,
          f"card interrupts: {result['interruptsPerSecond']:.2f} a second (audio alone needs {result['sampleRate'] / 8192:.2f})")
    loop = result["loopback"]
    check(result["routeRestored"], "the unit's routing is as it was before the test")
    if loop["found"] and loop["digital"]:
        check(loop["changedSamples"] == 0,
              f"sound through the card and the Symphony and back: {loop['changedSamples']} of {loop['samples']} samples changed")
        if baseline and baseline["loopback"].get("digital"):
            # One sample either way comes with the connection, not the driver:
            # build 173 gave 15 after one replug and 14 after the next.
            check(abs(loop["roundTripSamples"] - baseline["loopback"]["roundTripSamples"]) <= 1,
                  f"digital round trip: {loop['roundTripSamples']} samples, was {baseline['loopback']['roundTripSamples']}")
    if loop["found"]:
        check(loop["samples"] > 0 and loop["jumps"] == 0 and loop["missingBuffers"] == 0,
              f"looped sound on input {loop['input']}: {loop['jumps']} jumps and "
              f"{loop['missingBuffers']} missing buffers in {loop['samples']} samples")
    else:
        check(None, "the sound itself (" + ("no loopback found" if result["inputsReadable"]
              else "every input reads exact zero: allow the microphone for this tool") + ")")
    # What is recorded, never what the unit reads back.
    routing = result.get("inputRouting", {"checked": False, "why": "an older result"})
    if not routing["checked"]:
        check(None, f"Input Routing ({routing['why']})")
    else:
        check(routing["accepted"] and routing["toneDuring"] == routing["expected"] and not routing["toneBefore"]
              and not routing["toneAfter"],
              f"Input Routing changes the recording: a tone sent to record channels {routing['expected']} "
              f"was recorded on {routing['toneDuring'] or 'none'} (before {routing['toneBefore'] or 'none'}, "
              f"after {routing['toneAfter'] or 'none'})")
        if routing["inputsLive"] and routing["copyDifferedBefore"]:
            check(routing["copySame"] and routing["copyDiffersAfter"],
                  "Input Routing: a hardware input chosen for channel 32 is recorded there, sample for sample, "
                  "and gone once put back")
        else:
            check(None, "Input Routing between hardware inputs (input 1 is silent, or the same as input 32)")
        check(routing["restored"], "Input Routing is as it was before the test")
    if baseline:
        check(result["driverBuild"] != baseline["driverBuild"],
              f"a different driver from the baseline: build {result['driverBuild']}, was {baseline['driverBuild']}")
        for key, text in (("frameIntervalMs", "time between meter frames"),
                          ("delayMeanMs", "average delay to the meter"),
                          ("delayMaxMs", "longest delay to the meter")):
            now, was = result[key], baseline[key]
            check(now <= was * 1.15 + 2, f"{text}: {was:.1f} ms before (build {baseline['driverBuild']}), {now:.1f} ms now")
    return out


def main(argv):
    if len(argv) not in (2, 3):
        print(__doc__)
        return 2
    results = [json.load(open(path)) for path in argv[1:]]
    r = results[0]
    print(f"Driver build {r['driverBuild']}: a meter frame every {r['frameIntervalMs']} ms "
          f"(p10 {r['frameIntervalP10Ms']}, p90 {r['frameIntervalP90Ms']}); a sound shows after "
          f"{r['delayMeanMs']} ms on average ({r['delayMinMs']} to {r['delayMaxMs']}).")
    checks = judge(*results)
    for ok, text in checks:
        print(f"  {'not checked' if ok is None else 'pass' if ok else 'FAIL':<12}{text}")
    return 1 if any(ok is False for ok, _ in checks) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
