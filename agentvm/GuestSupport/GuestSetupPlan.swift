import Foundation

struct GuestSetupPlan: Codable, Equatable, Sendable {
    enum Step: String, Codable, CaseIterable, Sendable {
        case restore, administrator, guest, commandLineTools, xcode, additionalFiles

        init(_ tool: GuestDeveloperTool) {
            self = tool == .xcode ? .xcode : .commandLineTools
        }

        var title: String {
            switch self {
            case .restore: "Restore macOS"
            case .administrator: "Set up administrator"
            case .guest: "Connect AgentVM-Guest"
            case .commandLineTools: "Install Command Line Tools"
            case .xcode: "Install Xcode"
            case .additionalFiles: "Additional Files"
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

    var isComplete: Bool { steps.allSatisfy { $0.status == .complete } }

    subscript(step: Step) -> Entry? { steps.first { $0.id == step } }

    struct Action: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case additionalFilesDone, xcodeReady }

        let planID: UUID
        let bootID: UUID
        let kind: Kind
    }
}
