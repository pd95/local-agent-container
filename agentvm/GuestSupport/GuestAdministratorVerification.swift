import Foundation

enum GuestAdministratorVerification {
    static let port: UInt32 = 51810

    struct Account: Codable, Equatable, Sendable {
        let session: GuestShutdown.Session
        let username: String
        var accountID: UUID?

        var isValid: Bool {
            session.user != 0 && (1...255).contains(username.utf8.count)
                && !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    enum Result: String, Codable, Sendable {
        case verified, rejected, unavailable

        var title: String {
            switch self {
            case .verified: "Verified"
            case .rejected: "Password rejected"
            case .unavailable: "Unable to check"
            }
        }
    }

    struct Status: Codable, Equatable, Sendable {
        let boot: UUID
        let account: Account
        let saved: Bool
        let generation: UUID?
        var result: Result?
        var canVerify = true

        func matchesEntry(_ other: Self) -> Bool {
            boot == other.boot && account == other.account && saved == other.saved && generation == other.generation
        }
    }

    struct Request: Codable, Equatable, Sendable {
        let id: UUID
        let boot: UUID
        let account: Account
    }

    struct Reply: Codable, Equatable, Sendable {
        let request: Request
        let result: Result
    }
}
