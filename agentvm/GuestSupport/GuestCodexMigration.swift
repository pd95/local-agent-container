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
                "AgentVM kept the Codex folders. Check the hidden .agentvm-codex-import folder in the guest’s home."
            case .existingSignIn: "The replacement has a different Codex sign-in. Sign out there before importing."
            case .oldCapture: "Copy Codex data from the original again to include its full folder and saved sign-in."
            case .failed: "Codex data could not be copied. Try again from Manager."
            }
        }
    }

    struct Request: Codable, Equatable, Sendable {
        struct ImportOrigin: Codable, Equatable, Sendable {
            let id: UUID
            let boot: UUID
        }

        let id: UUID
        let replacement: UUID
        let boot: UUID
        let role: Role
        var format: Int? = GuestCodexMigration.currentFormat
        var recoveryVersion: Int?
        var importOrigin: ImportOrigin?

        var canRecover: Bool {
            recoveryVersion == 1 || (recoveryVersion == 2 && role == .import)
        }

        var stagingOrigin: ImportOrigin { importOrigin ?? .init(id: id, boot: boot) }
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

    static func performRequest(
        _ request: Request, in home: URL, writingTo results: URL,
        stillMounted: () -> Bool, work: () throws -> Void
    ) -> Bool {
        let lock = home.appending(path: ".agentvm-codex-transfer.lock")
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o077 == 0, info.st_nlink == 1, flock(descriptor, LOCK_EX | LOCK_NB) == 0, stillMounted()
        else { return false }

        let receiptFile = results.appending(path: receiptName)
        if let receipt = try? read(Receipt.self, at: receiptFile), receipt.request == request { return true }
        if request.canRecover {
            guard admitRecovery(in: results, user: geteuid()) else { return false }
        } else {
            // Legacy hosts and workers use a one-shot claim. Only a recoverable request can adopt interrupted work.
            let claim = results.appending(path: claimName)
            let fd = open(claim.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            close(fd)
        }

        let saved = home.appending(path: ".agentvm-codex-transfer-result.json")
        do {
            let receipt: Receipt
            if request.canRecover, let previous = try? read(Receipt.self, at: saved), previous.request == request {
                receipt = previous
            } else {
                let outcome: Outcome
                do {
                    try work()
                    outcome = .complete
                } catch let failure as Failure {
                    outcome = failure.outcome
                } catch {
                    outcome = .failed
                }
                receipt = Receipt(request: request, outcome: outcome)
                if request.canRecover { try write(receipt, to: saved) }
            }
            guard stillMounted() else { return false }
            try write(receipt, to: receiptFile)
            return true
        } catch {
            return false
        }
    }

    static func admitRecovery(in results: URL, user: uid_t) -> Bool {
        // The link's value binds this result share to the first console account without following the link.
        let claim = results.appending(path: claimName)
        let owner = "uid-\(user)"
        if symlink(owner, claim.path) == 0 { return true }
        guard errno == EEXIST else { return false }
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = bytes.withUnsafeMutableBytes { readlink(claim.path, $0.baseAddress, $0.count) }
        return count == owner.utf8.count && bytes.prefix(count).elementsEqual(owner.utf8)
    }
}
