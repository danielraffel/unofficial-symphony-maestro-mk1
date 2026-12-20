import CoreAudio

/// Where the auto-switch puts the default output when a Symphony comes up on
/// USB: Maestro USB, or Apple's USB Audio device while Maestro USB is not
/// there.
///
/// Maestro USB appears only once the helper has the unit. A unit that has
/// just been switched on (a mode change, a power cycle) holds its first
/// request for about 3.4 s, so that took about 5 s on 2026-12-20, and the
/// 3 s wait alone left the output on USB Audio. The output still falls back
/// after 3 s so there is sound, and moves to Maestro USB when it appears
/// within `followUpPolls`, unless the output has been changed since.
@MainActor
struct USBOutputAutoSwitch {
    var maestroUSB: () -> AudioDeviceID?
    var classCompliantUSB: () -> AudioDeviceID?
    var currentDefault: () -> AudioDeviceID?
    var setDefault: (AudioDeviceID) -> Bool
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    static let pollInterval: Duration = .milliseconds(250)
    /// 3 s before the fallback.
    static let firstPolls = 12
    /// A further 17 s for Maestro USB after the fallback (20 s in all).
    static let followUpPolls = 68

    /// Returns the device the output was moved to last, nil when none.
    @discardableResult
    func run() async -> AudioDeviceID? {
        for _ in 0..<Self.firstPolls {
            if Task.isCancelled { return nil }
            if let maestro = maestroUSB() { return switchTo(maestro) ? maestro : nil }
            await sleep(Self.pollInterval)
        }
        if Task.isCancelled { return nil }
        print("[Maestro] Auto-switch: Maestro USB not there after 3 s — using Apple's USB Audio device until it is")
        // Re-resolve: the ID captured at plug-in may be gone or renumbered by now.
        let fallback = classCompliantUSB()
        if let fallback, !switchTo(fallback) { return nil }
        for _ in 0..<Self.followUpPolls {
            await sleep(Self.pollInterval)
            if Task.isCancelled { return fallback }
            // Someone chose another output since the fallback: leave it.
            if let fallback, currentDefault() != fallback { return fallback }
            if let maestro = maestroUSB() { return switchTo(maestro) ? maestro : fallback }
        }
        print("[Maestro] Auto-switch: Maestro USB did not appear (AudioServerPlugin not installed?) — staying on Apple's USB Audio device")
        return fallback
    }

    private func switchTo(_ target: AudioDeviceID) -> Bool {
        guard currentDefault() != target else { return true }
        let ok = setDefault(target)
        print(ok ? "[Maestro] Auto-switch: default output → device \(target) (USB)"
                 : "[Maestro] Auto-switch: FAILED to set default output to device \(target)")
        return ok
    }
}
