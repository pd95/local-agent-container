import Foundation
import IOKit.pwr_mgt
import Security
import SystemConfiguration

struct GuestNameSync {
    private static let attemptKey = "guestSetup.nameAttempt"
    private var attempted: GuestComputerName?
    private var rejected = false
    private(set) var lockReview: GuestComputerName.LockReview?

    var reading: GuestComputerName.Reading {
        .init(
            computer: SCDynamicStoreCopyComputerName(nil, nil) as String?,
            local: SCDynamicStoreCopyLocalHostName(nil) as String?,
            attempted: attempted, rejected: attempted == nil ? nil : rejected,
            keptCurrent: lockReview.flatMap { decision(for: $0) == "kept" ? $0 : nil })
    }

    mutating func apply(_ target: GuestComputerName) {
        guard target.isValid else { return }
        lockReview = target.lockReview
        guard attempted?.sameNames(as: target) != true else { return }
        if reading.matches(target) {
            attempted = nil
            return
        }
        attempted = target
        if let data = UserDefaults.standard.data(forKey: Self.attemptKey),
            let saved = try? JSONDecoder().decode(GuestComputerName.self, from: data), saved.sameNames(as: target)
        {
            rejected = true
            return
        }
        if let data = try? JSONEncoder().encode(target) {
            UserDefaults.standard.set(data, forKey: Self.attemptKey)
        }
        rejected = !Self.write(target)
    }

    var needsReview: GuestComputerName? {
        guard let attempted, !reading.matches(attempted) else { return nil }
        return attempted
    }

    private func decisionKey(_ review: GuestComputerName.LockReview) -> String {
        "guestSetup.lock.\(review.vm).\(review.login.accountID)"
    }

    private func decision(for review: GuestComputerName.LockReview) -> String? {
        UserDefaults.standard.string(forKey: decisionKey(review))
    }

    func needsLockReview(_ settings: GuestSessionSettings?) -> Bool {
        guard let review = lockReview, let settings, settings.login == review.login,
            GuestBoot.consoleUser == review.login.user, settings.automaticLogin == .thisUser,
            decision(for: review) == nil
        else { return false }
        if settings.idleLockPassword == .never {
            UserDefaults.standard.set("verified", forKey: decisionKey(review))
        }
        if case .after = settings.idleLockPassword {
            UserDefaults.standard.set("verified", forKey: decisionKey(review))
        }
        return settings.idleLockPassword == .immediately
    }

    func keepCurrentLock(_ settings: GuestSessionSettings?) {
        guard let review = lockReview, needsLockReview(settings) else { return }
        UserDefaults.standard.set("kept", forKey: decisionKey(review))
    }

    func shouldPresentReview(session: GuestShutdown.Session, needsLock: Bool) -> Bool {
        let defaults = UserDefaults.standard
        var show = false
        if let review = lockReview {
            let key = "guestSetup.firstLogin.\(review.vm)"
            if defaults.string(forKey: key) == nil {
                defaults.set(session.guestBoot.uuidString, forKey: key)
            }
            if needsLock, defaults.string(forKey: key) == session.guestBoot.uuidString {
                let presented = decisionKey(review) + ".presented"
                show = !defaults.bool(forKey: presented)
                defaults.set(true, forKey: presented)
            }
        }
        if let target = needsReview {
            let key = "guestSetup.namesPresented.\(target.local)"
            if defaults.string(forKey: key) != target.computer {
                defaults.set(target.computer, forKey: key)
                show = true
            }
        }
        return show
    }

    static func applyWithApproval(_ target: GuestComputerName) -> Bool {
        guard target.isValid else { return false }
        var authorization: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &authorization) == errAuthorizationSuccess,
            let authorization
        else { return false }
        defer { AuthorizationFree(authorization, []) }
        guard
            let preferences = SCPreferencesCreateWithAuthorization(
                nil, "AgentVM-Guest" as CFString, nil, authorization)
        else { return false }
        return write(target, preferences: preferences)
    }

    private static func write(_ target: GuestComputerName) -> Bool {
        guard let preferences = SCPreferencesCreate(nil, "AgentVM-Guest" as CFString, nil) else { return false }
        return write(target, preferences: preferences)
    }

    private static func write(_ target: GuestComputerName, preferences: SCPreferences) -> Bool {
        guard SCPreferencesLock(preferences, false) else { return false }
        defer { SCPreferencesUnlock(preferences) }
        let encoding = CFStringBuiltInEncodings.UTF8.rawValue
        return SCPreferencesSetComputerName(preferences, target.computer as CFString, encoding)
            && SCPreferencesSetLocalHostName(preferences, target.local as CFString)
            && SCPreferencesCommitChanges(preferences) && SCPreferencesApplyChanges(preferences)
    }
}

enum GuestSessionSettingsReader {
    static func read() async -> GuestSessionSettings {
        await Task.detached(priority: .utility) { readSettings() }.value
    }

    private static func readSettings() -> GuestSessionSettings {
        let loginDomain = "com.apple.loginwindow" as CFString
        let login = CFPreferencesCopyAppValue("autoLoginUser" as CFString, loginDomain) as? String
        let screenDomain = "com.apple.screensaver" as CFString
        // Preference values may survive a change to the effective lock policy.
        let passwordStatus = readScreenLockStatus() ?? .unavailable
        let user = geteuid()
        let account = GuestLocalAdministrator.accountID(username: NSUserName(), uid: user)
        let owner = account.map { GuestSessionSettings.Login(user: user, accountID: $0) }
        return .init(
            login: owner,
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
