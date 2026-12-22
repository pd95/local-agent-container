import Foundation

struct VMSetupRestart: Codable, Equatable, Sendable {
    private(set) var baseline: GuestSetupPlan.RestartEvidence?
    private(set) var verifiedGuestBoot: UUID?

    var snapshot: GuestSetupPlan.Restart {
        .init(
            baselineGuestBoot: baseline?.guestBoot, baselineConsoleUser: baseline?.consoleUser,
            verified: verifiedGuestBoot != nil)
    }

    mutating func observe(_ evidence: GuestSetupPlan.RestartEvidence) {
        guard verifiedGuestBoot == nil, evidence.consoleUser != 0 else { return }
        if let baseline {
            guard baseline.consoleUser == evidence.consoleUser, baseline.guestBoot != evidence.guestBoot else { return }
            verifiedGuestBoot = evidence.guestBoot
        } else {
            baseline = evidence
        }
    }
}
