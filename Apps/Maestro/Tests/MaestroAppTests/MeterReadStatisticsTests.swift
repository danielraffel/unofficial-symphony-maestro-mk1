import Testing
@testable import MaestroApp

@Suite("Meter read diagnostics")
struct MeterReadStatisticsTests {
    @Test("the ten-second line includes timing, group, skipped and fallback counts")
    func lineShape() {
        var stats = MeterReadStatistics()
        stats.begin(group: "input")
        stats.finish(success: true, elapsed: 0.005)
        stats.skipped = 2
        stats.recordSource(.card)
        _ = stats.tick("ThunderBridge", now: 0)
        let line = stats.tick("ThunderBridge", now: 10)
        #expect(line?.contains("ThunderBridge meter reads") == true)
        #expect(line?.contains("attempted=1 completed=1 failed=0") == true)
        #expect(line?.contains("mean=5.0 ms max=5.0 ms skipped=2 fallback=1 rate=0.1/s source=card groups=input") == true)
    }

    @Test("unit and card samples report a mixed source")
    func mixedSources() {
        var stats = MeterReadStatistics()
        stats.begin(group: "output")
        stats.finish(success: true, elapsed: 0.09)
        stats.recordSource(.unit)
        stats.recordSource(.card)
        _ = stats.tick("ThunderBridge", now: 0)
        let line = stats.tick("ThunderBridge", now: 10)
        #expect(line?.contains("rate=0.1/s source=mixed") == true)
    }

    @Test("control-only failures keep the unit source")
    func controlOnlyFailureSource() {
        var stats = MeterReadStatistics(defaultSource: .unit)
        stats.begin(group: "input")
        stats.finish(success: false, elapsed: 0.01)
        _ = stats.tick("Control-only", now: 0)
        let line = stats.tick("Control-only", now: 10)
        #expect(line?.contains("source=unit") == true)
    }
}
