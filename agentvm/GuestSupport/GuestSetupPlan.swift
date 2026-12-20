import Foundation

struct GuestSetupPlan: Codable, Equatable, Sendable {
    enum Step: String, Codable, CaseIterable, Sendable {
        case restore, administrator, guest, commandLineTools, xcode, homebrew, codex, additionalFiles, restart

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
            case .commandLineTools: "Install Command Line Tools"
            case .xcode: "Install Xcode"
            case .homebrew: "Install Homebrew"
            case .codex: "Install Codex CLI"
            case .additionalFiles: "Additional Files"
            case .restart: "Restart VM"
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
    }

    let id: UUID
    let bootID: UUID?
    let steps: [Entry]
    var additionalFilesMounted = false
    var toolJobID: UUID?
    var restart: Restart?
    var onlineTools: Set<GuestDeveloperTool>?
    var requiredNetworkOnNextStart: Bool?

    struct Restart: Codable, Equatable, Sendable {
        var baselineGuestBoot: UUID?
        var baselineConsoleUser: UInt32?
        var verified = false
    }

    struct RestartEvidence: Codable, Equatable, Sendable {
        let guestBoot: UUID
        let consoleUser: UInt32
    }

    var setupStepsComplete: Bool { steps.allSatisfy { $0.status == .complete } }
    var isComplete: Bool { setupStepsComplete && restart?.verified != false }

    var checklist: [Entry] {
        guard let restart else { return steps }
        return steps + [.init(id: .restart, status: restart.verified ? .complete : .pending)]
    }

    subscript(step: Step) -> Entry? { steps.first { $0.id == step } }

    struct Action: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case additionalFilesDone, xcodeReady }

        let planID: UUID
        let bootID: UUID
        let kind: Kind
    }
}
