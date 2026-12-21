import Foundation

struct VMGuestSystem: Codable, Equatable, Sendable {
    let release: String
    let build: String?

    var version: GuestMacOSVersion? {
        guard GuestDetails.isVersionText(release), build.map(GuestDetails.isVersionText) ?? true,
            let version = GuestMacOSVersion(release), version.major > 0
        else { return nil }
        return version
    }

    var summary: String { build.map { "\(release) (\($0))" } ?? release }
}

struct GuestDetails: Codable, Equatable, Sendable {
    enum Tool: String, Codable, Sendable {
        case detected, notDetected, unavailable

        var summary: String {
            switch self {
            case .detected: "Detected"
            case .notDetected: "Not detected"
            case .unavailable: "Unavailable"
            }
        }
    }

    let macOSVersion: String
    let macOSBuild: String?
    let availableBytes: Int64?
    let xcode: Tool
    let commandLineTools: Tool
    let homebrew: Tool

    var isValid: Bool {
        Self.isVersionText(macOSVersion) && (macOSBuild.map(Self.isVersionText) ?? true)
            && (availableBytes.map { $0 >= 0 } ?? true)
    }

    var macOSSummary: String {
        if let macOSBuild { return "\(macOSVersion) (\(macOSBuild))" }
        return macOSVersion
    }

    var freeStorageSummary: String {
        availableBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Unavailable"
    }

    static func isVersionText(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 48 else { return false }
        return value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
        }
    }
}
