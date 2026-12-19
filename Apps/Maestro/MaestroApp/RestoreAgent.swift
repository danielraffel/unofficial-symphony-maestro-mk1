import CoreAudio
import CoreGraphics
import Foundation
import IOKit
import MaestroCore
import MaestroDevice

/// Issue 70: the resident background restore agent (`MaestroApp
/// --restore-saved-state`, started by launchd for the login session). With
/// the Maestro app closed it keeps the saved ThunderBridge/PCIe routing,
/// card mixers and device settings on the unit, as Apogee's daemon did on
/// every arrival: after a Mac restart, a driver restart or update, and a
/// Symphony power cycle, sleep/wake or replug.
///
/// States (planning p146, amendment 4):
/// - `offConsole`: this login session is not the one at the screen (fast
///   user switching): no lock, no connection, no writes. Leaving the console
///   while owner releases the unit as a yield does (drain first).
/// - `waitingForLock`: no connection, no writes, until it holds the
///   machine-wide hardware owner lock (`RestoreOwnershipLock`).
/// - `noDriver`: no ThunderBridge/PCIe Core Audio device. Woken by an IOKit
///   match of the card or the driver (`noteDriverEvent`) or a slow poll.
///   With the driver in the IORegistry the look is fast; if this process's
///   Core Audio list still lacks its device after `staleDeviceListLimit`,
///   the process ends (non-zero) so that launchd starts a fresh one.
/// - `unitOff`: connected, the link is not up. Reads link state only.
/// - `fresh`: a driver instance whose card mixer flags are both clear: the
///   whole of `HeadlessRestorePlan.fresh`, once per instance.
/// - `adopt`: flags set, flags unknown (older driver), or taking over after
///   the app: nothing written; later recoveries are owned.
/// - `ownerIdle`: link state read at the idle rate; no writes, no meters.
/// - `recovery`: the recovery count moved while owner:
///   `HeadlessRestorePlan.recovery` (never the app's
///   `restoreAfterLinkRecovery`, which rewrites every output and mixer).
/// - `failSafe`: converters, unread cards, or two units at 64 channels not
///   matched to what was saved for them: the driver's state is left alone;
///   link state only. At 64 channels, a change in unit B (the driver set it
///   up or left it) is worth one more evaluation.
/// - `guiOwned`: the app asked; writes drained, connection closed, lock
///   released.
/// - `errorBackoff`: the connection failed; closed, retried after a pause.
@MainActor
final class RestoreAgent {
    enum Phase: String, Equatable, Sendable {
        case offConsole, waitingForLock, noDriver, unitOff, fresh, adopt, ownerIdle, recovery, failSafe, guiOwned, errorBackoff
    }

    /// Everything the agent asks of the system, so tests run it against a
    /// fake driver and a scratch lock file.
    struct Environment {
        /// The lock, after `holdOff`, and whether another process held it
        /// meanwhile; nil only when cancelled.
        var acquireLock: (_ holdOff: Duration) async -> (lock: RestoreOwnershipLock, foundHeld: Bool)? = { holdOff in
            await RestoreOwnershipLock.waitForLockNotingHolder(holdOff: holdOff, poll: .milliseconds(500),
                                                               note: AppState.restoreNote)
        }
        /// Find and attach the ThunderBridge/PCIe device, with a new state
        /// (`headlessRestore` set); nil when there is none.
        var connect: @MainActor () async -> (AppState, ThunderboltDeviceConnection)? = RestoreAgent.connectViaCoreAudio
        /// Link state is read this often while owner, and the device looked
        /// for this often while there is none.
        var idle: Duration = .seconds(5)
        var noDriverPoll: Duration = .seconds(30)
        /// Faster looks for the device for a while after an IOKit match.
        var burst: Duration = .seconds(2)
        var burstLength = 15
        /// The first pause after a connection error; it doubles after each
        /// error in a row, up to `backoffCap`, and starts again from here
        /// once a connection is evaluated.
        var backoff: Duration = .seconds(2)
        var backoffCap: Duration = .seconds(60)
        /// After a yield: the longest the agent waits to see the app take the
        /// lock before it contends again (flock is not fair; it must not take
        /// it back first). Then it waits for the lock at a 0.5 s interval, so
        /// it is owner again within about half a second of the app quitting
        /// (it was a fixed 15 s, and changes made then were seen by no one).
        var yieldHoldOff: Duration = .seconds(2)
        /// A yield asked for during a FRESH or RECOVERY restore waits for the
        /// restore to end, at most this long (FRESH takes 14-15 s on the
        /// unit); then it is let go as any other yield. With
        /// `twoUnitUnlockLimit` after it, well below the app's wait
        /// (`AppHandOver.finishWait`, 30 s), so the agent lets go first.
        var finishBeforeYieldLimit: Duration = .seconds(22)
        /// Letting go during a two-unit replay: how long the stopped replay
        /// may take to send the units' unlock (the only write still
        /// admitted, `HardwareWriteGate.close`) before the gate is retired.
        var twoUnitUnlockLimit: Duration = .seconds(2)
        /// A unit-B-only recovery that did not write all of unit B's part
        /// (a write failed) is tried again this long after, at most
        /// `unitBRetries` times for the same set-up of unit B.
        var unitBRetryPause: Duration = .seconds(5)
        var unitBRetries = 5
        /// A yield asked for while the unit is off (or its device not yet
        /// found) waits at most this long for one look at the driver: if a
        /// restore is due and the unit is live, it runs as above; otherwise
        /// the agent lets go. Well inside the app's first wait
        /// (`AppHandOver.yieldWait`, 3 s), which ends at the finishing answer.
        var lookBeforeYieldLimit: Duration = .seconds(1)
        var settlePasses = 30
        var settlePause: Duration = .seconds(2)
        var identityWait: Duration = .seconds(10)
        /// Two units at 64 channels: how long unit B is waited for after
        /// the link is up, and the looks that must agree before anything is
        /// written (`AppState.headlessConfirmTwoUnits`).
        var twoUnitLooks = HeadlessTwoUnitLooks()
        /// Missed link-state reads before the connection counts as lost.
        var lostAfter = 3
        /// Whether this login session is the one at the screen.
        var onConsole: () -> Bool = RestoreAgent.sessionOnConsole
        /// Whether the connection's Core Audio device is still the one it
        /// was made with. A coreaudiod restart gives the device a new
        /// AudioDeviceID; the old one names nothing, or another device.
        var audioDeviceCurrent: @MainActor (AppState) -> Bool = RestoreAgent.audioDeviceStillPresent
        /// The driver's own service is in the IORegistry (IOKit, not Core
        /// Audio): the dext's audio driver has matched.
        var driverServicePresent: () -> Bool = RestoreAgent.driverServiceInRegistry
        /// This process's Core Audio device list has the driver's device.
        var coreAudioListsDriver: () -> Bool = RestoreAgent.coreAudioListsDriverDevice
        /// How long the driver may be in the IORegistry while this process's
        /// Core Audio device list lacks its device before the process ends
        /// so that launchd starts a fresh one (its Core Audio client is new).
        var staleDeviceListLimit: Duration = .seconds(10)
        /// A process younger than this has a new Core Audio client: ending
        /// it would not help (and could loop), so it keeps looking.
        var selfHealMinimumUptime: Duration = .seconds(60)
        /// The Mac's default output and Maestro's defaults, for putting the
        /// output back on a returning Symphony (`OutputReturn`).
        var outputSystem: OutputReturn.System = .live
        var outputDefaults: UserDefaults = .standard
        /// The app was removed: end for good (exit 0, launchd does not restart).
        var appRemoved: () -> Bool = {
            guard let path = Bundle.main.executablePath else { return false }
            return !FileManager.default.fileExists(atPath: path)
        }
    }

    let environment: Environment
    private(set) var phase: Phase = .waitingForLock
    /// Every phase entered, in order (tests and the log).
    private(set) var history: [Phase] = [.waitingForLock]
    private(set) var ownership: RestoreOwnershipLock?
    private(set) var state: AppState?
    private var connection: ThunderboltDeviceConnection?
    /// The driver instance and recovery count last seen while owner.
    private(set) var lastDriver: (nonce: UInt64?, recoveryCount: UInt32)?
    /// The next evaluation adopts: the agent is taking over after the app.
    private(set) var adoptNext = false
    private var yielding = false
    /// The app asked for the unit while a restore was running: it is let go
    /// as soon as that restore ends (`requestYield`).
    private(set) var yieldAfterRestore = false
    private var yieldAfterRestoreLimit: Task<Void, Never>?
    /// Tells the app that the restore is finished first (a Darwin
    /// notification it registered for before asking).
    var onFinishingBeforeYield: () -> Void = { RestoreOwnershipLock.postFinishing() }
    private var yieldTask: Task<Void, Never>?
    private var wakeContinuation: CheckedContinuation<Void, Never>?
    private var burstLeft = 0
    /// Last result of a drain, for the log and tests.
    private(set) var lastDrain: (drained: Bool, inFlight: Int)?
    /// Called when the app has been removed.
    var onAppRemoved: () -> Void = { exit(EXIT_SUCCESS) }
    /// Called when this process's Core Audio device list has gone stale:
    /// a non-zero exit, so launchd (KeepAlive SuccessfulExit false) starts
    /// a fresh process, which finds the lock free and evaluates the driver.
    var onStaleDeviceList: () -> Void = { exit(RestoreAgent.staleDeviceListExitStatus) }
    static let staleDeviceListExitStatus: Int32 = 75   // EX_TEMPFAIL
    /// The run has ended (the self-heal in tests; the process exits in use).
    private(set) var ended = false
    /// Since when the driver has been in the IORegistry without its device
    /// in this process's Core Audio list.
    private var driverUnlistedSince: ContinuousClock.Instant?
    private var youngProcessNoted = false
    private let startedAt = ContinuousClock.now

    /// The output Maestro moved off an unplugged Symphony goes back to it.
    let outputReturn: OutputReturn

    init(environment: Environment = Environment()) {
        self.environment = environment
        outputReturn = OutputReturn(defaults: environment.outputDefaults, system: environment.outputSystem)
    }

    private var lastDetail = ""

    private func enter(_ next: Phase, _ detail: String = "") {
        // Saving observed level changes is for an owner at rest only: never
        // while restoring, handing over, failed safe or without the unit.
        if ![.ownerIdle, .adopt].contains(next) { state?.headlessStopRecordingMonitorChanges() }
        guard next != phase || (!detail.isEmpty && detail != lastDetail) else { return }
        lastDetail = detail
        phase = next
        history.append(next)
        AppState.restoreNote("state \(next.rawValue)" + (detail.isEmpty ? "" : ": \(detail)"))
        // The restore the app waited for has ended (completed and stamped,
        // or stopped): let go now.
        if yieldAfterRestore, !Self.restoring.contains(next) {
            release(reason: "the restore ended; the app asked for the unit", then: .guiOwned)
        }
    }

    /// The phases in which a yield waits for the restore to end. A restore
    /// that failed and is backing off is not one of them.
    static let restoring: Set<Phase> = [.fresh, .recovery]

    // MARK: Events

    /// Core Audio's device list changed (a device came or went, or
    /// coreaudiod restarted and every device has a new ID): check the
    /// connection's device now rather than at the next idle look.
    func noteAudioDevicesChanged() {
        AppState.restoreNote("Core Audio's device list changed")
        wake()
    }

    /// An IOKit match or termination for the card: look again now.
    func noteDriverEvent() {
        AppState.restoreNote("IOKit: the card or its driver came or went")
        burstLeft = environment.burstLength
        wake()
    }

    /// The app asked for the unit (`RestoreOwnershipLock.yieldNotificationName`).
    /// No new write is admitted from this call on; the in-flight ones are
    /// awaited, then the connection is closed and the lock released.
    func requestYield() {
        guard ownership != nil, !yielding else {
            release(reason: "the app asked for the unit", then: .guiOwned)
            return
        }
        if Self.restoring.contains(phase) || yieldAfterRestore {
            finishRestoreBeforeYield()
            return
        }
        // The unit was off, or its device not yet found, at the last look:
        // it may be back (2026-12-13: the window opened 9 s after a power
        // cycle the driver had already recovered, before the agent's next
        // look, and wrote it all again). One look first, bounded.
        if Self.lookFirst.contains(phase) {
            guard !lookBeforeYield else { return }
            lookBeforeYield = true
            let limit = environment.lookBeforeYieldLimit
            AppState.restoreNote("the app asked for the unit while \(phase.rawValue); one look at the driver first (at most \(limit))")
            lookBeforeYieldLimit = Task { @MainActor [weak self] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled, let self, self.lookBeforeYield else { return }
                self.endLookAndYield("the look at the driver did not answer within \(limit)")
            }
            wake()
            return
        }
        release(reason: "the app asked for the unit", then: .guiOwned)
    }

    /// The phases in which a yield first takes one look at the driver.
    static let lookFirst: Set<Phase> = [.unitOff, .noDriver]
    /// A yield waits for the one look (`requestYield`).
    private(set) var lookBeforeYield = false
    private var lookBeforeYieldLimit: Task<Void, Never>?

    /// The look found nothing to restore, failed or did not answer in time:
    /// let go now, as any other yield.
    private func endLookAndYield(_ reason: String) {
        guard lookBeforeYield else { return }
        release(reason: "the app asked for the unit; \(reason)", then: .guiOwned)
    }

    /// Mid-restore (or a restore the look found due): let it finish and
    /// stamp, so the app adopts it instead of writing it all again (an
    /// audible cut on a mixer-fed output). Told again on each request (the
    /// app may have been opened again).
    private func finishRestoreBeforeYield() {
        lookBeforeYield = false
        lookBeforeYieldLimit?.cancel()
        lookBeforeYieldLimit = nil
        onFinishingBeforeYield()
        guard !yieldAfterRestore else { return }
        yieldAfterRestore = true
        let limit = environment.finishBeforeYieldLimit
        AppState.restoreNote("the app asked for the unit; \(Self.restoring.contains(phase) ? "during the \(phase.rawValue) restore" : "a restore is due"); finishing it first (at most \(limit))")
        yieldAfterRestoreLimit = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self, self.yieldAfterRestore else { return }
            self.release(reason: "the restore did not end within \(limit); the app asked for the unit", then: .guiOwned)
        }
    }

    private var releasedForConsole = false

    private func release(reason: String, then next: Phase) {
        guard ownership != nil, !yielding else { return }
        yieldAfterRestore = false
        yieldAfterRestoreLimit?.cancel()
        yieldAfterRestoreLimit = nil
        lookBeforeYield = false
        lookBeforeYieldLimit?.cancel()
        lookBeforeYieldLimit = nil
        yielding = true
        releasedForConsole = next == .offConsole
        state?.headlessStopWriting()
        AppState.restoreNote("\(reason); draining writes")
        yieldTask = Task { @MainActor in await self.completeYield(then: next) }
        wake()
    }

    /// False, after starting the release, when this session has left the
    /// console while owner.
    private func stillOnConsole() -> Bool {
        guard environment.onConsole() else {
            release(reason: "this login session left the console", then: .offConsole)
            return false
        }
        return true
    }

    private func completeYield(then next: Phase) async {
        // A two-unit write told to stop ends with its unlock first.
        await state?.headlessFinishTwoUnitReplay(limit: environment.twoUnitUnlockLimit)
        if let gate = connection?.hardwareWriteGate {
            // Never release with a write of ours still in the driver: wait
            // for it however long it takes. The app ends this process if it
            // does not let go in its window.
            while true {
                let drained = await gate.retireAndDrain(timeout: .seconds(5))
                lastDrain = (drained, gate.inFlightWrites)
                if drained { break }
                AppState.restoreNote("still \(gate.inFlightWrites) write(s) in the driver; waiting")
            }
        }
        closeConnection()
        // Saved levels recorded while owner reach the preferences daemon
        // before the app that takes the lock reads them.
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        ownership = nil   // releases the lock
        adoptNext = true
        enter(next, "writes drained, connection closed, lock released")
        // `yielding` stays set until the next session starts (`run`), so the
        // session that was interrupted unwinds without another write.
        wake()
    }

    private func wake() {
        wakeContinuation?.resume()
        wakeContinuation = nil
    }

    private var pauseToken = 0

    /// Sleep `span`, or less when woken by an event or a yield.
    private func pause(_ span: Duration) async {
        guard !yielding, !Task.isCancelled else { return }
        pauseToken += 1
        let token = pauseToken
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            wakeContinuation?.resume()
            wakeContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: span)
                guard let self, self.pauseToken == token else { return }
                self.wake()
            }
        }
    }

    // MARK: Run

    /// For the life of the process: own the unit whenever the lock is free.
    func run() async {
        defer { outputReturn.stopWatching() }
        var holdOff: Duration = .zero
        while !Task.isCancelled, !ended {
            // Decision F: only the login session at the screen contends.
            while !environment.onConsole() {
                enter(.offConsole)
                try? await Task.sleep(for: environment.idle)
                if Task.isCancelled { return }
            }
            enter(.waitingForLock)
            // Held only through `ownership`: a local reference (even the
            // acquired tuple) would keep the lock after a yield released it.
            var foundHeld = false
            if let acquired = await environment.acquireLock(holdOff) {
                ownership = acquired.lock
                foundHeld = acquired.foundHeld
            }
            guard ownership != nil else { return }
            // Read what the app saved while it owned the unit afresh: every
            // store the agent uses is made after this, per connection.
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
            // A move of the output the window made (the Symphony was
            // unplugged while it was open) is watched for another choice
            // from now on, also while the Symphony is away.
            outputReturn.refreshWatching()
            // Someone held the unit before us: the app, or this user's agent
            // before launchd restarted it (ended during a hand-over, so its
            // `adoptNext` was lost). What is on the driver now is theirs:
            // adopt it, exactly as after a yield.
            if foundHeld, !adoptNext {
                adoptNext = true
                AppState.restoreNote("the lock was held by another process; adopting what it left")
            }
            if let task = yieldTask { await task.value; yieldTask = nil }
            yielding = false
            AppState.restoreNote("hardware owner lock acquired")
            await ownSession()
            if let task = yieldTask { await task.value; yieldTask = nil }
            closeConnection()
            ownership = nil
            holdOff = adoptNext && !releasedForConsole ? environment.yieldHoldOff : .zero
        }
    }

    /// While holding the lock: find the device, evaluate it, restore or
    /// adopt, then watch. Returns when the app asked for the unit.
    private func ownSession() async {
        while !Task.isCancelled, !yielding, ownership != nil {
            guard stillOnConsole() else { return }
            if environment.appRemoved() {
                AppState.restoreNote("Maestro was removed; ending")
                closeConnection()
                ownership = nil
                onAppRemoved()
                return
            }
            guard let tb = await attach() else {
                if yielding { return }
                if lookBeforeYield { endLookAndYield("no ThunderBridge device yet"); return }
                enter(.noDriver)
                if driverUnlistedTooLong() {
                    ended = true
                    closeConnection()
                    ownership = nil
                    onStaleDeviceList()
                    return
                }
                if burstLeft > 0 {
                    burstLeft -= 1
                    await pause(environment.burst)
                } else if driverUnlistedSince != nil {
                    await pause(environment.burst)
                } else {
                    await pause(environment.noDriverPoll)
                }
                continue
            }
            driverUnlistedSince = nil
            await watch(tb)
            if yielding { return }
        }
    }

    /// No connection could be made. True when the driver's service has been
    /// in the IORegistry for `staleDeviceListLimit` while this process's
    /// Core Audio device list still lacks its device, and the process is old
    /// enough that a new one would have a new Core Audio client. Driver
    /// presence comes from IOKit; Core Audio only gives the device's ID,
    /// and a process whose Core Audio client stopped seeing arrivals would
    /// otherwise wait in noDriver forever (issue 70, 2026-12-12: a replug
    /// the agent never saw while a new process listed the device).
    private func driverUnlistedTooLong() -> Bool {
        guard environment.driverServicePresent(), !environment.coreAudioListsDriver() else {
            driverUnlistedSince = nil
            return false
        }
        let now = ContinuousClock.now
        guard let since = driverUnlistedSince else {
            driverUnlistedSince = now
            AppState.restoreNote("the driver is in the IORegistry; waiting for Core Audio to list its device")
            return false
        }
        guard now - since >= environment.staleDeviceListLimit else { return false }
        guard now - startedAt >= environment.selfHealMinimumUptime else {
            if !youngProcessNoted {
                youngProcessNoted = true
                AppState.restoreNote("the driver is in the IORegistry but Core Audio does not list its device; "
                    + "this process started moments ago, so a new one would see the same; still looking")
            }
            return false
        }
        AppState.restoreNote("the driver has been in the IORegistry for \((now - since).components.seconds) s "
            + "but this process's Core Audio device list still lacks its device; ending so that launchd "
            + "starts a new process (exit \(Self.staleDeviceListExitStatus))")
        return true
    }

    /// The dext's service (its IOUserClass, as `DextUserClient` finds it).
    nonisolated static func driverServiceInRegistry() -> Bool {
        guard let matching = IOServiceNameMatching("SymphonyThunderbridge") else { return false }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }

    /// A device with the dext's UID ("SymphonyThunderbridge-…", both the
    /// ThunderBridge and the PCIe card) in this process's Core Audio device
    /// list. Quiet: no per-device log lines.
    nonisolated static func coreAudioListsDriverDevice() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return false }
        return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).contains { id in
            var uidAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
            var uid: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &uidAddress, 0, nil, &uidSize, &uid) == noErr,
                  let value = uid?.takeRetainedValue() else { return false }
            return (value as String).hasPrefix("SymphonyThunderbridge-")
        }
    }

    private func attach() async -> ThunderboltDeviceConnection? {
        guard let (state, tb) = await environment.connect() else { return nil }
        guard !yielding, ownership != nil else {
            tb.closeDextClient()
            return nil
        }
        self.state = state
        self.connection = tb
        return tb
    }

    /// Connection errors since the last connection that was evaluated.
    private var errorsInARow = 0
    /// Every error pause taken, in order (tests and the log).
    private(set) var backoffs: [Duration] = []

    /// 2 s, 4 s, 8 s ... up to 60 s for errors in a row (p146 amendment 4).
    private func nextBackoff() -> Duration {
        var delay = environment.backoff
        for _ in 0..<min(errorsInARow, 16) where delay < environment.backoffCap { delay = delay * 2 }
        delay = min(delay, environment.backoffCap)
        errorsInARow += 1
        backoffs.append(delay)
        return delay
    }

    private func closeConnection() {
        unitBRetry = nil
        state?.headlessStopWriting()
        connection?.closeDextClient()
        connection = nil
        state = nil
    }

    /// Connected: evaluate once the link is up, then watch the link state.
    /// Returns when the connection was lost (closed here) or on a yield.
    private func watch(_ tb: ThunderboltDeviceConnection) async {
        guard let state else { return }
        var evaluated = false
        var misses = 0
        var liveReads = 0
        while !Task.isCancelled, !yielding {
            guard stillOnConsole() else { return }
            // As the window does on "audio device removed while hardware":
            // drop the connection and make it again with the device's new
            // ID. The driver instance is the same, so `evaluate` adopts
            // (same nonce: nothing written) and level tracking resumes on
            // the new ID.
            guard environment.audioDeviceCurrent(state) else {
                enter(.unitOff, "the ThunderBridge audio device \(state.activeAudioDeviceID.map(String.init) ?? "?") went away or Core Audio restarted; connecting again")
                closeConnection()
                // Look for it again at the fast rate while Core Audio comes back.
                burstLeft = environment.burstLength
                return
            }
            guard let reading = await state.headlessReadDriver(tb) else {
                if lookBeforeYield { endLookAndYield("the driver did not answer the look"); return }
                misses += 1
                if misses >= environment.lostAfter {
                    enter(.errorBackoff, "the driver stopped answering")
                    closeConnection()
                    await pause(nextBackoff())
                    return
                }
                await pause(environment.idle)
                continue
            }
            misses = 0
            if yielding { return }
            guard reading.live else {
                if lookBeforeYield { endLookAndYield("the unit is still off"); return }
                liveReads = 0
                enter(.unitOff)
                await pause(environment.idle)
                continue
            }
            liveReads += 1
            state.headlessMarkLive(tb)
            if lookBeforeYield {
                // The look: the unit is live. A new driver instance, or a
                // recovery since the last look, is a restore due (FRESH,
                // RECOVERY, or ADOPT by the stamp rule): finished first, as
                // a yield during a restore is. Anything else: let go now.
                let due = !evaluated || reading.nonce != lastDriver?.nonce
                    || reading.recoveryCount != lastDriver?.recoveryCount
                guard due else { endLookAndYield("the unit is live and nothing is due"); return }
                finishRestoreBeforeYield()
            } else if liveReads < 2, phase == .unitOff {
                // A unit that has just come on is left alone for one idle
                // period, as the app waits after a Symphony returns.
                await pause(environment.idle)
                continue
            }
            if !evaluated || reading.nonce != lastDriver?.nonce {
                // A driver instance this process has not watched: a Symphony
                // that returned (a replug starts a new instance), or the
                // first this process sees. Not the same instance found again
                // after a coreaudiod restart.
                let newInstance = lastDriver == nil || (reading.nonce != nil && reading.nonce != lastDriver?.nonce)
                evaluated = await evaluate(state, tb, reading)
                if evaluated { errorsInARow = 0 }
                if evaluated, newInstance { returnOutputIfOwed(tb, reading) }
                if !evaluated, !yielding {
                    // Error backoff: closed, and tried again on a new connection.
                    closeConnection()
                    await pause(nextBackoff())
                    return
                }
            } else if reading.recoveryCount != lastDriver?.recoveryCount {
                await recover(state, tb, reading)
            } else if twoUnitsChangedSinceStandDown(state, tb) {
                // Evaluated again as a driver not yet watched: the stamp
                // rule, then RECOVERY or FRESH.
                AppState.restoreNote("two units: unit B changed since standing down; looking again")
                lastDriver = nil
                evaluated = false
                continue
            } else if unitBReconfigured(state, tb) {
                AppState.restoreNote("two units: the driver set unit B up again")
                await recover(state, tb, reading, unitBOnly: true)
            } else if phase != .failSafe {
                enter(.ownerIdle)
                // Back from a short link drop with the same recovery count:
                // the levels settled on this connection still hold.
                if !yielding, !state.headlessRecordsMonitorChanges, state.monitorLevelsSettled?.connection === tb {
                    state.headlessStartRecordingMonitorChanges(tb)
                }
            }
            if yielding { return }
            await pause(environment.idle)
        }
    }

    /// Decide FRESH, ADOPT or RECOVERY for a connection just made (or a new
    /// driver instance) and act on it. False when it could not decide yet
    /// (the unit's identity is unknown): nothing was written, and the
    /// connection is closed and made again after the backoff.
    private func evaluate(_ state: AppState, _ tb: ThunderboltDeviceConnection,
                          _ reading: AppState.HeadlessDriverReading) async -> Bool {
        func remember() { lastDriver = (reading.nonce, reading.recoveryCount) }
        // Taking over (after the app, or a restart of this agent while
        // another process held the lock): what this process remembers of
        // the driver says nothing about what happened meanwhile.
        let takingOver = adoptNext
        adoptNext = false
        guard let nonce = reading.nonce, let flags = reading.holdsAppState else {
            remember()
            enter(.adopt, "the driver does not report its mixer state; nothing written")
            await recordAfterAdopt(state, tb)
            return true
        }
        if !takingOver, let last = lastDriver, last.nonce == nonce {
            if last.recoveryCount != reading.recoveryCount {
                await recover(state, tb, reading)
            } else {
                enter(.adopt, "same driver instance as before; nothing written")
                await recordAfterAdopt(state, tb)
            }
            return true
        }
        // A driver this process has not watched: one rule with the window's
        // launch (`HardwareOwnerStamp`). ADOPT only when the last owner
        // stamped this very driver state (same instance, no recovery or
        // re-init since: the unit was not power-cycled meanwhile). Otherwise
        // RECOVERY when the driver holds both mixers (it keeps them across a
        // power cycle; the unit's settings and input routing are put back),
        // FRESH when it does not.
        let refusal = state.ownerStampRefusal(ownership?.readStamp(), link: tb.linkState())
        if refusal == nil {
            remember()
            enter(.adopt, (takingOver ? "taking over after the app" : "the driver holds the stamped state")
                + "; nothing written")
            await recordAfterAdopt(state, tb)
            return true
        }
        AppState.restoreNote("not adopted: \(refusal ?? "")")
        if flags.count >= 2, flags.prefix(2).allSatisfy({ $0 }) {
            await recover(state, tb, reading)
            return true
        }
        guard await readUnit(state, tb), !yielding else { return false }
        // The saved state is kept per Symphony I/O: without its identity
        // nothing can be looked up, and nothing is written.
        guard state.unitAIdentity != nil else {
            enter(.errorBackoff, "the Symphony I/O's identity could not be read yet; nothing written")
            return false
        }
        if let reason = state.headlessFailSafeReason(tb) {
            remember()
            ownership?.writeStamp(nil)
            standDown(state, tb, reason)
            return true
        }
        remember()
        await state.headlessAdmitTwoUnits(tb)
        // No stamp while the restore runs: a hand-over or an end partway
        // leaves none (`HardwareOwnerStamp`). The driver state it starts on
        // is the only one it may stamp.
        ownership?.writeStamp(nil)
        let entry = tb.linkState()
        let plan: HeadlessRestorePlan = state.usesTwoUnitReplay ? .freshTwoUnits : .fresh
        enter(.fresh, "fresh driver; restoring the saved state" + (state.usesTwoUnitReplay ? " of both units" : ""))
        let ran = await state.runHeadlessPlan(plan, on: tb, stop: { [unowned self] in self.yielding })
        let owed = await state.headlessSettle(tb, passes: environment.settlePasses, pause: environment.settlePause,
                                              stop: { [unowned self] in self.yielding })
        guard !yielding else { return true }
        AppState.restoreNote("fresh restore: \(ran.map(\.rawValue).joined(separator: ", "))"
            + (owed.isEmpty ? "; nothing owed" : "; still owed: \(owed.joined(separator: ", "))"))
        stampAfterFresh(state, tb, entry: entry, completed: ran == plan.steps && owed.isEmpty)
        enter(.ownerIdle)
        if !yielding { state.headlessStartRecordingMonitorChanges(tb) }
        return true
    }

    /// The Symphony is back and live and its FRESH, RECOVERY or ADOPT has
    /// settled: the output Maestro moved off it when it was unplugged goes
    /// back to it (`OutputReturn`; not a unit write, so the owner stamp is
    /// untouched). Only for the session at the screen, while owner.
    private func returnOutputIfOwed(_ tb: ThunderboltDeviceConnection, _ reading: AppState.HeadlessDriverReading) {
        guard ownership != nil, !yielding, environment.onConsole() else { return }
        outputReturn.applyOnSymphonyReturn(symphonyUID: tb.identifier.deviceUID, nonce: reading.nonce)
    }

    /// A fresh restore that ran every step and settled with nothing owed:
    /// the window that opens next may adopt it. Otherwise no stamp.
    private func stampAfterFresh(_ state: AppState, _ tb: ThunderboltDeviceConnection, entry: LinkState?,
                                 completed: Bool) {
        guard let ownership, !yielding else { return }
        guard completed else {
            ownership.writeStamp(nil)
            AppState.restoreNote("no owner stamp: the restore did not complete")
            return
        }
        let (stamp, reason) = state.settledOwnerStamp(tb, link: tb.linkState(), entry: .some(entry))
        if let stamp, ownership.writeStamp(stamp) {
            AppState.restoreNote("owner stamp written (nonce \(String(stamp.nonce, radix: 16)), recovery \(stamp.recoveryCount), build \(stamp.build))")
        } else {
            ownership.writeStamp(nil)
            AppState.restoreNote("no owner stamp: \(stamp == nil ? reason : "the lock file could not be written")")
        }
    }

    /// A recovery that ran every step: the stamp of the driver state before
    /// the power cycle is carried to the new recovery count when it named
    /// this driver instance with no card re-init since. A link recovery
    /// leaves the card's output routes and mixers as they were (the driver
    /// re-programs the card only after the card itself lost its
    /// configuration, which is a re-init: Drivers/Thunderbolt/Source/
    /// SymphonyThunderbridge.cpp, link recovery and ReprogramCardAfterReset),
    /// and the recovery put back everything else. Otherwise no stamp.
    private func stampAfterRecovery(_ state: AppState, _ tb: ThunderboltDeviceConnection,
                                    prior: HardwareOwnerStamp?, entry: LinkState?, completed: Bool) {
        guard let ownership, !yielding else { return }
        guard completed, let prior else {
            AppState.restoreNote("no owner stamp: " + (completed ? "none named the state before the recovery" : "the recovery did not complete"))
            return
        }
        let (stamp, reason) = state.recoveryOwnerStamp(tb, prior: prior, link: tb.linkState(), entry: entry)
        if let stamp, ownership.writeStamp(stamp) {
            AppState.restoreNote("owner stamp carried to recovery \(stamp.recoveryCount)")
        } else {
            ownership.writeStamp(nil)
            AppState.restoreNote("no owner stamp: \(stamp == nil ? reason : "the lock file could not be written")")
        }
    }

    /// Adopted (nothing written): learn what is needed, without writing to
    /// the unit, to save the level and mute changes made from here on.
    private func recordAfterAdopt(_ state: AppState, _ tb: ThunderboltDeviceConnection) async {
        guard !yielding, ownership != nil else { return }
        // Two units: nothing written here either. The units are matched by
        // reads only, so that unit B switched off and on later is put back
        // (`unitBReconfigured`); a match that fails leaves that to the app.
        if PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2 {
            guard await readUnit(state, tb), !yielding else { return }
            if let reason = state.headlessFailSafeReason(tb) {
                AppState.restoreNote("adopted two units; a later power cycle of unit B is left for the app: \(reason)")
                state.headlessTwoUnits = nil
                state.headlessUnitBWatchedGeneration = nil
            }
            // Matched: kept for `unitBReconfigured`; admitted (and written)
            // only by a later recovery.
            return
        }
        guard await state.headlessPrepareRecordingAfterAdopt(tb, identityWait: environment.identityWait),
              !yielding, phase == .adopt || phase == .ownerIdle else {
            AppState.levelsLog.info("restore agent: adopted; level changes are not saved on this connection")
            return
        }
        state.headlessStartRecordingMonitorChanges(tb)
    }

    private func recover(_ state: AppState, _ tb: ThunderboltDeviceConnection,
                         _ reading: AppState.HeadlessDriverReading, unitBOnly: Bool = false) async {
        defer { lastDriver = (reading.nonce, reading.recoveryCount) }
        // The driver state this recovery replays: the only one it may stamp.
        let entry = tb.linkState()
        let before = state.cardLayout
        let seen = lastDriver?.recoveryCount
        guard await readUnit(state, tb), !yielding else { return }
        if let reason = state.headlessFailSafeReason(tb) {
            ownership?.writeStamp(nil)
            standDown(state, tb, reason)
            return
        }
        if before.slot1 != nil, before != state.cardLayout {
            ownership?.writeStamp(nil)
            enter(.failSafe, "the cards changed while the unit was off; left for the app")
            return
        }
        // No stamp while the recovery runs. The stamp before it, if it named
        // this driver instance before the power cycle, is carried forward
        // when the recovery completes (`stampAfterRecovery`).
        let prior = ownership?.readStamp().stamp
        ownership?.writeStamp(nil)
        await state.headlessAdmitTwoUnits(tb)
        let twoUnits = state.usesTwoUnitReplay
        let plan: HeadlessRestorePlan = !twoUnits ? .recovery : unitBOnly ? .unitBRecovery : .recoveryTwoUnits
        state.headlessUnitBWritten = false
        enter(.recovery, unitBOnly ? "unit B was set up again (two units)"
              : "link recovery \(seen.map(String.init) ?? "?") → \(reading.recoveryCount)" + (twoUnits ? " (two units)" : ""))
        let ran = await state.runHeadlessPlan(plan, on: tb, stop: { [unowned self] in self.yielding })
        guard !yielding else { return }
        let completed = ran == plan.steps && (!plan.steps.contains(.unitBSettings) || state.headlessUnitBWritten)
        noteUnitBRetry(state, owed: plan.steps.contains(.unitBSettings) && !state.headlessUnitBWritten)
        AppState.restoreNote("recovery restore: \(ran.map(\.rawValue).joined(separator: ", "))"
            + (completed ? "" : "; not complete"))
        stampAfterRecovery(state, tb, prior: prior, entry: entry, completed: completed)
        enter(.ownerIdle)
        // Restored first (the quieter of the saved and the unit's boot
        // level), then changes are saved again.
        if !yielding { state.headlessStartRecordingMonitorChanges(tb) }
    }

    /// The unit's identity and cards, and at 64 channels unit B's (looked
    /// at until they agree, `HeadlessTwoUnitLooks`).
    private func readUnit(_ state: AppState, _ tb: ThunderboltDeviceConnection) async -> Bool {
        await state.headlessReadUnit(tb, identityWait: environment.identityWait,
                                     twoUnits: environment.twoUnitLooks,
                                     stop: { [unowned self] in self.yielding })
    }

    /// Fail safe. At 64 channels unit B is remembered as the driver reports
    /// it, so that a change in it (set up later, or again) is looked at once
    /// more (`twoUnitsChangedSinceStandDown`).
    private func standDown(_ state: AppState, _ tb: ThunderboltDeviceConnection, _ reason: String) {
        state.headlessTwoUnitsStoodDownAt = PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2
            ? state.headlessUnitBReport(tb) ?? HeadlessUnitBReport(present: false, generation: 0) : nil
        enter(.failSafe, "\(reason); the driver's state is left alone")
    }

    /// Stood down at 64 channels and the driver has since set unit B up, or
    /// set it up again: evaluate once more.
    private func twoUnitsChangedSinceStandDown(_ state: AppState, _ tb: ThunderboltDeviceConnection) -> Bool {
        guard phase == .failSafe, let seen = state.headlessTwoUnitsStoodDownAt,
              let now = state.headlessUnitBReport(tb), now.present, now != seen else { return false }
        state.headlessTwoUnitsStoodDownAt = now
        return true
    }

    /// Two units restored and idle: the driver set unit B up again (unit B
    /// was switched off and on, which unit A's recovery count does not
    /// show). Its generation moved since the units were confirmed.
    ///
    /// Or unit B's part of the last recovery was not all written (a write
    /// failed): tried again after `unitBRetryPause`, at most `unitBRetries`
    /// times for the same set-up of unit B.
    private func unitBReconfigured(_ state: AppState, _ tb: ThunderboltDeviceConnection) -> Bool {
        guard phase == .ownerIdle, state.usesTwoUnitReplay, let watched = state.headlessUnitBWatchedGeneration,
              let now = state.headlessUnitBReport(tb), now.present else { return false }
        if now.generation != watched { return true }
        guard let retry = unitBRetry, retry.generation == now.generation,
              retry.attempts <= environment.unitBRetries, ContinuousClock.now >= retry.after else { return false }
        AppState.restoreNote("two units: unit B's settings were not all written; trying again (\(retry.attempts) of \(environment.unitBRetries))")
        return true
    }

    /// Unit B's part still owed after a recovery: when to try again.
    private var unitBRetry: (generation: UInt32, attempts: Int, after: ContinuousClock.Instant)?

    private func noteUnitBRetry(_ state: AppState, owed: Bool) {
        guard owed, phase != .failSafe, let generation = state.headlessUnitBWatchedGeneration else {
            unitBRetry = nil
            return
        }
        let attempts = unitBRetry?.generation == generation ? (unitBRetry?.attempts ?? 0) + 1 : 1
        unitBRetry = (generation, attempts, ContinuousClock.now + environment.unitBRetryPause)
    }

    /// The connection's AudioDeviceID still names a device with the UID it
    /// was found with (one HAL property read, no bus traffic).
    static func audioDeviceStillPresent(_ state: AppState) -> Bool {
        guard let tb = state.device as? ThunderboltDeviceConnection,
              let id = state.activeAudioDeviceID, id != kAudioObjectUnknown else { return true }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid) == noErr,
              let value = uid?.takeRetainedValue() else { return false }
        return (value as String) == tb.identifier.deviceUID
    }

    /// The console user's session (kCGSessionOnConsoleKey); true when it
    /// cannot be read, so a single-user Mac is never left without restores.
    nonisolated static func sessionOnConsole() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return session[kCGSessionOnConsoleKey] as? Bool ?? true
    }

    // MARK: Production connect

    /// The card's PCI function first (an IORegistry read, so a Mac without
    /// the card never asks Core Audio anything), then Core Audio discovery,
    /// ThunderBridge/PCIe only, then the app's attach on a new state.
    static func connectViaCoreAudio() async -> (AppState, ThunderboltDeviceConnection)? {
        guard SystemExtensionInstaller.shared.isThunderBridgePresent() else { return nil }
        let discovered = await Task.detached(priority: .utility) {
            CoreAudioDeviceConnection.discoverAllSymphonyIO()
        }.value
        let bridges = discovered.filter { $0.transportType == .thunderbolt }
        guard !bridges.isEmpty else { return nil }
        let state = AppState()
        state.headlessRestore = true
        state.launchDiscoveryPending = false
        guard state.connectAtLaunch(bridges), let tb = state.device as? ThunderboltDeviceConnection else { return nil }
        return (state, tb)
    }
}
