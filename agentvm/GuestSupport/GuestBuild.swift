import Foundation
import Security

struct GuestBuild: Codable, Equatable, Sendable {
    static let maximumRevisionBytes = 66

    let identity: Data
    var revision: String?
    var fingerprint: String?
    var version: String?
    var buildNumber: String?

    struct Report: Codable, Equatable, Sendable {
        let session: GuestShutdown.Session
        let installed: GuestBuild
        var offered: GuestBuild?
        var supportsUpdate = false
        var execSession: GuestExecWire.Session?
        var supportsInstallers: Bool?
        var supportsQueue: Bool?

        var supportsXcodeSetup: Bool?
        var supportsPackages: Bool?
        var supportsOnlineTools: Bool?
        var supportsInstallerUpdate: Bool?
        var supportsHomebrewSearch: Bool?
        var supportsSoftwareUpdates: Bool?
        var supportsWorkspace: Bool?

        var matchesInstallerBuild: Bool { installed.identity == offered?.identity }

        func needsUpdate(installerJob: UUID?) -> Bool {
            guard supportsUpdate, let offered, !matchesInstallerBuild else { return false }
            return installed.needsUpdate(from: offered) || (installerJob != nil && supportsInstallerUpdate == true)
        }

        var isValid: Bool {
            session.user != 0 && installed.isValid && (offered?.isValid ?? true)
                && (execSession.map { $0.guestBoot == session.guestBoot && $0.effectiveUser == session.user } ?? true)
        }
    }

    var isValid: Bool {
        identity.count == 20 && (revision.map { Self.parseRevision(Data($0.utf8)) == $0 } ?? true)
            && (fingerprint.map { Self.parseFingerprint(Data(($0 + "\n").utf8)) == $0 } ?? true)
    }

    private static func signedInformation(at url: URL) -> (identity: Data, plist: [String: Any]?)? {
        var code: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
            let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let details = info as? [String: Any],
            details[kSecCodeInfoIdentifier as String] as? String == "local.agentctl.AgentVM.Guest",
            let identity = details[kSecCodeInfoUnique as String] as? Data, identity.count == 20
        else { return nil }
        return (identity, details[kSecCodeInfoPList as String] as? [String: Any])
    }

    static func signedIdentity(at url: URL) -> Data? {
        signedInformation(at: url)?.identity
    }

    static func signed(at url: URL) -> GuestBuild? {
        guard let signed = signedInformation(at: url) else { return nil }
        let resources = url.appending(path: "Contents/Resources")
        func metadata(_ name: String) -> Data? {
            guard let (file, size) = try? GuestDeveloperToolsJob.openFile(resources.appending(path: name))
            else { return nil }
            defer { try? file.close() }
            guard size <= maximumRevisionBytes else { return nil }
            return try? file.read(upToCount: maximumRevisionBytes + 1)
        }
        return GuestBuild(
            identity: signed.identity, revision: metadata("GuestBuildRevision.txt").flatMap(parseRevision),
            fingerprint: metadata("GuestBuildFingerprint.txt").flatMap(parseFingerprint),
            version: signed.plist?["CFBundleShortVersionString"] as? String,
            buildNumber: signed.plist?["CFBundleVersion"] as? String)
    }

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
        guard let version, version.utf8.count <= 32, version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil
        else { return "Version unavailable" }
        guard let buildNumber, buildNumber.utf8.count <= 12, buildNumber.wholeMatch(of: /[1-9][0-9]*/) != nil
        else { return "\(version) (Build unknown)" }
        return "\(version) (Build \(buildNumber))"
    }

    var details: String {
        let identifier = identity.prefix(5).map { String(format: "%02x", $0) }.joined()
        if let revision { return "Git \(revision) · ID \(identifier)" }
        return "ID \(identifier)"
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
