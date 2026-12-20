import Foundation

enum GuestAdministratorEnrollmentWire {
    static let port: UInt32 = 51809

    struct Offer: Codable, Equatable, Sendable {
        let guest: GuestPasswordRequestWire.Identity
        let plan: UUID
        let hostBoot: UUID
    }

    enum Status: String, Codable, Sendable {
        case approved, denied, expired, unavailable, alreadySaved, saved
    }

    struct Reply: Codable, Sendable {
        let status: Status
        var challenge: UUID?

        var isApprovalDecision: Bool {
            switch status {
            case .approved: challenge != nil
            case .denied, .expired, .unavailable, .alreadySaved: challenge == nil
            case .saved: false
            }
        }

        var isSubmissionResult: Bool {
            switch status {
            case .saved, .alreadySaved, .unavailable: challenge == nil
            case .approved, .denied, .expired: false
            }
        }
    }

    struct Submission: Codable, Sendable {
        let challenge: UUID
        let password: String

        func matches(_ expected: UUID) -> Bool {
            challenge == expected && GuestCLTAuthorization.supportsPassword(password)
        }
    }
}
