import Foundation

struct GuestRefreshPlan: Codable, Equatable, Sendable {
    enum ToolStatus: String, Codable, Sendable { case working, needsAttention }
    enum Shutdown: String, Codable, Sendable { case requested, tryAgain }

    struct Xcode: Codable, Equatable, Sendable {
        let version: String
        let build: String
        var signedXcode: GuestXcodeBuild?
    }

    struct Action: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case finalize }

        let id: UUID
        let planID: UUID
        let bootID: UUID
        let kind: Kind
        let guest: GuestSetupPlan.RestartEvidence
        var session: GuestShutdown.Session?
    }

    var restart: GuestSetupPlan.Restart
    var verifiedGuest: GuestSetupPlan.RestartEvidence?
    var tools: ToolStatus?
    var shutdown: Shutdown?
    var handledFinalizeID: UUID?
}
