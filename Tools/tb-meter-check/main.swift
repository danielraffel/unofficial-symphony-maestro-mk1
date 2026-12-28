// tb-meter-check: DEV TOOL (not shipped in the PKG). Run it with
// Tools/tb-meter-check.sh, which signs it so that the driver lets it in.
//
// Checks a ThunderBridge / PCIe driver build on real hardware:
//   1. how often the card writes a meter frame;
//   2. how long after a sound a frame shows it (ticks played at known times);
//   3. that the audio clock is right (the sample clock against the Mac's);
//   4. that Core Audio reports no overload, while the meters are read;
//   5. with an output looped back to an input, that the captured sound is
//      whole (a steady tone, checked sample by sample for jumps);
//   6. that Input Routing changes what is recorded. It writes routes as the
//      page does and looks only at the captured sound: the unit accepts and
//      reads back a route that does nothing, which hid a fault until driver
//      171. Reading a route back is never counted as proof here.
//
// The loopback needs no cable with a Symphony I/O: its own routing sends the
// played channel to record channel 32 for the length of that check, so the
// sound goes Mac, card, unit, card, Mac, all digital, and must come back equal
// sample for sample. The route is read first, put back afterwards (also when
// the tool is interrupted) and read again. Nothing else is changed. With
// converters, or "cable" as the last argument, it looks for a cable instead.
//
//   main <result.json> [ticks] [tone seconds] [first output, 1-based] [unit|cable]

import CoreAudio
import Foundation
import IOKit

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count > 1 else { print("usage: tb-meter-check <result.json> [ticks] [tone seconds] [first output]"); exit(2) }
let tickCount: Int = args.count > 2 ? Int(args[2]) ?? 30 : 30
let toneSeconds: Double = args.count > 3 ? Double(args[3]) ?? 20 : 20
let firstOutput: Int = max(0, (args.count > 4 ? Int(args[4]) ?? 31 : 31) - 1)
let wantsUnitLoop: Bool = !(args.count > 5 && args[5] == "cable")

// MARK: Finding a break in a steady tone

let toneHz: Double = 997
let level: Double = 0.0316   // -30 dBFS: heard, not loud

/// For a pure tone x[n] = 2cos(w)x[n-1] - x[n-2]. A lost, repeated or changed
/// sample breaks that at one place; ordinary noise stays near its usual size.
func findJumps(_ sound: [Double]) -> (at: [Int], peak: Double) {
    guard sound.count > 1000 else { return ([], 0) }
    let k: Double = 2 * cos(2 * Double.pi * toneHz / checkRate)
    var errors = [0.0, 0.0], peak = 0.0
    for i in 2..<sound.count {
        errors.append(abs(sound[i] - k * sound[i - 1] + sound[i - 2]))
        peak = max(peak, abs(sound[i]))
    }
    let limit = max(errors.sorted()[errors.count / 2] * 12, 2e-6)
    var jumps: [Int] = []
    for (i, e) in errors.enumerated() where e > limit {
        if let last = jumps.last, i - last < 32 { continue }
        jumps.append(i)
    }
    return (jumps, peak)
}
var checkRate: Double = 48000

/// --self-test: the check for breaks finds each kind, and passes a clean tone
/// with converter-like noise (-100 dBFS). Needs no hardware.
if args[1] == "--self-test" {
    var seed: UInt64 = 1
    func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (Double(seed >> 33) / Double(1 << 31) - 0.5) * 2e-5 }
    let step: Double = 2 * Double.pi * toneHz / checkRate
    let clean: [Double] = (0..<480_000).map { sin(Double($0) * step) * level + noise() }
    // Away from the steepest part of the wave a lost sample changes less, so
    // every phase of the wave is tried.
    var missedBreaks = 0
    for at in 100_000..<100_048 {
        var lost = clean; lost.remove(at: at)
        var twice = clean; twice.insert(clean[at], at: at)
        var zeroed = clean; for i in at..<(at + 16) { zeroed[i] = 0 }
        for broken in [lost, twice, zeroed] where findJumps(broken).at.isEmpty { missedBreaks += 1 }
    }
    let falseAlarms = findJumps(clean).at.count
    print("self-test: \(falseAlarms) false alarms, \(missedBreaks) of 144 breaks missed")
    exit(falseAlarms == 0 && missedBreaks == 0 ? 0 : 1)
}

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
// --buffer: this program's own buffer; macOS keeps one per program, so no other app is affected.
if args.count > 6, var wanted = UInt32(args[6]), wanted > 0 {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: global, mElement: 0)
    AudioObjectSetPropertyData(device, &address, 0, nil, 4, &wanted)
}
let bufferFrames: UInt32 = value(device, kAudioDevicePropertyBufferFrameSize, global, UInt32(0))
guard rate > 0 else { print("The device reports no sample rate."); exit(1) }
checkRate = rate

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

// MARK: The unit's own loopback

/// Routing bytes of the Symphony I/O (command 0x31): host playback n over
/// XLink is source n, and entry n (0-31) is what the unit sends to the card for
/// host record channel n. The loopback writes that entry directly, so it works
/// on every driver. Maestro writes record channel n as 192 + n, which driver
/// 173 and later turn into entry n; the Input Routing check goes that way.
let recordRoute: UInt32 = 31
let pageBase: UInt32 = 192
/// Beside the app, not in it: a file inside stops the next run being signed.
let routeNote = (0..<4).reduce(URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL) { url, _ in url.deletingLastPathComponent() }
    .appendingPathComponent("routes-to-restore.json")

func readRoute(_ entry: UInt32 = recordRoute) -> UInt8? {
    // SymphonyVendorReadInput: magic, command, port, 2 spare, value, length; packed, 14 bytes.
    var input: [UInt32] = [0x5359_4D50, 0x31, entry, 1]
    var output = [UInt8](repeating: 0, count: 72)
    var size = output.count
    guard IOConnectCallStructMethod(connection, 4, &input, 14, &output, &size) == KERN_SUCCESS,
          output[0..<4].allSatisfy({ $0 == 0 }) else { return nil }
    return output[8]
}
func writeRoute(_ source: UInt8, entry: UInt32 = recordRoute) -> Bool {
    // SymphonyVendorCommandInput, packed: magic, command, port, 2 spare, value, length, payload.
    var input = [UInt8](repeating: 0, count: 78)
    input.replaceSubrange(0..<5, with: [0x50, 0x4D, 0x59, 0x53, 0x31])
    input[12] = 2; input[14] = UInt8(entry); input[15] = source
    var status: UInt32 = 1
    var size = 4
    return IOConnectCallStructMethod(connection, 0, &input, input.count, &status, &size) == KERN_SUCCESS && status == 0
}
/// --routes: print what each record channel is recorded from, and change nothing.
if args[1] == "--routes" {
    let sources = (0..<UInt32(32)).map { readRoute($0) ?? readRoute($0) }
    print("driver \(build), record channels 1-32 from: " + sources.map { $0.map(String.init) ?? "unread" }.joined(separator: " "))
    exit(sources.contains { $0 == nil } ? 1 : 0)
}
let routeLock = NSLock()
/// Every entry this run may change, as found: 0-31, which are what is recorded,
/// and, for drivers before 173, 192-223, which those write.
var routesToRestore: [UInt32: UInt8] = [:]
/// True when the routes are as they were found.
@discardableResult func restoreRoute() -> Bool {
    routeLock.lock(); defer { routeLock.unlock() }
    guard !routesToRestore.isEmpty else { return true }
    for _ in 0..<3 {
        // As Maestro writes it, so that the driver's names and MicPre controls
        // follow too: from driver 173 on, 192 + n is entry n.
        for (entry, source) in routesToRestore where readRoute(entry) != source {
            _ = writeRoute(source, entry: build >= 173 ? pageBase + entry : entry)
        }
        if routesToRestore.allSatisfy({ readRoute($0.key) == $0.value }) {
            routesToRestore = [:]
            try? FileManager.default.removeItem(at: routeNote)
            return true
        }
        usleep(100_000)
    }
    print("THE SYMPHONY'S INPUT ROUTING WAS NOT PUT BACK. Run this tool again, or use Reset Routing in Maestro.")
    return false
}
func saveRoutes() -> Bool {
    var found: [UInt32: UInt8] = [:]
    // From driver 173 on, 192 + n is entry n itself.
    for entry in Array(0..<UInt32(32)) + (build >= 173 ? [] : Array(pageBase..<pageBase + 32)) {
        guard let source = readRoute(entry) ?? readRoute(entry) else { return false }
        found[entry] = source
    }
    guard let note = try? JSONEncoder().encode(found), (try? note.write(to: routeNote)) != nil else { return false }
    routesToRestore = found
    return true
}
// A run that was killed outright left its note behind.
if let note = try? Data(contentsOf: routeNote), let found = try? JSONDecoder().decode([UInt32: UInt8].self, from: note) {
    let written = (try? FileManager.default.attributesOfItem(atPath: routeNote.path)[.modificationDate]) as? Date
    // An old note may undo routing chosen since, or belong to another unit.
    if let written, -written.timeIntervalSinceNow < 3600 {
        routesToRestore = found.filter { $0.key < 32 || build < 173 }
        guard restoreRoute() else { print("Nothing was tested."); exit(1) }
        print("Put back the routes an interrupted run left.")
    } else {
        print("An interrupted run over an hour ago left \(routeNote.path). It is not used; check Maestro's Input Routing, then remove it.")
        exit(1)
    }
}
atexit { restoreRoute() }
var signalSources: [DispatchSourceSignal] = []
for number in [SIGINT, SIGTERM, SIGHUP] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: DispatchQueue(label: "signal"))
    source.setEventHandler { restoreRoute(); _exit(130) }
    source.resume(); signalSources.append(source)
}

/// Interrupts the driver has handled since it started (selector 5).
func interrupts() -> UInt64? {
    guard let words = read(5, words: 16), words[0] == 0 else { return nil }
    return UInt64(words[5]) << 32 | UInt64(words[4])
}

// MARK: Audio callback state. Plain memory, so the callback never allocates or locks.

enum Mode { static let silence = 0, ticks = 1, findLoop = 2, tone = 3, everything = 4 }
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
    let captureStart = UnsafeMutablePointer<Double>.allocate(capacity: 1)
    let heard = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    // Mode.everything: every input, `allFrames` long, channel after channel.
    static let allChannels = 64
    let allFrames: Int
    let all: UnsafeMutablePointer<Float>
    let allDone = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    init(ticks: Int, captureCapacity: Int, allFrames: Int) {
        self.allFrames = allFrames
        all = .allocate(capacity: allFrames * Shared.allChannels)
        all.initialize(repeating: 0, count: allFrames * Shared.allChannels); allDone.pointee = 0
        mode.pointee = Mode.silence; modeStart.pointee = -1
        tickAt = .allocate(capacity: ticks); tickAt.initialize(repeating: 0, count: ticks)
        tickHost = .allocate(capacity: ticks); tickHost.initialize(repeating: 0, count: ticks)
        self.captureCapacity = captureCapacity
        capture = .allocate(capacity: captureCapacity); capture.initialize(repeating: 0, count: captureCapacity)
        captured.pointee = 0; captureChannel.pointee = -1; captureHole.pointee = 0; captureNext.pointee = -1
        energy.initialize(repeating: 0, count: 512)
        clock = .allocate(capacity: clockCapacity); clocked.pointee = 0; overloads.pointee = 0; heard.pointee = false
    }
    func enter(_ next: Int) { modeStart.pointee = -1; mode.pointee = next }
}
let shared = Shared(ticks: tickCount, captureCapacity: Int(rate * (toneSeconds + 2)), allFrames: Int(rate / 2))

// 750 to 1190 ms apart, so the ticks land everywhere within a frame.
var tickTimes: [Double] = [1000]
for i in 1..<tickCount { tickTimes.append(tickTimes[i - 1] + 750 + Double((i * 173) % 440)) }
for i in 0..<tickCount { shared.tickAt[i] = Int(tickTimes[i] * rate / 1000) }

let toneStep: Double = 2 * Double.pi * toneHz / rate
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
            } else if mode == Mode.findLoop || mode == Mode.tone || (mode == Mode.everything && target == firstOutput) {
                for f in 0..<frames {
                    let x: Double = (Double(at + f) * toneStep).truncatingRemainder(dividingBy: 2 * Double.pi)
                    data[f * channels + c] = Float(sin(x) * level)
                }
            }
        }
    }

    if mode == Mode.everything {
        // After a quarter second, so that a new route has settled.
        guard at >= Int(rate / 4), s.allDone.pointee < s.allFrames else { return }
        var base = 0, took = 0
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let channels = max(1, Int(buffer.mNumberChannels))
            took = min(Int(buffer.mDataByteSize) / 4 / channels, s.allFrames - s.allDone.pointee)
            for c in 0..<channels where base + c < Shared.allChannels {
                let to = s.all + (base + c) * s.allFrames + s.allDone.pointee
                for f in 0..<took { to[f] = data[f * channels + c] }
            }
            base += channels
        }
        s.allDone.pointee += took
        return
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
                    let v = Double(data[f * channels + c]); if v != 0 { s.heard.pointee = true }; re += v * cos(x); im += v * sin(x)
                }
                s.energy[(base + c) * 2] += re; s.energy[(base + c) * 2 + 1] += im
            }
        } else if s.captureChannel.pointee >= base, s.captureChannel.pointee < base + channels {
            let c = s.captureChannel.pointee - base
            if s.captureNext.pointee >= 0, inSample != s.captureNext.pointee { s.captureHole.pointee += 1 }
            s.captureNext.pointee = inSample + Double(frames)
            if s.captured.pointee == 0 { s.captureStart.pointee = inSample }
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
    var answered = now()
    while now() < end {
        if let words = meters() {
            reads += 1; answered = now()
            if frames.last?.words != words { frames.append((now(), words)) }
        } else {
            unreadable += 1
            // A replugged ThunderBridge gets a new driver process; this
            // connection is dead, and nothing measured past here counts.
            if now() - answered > 1000 { print("The driver stopped answering: the ThunderBridge was unplugged or its driver restarted. Run this again."); exit(1) }
        }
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

var unitLoop = false
let routesSaved = wantsUnitLoop && saveRoutes()
if routesSaved, let original = routesToRestore[recordRoute] {
    unitLoop = writeRoute(UInt8(firstOutput)) && readRoute() == UInt8(firstOutput)
    print(unitLoop ? "The Symphony now sends output \(firstOutput + 1) to record channel 32 (its source byte was \(original))."
          : "The Symphony did not take the loopback route.")
}
if wantsUnitLoop, !routesSaved { print("The unit did not answer a routing read, so its own loopback is not used.") }
print("Looking for the loopback (2 s of quiet tone)…")
shared.enter(Mode.findLoop)
watch(for: 2000)
let strengths = (0..<256).map { (channel: $0, size: hypot(shared.energy[$0 * 2], shared.energy[$0 * 2 + 1]) * 2 / (rate * 2)) }
let best = strengths.max { $0.size < $1.size }!
let loop: Int? = best.size > level * 0.02 ? best.channel : nil
print("Strongest inputs: " + strengths.sorted { $0.size > $1.size }.prefix(3).map {
    "\($0.channel + 1) at \(Int(20 * log10(max($0.size, 1e-9)))) dB" }.joined(separator: ", ") + " (played at -30 dB).")
var toneAnalysis: [String: Any] = ["found": false]
if let loop {
    shared.captureChannel.pointee = loop
    print("Loopback on input \(loop + 1), \(String(format: "%.1f", 20 * log10(best.size / level))) dB. Checking \(Int(toneSeconds)) s of tone…")
    shared.enter(Mode.tone)
    watch(for: toneSeconds * 1000)
} else {
    print(shared.heard.pointee ? "No loopback found: the sound itself was not checked."
          : "Every input reads exact zero: macOS may be refusing this tool the microphone.")
}
var interruptRate = -1.0
if let before = interruptsBefore, let after = interrupts(), after >= before {
    interruptRate = Double(after - before) / ((now() - interruptsFrom) / 1000)
}
let toneStart = shared.modeStart.pointee
shared.enter(Mode.silence)   // stop recording first: putting the route back ends the loop
usleep(100_000)
let restoredLoop = restoreRoute()

// 6. Input Routing, by what is recorded.
/// Half a second of every input while the tone plays on the first output.
func recordEverything() -> [[Float]] {
    shared.allDone.pointee = 0
    shared.enter(Mode.everything)
    let end = now() + 3000
    while shared.allDone.pointee < shared.allFrames, now() < end { usleep(20_000) }
    shared.enter(Mode.silence)
    guard shared.allDone.pointee == shared.allFrames else { return [] }
    return (0..<32).map { Array(UnsafeBufferPointer(start: shared.all + $0 * shared.allFrames, count: shared.allFrames)) }
}
/// The record channels (1-based) that carry the tone at nearly its full level.
func carryTone(_ inputs: [[Float]]) -> [Int] {
    inputs.indices.filter { c in
        var re = 0.0, im = 0.0
        for (f, v) in inputs[c].enumerated() { let x = Double(f) * toneStep; re += Double(v) * cos(x); im += Double(v) * sin(x) }
        return hypot(re, im) * 2 / Double(max(1, inputs[c].count)) > level * 0.5
    }.map { $0 + 1 }
}
var inputRouting: [String: Any] = ["checked": false, "why": "no Symphony I/O routing to test"]
let toneSource = UInt8(firstOutput)
if unitLoop, loop == nil { inputRouting["why"] = "the tone does not reach the Symphony: Output Routing sends something else there" }
if loop != nil, unitLoop, firstOutput < 32, restoredLoop, saveRoutes(), let firstSource = routesToRestore[0] {
    print("Input Routing: setting routes as Maestro's page does, and listening to what is recorded…")
    let before = recordEverything()
    // Record channels 2 and 31 from the played output; 32 from channel 1's own input.
    let wrote = [(1, toneSource), (30, toneSource), (31, firstSource)].allSatisfy { writeRoute($0.1, entry: pageBase + $0.0) }
    let during = recordEverything()
    let backAgain = restoreRoute()
    let after = recordEverything()
    if before.count == 32, during.count == 32, after.count == 32 {
        inputRouting = [
            "checked": true, "accepted": wrote, "expected": [2, 31],
            "toneBefore": carryTone(before), "toneDuring": carryTone(during), "toneAfter": carryTone(after),
            // Channel 1 must carry something (a live input's own noise will do) for a copy of it to prove anything.
            "inputsLive": before[0].contains { $0 != 0 } && during[0].contains { $0 != 0 },
            "copyDifferedBefore": before[0] != before[31], "copySame": during[0] == during[31],
            "copyDiffersAfter": after[0] != after[31], "restored": backAgain,
        ]
        print("Input Routing: the tone is on record channels \(carryTone(during)) (should be [2, 31]); channel 32 \(during[0] == during[31] ? "carries" : "does NOT carry") channel 1's input.")
    } else { inputRouting["why"] = "the inputs could not be recorded" }
}
let restored = restoreRoute() && restoredLoop
if wantsUnitLoop { print(restored ? "The Symphony's routes are as they were." : "") }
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

// 5. The looped sound.
if let loop {
    let skip = Int(rate * 0.5), total = shared.captured.pointee
    let sound = total > skip ? (skip..<total).map { Double(shared.capture[$0]) } : []
    let (jumps, peak) = findJumps(sound)
    // Digital all the way: find the delay, then compare every sample with the
    // one that was played.
    var changed = -1, roundTrip = -1, old = 0
    if unitLoop, best.channel == 31, sound.count > 30_000 {
        func played(_ n: Double) -> Float {
            let x: Double = (n * toneStep).truncatingRemainder(dividingBy: 2 * Double.pi)
            return Float(sin(x) * level)
        }
        let first: Double = shared.captureStart.pointee + Double(skip) - toneStart
        let same: Double = 3.0 / 8_388_608   // three steps of 24 bits: float and integer rounding
        for delay in 0..<20_000 {
            if (0..<64).allSatisfy({ abs(sound[$0] - Double(played(first + Double($0 - delay)))) <= same }) { roundTrip = delay; break }
        }
        changed = roundTrip < 0 ? sound.count
            : sound.indices.reduce(0) { $0 + (abs(sound[$1] - Double(played(first + Double($1 - roundTrip)))) <= same ? 0 : 1) }
    }
    // Of the changed samples, those that are the right sound from one or two
    // turns of the driver's 8192-sample ring ago: read before the card wrote
    // them, or played after the card had passed.
    if unitLoop, roundTrip >= 0 || changed == sound.count {
        let first: Double = shared.captureStart.pointee + Double(skip) - toneStart, same: Double = 3.0 / 8_388_608
        func played(_ n: Double) -> Double { Double(Float(sin((n * toneStep).truncatingRemainder(dividingBy: 2 * Double.pi)) * level)) }
        let delays = roundTrip >= 0 ? [roundTrip % 8192] : [13, 14, 15, 16]
        old = delays.map { delay in
            stride(from: 0, to: sound.count - 3, by: 4).reduce(0) { sum, block in
                let late = (1...2).contains { turn in
                    (0..<4).allSatisfy { abs(sound[block + $0] - played(first + Double(block + $0 - delay - 8192 * turn))) <= same }
                }
                return sum + (late ? 4 : 0)
            }
        }.max() ?? 0
    }
    toneAnalysis = ["oldSamples": old, "changedSamples": changed, "roundTripSamples": roundTrip, "digital": unitLoop, "found": true, "input": loop + 1, "samples": sound.count, "jumps": jumps.count,
                    "missingBuffers": shared.captureHole.pointee, "firstJumps": Array(jumps.prefix(8)),
                    "peakDb": rounded(20 * log10(max(peak, 1e-9)))]
}

let result: [String: Any] = [
    "driverBuild": build, "sampleRate": rate, "buffer": bufferFrames,
    "frameIntervalMs": rounded(interval), "frameIntervalP10Ms": rounded(percentile(lengths, 0.1)), "frameIntervalP90Ms": rounded(percentile(lengths, 0.9)),
    "delayMeanMs": rounded(meanLag), "delayMinMs": rounded(lags.first ?? 0), "delayMaxMs": rounded(lags.last ?? 0),
    "ticks": lags.count, "ticksMissed": missed, "ticksDisturbed": disturbed, "meterReads": reads, "meterReadsMidWrite": unreadable,
    "clockErrorPpm": rounded(rateError), "clockWanderSamples": rounded(wander), "overloads": shared.overloads.pointee, "interruptsPerSecond": rounded(interruptRate, 100),
    "inputRouting": inputRouting, "loopback": toneAnalysis, "inputsReadable": shared.heard.pointee, "routeRestored": restored,
]
let json = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
try json.write(to: URL(fileURLWithPath: args[1]))
print("Saved \(args[1])")
