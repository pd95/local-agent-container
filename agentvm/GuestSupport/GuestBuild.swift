import Foundation

struct GuestBuild: Equatable {
    static let maximumRevisionBytes = 66

    let identity: Data
    var revision: String?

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
        if isFromSetupShare, opened != nil, installed != nil, !matchesInstallation { return .replace }
        return .openInstalled
    }

    var replacement: GuestBuild? { action == .replace ? opened : nil }
}
