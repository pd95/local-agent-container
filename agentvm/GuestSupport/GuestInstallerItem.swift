import Foundation

struct GuestInstallerItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String?
    let bytes: Int64

    var label: String {
        let release = version ?? "Version unknown"
        return "Codex CLI \(release) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }

    var isValid: Bool {
        GuestDeveloperToolsJob.isDigest(id) && bytes > 0 && !name.isEmpty && name.utf8.count <= 255
            && !name.contains("/") && name.rangeOfCharacter(from: .controlCharacters) == nil
            && (version.map(Self.isVersion) ?? true)
    }

    static func isVersion(_ value: String) -> Bool {
        value.utf8.count <= 64 && value.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.version != rhs.version {
            guard let left = lhs.version, let right = rhs.version else { return lhs.version != nil }
            return left.compare(right, options: .numeric) == .orderedDescending
        }
        return lhs.id < rhs.id
    }
}
