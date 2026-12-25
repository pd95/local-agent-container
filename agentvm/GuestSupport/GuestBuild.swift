import Foundation

struct GuestBuild: Codable, Equatable, Sendable {
    static let maximumRevisionBytes = 66

    let identity: Data
    var revision: String?
    var fingerprint: String?

    static func parseFingerprint(_ data: Data) -> String? {
        guard data.count == 65, data.last == 10 else { return nil }
        let value = String(decoding: data.dropLast(), as: UTF8.self)
        return value.wholeMatch(of: /[0-9a-f]{64}/) == nil ? nil : value
    }

    func needsUpdate(from offered: GuestBuild) -> Bool {
        guard identity != offered.identity else { return false }
        guard let fingerprint, let other = offered.fingerprint else { return true }
        return fingerprint != other
    }

    static func parseRevision(_ data: Data) -> String? {
        guard data.count <= maximumRevisionBytes else { return nil }
        let revision = String(decoding: data.last == 10 ? data.dropLast() : data[...], as: UTF8.self)
        return revision.wholeMatch(of: /[0-9a-f]{12,64}\+?/) == nil ? nil : revision
    }

    var label: String {
        let identifier = identity.prefix(5).map { String(format: "%02x", $0) }.joined()
        if let revision { return "Git \(revision) · Build \(identifier)" }
        return "Build \(identifier)"
    }
}

struct GuestBuildComparison {
    enum Action: Equatable {
        case install, openInstalled, replace
    }

    let opened: GuestBuild?
    let installed: GuestBuild?
    let hasInstallation: Bool
    let isFromSetupShare: Bool

    var matchesInstallation: Bool {
        guard let opened, let installed else { return false }
        return opened.identity == installed.identity
    }

    var action: Action {
        guard hasInstallation else { return .install }
        if isFromSetupShare, let opened, let installed, installed.needsUpdate(from: opened) { return .replace }
        return .openInstalled
    }

    var replacement: GuestBuild? { action == .replace ? opened : nil }
}
