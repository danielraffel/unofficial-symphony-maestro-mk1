import AppKit
import CoreServices
import MaestroDevice

/// Wait for an app-owned format task without putting a non-cancellable task
/// inside a task group. A late completion only releases this waiter once.
final class QuitFormatWriteDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var completed = false

    private func install(_ value: CheckedContinuation<Void, Never>) {
        let alreadyCompleted = lock.withLock {
            if completed { return true }
            continuation = value
            return false
        }
        if alreadyCompleted { value.resume() }
    }

    private func finish() {
        let pending = lock.withLock {
            completed = true
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume()
    }

    static func wait(for writes: [Task<Void, Error>], timeout: Duration) async {
        let deadline = QuitFormatWriteDeadline()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            deadline.install(continuation)
            Task {
                for write in writes { _ = await write.result }
                deadline.finish()
            }
            Task {
                try? await Task.sleep(for: timeout)
                deadline.finish()
            }
        }
    }
}

@MainActor
final class MaestroAppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState? {
        didSet {
            if pendingOpenURL != nil { appState?.recentSetupRecallHandled = true }
            openPendingSetup()
        }
    }
    var showMainWindow: (@MainActor () -> Void)?
    private var pendingOpenURL: URL?
    private var quitFromMenuRequested = false
    private var terminatingFromSignal = false

    /// SIGTERM (the installer's `pkill` or `kill`) runs the normal quit,
    /// so Identify OFF and the other quit-time cleanup still happen.
    private var terminationSignal: DispatchSourceSignal?

    func applicationWillFinishLaunching(_ notification: Notification) {
        ToolbarItemsUnbordered.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TitleBarDoubleClick.install()
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            self?.terminatingFromSignal = true
            NSApp.terminate(nil)
        }
        source.resume()
        terminationSignal = source
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.last else { return }
        pendingOpenURL = url
        appState?.recentSetupRecallHandled = true
        openPendingSetup()
    }

    func openPendingSetup() {
        guard let state = appState, state.initialSetupRestoreFinished,
              let url = pendingOpenURL else { return }
        pendingOpenURL = nil
        showMainWindow?()
        Task { await state.openSetupFromUser(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The level overlay and front-panel sync keep running with the window closed.
        false
    }

    /// A Dock click with the main window closed or minimized brings it back.
    /// An open Help window counts as a visible window, so AppKit would not.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let help = HelpWindow.current, help.isVisible || help.isMiniaturized,
              WindowDocumentBridge.currentWindow?.isVisible != true else { return true }
        showMainWindow?()
        return false
    }

    func quitFromMenu() {
        quitFromMenuRequested = true
        defer { quitFromMenuRequested = false }
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let reason = SetupQuitReason(
            fromMenu: quitFromMenuRequested,
            fromSignal: terminatingFromSignal,
            appleEventReason: event?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
        )
        if let state = appState,
           SetupDocumentDecision.forQuit(reason: reason, edited: state.setupDocumentEdited,
                                         hasCurrentFile: state.currentSetupURL != nil) == .askToSave,
           let url = state.existingSetupURL() {
            switch state.unsavedSetupAlert().runModal() {
            case .alertFirstButtonReturn:
                Task {
                    do {
                        try await state.savePresetBundle(to: url)
                        guard !state.setupDocumentEdited else {
                            sender.reply(toApplicationShouldTerminate: false)
                            return
                        }
                        if finishTermination(sender) == .terminateNow {
                            sender.reply(toApplicationShouldTerminate: true)
                        }
                    } catch {
                        NSAlert(error: error).runModal()
                        sender.reply(toApplicationShouldTerminate: false)
                    }
                }
                return .terminateLater
            case .alertSecondButtonReturn:
                state.setupDocumentEdited = false
            default:
                return .terminateCancel
            }
        }
        return finishTermination(sender)
    }

    private func finishTermination(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Send Identify OFF first if a unit's lights are on (a write started
        // in willTerminate can be killed at exit), 1.5 s at most. Then admit
        // no new hardware write and wait, 2 s at most, for those already in
        // the driver: the lock is released when this process ends, and the
        // restore agent must not write alongside one of ours (issue 70).
        // A stuck device never holds up quitting beyond those bounds.
        guard let appState else { return .terminateNow }
        let identify = appState.identifyA.isOn || appState.identifyB.isOn
        // An edit's USB plan still waiting to be published goes to the helper
        // first, so the next launch can skip the restore (1.5 s at most).
        let plan = appState.usbPlanPublishPendingForQuit
        let formatWrites = appState.controlOnlyFormatWritesForQuit
        // Nothing to send and nothing in the driver: quit now. Do not retire a
        // gate merely to inspect it, because an admitted format change must be
        // allowed to finish before the quit drain begins.
        if !identify, !plan, formatWrites.isEmpty,
           appState.retireHardwareWritesForQuit().isEmpty { return .terminateNow }
        let a = identify ? appState.identifyA.reset() : nil
        let b = identify ? appState.identifyB.reset() : nil
        Task { @MainActor in
            if !formatWrites.isEmpty {
                // A format task owns the gate until it completes. Give both
                // units a shared two-second budget, then retire and drain as
                // usual so a stuck EP0 cannot hold up quitting forever.
                await QuitFormatWriteDeadline.wait(for: formatWrites, timeout: .seconds(2))
            }
            if plan { await appState.flushPendingUSBPlanForQuit() }
            if identify {
                let lights = Task { @MainActor in
                    await a?.value
                    await b?.value
                }
                let bound = Task { try? await Task.sleep(for: .milliseconds(1500)) }
                // Whichever ends first.
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await lights.value }
                    group.addTask { await bound.value }
                    await group.next()
                    group.cancelAll()
                }
                bound.cancel()
            }
            _ = await appState.retireAndDrainHardwareWritesForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.identifyA.reset()
        appState?.identifyB.reset()
        // The delegate can receive Quit before the window has supplied appState.
        guard !ControlOnlySimulation.isRequested, appState?.connectionMode != .simulated else { return }
        let deadline = DispatchTime.now() + .milliseconds(500)
        let peer = (appState?.device as? XPCDeviceConnection) ?? appState?.lastUSBPlanConnection
        let replies = DispatchGroup()
        // The deadline includes reading defaults, opening XPC and sending every request.
        DispatchQueue.global().async(group: replies) {
            USBPlanRow.retryDiscards(on: peer, replies: replies)
        }
        _ = replies.wait(timeout: deadline)
    }
}
