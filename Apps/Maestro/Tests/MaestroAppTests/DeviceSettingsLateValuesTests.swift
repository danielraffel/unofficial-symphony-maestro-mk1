import Testing
@testable import MaestroApp

@MainActor
@Suite("Device Settings late values")
struct DeviceSettingsLateValuesTests {
    @Test("The first load's values wait for the second's, and both are set together")
    func together() async {
        let gate = DeviceSettingsLateValues()
        var set: [String] = []
        gate.begin("settings"); gate.begin("properties")
        let first = Task { await gate.apply("settings", limit: .seconds(5)) { set.append("settings") } }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(set.isEmpty)
        await gate.apply("properties", limit: .seconds(5)) { set.append("properties") }
        #expect(Set(set) == ["settings", "properties"])
        await first.value
        #expect(set.count == 2)
    }

    @Test("A load that never hands its values over holds the other back only up to the limit")
    func limit() async {
        let gate = DeviceSettingsLateValues()
        var set = false
        gate.begin("settings"); gate.begin("properties")
        let clock = ContinuousClock()
        let start = clock.now
        await gate.apply("settings", limit: .milliseconds(150)) { set = true }
        #expect(set)
        #expect(clock.now - start >= .milliseconds(150))
    }

    @Test("A load that ends without values releases the other at once")
    func endReleases() async {
        let gate = DeviceSettingsLateValues()
        var set = false
        gate.begin("settings"); gate.begin("properties")
        let first = Task { await gate.apply("settings", limit: .seconds(5)) { set = true } }
        try? await Task.sleep(for: .milliseconds(50))
        gate.end("properties")
        #expect(set)
        await first.value
    }

    @Test("A load alone is not held")
    func alone() async {
        let gate = DeviceSettingsLateValues()
        var set = false
        gate.begin("settings")
        await gate.apply("settings", limit: .seconds(5)) { set = true }
        #expect(set)
    }
}
