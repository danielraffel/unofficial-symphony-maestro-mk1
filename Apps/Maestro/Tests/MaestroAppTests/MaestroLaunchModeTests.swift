import Testing
@testable import MaestroApp

struct MaestroLaunchModeTests {
    @Test func exactDeactivationCommandSelectsHeadlessMode() {
        #expect(MaestroLaunchMode(arguments: ["--deactivate-driver"]) == .deactivateDriver)
    }

    @Test func exactRestoreCommandSelectsHeadlessRestore() {
        #expect(MaestroLaunchMode(arguments: ["--restore-saved-state"]) == .restoreSavedState)
    }

    @Test(arguments: [
        [],
        ["--restore-saved-state", "extra"],
        ["--restore-saved-state=yes"],
        ["-restore-saved-state"],
        ["extra", "--restore-saved-state"],
        ["-MaestroDiagnosticsSelfTest", "20"],
        ["--deactivate-driver", "extra"],
        ["--deactivate-driver=no"],
    ])
    func otherArgumentsKeepNormalLaunch(arguments: [String]) {
        #expect(MaestroLaunchMode(arguments: arguments) == .app)
    }
}
