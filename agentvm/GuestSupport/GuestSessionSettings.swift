import Foundation

struct GuestSessionSettings: Codable, Equatable, Sendable {
    struct Login: Codable, Equatable, Sendable {
        let user: UInt32
        let accountID: UUID
    }

    var login: Login?
    var automaticLogin = AutomaticLogin.unavailable
    var idleLockPassword = IdleLockPassword.unavailable
    var screenSaverStarts: Int?
    var displayTurnsOff: Int?
    var screenSaverText: String { Self.idleTimerText(seconds: screenSaverStarts) }
    var displayOffText: String { Self.idleTimerText(seconds: displayTurnsOff) }

    var isValid: Bool {
        if case .after(let seconds) = idleLockPassword, !(1..<Int(Int32.max)).contains(seconds) { return false }
        return [screenSaverStarts, displayTurnsOff].compactMap { $0 }.allSatisfy { (0...Int(Int32.max)).contains($0) }
    }

    var unattendedReadiness: Bool? {
        if automaticLogin == .thisUser, idleLockPassword == .never { return true }
        if automaticLogin == .off || automaticLogin == .otherUser { return false }
        if idleLockPassword != .never, idleLockPassword != .unavailable { return false }
        return nil
    }

    var settingsPanesToReview: [SettingsPane] {
        var panes: [SettingsPane] = []
        if automaticLogin == .off || automaticLogin == .otherUser { panes.append(.usersAndGroups) }
        if idleLockPassword != .never && idleLockPassword != .unavailable { panes.append(.lockScreen) }
        return panes
    }

    enum SettingsPane: String, Hashable, Sendable {
        case usersAndGroups = "com.apple.Users-Groups-Settings.extension"
        case lockScreen = "com.apple.Lock-Screen-Settings.extension"
        case softwareUpdate = "com.apple.Software-Update-Settings.extension"
        case privacy = "com.apple.settings.PrivacySecurity.extension"
        case accessibility = "com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"

        var url: URL? { URL(string: "x-apple.systempreferences:\(rawValue)") }

        var buttonTitle: String {
            switch self {
            case .usersAndGroups: "Open Users & Groups…"
            case .lockScreen: "Open Lock Screen Settings…"
            case .softwareUpdate: "Open Software Update…"
            case .privacy: "Open Privacy & Security…"
            case .accessibility: "Review App Access…"
            }
        }
    }

    static func accessibilityGuidance(for os: OperatingSystemVersion, allowed: Bool) -> String {
        if offersAppControlScopes(on: os) {
            let panel = "Privacy & Security → System & App Protection Override"
            if allowed {
                return "In \(panel), use ⓘ to review selected apps. "
                    + "To revoke or change scope, remove AgentVM-Guest with −. Add it again only if needed."
            }
            return "In \(panel), choose + → Recently Requested → AgentVM-Guest. "
                + "If already listed, use ⓘ. If unavailable, check Accessibility or continue without access."
        }
        if allowed { return "Review AgentVM-Guest in Privacy & Security → Accessibility." }
        return "In Privacy & Security → Accessibility, enable AgentVM-Guest. "
            + "If needed, use + to add ~/Applications/AgentVM-Guest.app. "
            + "This permits control of other apps in this VM. If unavailable, continue without access."
    }

    static func offersAppControlScopes(on os: OperatingSystemVersion) -> Bool {
        os.majorVersion > 27 || (os.majorVersion == 27 && os.minorVersion >= 3)
    }

    static func idleTimerText(seconds: Int?) -> String {
        guard let seconds else { return "Unavailable" }
        return seconds == 0 ? "Never" : "After " + durationText(seconds)
    }

    private static func durationText(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds]))
    }

    enum AutomaticLogin: String, Codable, Sendable {
        case thisUser, otherUser, off, unavailable

        var text: String {
            switch self {
            case .thisUser: "Configured for this user"
            case .otherUser: "Configured for another user"
            case .off: "Off"
            case .unavailable: "Unavailable"
            }
        }

        init(configuredUser: String?, currentUser: String) {
            guard let configuredUser else {
                self = .unavailable
                return
            }
            if configuredUser.isEmpty {
                self = .off
            } else {
                self = configuredUser == currentUser ? .thisUser : .otherUser
            }
        }
    }

    enum IdleLockPassword: Codable, Hashable, Sendable {
        case after(seconds: Int)
        case immediately, never, unavailable

        var text: String {
            switch self {
            case .immediately: "Immediately"
            case .after(let seconds): "After " + GuestSessionSettings.durationText(seconds)
            case .never: "Never"
            case .unavailable: "Unavailable"
            }
        }

        init(requiresPassword: Bool?, delaySeconds: Int?) {
            if requiresPassword == false {
                self = .never
                return
            }
            guard requiresPassword == true, let delaySeconds, (0...Int(Int32.max)).contains(delaySeconds) else {
                self = .unavailable
                return
            }
            switch delaySeconds {
            case 0: self = .immediately
            case Int(Int32.max): self = .never
            default: self = .after(seconds: delaySeconds)
            }
        }

        static func readingScreenLockStatus(_ output: String) -> Self? {
            let results: [Self] = output.split(whereSeparator: \.isNewline).compactMap { line in
                let message = line.lowercased().trimmingCharacters(in: .whitespaces)
                if message.hasSuffix("screenlock is off") || message.hasSuffix("screenlock is disabled") {
                    return .never
                }
                guard let status = message.range(of: "screenlock delay is ") else { return nil }
                let delay = message[status.upperBound...]
                switch delay {
                case "off", "never": return .never
                case "immediate": return .immediately
                default:
                    guard delay.hasSuffix(" seconds"), let seconds = Int(delay.dropLast(" seconds".count)),
                        (0...Int(Int32.max)).contains(seconds)
                    else { return nil }
                    return Self(requiresPassword: true, delaySeconds: seconds)
                }
            }
            let unique = Set(results)
            return unique.count == 1 ? results.first : nil
        }
    }
}
