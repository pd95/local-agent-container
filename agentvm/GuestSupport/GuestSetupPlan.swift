import Foundation

struct GuestSetupPlan: Codable, Equatable, Sendable {
    enum Step: String, Codable, CaseIterable, Sendable {
        case restore, administrator, guest, commandLineTools, xcode, homebrew, codex, additionalFiles, restart
        case finalizeRefresh, unattendedUse, software

        init(_ tool: GuestDeveloperTool) {
            switch tool {
            case .commandLineTools: self = .commandLineTools
            case .xcode: self = .xcode
            case .homebrew: self = .homebrew
            case .codex: self = .codex
            }
        }

        var title: String {
            switch self {
            case .restore: "Restore macOS"
            case .administrator: "Set up administrator"
            case .guest: "Connect AgentVM-Guest"
            case .software: "Install Software"
            case .commandLineTools: "Install Command Line Tools"
            case .xcode: "Install Xcode"
            case .homebrew: "Install Homebrew"
            case .codex: "Install Codex CLI"
            case .additionalFiles: "Additional Files"
            case .restart: "Restart VM"
            case .finalizeRefresh: "Shut Down and Finalize"
            case .unattendedUse: "Unattended Use"
            }
        }

        var installationProgress: String {
            switch self {
            case .commandLineTools: "Installing Command Line Tools…"
            case .xcode: "Setting up Xcode…"
            case .homebrew: "Installing and checking Homebrew…"
            case .codex: "Installing and checking Codex CLI…"
            default: "Installing…"
            }
        }
    }

    enum Status: String, Codable, Sendable {
        case pending, waitingForGuest, approval, installing, firstLaunch, paused, complete

        var title: String {
            switch self {
            case .pending: "Pending"
            case .waitingForGuest: "Waiting for AgentVM-Guest"
            case .approval: "Approve in the guest"
            case .installing: "Installing…"
            case .firstLaunch: "Open Xcode to finish setup"
            case .paused: "Needs attention"
            case .complete: "Done"
            }
        }
    }

    struct Entry: Codable, Equatable, Sendable, Identifiable {
        let id: Step
        var status: Status
        var detail: String?
        var version: String?
        var build: String?
        var signedXcode: GuestXcodeBuild?
    }

    let id: UUID
    let bootID: UUID?
    let steps: [Entry]
    var additionalFilesMounted = false
    var toolJobID: UUID?
    var restart: Restart?
    var onlineTools: Set<GuestDeveloperTool>?
    var requiresXcodeSetup: Bool?
    var requiredNetworkOnNextStart: Bool?
    var refresh: GuestRefreshPlan?
    var offersAdministratorEnrollment: Bool?
    var unattendedUse: UnattendedUse?

    enum UnattendedUse: String, Codable, Sendable {
        case pending, configured, keptCurrent
    }

    struct Restart: Codable, Equatable, Sendable {
        var baselineGuestBoot: UUID?
        var baselineConsoleUser: UInt32?
        var verified = false
    }

    struct RestartEvidence: Codable, Equatable, Sendable {
        let guestBoot: UUID
        let consoleUser: UInt32
        var unattendedSettingsReady: Bool?
        var guestSystem: VMGuestSystem?
    }

    var setupStepsComplete: Bool { steps.allSatisfy { $0.status == .complete } }
    var isComplete: Bool {
        refresh == nil && setupStepsComplete && unattendedUse != .pending && restart?.verified != false
    }

    var xcodeFirstLaunch: Entry? {
        if let xcode = refresh?.xcode {
            return .init(
                id: .xcode, status: .firstLaunch, version: xcode.version, build: xcode.build,
                signedXcode: xcode.signedXcode)
        }
        guard let step = self[.xcode], step.status == .firstLaunch else { return nil }
        return step
    }

    var checklist: [Entry] {
        if let refresh {
            return [
                .init(id: .restart, status: refresh.restart.verified ? .complete : .pending),
                .init(id: .finalizeRefresh, status: .pending),
            ]
        }
        var entries = steps
        if let unattendedUse {
            entries.append(
                .init(
                    id: .unattendedUse, status: unattendedUse == .pending ? .pending : .complete,
                    detail: unattendedUse == .keptCurrent ? "Used current settings" : nil))
        }
        if let restart { entries.append(.init(id: .restart, status: restart.verified ? .complete : .pending)) }
        return entries
    }

    subscript(step: Step) -> Entry? { steps.first { $0.id == step } }

    struct Action: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case additionalFilesDone, xcodeReady, keepCurrentUnattendedSettings }

        let planID: UUID
        let bootID: UUID
        let kind: Kind
    }
}

extension GuestSetupPlan.RestartEvidence {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guestBoot = try values.decode(UUID.self, forKey: .guestBoot)
        consoleUser = try values.decode(UInt32.self, forKey: .consoleUser)
        unattendedSettingsReady = try values.decodeIfPresent(Bool.self, forKey: .unattendedSettingsReady)
        guestSystem = try? values.decode(VMGuestSystem.self, forKey: .guestSystem)
    }
}
