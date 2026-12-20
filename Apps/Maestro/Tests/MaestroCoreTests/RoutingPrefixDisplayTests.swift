import Testing
@testable import MaestroCore

/// App Settings › "Hide the prefix letter in Input and Output Routing"
/// (owner, 2026-12-20): display only.
struct RoutingPrefixDisplayTests {
    @Test func oneUnitsLetterIsDroppedAndNAStays() {
        #expect(CardLayout.namesWithoutSharedPrefix(["A Line 1/2", "N.A.", "A ADAT 7/8", ""])
                == ["Line 1/2", "N.A.", "ADAT 7/8", ""])
    }

    @Test func namesOfMoreThanOneUnitKeepTheirLetters() {
        let two = ["A Line 1/2", "B Line 1/2"]
        #expect(CardLayout.namesWithoutSharedPrefix(two) == two)
    }

    @Test func aNameWithoutALetterLeavesEveryNameAsItIs() {
        let mixed = ["A Line 1/2", "Mixer 1"]
        #expect(CardLayout.namesWithoutSharedPrefix(mixed) == mixed)
        #expect(CardLayout.namesWithoutSharedPrefix(["N.A.", "N.A."]) == ["N.A.", "N.A."])
        #expect(CardLayout.namesWithoutSharedPrefix([]) == [])
    }
}
