import Foundation

enum GuestShutdown {
    struct Session: Codable, Equatable, Sendable {
        let guestBoot: UUID
        let user: UInt32
        let app: UUID
    }

    struct Request: Codable, Equatable, Sendable {
        let id: UUID
        let hostBoot: UUID
        let session: Session
    }

    enum Outcome: String, Codable, Sendable {
        case submitted, denied, failed, unconfirmed, busy
    }

    struct Result: Codable, Equatable, Sendable {
        let request: Request
        let outcome: Outcome
        var canceled: Bool?
    }
}
