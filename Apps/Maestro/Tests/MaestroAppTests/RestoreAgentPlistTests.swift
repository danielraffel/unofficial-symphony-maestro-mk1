import Foundation
import Testing
@testable import MaestroApp

/// The headless restore's login agent
/// (Installer/LaunchAgents/com.danielraffel.Maestro.restore.plist).
@MainActor
struct RestoreAgentPlistTests {
    private func agent() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Installer/LaunchAgents/\(HeadlessRestore.agentLabel).plist")
        let data = try Data(contentsOf: url)
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test("label and the exact arguments that select the headless restore")
    func labelAndArguments() throws {
        let plist = try agent()
        #expect(plist["Label"] as? String == HeadlessRestore.agentLabel)
        let arguments = try #require(plist["ProgramArguments"] as? [String])
        #expect(arguments.first == "/Applications/Maestro.app/Contents/MacOS/MaestroApp")
        #expect(MaestroLaunchMode(arguments: Array(arguments.dropFirst())) == .restoreSavedState)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["LimitLoadToSessionType"] as? String == "Aqua")
        #expect((plist["ThrottleInterval"] as? Int ?? 0) >= 5)
    }

    @Test("resident: launchd restarts it after a crash or a non-zero exit, never after exit 0")
    func keepAliveOnFailureOnly() throws {
        let plist = try agent()
        let keepAlive = try #require(plist["KeepAlive"] as? [String: Any])
        #expect(keepAlive.count == 1)
        #expect(keepAlive["SuccessfulExit"] as? Bool == false)
        #expect(plist["ThrottleInterval"] as? Int == 30)
        #expect(plist["ProcessType"] as? String == "Background")
        #expect(plist["AssociatedBundleIdentifiers"] as? String == "com.danielraffel.maestro")
    }

    @Test("no LaunchEvents: the process watches for the driver itself")
    func noLaunchEvents() throws {
        let plist = try agent()
        #expect(plist["LaunchEvents"] == nil)
    }

    @Test("launchd output goes nowhere; the process keeps its own log")
    func outputDiscarded() throws {
        let plist = try agent()
        #expect(plist["StandardOutPath"] as? String == "/dev/null")
        #expect(plist["StandardErrorPath"] as? String == "/dev/null")
    }
}
