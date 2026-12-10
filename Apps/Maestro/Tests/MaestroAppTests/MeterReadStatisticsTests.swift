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
        stats.recordFallback()
        _ = stats.tick("ThunderBridge", now: 0)
        let line = stats.tick("ThunderBridge", now: 10)
        #expect(line?.contains("ThunderBridge meter reads") == true)
        #expect(line?.contains("attempted=1 completed=1 failed=0") == true)
        #expect(line?.contains("mean=5.0 ms max=5.0 ms skipped=2 fallback=1 groups=input") == true)
    }
}
