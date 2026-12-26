import Darwin
import Foundation

enum GuestPasswordRequestWire {
    enum Action: String, Codable, Sendable { case request, check, cancel, copy }
    enum Status: String, Codable, Sendable { case waiting, approved, denied, expired, unavailable, copied }

    struct Identity: Codable, Equatable, Sendable {
        let id: UUID
        let boot: UUID
        let userID: UInt32
        let username: String
        var accountID: UUID?

        var isValid: Bool {
            userID != 0 && (1...255).contains(username.utf8.count)
                && !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    struct Request: Codable, Sendable {
        let identity: Identity
        let action: Action
    }

    struct Reply: Codable, Sendable {
        let status: Status
        var password: String?

        var isValid: Bool {
            status == .copied ? password.map(GuestAdministratorValidation.supportsPassword) == true : password == nil
        }
    }

    static let port: UInt32 = 51808

    static func exchange(_ request: Request) -> Reply? {
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let deadline = ContinuousClock.now + .seconds(2)
        guard GuestSocketIO.prepare(descriptor),
            GuestSocketIO.connectToHost(descriptor, port: port, deadline: deadline),
            GuestSocketIO.writeMessage(request, on: descriptor, deadline: deadline),
            let reply = GuestSocketIO.readMessage(Reply.self, on: descriptor, deadline: deadline), reply.isValid,
            reply.status != .copied || request.action == .copy
        else { return nil }
        return reply
    }
}
