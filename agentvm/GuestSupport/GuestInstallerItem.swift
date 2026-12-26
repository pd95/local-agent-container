import Foundation

struct GuestInstallerItem: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case codex, xcode, commandLineTools, homebrew, app, zip, dmg, pkg, manual

        var tool: GuestDeveloperTool? { GuestDeveloperTool(rawValue: rawValue) }
    }

    let id: String
    let name: String
    let version: String?
    let bytes: Int64
    var kind: Kind = .codex
    var bundleID: String?

    var product: String {
        kind.tool?.title ?? (name as NSString).deletingPathExtension
    }

    var label: String {
        let release = version ?? "Version unknown"
        return "\(product) \(release) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }

    var isValid: Bool {
        GuestDeveloperToolsJob.isDigest(id) && bytes > 0 && !name.isEmpty && name.utf8.count <= 255
            && !name.contains("/") && !name.contains(":") && !name.hasPrefix(".")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && (version.map { GuestDetails.isVersionText($0) && !$0.hasPrefix(".") } ?? true)
            && (bundleID.map { kind == .app && !$0.isEmpty && $0.utf8.count <= 255 } ?? true)
    }

    static func isVersion(_ value: String) -> Bool {
        value.utf8.count <= 64 && value.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.product != rhs.product { return lhs.product.localizedStandardCompare(rhs.product) == .orderedAscending }
        if lhs.version != rhs.version {
            guard let left = lhs.version, let right = rhs.version else { return lhs.version != nil }
            return left.compare(right, options: .numeric) == .orderedDescending
        }
        return lhs.id < rhs.id
    }
}
