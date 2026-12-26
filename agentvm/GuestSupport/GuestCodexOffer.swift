import Foundation

struct GuestCodexOffer: Codable, Equatable, Identifiable, Sendable {
    let version: String
    let bytes: Int64
    let digest: String

    var id: String { "codex-\(version)-\(digest)" }
    var isValid: Bool {
        GuestInstallerItem.isVersion(version) && bytes > 0 && bytes <= GuestCodexReleaseArchive.maximumBytes
            && GuestDeveloperToolsJob.isDigest(digest)
    }

    var label: String {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return "Codex CLI \(version) · \(size)"
    }
}
