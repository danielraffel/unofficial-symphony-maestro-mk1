import Darwin
import notify
import CoreAudio
import Foundation
import IOKit

/// `MaestroApp --restore-saved-state`: the resident background restore
/// agent that launchd runs for the login session
/// (Installer/LaunchAgents/com.danielraffel.Maestro.restore.plist). No
/// window, no Dock icon, no update check. The work is `RestoreAgent`.
///
/// Exit status: 0 only when the app has been removed (launchd does not
/// restart it). SIGTERM keeps its default action (the process ends by the
/// signal), so when the app ends a stuck agent, launchd starts it again and
/// it waits for the lock the app holds.
@MainActor
enum HeadlessRestore {
    static let argument = "--restore-saved-state"
    static let agentLabel = "com.danielraffel.Maestro.restore"

    private static var agent: RestoreAgent?
    private static var yieldToken: Int32 = 0
    private static var watcher: DriverArrivalWatcher?

    static func run() -> Never {
        sendOutputToLogFile()
        AppState.restoreAgentProcess = true
        let agent = RestoreAgent()
        Self.agent = agent
        // The app (any user's) wants the unit.
        notify_register_dispatch(RestoreOwnershipLock.yieldNotificationName, &yieldToken, DispatchQueue.main) { _ in
            MainActor.assumeIsolated { Self.agent?.requestYield() }
        }
        // The card or its driver came or went: look again now.
        watcher = DriverArrivalWatcher(matches: Array(AutoLaunchManager.pciMatches().values)) {
            MainActor.assumeIsolated { Self.agent?.noteDriverEvent() }
        }
        // Core Audio's device list: the signal the window uses for "audio
        // device removed" and a coreaudiod restart (new device IDs).
        var devices = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, DispatchQueue.main) { _, _ in
            MainActor.assumeIsolated { Self.agent?.noteAudioDevicesChanged() }
        }
        Task { @MainActor in await agent.run() }
        dispatchMain()
    }

    /// ~/Library/Logs/Maestro/restore-agent.log, started afresh when it has
    /// grown past 1 MB. launchd sends the job's output to /dev/null; the
    /// app's own `[Maestro]` lines land here instead.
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
        print("[Maestro] restore agent: started \(Date()) pid \(getpid())")
    }
}

/// IOKit first-match and terminate notifications for the ThunderBridge/PCIe
/// card's PCI function, in process (no launchd LaunchEvents). Only wakes the
/// agent; it reads nothing from the card.
final class DriverArrivalWatcher {
    private let port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private let onEvent: () -> Void

    init(matches: [[String: Any]], onEvent: @escaping () -> Void) {
        self.onEvent = onEvent
        port = IONotificationPortCreate(kIOMainPortDefault)
        guard let port else { return }
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            let watcher = Unmanaged<DriverArrivalWatcher>.fromOpaque(context).takeUnretainedValue()
            DriverArrivalWatcher.drain(iterator)
            watcher.onEvent()
        }
        for match in matches {
            for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
                var iterator: io_iterator_t = 0
                // IOServiceAddMatchingNotification consumes one reference.
                let dictionary = match as NSDictionary as CFDictionary
                guard IOServiceAddMatchingNotification(port, type, dictionary, callback, context,
                                                       &iterator) == KERN_SUCCESS else { continue }
                // Arm the notification; what is already there is not an event.
                Self.drain(iterator)
                iterators.append(iterator)
            }
        }
    }

    deinit {
        for iterator in iterators { IOObjectRelease(iterator) }
        if let port { IONotificationPortDestroy(port) }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let object = IOIteratorNext(iterator), object != 0 { IOObjectRelease(object) }
    }
}
