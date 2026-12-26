import Darwin
import Foundation
import OpenDirectory

enum GuestCLTAuthorization {
    enum VerificationFailure {
        case credentialsInvalid, nodeUnavailable, accountUnavailable, accountMissing
        case userMismatch, verificationUnavailable

        enum Stage { case node, account, password }

        static func classify(_ error: NSError, at stage: Stage) -> Self {
            if stage == .node { return .nodeUnavailable }
            if error.domain == ODFrameworkErrorDomain {
                switch error.code {
                case Int(kODErrorRecordNoLongerExists.rawValue), Int(kODErrorCredentialsAccountNotFound.rawValue):
                    return .accountMissing
                case Int(kODErrorCredentialsInvalid.rawValue) where stage == .password:
                    return .credentialsInvalid
                default: break
                }
            }
            return stage == .account ? .accountUnavailable : .verificationUnavailable
        }

        static func checkUser(_ value: String?, expected: uid_t, console: uid_t?) -> Self? {
            guard let value, let uid = uid_t(value) else { return .accountUnavailable }
            return uid != 0 && uid == expected && uid == console ? nil : .userMismatch
        }
    }

    struct Request: Codable, Equatable, Sendable {
        let job: UUID
        let manifestDigest: String
        let username: String
        var accountID: UUID?

        func accepts(_ request: Self) -> Bool {
            job == request.job && manifestDigest == request.manifestDigest && username == request.username
                && (accountID == nil || accountID == request.accountID)
        }
    }

    struct Grant: Codable, Sendable {
        let vm: UUID
        let machineIdentifier: String
        let request: Request
        let password: String
        var generation: UUID?

        var isValid: Bool {
            GuestCLTAuthorization.supportsPassword(password) && GuestDeveloperToolsJob.isDigest(machineIdentifier)
        }

        func authorizes(_ job: GuestDeveloperToolsJob, digest: String) -> Bool {
            isValid && job.isValid && job.isLocalCLTOnly && job.usesSavedAdministrator == true
                && job.id == request.job && request.manifestDigest == digest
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
