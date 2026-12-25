import Foundation

struct GuestXcodeMCP: Codable, Equatable, Sendable {
    enum Policy: String, Codable, Sendable {
        case ordinary
        case allAgents = "all-agents"

        var permission: Permission { self == .ordinary ? .ordinary : .allAgents }
    }

    struct Change: Codable, Sendable {
        let id: UUID
        let expected: GuestXcodeMCP
        let policy: Policy
        let administrator: String

        func accepts(_ current: GuestXcodeMCP) -> Bool {
            current.canChange && current.matchesInstallation(expected) && current.permission == expected.permission
        }
    }

    struct Result: Codable, Sendable {
        let id: UUID
        let status: GuestXcodeMCP?
        let error: String?
        var accountID: UUID?
    }

    enum AuthorizationFailure: Int32 {
        case invalidInput = 10
        case accountChanged = 11
        case pipeUnavailable = 12
        case launchFailed = 13
        case writeFailed = 14
        case timedOut = 15
        case interrupted = 16
        case sudoFailed = 17
        case authenticationRejected = 18
        case missingPassword = 19
        case terminalRequired = 20
        case policyDenied = 21
        case selectionUnavailable = 40
        case selectionChanged = 41
        case commandFailed = 42

        static func fromSudo(_ status: Int32, diagnostic: SudoDiagnostic = .init()) -> Self {
            switch status {
            case selectionUnavailable.rawValue: .selectionUnavailable
            case selectionChanged.rawValue: .selectionChanged
            case commandFailed.rawValue: .commandFailed
            default: diagnostic.failure
            }
        }

        var message: String {
            switch self {
            case .invalidInput: "AgentVM-Guest could not validate the Xcode MCP request."
            case .accountChanged: "The guest boot or signed-in administrator changed."
            case .pipeUnavailable: "AgentVM-Guest could not prepare the private authorization pipe."
            case .launchFailed: "AgentVM-Guest could not start guest sudo."
            case .writeFailed: "AgentVM-Guest could not send the credential to guest sudo."
            case .timedOut: "Guest sudo timed out. Check Xcode MCP status before retrying."
            case .interrupted: "Guest authorization ended unexpectedly. Check Xcode MCP status before retrying."
            case .sudoFailed: "Guest sudo did not confirm authorization or start the Xcode command."
            case .authenticationRejected: "Guest sudo rejected the authentication attempt."
            case .missingPassword: "Guest sudo asked for a password but reported that none was available."
            case .terminalRequired: "Guest sudo requires an interactive terminal for authorization."
            case .policyDenied: "Guest sudo denied the administrator or command under its authorization policy."
            case .selectionUnavailable: "The administrator process could not read the selected Xcode."
            case .selectionChanged: "The administrator process selected a different Xcode installation."
            case .commandFailed: "The guest’s xcrun mcp-server enable command failed."
            }
        }
    }

    // Only fixed categories cross the worker boundary. Never display or persist sudo output.
    struct SudoDiagnostic {
        private static let limit = 4096
        private var bytes = Data()
        private var truncated = false

        mutating func append(_ chunk: ArraySlice<UInt8>) {
            guard !truncated else { return }
            guard chunk.count <= Self.limit - bytes.count else {
                truncated = true
                bytes.removeAll()
                return
            }
            bytes.append(contentsOf: chunk)
        }

        var failure: AuthorizationFailure {
            guard !truncated else { return .sudoFailed }
            let lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n")
            if lines.contains("Sorry, try again.") || lines.contains("sudo: 1 incorrect password attempt") {
                return .authenticationRejected
            }
            if lines.contains("sudo: no password was provided") || lines.contains("sudo: a password is required") {
                return .missingPassword
            }
            if lines.contains("sudo: sorry, you must have a tty to run sudo")
                || lines.contains(where: { $0.hasPrefix("sudo: a terminal is required to read the password;") })
            {
                return .terminalRequired
            }
            if lines.contains(where: { $0.hasSuffix(" is not in the sudoers file.") })
                || lines.contains(where: { $0.hasPrefix("sudo: user ") && $0.contains(" is not allowed to execute ") })
            {
                return .policyDenied
            }
            return .sudoFailed
        }
    }

    struct AuthorizationInput: Codable {
        let change: Change
        let password: String

        // A passwordless sudo policy can leave the entire input line unread.
        // Replace stdin before running even the installation check.
        private static let command = """
            set -eu
            exec </dev/null
            unset DEVELOPER_DIR
            selected=$(/usr/bin/xcode-select -p) || exit 40
            [ "$selected" = "$1" ] || exit 41
            # Keep sudo's invoking-user identity for mcp-server.
            export DEVELOPER_DIR="$1"
            shift
            /usr/bin/xcrun mcp-server enable "$@" || exit 42
            """

        func sendPassword(to writer: FileHandle) throws {
            defer { try? writer.close() }
            try writer.write(contentsOf: Data("\(password)\n".utf8))
        }

        var arguments: [String] {
            var args = [
                "-k", "-S", "-p", "", "--", "/bin/sh", "-c", Self.command, "agentvm-xcode-mcp",
                change.expected.developerDirectory,
            ]
            if change.policy == .allAgents { args.append("--unsafe-always-allow-all-agents") }
            return args
        }
    }

    enum Permission: String, Codable, Sendable {
        case ordinary, allAgents, disabled, unsupported, unavailable

        var title: String {
            switch self {
            case .ordinary: "Enabled · Per-agent approval"
            case .allAgents: "Enabled · All agents preapproved"
            case .disabled: "Disabled"
            case .unsupported: "Requires full Xcode 27 or later"
            case .unavailable: "Couldn’t verify"
            }
        }
    }

    let session: GuestExecWire.Session
    let developerDirectory: String
    let version: String?
    let build: String?
    let permission: Permission
    let serverRunning: Bool?

    var isValid: Bool {
        session.effectiveUser != 0 && session.version == GuestExecWire.version
            && developerDirectory.hasPrefix("/") && developerDirectory.utf8.count <= 512
            && developerDirectory.rangeOfCharacter(from: .controlCharacters) == nil
            && (build.map(GuestDetails.isVersionText) ?? true)
            && (version.map(GuestDetails.isVersionText) ?? (permission == .unsupported || permission == .unavailable))
    }

    var installation: String {
        guard let version else { return developerDirectory }
        let release = build.map { "\(version) (\($0))" } ?? version
        return "Xcode \(release) · \(developerDirectory)"
    }

    var canChange: Bool {
        isValid && [.ordinary, .allAgents, .disabled].contains(permission)
    }

    func matchesInstallation(_ other: Self) -> Bool {
        session == other.session && developerDirectory == other.developerDirectory
            && version == other.version && build == other.build
    }

    var summary: String {
        guard let serverRunning else { return permission.title }
        return "\(permission.title) · Server \(serverRunning ? "running" : "stopped")"
    }

    static func parse(_ output: String) -> (permission: Permission, running: Bool?) {
        let lines = output.split(whereSeparator: \.isNewline)
        let permissions = lines.filter { $0.hasPrefix("Permission:") }
        guard permissions.count == 1 else { return (.unavailable, nil) }
        let permission: Permission
        switch permissions[0] {
        case "Permission: enabled": permission = .ordinary
        case "Permission: enabled (--unsafe-always-allow-all-agents)": permission = .allAgents
        case "Permission: disabled": permission = .disabled
        default: return (.unavailable, nil)
        }
        let activity = lines.filter { $0 == "mcp-server: running" || $0 == "mcp-server: not running" }
        return (permission, activity.count == 1 ? activity[0] == "mcp-server: running" : nil)
    }
}
