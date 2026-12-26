import Foundation

enum GuestAdministratorEnrollmentWire {
    static let port: UInt32 = 51809

    struct Offer: Codable, Equatable, Sendable {
        enum Operation: String, Codable, Sendable { case recheck, update }

        let guest: GuestPasswordRequestWire.Identity
        let plan: UUID
        let hostBoot: UUID
        var operation: Operation?
        var status: GuestAdministratorVerification.Status?

        var isLive: Bool {
            guard let operation, let status else { return false }
            return status.boot == hostBoot && status.account.session.guestBoot == guest.boot
                && status.account.session.user == guest.userID && status.account.username == guest.username
                && (operation == .update || status.saved)
        }

        func summary(vm: String) -> String {
            switch operation {
            case .recheck: "Check the saved password for \(guest.username) in \(vm)?"
            case .update: "Replace the saved password for \(guest.username) in \(vm)?"
            case nil: "Save \(guest.username)’s password in the Mac Keychain for \(vm)?"
            }
        }

        var approvalTitle: String {
            switch operation {
            case .recheck: "Authenticate and Check"
            case .update: "Authenticate and Replace"
            case nil: "Authenticate and Save"
            }
        }
    }

    enum Status: String, Codable, Sendable {
        case approved, denied, expired, unavailable, alreadySaved, saved, verified, rejected
    }

    struct Reply: Codable, Sendable {
        let status: Status
        var challenge: UUID?

        var isApprovalDecision: Bool {
            switch status {
            case .approved: challenge != nil
            case .denied, .expired, .unavailable, .alreadySaved: challenge == nil
            case .saved, .verified, .rejected: false
            }
        }

        var isSubmissionResult: Bool {
            switch status {
            case .saved, .alreadySaved, .unavailable, .verified, .rejected: challenge == nil
            case .approved, .denied, .expired: false
            }
        }
    }

    struct Submission: Codable, Sendable {
        let challenge: UUID
        let password: String

        func matches(_ expected: UUID) -> Bool {
            challenge == expected && GuestAdministratorValidation.supportsPassword(password)
        }
    }
}
