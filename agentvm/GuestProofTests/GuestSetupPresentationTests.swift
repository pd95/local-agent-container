import Foundation
import Testing

@testable import AgentVM

struct GuestSetupPresentationTests {
    @Test func opensAgainUntilTheWelcomeWindowAndConnectionBothOccur() throws {
        try withPreferences { preferences in
            var waiting = GuestSetupPresentation(installed: true, preferences: preferences)
            #expect(waiting.opensOnLaunch)
            waiting.windowDidAppear()
            #expect(GuestSetupPresentation(installed: true, preferences: preferences).opensOnLaunch)
            waiting.updateConnection(true)
            #expect(GuestSetupPresentation(installed: true, preferences: preferences).opensOnLaunch == false)
        }
    }

    @Test func acceptsConnectionBeforePresentationAndKeepsInstallerSeparate() throws {
        try withPreferences { preferences in
            var installer = GuestSetupPresentation(installed: false, preferences: preferences)
            installer.updateConnection(true)
            installer.windowDidAppear()
            var installed = GuestSetupPresentation(installed: true, preferences: preferences)
            #expect(installer.opensOnLaunch)
            #expect(installed.opensOnLaunch)
            installed.updateConnection(true)
            installed.updateConnection(false)
            #expect(GuestSetupPresentation(installed: true, preferences: preferences).opensOnLaunch)
            installed.windowDidAppear()
            #expect(GuestSetupPresentation(installed: true, preferences: preferences).opensOnLaunch == false)
        }
    }

    private func withPreferences(_ check: (UserDefaults) -> Void) throws {
        let suite = "local.agentctl.AgentVM.Guest-proof.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        check(preferences)
    }
}
