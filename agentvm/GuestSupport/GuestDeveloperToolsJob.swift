import CryptoKit
import Darwin
import Foundation

struct GuestDeveloperToolsJob: Codable, Equatable, Sendable {
    struct Media: Codable, Equatable, Sendable {
        let tool: GuestDeveloperTool
        let format: String
        let bytes: Int64
        let digest: String

        var fileName: String { "\(tool.rawValue).\(format)" }

        var isValid: Bool {
            tool.extensions.contains(format) && bytes > 0 && GuestDeveloperToolsJob.isDigest(digest)
        }
    }

    static let shareName = "AgentVM Installers"
    static let additionalFilesName = "Additional Files"
    static let filename = ".request.json"
    static let maximumRequestBytes = 2048
    static let guestVolume = URL(filePath: "/Volumes/My Shared Files", directoryHint: .isDirectory)

    let id: UUID
    let media: [Media]
    var hasAdditionalFiles: Bool?

    var isValid: Bool {
        (!media.isEmpty || hasAdditionalFiles == true) && Set(media.map(\.tool)).count == media.count
            && media.allSatisfy(\.isValid)
    }

    static func read(from directory: URL, id: UUID) throws -> (job: Self, digest: String) {
        let url = directory.appending(path: filename)
        let (file, size) = try openFile(url)
        defer { try? file.close() }
        guard size <= Int64(maximumRequestBytes), let data = try file.read(upToCount: maximumRequestBytes + 1),
            data.count <= maximumRequestBytes, let job = try? JSONDecoder().decode(Self.self, from: data),
            job.isValid, job.id == id
        else { throw GuestDeveloperToolsError("The Developer Tools request does not match this VM boot.") }
        return (job, hex(SHA256.hash(data: data)))
    }

    static func openFile(_ url: URL) throws -> (file: FileHandle, size: Int64) {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw GuestDeveloperToolsError("Could not open \(url.lastPathComponent).") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            close(descriptor)
            throw GuestDeveloperToolsError("Choose a regular, nonempty installer file.")
        }
        return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), info.st_size)
    }

    static func digest(of file: FileHandle, bytes expected: Int64) throws -> String {
        var digest = SHA256()
        var remaining = expected
        while let data = try file.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            remaining -= Int64(data.count)
            guard remaining >= 0 else { throw GuestDeveloperToolsError("The installer size changed.") }
            digest.update(data: data)
        }
        guard remaining == 0 else { throw GuestDeveloperToolsError("The installer size changed.") }
        return hex(digest.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct GuestDeveloperToolsReport: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case waitingForGuest, approval, installing, complete, cancelled, failed, interrupted

        var isFinished: Bool { self == .complete || self == .cancelled || self == .failed || self == .interrupted }
    }

    struct Result: Codable, Equatable, Sendable {
        let tool: GuestDeveloperTool
        var version: String?
        var build: String?
        var needsFirstLaunch: Bool?
        var failure: String?

        var isValid: Bool {
            (version.map(GuestDetails.isVersionText) ?? (failure != nil))
                && (build.map(GuestDetails.isVersionText) ?? true)
                && (failure.map(GuestDeveloperToolsReport.validMessage) ?? true)
        }
    }

    let jobID: UUID
    var phase: Phase
    var currentTool: GuestDeveloperTool?
    var results: [Result] = []
    var message: String?

    var isValid: Bool {
        results.count <= GuestDeveloperTool.allCases.count && Set(results.map(\.tool)).count == results.count
            && results.allSatisfy(\.isValid) && (message.map(Self.validMessage) ?? true)
    }

    private static func validMessage(_ text: String) -> Bool {
        text.utf8.count <= 256 && text.rangeOfCharacter(from: .controlCharacters) == nil
    }
}
