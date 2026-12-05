import XCTest
@testable import MaestroCore

final class ConverterMeterWidthTests: XCTestCase {
    func testSixtyFourOutputsGetSixtyFourStrips() {
        XCTAssertEqual(ConverterMeterWidth.strips(base: 32, hostChannels: 64), 64)
        let grown = ConverterMeterWidth.resized([Double](repeating: -12, count: 32), to: 64)
        XCTAssertEqual(grown.count, 64)
        XCTAssertEqual(Array(grown[0..<32]), [Double](repeating: -12, count: 32))
        XCTAssertEqual(Array(grown[32...]), [Double](repeating: -60, count: 32))
    }

    func testNoConvertersKeepsTheStreamWidth() {
        XCTAssertEqual(ConverterMeterWidth.strips(base: 32, hostChannels: nil), 32)
        XCTAssertEqual(ConverterMeterWidth.strips(base: 16, hostChannels: nil), 16)
        XCTAssertEqual(ConverterMeterWidth.resized([-3, -6], to: 2), [-3, -6])
    }

    func testNeverBelowTheStreamWidthNorPastTheCard() {
        XCTAssertEqual(ConverterMeterWidth.strips(base: 32, hostChannels: 16), 32)
        XCTAssertEqual(ConverterMeterWidth.strips(base: 32, hostChannels: 48), 48)
        XCTAssertEqual(ConverterMeterWidth.strips(base: 32, hostChannels: 200), 64)
    }

    /// 64 back to 32 without a reconnect: the tail goes, so an old level or
    /// held peak on outputs 33-64 cannot come back later.
    func testGoingBackToThirtyTwoDropsTheTail() {
        var bank = [Double](repeating: -60, count: 64)
        bank[40] = -3
        let width = ConverterMeterWidth.strips(base: 32, hostChannels: 32)
        bank = ConverterMeterWidth.resized(bank, to: width)
        XCTAssertEqual(bank.count, 32)
        bank = ConverterMeterWidth.resized(bank, to: ConverterMeterWidth.strips(base: 32, hostChannels: 64))
        XCTAssertEqual(bank[40], -60)
    }

    /// The tester's chain (2026-12-05): port 1 AD-16X, DA-16X, DA-16X; port 2
    /// DA-16X and a DA-16X in Advanced Routing. 64 outputs, so 64 strips, at
    /// both places the bank is sized.
    func testThePollAndItsStartBothUseTheRule() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MaestroApp/AppState.swift"))
        XCTAssertEqual(source.components(separatedBy: "ConverterMeterWidth.strips(").count - 1, 2,
                       "startMeterPolling and the ThunderBridge poll must size the output bank the same way")
        XCTAssertTrue(source.contains("ConverterMeterWidth.resized(self.outputMeterLevels"))
        XCTAssertTrue(source.contains("ConverterMeterWidth.resized(self.outputPeakHold"))
    }
}
