import Darwin
import notify
import Foundation

/// One Maestro per user writes the saved state to the unit: the app, or the
/// headless restore that the login agent starts with the app closed
/// (`HeadlessRestore`). Whoever holds an advisory `flock` on a file in
/// Maestro's Application Support folder owns the unit. The lock is held for
/// the life of the process and never released by hand: the kernel releases
/// it when the process exits, so once the app has it the headless run can
/// no longer write anything.
///
/// - The headless run takes it without waiting and exits at once when the
///   app has it.
/// - The app, before it looks for the Symphony, takes it; when the headless
///   run has it, the app asks it to stop (a Darwin notification for this
///   user, `yieldNotificationName`) and waits a few seconds for it to go.
final class RestoreOwnershipLock: @unchecked Sendable {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { close(fd) }

    /// ~/Library/Application Support/Maestro/restore-owner.lock
    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Maestro", isDirectory: true)
            .appendingPathComponent("restore-owner.lock")
    }

    enum Attempt {
        case acquired(RestoreOwnershipLock)
        /// Another process (or another open of the file in this one) has it.
        case held
        /// The file could not be opened or locked for another reason.
        case unavailable
    }

    static func attempt(at url: URL = defaultURL) -> Attempt {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            return busy ? .held : .unavailable
        }
        return .acquired(RestoreOwnershipLock(fd: fd))
    }

    /// The lock now, without waiting; nil while someone else holds it or
    /// when it cannot be taken at all.
    static func tryAcquire(at url: URL = defaultURL) -> RestoreOwnershipLock? {
        if case .acquired(let lock) = attempt(at: url) { return lock }
        return nil
    }

    /// The app's side: the lock, asking a running headless restore to stop
    /// first when it has it. Gives up after `timeout` (a headless run that
    /// does not answer must not keep the app from starting), or at once when
    /// the lock file cannot be used, and returns nil; the app then goes on
    /// without it, as before this lock existed.
    @MainActor
    static func acquireForApp(at url: URL = defaultURL, timeout: Duration = .seconds(4),
                              poll: Duration = .milliseconds(50),
                              requestYield: () -> Void = { RestoreOwnershipLock.postYield() }) async -> RestoreOwnershipLock? {
        switch attempt(at: url) {
        case .acquired(let lock): return lock
        // Nothing to wait for: a lock that cannot be taken at all never
        // delays the app's start.
        case .unavailable: return nil
        case .held: break
        }
        requestYield()
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            try? await Task.sleep(for: poll)
            if let lock = tryAcquire(at: url) { return lock }
        }
        return nil
    }

    /// Per user: another user's Maestro (fast user switching) never stops
    /// this user's headless restore.
    static func yieldNotificationName(uid: uid_t = getuid()) -> String {
        "com.danielraffel.maestro.restore.yield.\(uid)"
    }

    static func postYield() {
        notify_post(yieldNotificationName())
    }
}
