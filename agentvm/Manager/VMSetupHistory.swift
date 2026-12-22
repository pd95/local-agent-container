import Foundation

struct VMSetupHistory: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case savedMediaUnavailable, installerShareUnavailable, installationInterrupted
        case installationCancelled, installationFailed, installationUnverified, retryRequested

        var title: String {
            switch self {
            case .savedMediaUnavailable: "AgentVM could not prepare the saved files. Choose the files again to retry."
            case .installerShareUnavailable: "AgentVM Installers could not be attached. Retry setup."
            case .installationInterrupted: "The VM stopped before installation was verified."
            case .installationCancelled: "Installation was cancelled. Retry setup when you’re ready."
            case .installationFailed: "Installation failed. Review the Developer Tools result before retrying."
            case .installationUnverified: "AgentVM could not verify the installation. Review it in the guest."
            case .retryRequested: "Ready to retry on the next start."
            }
        }

        init?(report: GuestDeveloperToolsReport) {
            switch report.phase {
            case .waitingForGuest, .approval, .installing: return nil
            case .complete, .interrupted: self = .installationUnverified
            case .cancelled: self = .installationCancelled
            case .failed: self = .installationFailed
            }
        }
    }

    struct Event: Codable, Equatable, Sendable {
        let status: GuestSetupPlan.Status
        let date: Date
        var reason: Reason?
    }

    struct Entry: Codable, Equatable, Sendable {
        let step: GuestSetupPlan.Step
        let latest: Event
        var previousFailure: Event?
    }

    private var entries: [GuestSetupPlan.Step: Entry] = [:]

    var isEmpty: Bool { entries.isEmpty }

    init() {}

    init(from decoder: any Decoder) throws {
        // History is optional. A malformed entry must not prevent setup from resuming.
        guard let container = try? decoder.singleValueContainer(),
            let decoded = try? container.decode([Entry].self), decoded.count <= GuestSetupPlan.Step.allCases.count,
            Set(decoded.map(\.step)).count == decoded.count,
            decoded.allSatisfy({ $0.previousFailure.map { $0.status == .paused } ?? true })
        else { return }
        entries = Dictionary(uniqueKeysWithValues: decoded.map { ($0.step, $0) })
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(GuestSetupPlan.Step.allCases.compactMap { entries[$0] })
    }

    subscript(_ step: GuestSetupPlan.Step) -> Entry? { entries[step] }

    mutating func record(_ step: GuestSetupPlan.Step, event: Event) {
        let entry = entries[step]
        guard entry?.latest.status != event.status else { return }
        let previousFailure = entry?.latest.status == .paused ? entry?.latest : entry?.previousFailure
        entries[step] = Entry(step: step, latest: event, previousFailure: previousFailure)
    }
}
