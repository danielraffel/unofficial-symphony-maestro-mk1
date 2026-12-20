import Foundation
import Testing
@testable import MaestroApp

@Suite("Tooltips")
@MainActor
struct TooltipsTests {
    @Test("tooltips are enabled by default and follow the preference")
    func preferenceControlsHelp() {
        let defaults = ScratchUserDefaults(suiteName: "TooltipsTests-\(UUID().uuidString)")!
        let byDefault = MaestroHelpModifier.isEnabled(defaults: defaults)
        #expect(byDefault)
        defaults.set(false, forKey: MaestroHelpModifier.preferenceKey)
        let off = MaestroHelpModifier.isEnabled(defaults: defaults)
        #expect(!off)
        defaults.set(true, forKey: MaestroHelpModifier.preferenceKey)
        let on = MaestroHelpModifier.isEnabled(defaults: defaults)
        #expect(on)
    }

    @Test("all app help text goes through the shared modifier")
    func noRawHelpCallsRemain() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let appRoot = testFile
            .deletingLastPathComponent()   // MaestroAppTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // Apps/Maestro
            .appendingPathComponent("MaestroApp")
        let files = try FileManager.default.contentsOfDirectory(at: appRoot,
                                                                  includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "Tooltips.swift" }
        #expect(files.count > 10)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains(".help("), "raw help call in \(file.lastPathComponent)")
        }
    }

    /// macOS 26 could open its Writing Tools or suggestions panel, empty,
    /// under a knob's type-in field (owner, 2026-12-20). Every untitled
    /// value or name field opts out.
    @Test("every untitled type-in field opts out of Writing Tools and suggestions")
    func typeInFieldsArePlain() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MaestroApp")
        var found = 0
        for file in try FileManager.default.contentsOfDirectory(at: appRoot, includingPropertiesForKeys: nil)
            where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (n, line) in lines.enumerated() where line.contains("TextField(\"\", text:") {
                found += 1
                let next = lines[n..<min(n + 6, lines.count)].joined()
                #expect(next.contains(".plainValueEntry()"), "\(file.lastPathComponent):\(n + 1)")
            }
        }
        #expect(found >= 4)
    }
}
