import Foundation
import IOKit.pwr_mgt

enum GuestSessionSettingsReader {
    static func read() async -> GuestSessionSettings {
        await Task.detached(priority: .utility) { readSettings() }.value
    }

    private static func readSettings() -> GuestSessionSettings {
        let loginDomain = "com.apple.loginwindow" as CFString
        let login = CFPreferencesCopyAppValue("autoLoginUser" as CFString, loginDomain) as? String
        let screenDomain = "com.apple.screensaver" as CFString
        let password = CFPreferencesCopyAppValue("askForPassword" as CFString, screenDomain) as? NSNumber
        let requiresPassword = password.flatMap { value -> Bool? in
            guard value == 0 || value == 1 else { return nil }
            return value.boolValue
        }
        let passwordStatus =
            readScreenLockStatus()
            ?? .init(requiresPassword: requiresPassword, delaySeconds: seconds("askForPasswordDelay", in: screenDomain))
        return .init(
            automaticLogin: .init(configuredUser: login, currentUser: NSUserName()),
            idleLockPassword: passwordStatus,
            screenSaverStarts: seconds("idleTime", in: screenDomain), displayTurnsOff: displayOffSeconds())
    }

    private static func readScreenLockStatus() -> GuestSessionSettings.IdleLockPassword? {
        let files = FileManager.default
        let work = files.temporaryDirectory.appending(path: "avm-lock-status-\(UUID().uuidString)")
        do {
            try files.createDirectory(
                at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: work) }
            let result = try GuestDeveloperToolsCommand(work: work).run(
                "/usr/sbin/sysadminctl", ["-screenLock", "status"], timeout: .seconds(2))
            return GuestSessionSettings.IdleLockPassword.readingScreenLockStatus(result.output)
        } catch {
            return nil
        }
    }

    private static func seconds(_ key: String, in domain: CFString) -> Int? {
        guard let value = CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber,
            CFGetTypeID(value) != CFBooleanGetTypeID(), let seconds = Int(value.stringValue), seconds >= 0
        else { return nil }
        return seconds
    }

    private static func displayOffSeconds() -> Int? {
        let connection = IOPMFindPowerManagement(0)
        guard connection != 0 else { return nil }
        defer { IOServiceClose(connection) }
        var minutes: UInt = 0
        guard IOPMGetAggressiveness(connection, UInt(kPMMinutesToDim), &minutes) == kIOReturnSuccess,
            minutes <= UInt(Int.max / 60)
        else { return nil }
        return Int(minutes) * 60
    }
}
