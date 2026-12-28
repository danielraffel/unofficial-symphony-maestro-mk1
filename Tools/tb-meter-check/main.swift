// tb-meter-check: DEV TOOL (not shipped in the PKG). Run it with
// Tools/tb-meter-check.sh, which signs it so that the driver lets it in.
//
// Checks a ThunderBridge / PCIe driver build on real hardware:
//   1. how often the card writes a meter frame;
//   2. how long after a sound a frame shows it (ticks played at known times);
//   3. that the audio clock is right (the sample clock against the Mac's);
//   4. that Core Audio reports no overload, while the meters are read;
//   5. with an output looped back to an input, that the captured sound is
//      whole (a steady tone, checked sample by sample for jumps).
// It only reads from the driver (selectors 1, 3 and 6), and changes no setting.
//
//   main <result.json> [ticks] [tone seconds] [first output, 1-based]

import CoreAudio
import Foundation
import IOKit

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count > 1 else { print("usage: tb-meter-check <result.json> [ticks] [tone seconds] [first output]"); exit(2) }
let tickCount: Int = args.count > 2 ? Int(args[2]) ?? 30 : 30
let toneSeconds: Double = args.count > 3 ? Double(args[3]) ?? 20 : 20
let firstOutput: Int = max(0, (args.count > 4 ? Int(args[4]) ?? 1 : 1) - 1)

// MARK: Time

var timebase = mach_timebase_info()
mach_timebase_info(&timebase)
let msPerUnit: Double = Double(timebase.numer) / Double(timebase.denom) / 1e6
func ms(_ t: UInt64) -> Double { Double(t) * msPerUnit }
func now() -> Double { ms(mach_absolute_time()) }

// MARK: Audio device

let global = kAudioObjectPropertyScopeGlobal
func value<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ initial: T) -> T {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
    var result = initial
    var size = UInt32(MemoryLayout<T>.size)
    withUnsafeMutableBytes(of: &result) { _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!) }
    return result
}
func name(_ id: AudioObjectID) -> String {
    var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: global, mElement: 0)
    var text: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    AudioObjectGetPropertyData(id, &address, 0, nil, &size, &text)
    return text.map { $0.takeRetainedValue() as String } ?? ""
}
func thunderBridge() -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: global, mElement: 0)
    var size: UInt32 = 0
    let system = AudioObjectID(kAudioObjectSystemObject)
    AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids)
    return ids.first { name($0).contains("ThunderBridge") }
}
guard let device = thunderBridge() else { print("No ThunderBridge audio device."); exit(1) }
let rate: Double = value(device, kAudioDevicePropertyNominalSampleRate, global, Float64(0))
let bufferFrames: UInt32 = value(device, kAudioDevicePropertyBufferFrameSize, global, UInt32(0))
guard rate > 0 else { print("The device reports no sample rate."); exit(1) }

// MARK: Driver

let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("SymphonyThunderbridge"))
var connection: io_connect_t = 0
let opened = IOServiceOpen(service, mach_task_self_, 0x5359_4D43, &connection)
guard service != 0, opened == KERN_SUCCESS else {
    print("The driver did not let this tool in (0x\(String(UInt32(bitPattern: opened), radix: 16))). Run it with Tools/tb-meter-check.sh.")
    exit(1)
}
func read(_ selector: UInt32, words count: Int) -> [UInt32]? {
    var words = [UInt32](repeating: 0, count: count)
    var size = count * MemoryLayout<UInt32>.size
    let result = words.withUnsafeMutableBytes { IOConnectCallStructMethod(connection, selector, nil, 0, $0.baseAddress, &size) }
    return result == KERN_SUCCESS ? words : nil
}
func meters() -> [UInt32]? {
    guard let words = read(1, words: 257), words[0] == 0 else { return nil }
    return Array(words[1...])
}
var build: UInt32 = 0
if let words = read(6, words: 2) { build = words[1] }

/// Interrupts the driver has handled since it started (selector 5).
func interrupts() -> UInt64? {
    guard let words = read(5, words: 16), words[0] == 0 else { return nil }
    return UInt64(words[5]) << 32 | UInt64(words[4])
}

// MARK: Audio callback state. Plain memory, so the callback never allocates or locks.

enum Mode { static let silence = 0, ticks = 1, findLoop = 2, tone = 3 }
final class Shared: @unchecked Sendable {
    let mode = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    let modeStart = UnsafeMutablePointer<Double>.allocate(capacity: 1)
    let tickAt: UnsafeMutablePointer<Int>
    let tickHost: UnsafeMutablePointer<UInt64>
    let capture: UnsafeMutablePointer<Float>
    let captureCapacity: Int
    let captured = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    let captureChannel = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    let captureHole = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    let captureNext = UnsafeMutablePointer<Double>.allocate(capacity: 1)
    let energy = UnsafeMutablePointer<Double>.allocate(capacity: 256 * 2)
    let clock: UnsafeMutablePointer<(Double, UInt64)>
    let clockCapacity = 200_000
    let clocked = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    let overloads = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    init(ticks: Int, captureCapacity: Int) {
        mode.pointee = Mode.silence; modeStart.pointee = -1
        tickAt = .allocate(capacity: ticks); tickAt.initialize(repeating: 0, count: ticks)
        tickHost = .allocate(capacity: ticks); tickHost.initialize(repeating: 0, count: ticks)
        self.captureCapacity = captureCapacity
        capture = .allocate(capacity: captureCapacity); capture.initialize(repeating: 0, count: captureCapacity)
        captured.pointee = 0; captureChannel.pointee = -1; captureHole.pointee = 0; captureNext.pointee = -1
        energy.initialize(repeating: 0, count: 512)
        clock = .allocate(capacity: clockCapacity); clocked.pointee = 0; overloads.pointee = 0
    }
    func enter(_ next: Int) { modeStart.pointee = -1; mode.pointee = next }
}
let shared = Shared(ticks: tickCount, captureCapacity: Int(rate * (toneSeconds + 2)))

// 750 to 1190 ms apart, so the ticks land everywhere within a frame.
var tickTimes: [Double] = [1000]
for i in 1..<tickCount { tickTimes.append(tickTimes[i - 1] + 750 + Double((i * 173) % 440)) }
for i in 0..<tickCount { shared.tickAt[i] = Int(tickTimes[i] * rate / 1000) }

let toneHz: Double = 997
let toneStep: Double = 2 * Double.pi * toneHz / rate
let level: Double = 0.0316   // -30 dBFS: heard, not loud
let tickLength = Int(rate * 0.005)
let samplesToHost: Double = 1000 / rate / msPerUnit

var procID: AudioDeviceIOProcID?
let created = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { _, input, inputTime, output, outputTime in
    let s = shared
    let mode = s.mode.pointee
    let outSample: Double = outputTime.pointee.mSampleTime
    if s.modeStart.pointee < 0 { s.modeStart.pointee = outSample }
    let at = Int(outSample - s.modeStart.pointee)
    if s.clocked.pointee < s.clockCapacity {
        s.clock[s.clocked.pointee] = (outSample, outputTime.pointee.mHostTime); s.clocked.pointee += 1
    }

    var channelBase = 0
    for buffer in UnsafeMutableAudioBufferListPointer(output) {
        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let channels = max(1, Int(buffer.mNumberChannels))
        let frames = Int(buffer.mDataByteSize) / 4 / channels
        for i in 0..<(frames * channels) { data[i] = 0 }
        defer { channelBase += channels }
        for target in firstOutput...(firstOutput + 1) where target >= channelBase && target < channelBase + channels {
            let c = target - channelBase
            if mode == Mode.ticks {
                for k in 0..<tickCount where s.tickAt[k] < at + frames && s.tickAt[k] + tickLength > at {
                    let start = s.tickAt[k]
                    if start >= at { s.tickHost[k] = outputTime.pointee.mHostTime + UInt64(Double(start - at) * samplesToHost) }
                    for f in max(0, start - at)..<min(frames, start + tickLength - at) {
                        let x: Double = Double(at + f - start) * toneStep
                        data[f * channels + c] = Float(sin(x) * level)
                    }
                }
            } else if mode == Mode.findLoop || mode == Mode.tone {
                for f in 0..<frames {
                    let x: Double = (Double(at + f) * toneStep).truncatingRemainder(dividingBy: 2 * Double.pi)
                    data[f * channels + c] = Float(sin(x) * level)
                }
            }
        }
    }

    guard mode == Mode.findLoop || mode == Mode.tone else { return }
    let inSample: Double = inputTime.pointee.mSampleTime
    var base = 0
    for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let channels = max(1, Int(buffer.mNumberChannels))
        let frames = Int(buffer.mDataByteSize) / 4 / channels
        defer { base += channels }
        if mode == Mode.findLoop {
            for c in 0..<channels where base + c < 256 {
                var re = 0.0, im = 0.0
                for f in 0..<frames {
                    let x: Double = ((inSample + Double(f)) * toneStep).truncatingRemainder(dividingBy: 2 * Double.pi)
                    let v = Double(data[f * channels + c]); re += v * cos(x); im += v * sin(x)
                }
                s.energy[(base + c) * 2] += re; s.energy[(base + c) * 2 + 1] += im
            }
        } else if s.captureChannel.pointee >= base, s.captureChannel.pointee < base + channels {
            let c = s.captureChannel.pointee - base
            if s.captureNext.pointee >= 0, inSample != s.captureNext.pointee { s.captureHole.pointee += 1 }
            s.captureNext.pointee = inSample + Double(frames)
            for f in 0..<frames where s.captured.pointee < s.captureCapacity {
                s.capture[s.captured.pointee] = data[f * channels + c]; s.captured.pointee += 1
            }
        }
    }
}
var overloadAddress = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload, mScope: global, mElement: 0)
AudioObjectAddPropertyListenerBlock(device, &overloadAddress, DispatchQueue(label: "overload")) { _, _ in shared.overloads.pointee += 1 }

guard created == noErr, AudioDeviceStart(device, procID) == noErr else { print("Could not start audio."); exit(1) }

// MARK: Read the meters for as long as a phase lasts

var frames: [(at: Double, words: [UInt32])] = []
var reads = 0, unreadable = 0
func watch(for duration: Double) {
    let end = now() + duration
    while now() < end {
        if let words = meters() {
            reads += 1
            if frames.last?.words != words { frames.append((now(), words)) }
        } else { unreadable += 1 }
        usleep(1000)
    }
}

print("Driver build \(build), \(name(device)), \(Int(rate)) Hz, buffer \(bufferFrames).")
let interruptsBefore = interrupts(), interruptsFrom = now()
print("Ticks: \(Int(tickTimes.last! / 1000) + 1) s of quiet clicks on outputs \(firstOutput + 1)-\(firstOutput + 2)…")
shared.enter(Mode.ticks)
watch(for: tickTimes.last! + 1000)
// Only the words of the two outputs that play (host output n is word 64 + n),
// so other channels in use cannot be mistaken for a click.
let tickFrames = frames.map { (at: $0.at, level: max($0.words[64 + firstOutput], $0.words[65 + firstOutput]) >> 24) }

print("Looking for a loopback (2 s of quiet tone)…")
shared.enter(Mode.findLoop)
watch(for: 2000)
let strengths = (0..<256).map { (channel: $0, size: hypot(shared.energy[$0 * 2], shared.energy[$0 * 2 + 1]) * 2 / (rate * 2)) }
let best = strengths.max { $0.size < $1.size }!
let loop: Int? = best.size > level * 0.02 ? best.channel : nil
var toneAnalysis: [String: Any] = ["found": false]
if let loop {
    shared.captureChannel.pointee = loop
    print("Loopback on input \(loop + 1), \(String(format: "%.1f", 20 * log10(best.size / level))) dB. Checking \(Int(toneSeconds)) s of tone…")
    shared.enter(Mode.tone)
    watch(for: toneSeconds * 1000)
} else {
    print("No loopback found: the sound itself was not checked.")
}
var interruptRate = -1.0
if let before = interruptsBefore, let after = interrupts(), after >= before {
    interruptRate = Double(after - before) / ((now() - interruptsFrom) / 1000)
}
AudioDeviceStop(device, procID)
if let procID { AudioDeviceDestroyIOProcID(device, procID) }

// MARK: Results

func percentile(_ sorted: [Double], _ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
func rounded(_ x: Double, _ places: Double = 10) -> Double { (x * places).rounded() / places }

// 1 and 2. A click is much shorter than a frame, so the first frame with a
// rise shows how late the meter is, and the next frame, where the level falls
// again, how long a frame is.
var lags: [Double] = [], lengths: [Double] = []
var missed = 0, disturbed = 0
for k in 0..<tickCount where shared.tickHost[k] > 0 {
    let t = ms(shared.tickHost[k])
    let before = tickFrames.last { $0.at < t - 2 }?.level ?? 0
    if before > 1 { disturbed += 1; continue }
    guard let rise = tickFrames.firstIndex(where: { $0.at > t - 2 && $0.at < t + 400 && $0.level > before + 2 }) else { missed += 1; continue }
    lags.append(tickFrames[rise].at - t)
    if let fall = tickFrames[rise...].first(where: { $0.level <= before + 1 }) { lengths.append(fall.at - tickFrames[rise].at) }
}
lags.sort(); lengths.sort()
let interval = percentile(lengths, 0.5)
let meanLag = lags.isEmpty ? 0 : lags.reduce(0, +) / Double(lags.count)

// 3. Sample clock against the Mac's clock: a straight-line fit over the run.
// A meter interrupt counted as audio would push this far off.
let points = (0..<shared.clocked.pointee).map { (x: ms(shared.clock[$0].1) / 1000, y: shared.clock[$0].0) }
let x0 = points[0].x, y0 = points[0].y
var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
for p in points { let x = p.x - x0, y = p.y - y0; sx += x; sy += y; sxx += x * x; sxy += x * y }
let count = Double(points.count)
let measuredRate = (count * sxy - sx * sy) / (count * sxx - sx * sx)
let offset = (sy - measuredRate * sx) / count
let wander = points.map { abs(($0.y - y0) - (measuredRate * ($0.x - x0) + offset)) }.max() ?? 0
let rateError = (measuredRate / rate - 1) * 1e6

// 5. For a pure tone x[n] = 2cos(w)x[n-1] - x[n-2]. A jump in the waveform
// breaks that at one place; noise does not reach eight times the usual error.
if let loop {
    let skip = Int(rate * 0.5), total = shared.captured.pointee
    var errors: [Double] = []
    errors.reserveCapacity(max(0, total - skip))
    let k: Double = 2 * cos(toneStep)
    var peak = 0.0
    if total > skip + 1000 {
        for i in (skip + 2)..<total {
            let a = Double(shared.capture[i]), b = Double(shared.capture[i - 1]), c = Double(shared.capture[i - 2])
            errors.append(abs(a - k * b + c)); peak = max(peak, abs(a))
        }
    }
    let usual = percentile(errors.sorted(), 0.5)
    let limit = max(usual * 12, peak * 0.004)
    var jumps: [Int] = []
    for (i, e) in errors.enumerated() where e > limit { if let last = jumps.last, i - last < 32 { continue }; jumps.append(i) }
    toneAnalysis = ["found": true, "input": loop + 1, "samples": errors.count, "jumps": jumps.count,
                    "missingBuffers": shared.captureHole.pointee, "firstJumps": Array(jumps.prefix(8)),
                    "peakDb": rounded(20 * log10(max(peak, 1e-9)))]
}

let result: [String: Any] = [
    "driverBuild": build, "sampleRate": rate, "buffer": bufferFrames,
    "frameIntervalMs": rounded(interval), "frameIntervalP10Ms": rounded(percentile(lengths, 0.1)), "frameIntervalP90Ms": rounded(percentile(lengths, 0.9)),
    "delayMeanMs": rounded(meanLag), "delayMinMs": rounded(lags.first ?? 0), "delayMaxMs": rounded(lags.last ?? 0),
    "ticks": lags.count, "ticksMissed": missed, "ticksDisturbed": disturbed, "meterReads": reads, "meterReadsMidWrite": unreadable,
    "clockErrorPpm": rounded(rateError), "clockWanderSamples": rounded(wander), "overloads": shared.overloads.pointee, "interruptsPerSecond": rounded(interruptRate, 100),
    "loopback": toneAnalysis,
]
let json = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
try json.write(to: URL(fileURLWithPath: args[1]))
print("Saved \(args[1])")
