import Foundation
import MaestroCore

/// The transport the app last connected over, so Device Settings can lay
/// out that transport's rows while Maestro is still looking at launch
/// (`AppState.layoutTransport`). Only which rows to show is remembered,
/// never a setting. Written by the app itself only: tests and the restore
/// agent leave it alone.
enum LaunchLayout {
    static let key = "MaestroLastTransport"

    static var writes: Bool {
        Bundle.main.bundleIdentifier == "com.danielraffel.maestro" && !AppState.restoreAgentProcess
    }

    static func remember(_ transport: TransportType, in defaults: UserDefaults = .standard) {
        guard writes || defaults !== UserDefaults.standard else { return }
        if defaults.string(forKey: key) != transport.rawValue { defaults.set(transport.rawValue, forKey: key) }
    }

    static func lastTransport(in defaults: UserDefaults = .standard) -> TransportType? {
        defaults.string(forKey: key).flatMap(TransportType.init(rawValue:))
    }
}
