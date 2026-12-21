import Testing
@testable import MaestroCore

/// The latest versions are those in Apogee's 5.4c images, normal or Safe
/// (the unofficial updater's VersionRules and UpdateVersionsList.plist).
struct SymphonyLatestFirmwareTests {
    private func v(_ major: UInt8, _ minor: UInt8 = 0, _ build: UInt8 = 0) -> SymphonyVersionReply {
        SymphonyVersionReply(major: major, minor: minor, build: build)
    }

    @Test func firmwareIs1_6_48InBCD() {
        #expect(!SymphonyLatestFirmware.isNotLatest(.overall, v(0x01, 0x06, 0x48)))
        #expect(SymphonyLatestFirmware.isNotLatest(.overall, v(0x01, 0x06, 0x40)))
        #expect(SymphonyLatestFirmware.latestText(.overall) == "1.6.48")
    }

    @Test func normalAndSafeImagesAreBothLatest() {
        for major: UInt8 in [0x73, 0x74] { #expect(!SymphonyLatestFirmware.isNotLatest(.mainFPGA, v(major))) }
        #expect(SymphonyLatestFirmware.isNotLatest(.mainFPGA, v(0x70)))
        #expect(SymphonyLatestFirmware.latestText(.mainFPGA) == "v73")
        let cards: [(IOCardType, [UInt8], UInt8, String)] = [
            (.analogADDA16, [0x0A, 0x08], 0x09, "vA"), (.analogAD16, [0x0F, 0x0E], 0x06, "vF"),
            (.analogDA16, [0x0A, 0x09], 0x03, "vA"), (.optical, [0x33, 0x31], 0x25, "v33"),
            (.analogAES, [0x33, 0x31], 0x32, "v33"), (.twoBySix, [0x06, 0x05], 0x04, "v6"),
        ]
        for (card, latest, old, text) in cards {
            for major in latest { #expect(!SymphonyLatestFirmware.isNotLatest(.primaryFPGA, v(major), card: card)) }
            #expect(SymphonyLatestFirmware.isNotLatest(.secondaryFPGA, v(old), card: card), "\(card)")
            #expect(SymphonyLatestFirmware.latestText(.primaryFPGA, card: card) == text)
        }
    }

    @Test func nothingToCompareIsNeverFlagged() {
        #expect(!SymphonyLatestFirmware.isNotLatest(.primaryFPGA, v(1), card: .micPre8))
        #expect(!SymphonyLatestFirmware.isNotLatest(.primaryFPGA, v(1), card: IOCardType.none))
        #expect(!SymphonyLatestFirmware.isNotLatest(.primaryFPGA, v(1), card: nil))
        #expect(!SymphonyLatestFirmware.isNotLatest(.overall, nil))
        #expect(SymphonyLatestFirmware.checkLine(SymphonyVersions(), card1: .analogADDA16, card2: .micPre8) == nil)
    }

    @Test func checkLineNamesWhatIsNotLatest() {
        var versions = SymphonyVersions(replies: [.overall: v(0x01, 0x06, 0x48), .mainFPGA: v(0x73),
                                                  .primaryFPGA: v(0x0A)])
        #expect(SymphonyLatestFirmware.checkLine(versions, card1: .analogADDA16, card2: .micPre8)
                == "Firmware check: every version read is the latest")
        versions.replies[.primaryFPGA] = v(0x09)
        versions.replies[.mainFPGA] = v(0x70)
        #expect(SymphonyLatestFirmware.checkLine(versions, card1: .analogADDA16, card2: .micPre8)
                == "Firmware check: not the latest: FPGA v70 (latest v73), IOBoard1 v9 (latest vA)")
    }
}
