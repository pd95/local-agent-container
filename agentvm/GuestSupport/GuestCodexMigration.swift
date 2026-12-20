import Darwin
import Foundation

enum GuestCodexMigration {
    static let currentFormat = 2
    enum Role: String, Codable, Sendable {
        case export, `import`
    }

    enum Outcome: String, Codable, Sendable {
        case complete, codexOpen, noCodexHome, differentAccount, existingHistory, unsupportedHistory, guestUnavailable
        case preservedTarget, existingSignIn, oldCapture, failed

        var message: String {
            switch self {
            case .complete: "Codex data copied."
            case .codexOpen: "Quit Codex and its background server in the guest, then try again."
            case .noCodexHome: "Sign in to the original guest account that uses Codex, then try again."
            case .differentAccount: "Sign in to the replacement with the same macOS account name, then try again."
            case .existingHistory: "The replacement already has Codex conversations. Both copies were kept."
            case .unsupportedHistory: "AgentVM could not copy this Codex folder safely. The original is available."
            case .guestUnavailable: "Open the current AgentVM-Guest in the VM and try again."
            case .preservedTarget:
                "The previous Codex data was kept in a hidden .agentvm-codex-import folder in the guest’s home."
            case .existingSignIn: "The replacement has a different Codex sign-in. Sign out there before importing."
            case .oldCapture: "Copy Codex data from the original again to include its full folder and saved sign-in."
            case .failed: "Codex data could not be copied. Try again from Manager."
            }
        }
    }

    struct Request: Codable, Equatable, Sendable {
        let id: UUID
        let replacement: UUID
        let boot: UUID
        let role: Role
        var format: Int? = GuestCodexMigration.currentFormat
    }

    struct Receipt: Codable, Equatable, Sendable {
        let request: Request
        let outcome: Outcome
    }

    struct Failure: Error {
        let outcome: Outcome
        let location: String

        init(_ outcome: Outcome, file: String = #fileID, line: Int = #line) {
            self.outcome = outcome
            location = "\(file):\(line)"
        }
    }

    static let requestShare = "AgentVM Codex Request"
    static let dataShare = "AgentVM Codex Data"
    static let resultShare = "AgentVM Codex Result"
    static let shareNames = [requestShare, dataShare, resultShare]
    static let requestName = "request.json"
    static let receiptName = "receipt.json"
    static let claimName = "claim"
    static let payloadName = "payload"

    static func shareName(_ name: String, for request: Request) -> String {
        "\(name) \(request.id.uuidString)"
    }

    static func share(_ name: String, for request: Request) -> URL {
        GuestDeveloperToolsJob.guestVolume.appending(path: shareName(name, for: request), directoryHint: .isDirectory)
    }

    static func read<Value: Decodable>(_ type: Value.Type, at url: URL, limit: Int = 4096) throws -> Value {
        let (file, count) = try GuestDeveloperToolsJob.openFile(url)
        defer { try? file.close() }
        guard count <= limit, let data = try file.read(upToCount: limit + 1), data.count == count else {
            throw Failure(.failed)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
}
