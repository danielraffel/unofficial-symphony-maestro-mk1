import Darwin
import notify
import Foundation
import XPC

/// `MaestroApp --restore-saved-state`: what the login agent
/// (Installer/LaunchAgents/com.danielraffel.Maestro.restore.plist) runs at
/// login and when the ThunderBridge or PCIe card appears. With the app
/// closed, it puts the saved routing and card mixers on a driver that has
/// just started (`AppState.runHeadlessRestore`) and exits. No window, no
/// Dock icon, no update check.
@MainActor
enum HeadlessRestore {
    static let argument = "--restore-saved-state"
    static let agentLabel = "com.danielraffel.Maestro.restore"
    /// The stream the agent's LaunchEvents name (man xpc_events). Events
    /// that arrive while the run is alive are consumed by the same handler.
    static let iokitStream = "com.apple.iokit.matching"

    /// Kept for the life of the process; the kernel releases it at exit.
    private static var ownership: RestoreOwnershipLock?
    private static var state: AppState?
    private static var yieldToken: Int32 = 0

    static func run() -> Never {
        // launchd started this job for an IOKit match (or at load): check in
        // for the stream before anything else, as launchd.plist(5) and
        // xpc_events(3) require of a job with LaunchEvents. The event is
        // consumed by being delivered here; the restore looks for the
        // device itself.
        xpc_set_event_stream_handler(iokitStream, DispatchQueue.main) { event in
            let name = xpc_dictionary_get_string(event, XPC_EVENT_KEY_NAME).map { String(cString: $0) } ?? "?"
            AppState.restoreLog.notice("headless restore: IOKit event \(name, privacy: .public)")
            // A card that came back while this run waits for the Symphony.
            MainActor.assumeIsolated { Self.state?.headlessNoteDeviceEvent() }
        }
        sendOutputToLogFile()
        guard let lock = RestoreOwnershipLock.tryAcquire() else {
            exit(with: .appOwnsUnit)
        }
        ownership = lock
        // Cheap first: a Mac without a ThunderBridge or PCIe card exits
        // before Core Audio is asked anything.
        guard SystemExtensionInstaller.shared.isThunderBridgePresent() else {
            exit(with: .notThunderBridge)
        }
        let state = AppState()
        state.headlessRestore = true
        state.headlessFinish = { exit(with: $0) }
        Self.state = state
        // The app wants the unit: stop before the next command.
        notify_register_dispatch(RestoreOwnershipLock.yieldNotificationName(), &yieldToken, DispatchQueue.main) { _ in
            MainActor.assumeIsolated { Self.state?.yieldHeadlessRestore() }
        }
        Task { @MainActor in await state.runHeadlessRestore() }
        dispatchMain()
    }

    /// Every outcome is a normal end (launchd does not relaunch the job for
    /// it); the reason is in the log.
    private static func exit(with outcome: HeadlessRestoreOutcome) -> Never {
        AppState.restoreLog.notice("headless restore: exit (\(outcome.rawValue, privacy: .public))")
        print("[Maestro] Headless restore: exit (\(outcome.rawValue))")
        fflush(stdout)
        Darwin.exit(EXIT_SUCCESS)
    }

    /// ~/Library/Logs/Maestro/restore-agent.log, started afresh when it has
    /// grown past 1 MB. The app's own `[Maestro]` lines land there.
    private static func sendOutputToLogFile() {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Maestro", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("restore-agent.log")
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        let flags = O_WRONLY | O_CREAT | O_CLOEXEC | (size > 1_000_000 ? O_TRUNC : O_APPEND)
        let fd = open(file.path, flags, 0o600)
        guard fd >= 0 else { return }
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
        setvbuf(stdout, nil, _IOLBF, 0)
        print("[Maestro] Headless restore: started \(Date()) pid \(getpid())")
    }
}
