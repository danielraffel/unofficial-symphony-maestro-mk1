import Darwin
import notify
import Foundation
import MaestroDevice
import os

/// Issue 70: one process on the Mac writes to the Symphony at a time: the
/// Maestro app, or the background restore agent (`HeadlessRestore`, the same
/// binary run by launchd with `--restore-saved-state`). Whoever holds an
/// advisory `flock` on `/Library/Application Support/Maestro/hardware-owner.lock`
/// (made by the installer, mode 666) owns the unit; only the owner opens a
/// write-capable driver connection. The lock is never released by hand
/// except by the agent when it yields; the kernel releases it when its
/// holder exits or crashes.
///
/// The file is opened read-only and never created here: the folder is
/// root's, and a file created by one user with a private mode would lock
/// every other user out.
///
/// Fail closed for the agent (no lock, no writes, ever) and fail open for
/// the app, except against our own agent: the app asks it to yield, then
/// ends it, and only when the lock is still held by something else, or the
/// file cannot be used, goes on without it (`acquireForApp`).
final class RestoreOwnershipLock: @unchecked Sendable {
    private let fd: Int32
    /// The file locked, for the holder's stamp (`writeStamp`).
    let url: URL

    private init(fd: Int32, url: URL) { self.fd = fd; self.url = url }

    /// The locked descriptor (read-only), for the stamp read.
    var descriptor: Int32 { fd }

    deinit { close(fd) }

    static let defaultURL = URL(fileURLWithPath: "/Library/Application Support/Maestro/hardware-owner.lock")

    /// Machine-wide: the app of any user asks whichever agent holds the
    /// lock to let go. Agents that do not hold it ignore it.
    static let yieldNotificationName = "com.danielraffel.maestro.restore.yield"

    /// The agent's answer to a yield asked for while it runs a FRESH or
    /// RECOVERY restore: it finishes that restore (and stamps it) first,
    /// then lets go. The app then waits for it, bounded (`AppHandOver.finishWait`).
    static let finishingNotificationName = "com.danielraffel.maestro.restore.finishing"

    static func postFinishing() {
        notify_post(finishingNotificationName)
    }

    /// Whether the finishing answer has been posted since this was made.
    /// Registered before the yield is asked for, so the answer is never
    /// missed; delivered on the main queue, which the app's wait leaves free.
    @MainActor
    final class FinishingWatch {
        private var token: Int32 = 0
        private var registered = false
        private(set) var signalled = false

        init() {
            registered = notify_register_dispatch(RestoreOwnershipLock.finishingNotificationName, &token,
                                                  DispatchQueue.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.signalled = true }
            } == NOTIFY_STATUS_OK
        }

        deinit { if registered { notify_cancel(token) } }
    }

    static let log = Logger(subsystem: "com.danielraffel.maestro", category: "hardware-owner")

    enum Attempt {
        case acquired(RestoreOwnershipLock)
        /// Another process (or another open of the file in this one) has it.
        case held
        /// The file is missing or could not be opened or locked.
        case unavailable(String)
    }

    static func attempt(at url: URL = defaultURL) -> Attempt {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return .unavailable("open \(url.path): \(String(cString: strerror(errno)))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            return code == EWOULDBLOCK ? .held : .unavailable("flock: \(String(cString: strerror(code)))")
        }
        return .acquired(RestoreOwnershipLock(fd: fd, url: url))
    }

    static func tryAcquire(at url: URL = defaultURL) -> RestoreOwnershipLock? {
        if case .acquired(let lock) = attempt(at: url) { return lock }
        return nil
    }

    // MARK: App side

    /// What the app's start did about the lock.
    enum AppResult {
        case acquired(RestoreOwnershipLock)
        /// Going on without the lock; the reason is logged.
        case proceeded(String)

        var lock: RestoreOwnershipLock? {
            if case .acquired(let lock) = self { return lock }
            return nil
        }
    }

    /// The seams the app's hand-over uses, so tests never post a real
    /// notification or send a real signal.
    struct AppHandOver {
        var requestYield: () -> Void = { RestoreOwnershipLock.postYield() }
        /// Our restore agent's processes (`RestoreAgentProcesses.find`).
        var findAgents: () -> [pid_t] = { RestoreAgentProcesses.find() }
        var signal: (pid_t, Int32) -> Void = { pid, sig in _ = kill(pid, sig) }
        var yieldWait: Duration = .seconds(3)
        /// Starts listening for the agent's "finishing a restore first"
        /// answer; the closure says whether it has come.
        var watchFinishing: @MainActor () -> () -> Bool = {
            let watch = FinishingWatch()
            return { watch.signalled }
        }
        /// How long the app waits, from that answer, for the agent to let go
        /// (a FRESH restore takes 14-15 s on the unit). Then as without it.
        var finishWait: Duration = .seconds(30)
        var killWait: Duration = .seconds(1)
        var poll: Duration = .milliseconds(50)
        var note: (String) -> Void = { RestoreOwnershipLock.log.notice("\($0, privacy: .public)") }
    }

    /// The app's start, before any discovery or monitoring that can open a
    /// write-capable connection:
    /// 1. free lock: take it;
    /// 2. file missing or unusable: go on at once without it;
    /// 3. held: ask the agent to yield and wait `yieldWait`;
    /// 4. still held: SIGTERM our agent (verified by executable and
    ///    argument), wait `killWait`; then SIGKILL it, wait `killWait`;
    /// 5. still held, or held by something that is not our agent: go on
    ///    without it. The app never becomes unusable because of the lock.
    @MainActor
    static func acquireForApp(at url: URL = defaultURL, handOver: AppHandOver = AppHandOver()) async -> AppResult {
        func proceed(_ reason: String) -> AppResult {
            handOver.note("hardware owner lock: going on without it: \(reason)")
            return .proceeded(reason)
        }
        func wait(_ span: Duration, finishing: (() -> Bool)? = nil) async -> RestoreOwnershipLock? {
            let clock = ContinuousClock()
            var deadline = clock.now + span
            var extended = false
            while clock.now < deadline {
                try? await Task.sleep(for: handOver.poll)
                switch attempt(at: url) {
                case .acquired(let lock): return lock
                case .unavailable: return nil
                case .held: break
                }
                // The agent is finishing a restore first: wait for it to let
                // go, at most `finishWait` from its answer. If it ends
                // instead, the kernel frees the lock and the next look has it.
                if !extended, let finishing, finishing() {
                    extended = true
                    deadline = clock.now + handOver.finishWait
                    handOver.note("hardware owner lock: the restore agent is finishing a restore first; waiting at most \(handOver.finishWait)")
                }
            }
            return nil
        }

        switch attempt(at: url) {
        case .acquired(let lock): return .acquired(lock)
        case .unavailable(let why): return proceed(why)
        case .held: break
        }
        handOver.note("hardware owner lock held; asking the restore agent to yield")
        let finishing = handOver.watchFinishing()
        handOver.requestYield()
        if let lock = await wait(handOver.yieldWait, finishing: finishing) {
            handOver.note("hardware owner lock: the restore agent yielded")
            return .acquired(lock)
        }
        let agents = handOver.findAgents()
        guard !agents.isEmpty else { return proceed("held by a process that is not this user's restore agent") }
        for sig in [SIGTERM, SIGKILL] {
            let still = Set(handOver.findAgents()).intersection(agents)
            guard !still.isEmpty else { break }
            for pid in still.sorted() {
                handOver.note("hardware owner lock: restore agent \(pid) did not yield; sending signal \(sig)")
                handOver.signal(pid, sig)
            }
            if let lock = await wait(handOver.killWait) { return .acquired(lock) }
        }
        if let lock = tryAcquire(at: url) { return .acquired(lock) }
        return proceed("still held after ending the restore agent")
    }

    static func postYield() {
        notify_post(yieldNotificationName)
    }

    // MARK: Agent side

    /// The agent's wait: the lock, polled every `poll`. Never returns
    /// without it unless cancelled (nil). See `waitForLockNotingHolder` for
    /// `holdOff`.
    static func waitForLock(at url: URL = defaultURL, holdOff: Duration = .zero,
                            poll: Duration = .seconds(2),
                            note: (String) -> Void = { _ in }) async -> RestoreOwnershipLock? {
        await waitForLockNotingHolder(at: url, holdOff: holdOff, poll: poll, note: note)?.lock
    }

    /// As `waitForLock`, and whether another process held the lock at any
    /// attempt (the app, or this user's agent before a restart).
    ///
    /// `holdOff` (after a yield): first wait, at most this long, until the
    /// app that asked has taken the lock, so the agent never takes it back
    /// first (flock is not fair). Each look takes the lock and lets it go at
    /// once when it is free; the app, polling every 50 ms, then finds it
    /// free on its next look. Once the app holds it, or the bound passed
    /// (the app never took it), the agent waits for it as usual.
    static func waitForLockNotingHolder(at url: URL = defaultURL, holdOff: Duration = .zero,
                                        poll: Duration = .seconds(2),
                                        note: (String) -> Void = { _ in })
        async -> (lock: RestoreOwnershipLock, foundHeld: Bool)? {
        var lastReason: String?
        var foundHeld = false
        if holdOff > .zero {
            let clock = ContinuousClock()
            let deadline = clock.now + holdOff
            while !Task.isCancelled, clock.now < deadline {
                if case .held = attempt(at: url) {
                    foundHeld = true
                    break
                }
                try? await Task.sleep(for: min(poll, .milliseconds(50)))
            }
        }
        while !Task.isCancelled {
            switch attempt(at: url) {
            case .acquired(let lock): return (lock, foundHeld)
            case .held:
                foundHeld = true
                if lastReason != "held" { note("hardware owner lock held by another process; waiting") }
                lastReason = "held"
            case .unavailable(let why):
                if lastReason != why { note("hardware owner lock unusable (\(why)); writing nothing, retrying") }
                lastReason = why
            }
            try? await Task.sleep(for: poll)
        }
        return nil
    }
}

/// Finds this user's restore agent: a process of the same user whose
/// executable is this app's executable and whose arguments include
/// `--restore-saved-state`. Nothing else is ever signalled.
enum RestoreAgentProcesses {
    static func find(executable: String? = Bundle.main.executablePath,
                     uid: uid_t = getuid(), excluding me: pid_t = getpid()) -> [pid_t] {
        guard let executable else { return [] }
        let wanted = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes {
            proc_listallpids($0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled)).filter { pid in
            guard pid > 0, pid != me, owner(of: pid) == uid,
                  let path = path(of: pid),
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == wanted,
                  let args = arguments(of: pid) else { return false }
            return isRestoreAgent(arguments: args)
        }
    }

    /// argv without the program: exactly the agent's argument list.
    static func isRestoreAgent(arguments: [String]) -> Bool {
        MaestroLaunchMode(arguments: Array(arguments.dropFirst())) == .restoreSavedState
    }

    static func owner(of pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_uid
    }

    static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// argv from KERN_PROCARGS2: argc, the exec path, padding, then argv.
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseProcArgs(Array(buffer.prefix(size)))
    }

    static func parseProcArgs(_ bytes: [UInt8]) -> [String]? {
        let intSize = MemoryLayout<Int32>.size
        guard bytes.count > intSize else { return nil }
        let argc = bytes.prefix(intSize).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var index = intSize
        while index < bytes.count, bytes[index] != 0 { index += 1 }   // exec path
        while index < bytes.count, bytes[index] == 0 { index += 1 }   // padding
        var args: [String] = []
        while args.count < Int(argc), index < bytes.count {
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            args.append(String(decoding: bytes[start..<index], as: UTF8.self))
            index += 1
        }
        return args.count == Int(argc) ? args : nil
    }
}

extension AppState {
    /// The app went on without the lock (`acquireForApp`): take it as soon
    /// as it is free, so a restore agent that starts later finds it held and
    /// stays idle while the app is open.
    @MainActor
    func keepTryingForRestoreOwnership(every interval: Duration = .seconds(2),
                                       at url: URL = RestoreOwnershipLock.defaultURL) {
        Task { @MainActor [weak self] in
            while let self, self.restoreOwnership == nil {
                if let lock = RestoreOwnershipLock.tryAcquire(at: url) {
                    self.restoreOwnership = lock
                    // This launch did not adopt anything: whatever stamp
                    // is there no longer describes the unit's owner.
                    lock.writeStamp(nil)
                    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
                    RestoreOwnershipLock.log.notice("hardware owner lock taken after start")
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
    }
}

extension AppState {
    @MainActor
    var controlOnlyFormatWritesForQuit: [Task<Void, Error>] {
        [controlOnlySession.formatWrites, secondControlOnlySession?.formatWrites].compactMap { $0 }
    }

    /// Admit no new hardware write on either unit's connection; the gates
    /// that still have a write in the driver (empty: nothing to wait for).
    @MainActor
    @discardableResult
    func retireHardwareWritesForQuit() -> [HardwareWriteGate] {
        // What the next launch may adopt, decided while nothing is retired.
        decideOwnerStampAtQuit()
        var gates: [HardwareWriteGate] = []
        for gate in [device?.hardwareWriteGate, unitBDevice?.hardwareWriteGate,
                     secondControlOnlySession?.secondaryConnection?.hardwareWriteGate].compactMap({ $0 })
            where !gates.contains(where: { $0 === gate }) {
            gates.append(gate)
        }
        stopThunderboltHealthCheck()
        cardMixerRestoreRun?.task.cancel()
        for gate in gates { gate.retire() }
        // Everything saved reaches the preferences daemon before the lock is
        // released at exit and the agent reads it.
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        let busy = gates.filter { $0.inFlightWrites > 0 }
        if busy.isEmpty { leaveOwnerStampAtQuit(drained: true) }
        return busy
    }

    /// The longest a quit waits for the app's own hardware writes.
    static let quitDrainTimeout: Duration = .seconds(2)

    /// On quit, before the process ends and the kernel releases the
    /// hardware owner lock: admit no new write on either unit's connection
    /// and wait, at most `timeout`, for the ones already in the driver, so
    /// the restore agent that takes the lock next never writes alongside
    /// one of ours. True when every write returned in time. Never waits
    /// longer than `timeout`: quitting is never held up by a stuck device.
    @MainActor
    func retireAndDrainHardwareWritesForQuit(timeout: Duration = AppState.quitDrainTimeout) async -> Bool {
        let gates = retireHardwareWritesForQuit()
        guard !gates.isEmpty else { return true }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var drained = true
        for gate in gates {
            let left = deadline - clock.now
            if !(await gate.retireAndDrain(timeout: max(left, Duration.zero))) { drained = false }
        }
        if !drained { print("[Maestro] Quit: a hardware write was still in the driver after \(timeout); quitting anyway") }
        leaveOwnerStampAtQuit(drained: drained)
        return drained
    }
}
