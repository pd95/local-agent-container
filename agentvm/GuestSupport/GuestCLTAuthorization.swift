import Darwin
import Foundation

enum GuestCLTAuthorization {
    struct Request: Codable, Equatable, Sendable {
        let job: UUID
        let manifestDigest: String
        let username: String
    }

    struct Grant: Codable, Sendable {
        let vm: UUID
        let machineIdentifier: String
        let request: Request
        let password: String

        var isValid: Bool {
            GuestCLTAuthorization.supportsPassword(password) && GuestDeveloperToolsJob.isDigest(machineIdentifier)
        }
    }

    private struct Reply: Codable {
        let password: String
    }

    static let port: UInt32 = 51807
    static let maximumBytes = 2048

    static func readRequest(on descriptor: Int32, deadline: ContinuousClock.Instant) -> Request? {
        read(Request.self, on: descriptor, deadline: deadline)
    }

    static func sendPassword(_ password: String, on descriptor: Int32, deadline: ContinuousClock.Instant) {
        _ = write(Reply(password: password), on: descriptor, deadline: deadline)
    }

    static func requestPassword(_ request: Request) -> String? {
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let deadline = ContinuousClock.now + .seconds(2)
        guard GuestSocketIO.prepare(descriptor),
            GuestSocketIO.connectToHost(descriptor, port: port, deadline: deadline),
            write(request, on: descriptor, deadline: deadline),
            let reply = read(Reply.self, on: descriptor, deadline: deadline), supportsPassword(reply.password)
        else { return nil }
        return reply.password
    }

    static func supportsPassword(_ password: String) -> Bool {
        !password.isEmpty && password.utf8.count <= 256 && !password.contains("\0")
            && !password.contains("\n") && !password.contains("\r")
    }

    private static func read<Value: Decodable>(
        _ type: Value.Type, on descriptor: Int32, deadline: ContinuousClock.Instant
    ) -> Value? {
        guard let header = GuestSocketIO.read(count: 2, on: descriptor, deadline: deadline) else { return nil }
        let count = Int(header[0]) * 256 + Int(header[1])
        guard (1...maximumBytes).contains(count),
            let body = GuestSocketIO.read(count: count, on: descriptor, deadline: deadline)
        else { return nil }
        return try? JSONDecoder().decode(type, from: Data(body))
    }

    private static func write<Value: Encodable>(
        _ value: Value, on descriptor: Int32, deadline: ContinuousClock.Instant
    ) -> Bool {
        guard let body = try? JSONEncoder().encode(value), (1...maximumBytes).contains(body.count) else { return false }
        let header = [UInt8(body.count / 256), UInt8(body.count % 256)]
        return GuestSocketIO.write(header + body, on: descriptor, deadline: deadline)
    }
}
