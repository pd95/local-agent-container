import Testing

@testable import AgentVM

struct GuestSessionSettingsTests {
    @Test func reportsOnlyKnownAutomaticLoginPreferences() {
        let current = "agent"
        #expect(GuestSessionSettings.AutomaticLogin(configuredUser: nil, currentUser: current) == .unavailable)
        #expect(GuestSessionSettings.AutomaticLogin(configuredUser: "", currentUser: current) == .off)
        #expect(GuestSessionSettings.AutomaticLogin(configuredUser: "agent", currentUser: current) == .thisUser)
        #expect(GuestSessionSettings.AutomaticLogin(configuredUser: "other", currentUser: current) == .otherUser)
    }

    @Test func distinguishesPasswordDelayFromUnavailableSettings() {
        #expect(GuestSessionSettings.IdleLockPassword(requiresPassword: nil, delaySeconds: nil) == .unavailable)
        #expect(GuestSessionSettings.IdleLockPassword(requiresPassword: false, delaySeconds: nil) == .never)
        #expect(GuestSessionSettings.IdleLockPassword(requiresPassword: true, delaySeconds: 0) == .immediately)
        #expect(GuestSessionSettings.IdleLockPassword(requiresPassword: nil, delaySeconds: 300) == .unavailable)
        let fiveMinutes = GuestSessionSettings.IdleLockPassword(requiresPassword: true, delaySeconds: 300)
        #expect(fiveMinutes == .after(seconds: 300))
        #expect(GuestSessionSettings.IdleLockPassword(requiresPassword: true, delaySeconds: Int(Int32.max)) == .never)
    }

    @Test func readsOnlyRecognizedScreenLockStatus() {
        let status = GuestSessionSettings.IdleLockPassword.readingScreenLockStatus
        #expect(status("2026-12-20 sysadminctl[881:32] screenLock delay is immediate") == .immediately)
        #expect(status("screenLock delay is 300 seconds") == .after(seconds: 300))
        #expect(status("screenLock delay is off") == .never)
        #expect(status("screenLock is disabled") == .never)
        #expect(status("screenLock delay is -1 seconds") == nil)
        #expect(status("This action requires admin privileges") == nil)
        #expect(status("screenLock delay is immediate\nscreenLock delay is off") == nil)
    }

    @Test func offersDirectSettingsPanesForKnownIssues() {
        var settings = GuestSessionSettings()
        #expect(settings.settingsPanesToReview.isEmpty)

        settings.idleLockPassword = .immediately
        #expect(settings.settingsPanesToReview == [.lockScreen])
        settings.automaticLogin = .off
        #expect(settings.settingsPanesToReview == [.usersAndGroups, .lockScreen])
        settings.idleLockPassword = .never
        #expect(settings.settingsPanesToReview == [.usersAndGroups])
        settings.automaticLogin = .otherUser
        #expect(settings.settingsPanesToReview == [.usersAndGroups])
        settings.automaticLogin = .thisUser
        #expect(settings.settingsPanesToReview.isEmpty)
    }

    @Test func linksToTheSystemSettingsExtensions() {
        #expect(
            GuestSessionSettings.SettingsPane.usersAndGroups.url?.absoluteString
                == "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension")
        #expect(
            GuestSessionSettings.SettingsPane.lockScreen.url?.absoluteString
                == "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")
        #expect(
            GuestSessionSettings.SettingsPane.softwareUpdate.url?.absoluteString
                == "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")
    }
}
