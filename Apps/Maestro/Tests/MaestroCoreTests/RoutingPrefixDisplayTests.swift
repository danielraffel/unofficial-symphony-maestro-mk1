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

    @Test func namesWithoutALetterStayAndTheOthersLoseIt() {
        // Output Routing: the unit's outputs, then the two mixers.
        #expect(CardLayout.namesWithoutSharedPrefix(["A Line 1/2", "A ADAT 23/24", "Mixer 1", "Mixer 2"])
                == ["Line 1/2", "ADAT 23/24", "Mixer 1", "Mixer 2"])
        #expect(CardLayout.namesWithoutSharedPrefix(["Mixer 1"]) == ["Mixer 1"])
        #expect(CardLayout.namesWithoutSharedPrefix(["N.A.", "N.A."]) == ["N.A.", "N.A."])
        #expect(CardLayout.namesWithoutSharedPrefix([]) == [])
    }
}
