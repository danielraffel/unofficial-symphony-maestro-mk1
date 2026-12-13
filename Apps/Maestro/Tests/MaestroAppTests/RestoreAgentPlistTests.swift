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

    @Test("no KeepAlive: a run that ends is not restarted")
    func noKeepAlive() throws {
        let plist = try agent()
        #expect(plist["KeepAlive"] == nil)
    }

    @Test("the PCI matches are the auto-launch agent's, each marked for XPC launch events")
    func pciMatchesEqualAutoLaunch() throws {
        let plist = try agent()
        let events = try #require(plist["LaunchEvents"] as? [String: Any])
        #expect(Set(events.keys) == [HeadlessRestore.iokitStream])
        let matches = try #require(events[HeadlessRestore.iokitStream] as? [String: [String: Any]])
        let expected = AutoLaunchManager.pciMatches()
        #expect(Set(matches.keys) == Set(expected.keys))
        for (name, match) in matches {
            // xpc_events(3): required, and filtered out before IOKit matches.
            #expect(match["IOMatchLaunchStream"] as? Bool == true, "\(name)")
            var rest = match
            rest["IOMatchLaunchStream"] = nil
            let wanted = try #require(expected[name])
            #expect(NSDictionary(dictionary: rest).isEqual(to: wanted), "\(name)")
        }
    }
}
