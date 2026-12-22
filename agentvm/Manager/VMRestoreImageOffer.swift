import Foundation
import Virtualization

struct VMRestoreImageOffer: Identifiable, Sendable {
    enum Source: Sendable {
        case latestSupported
        case catalogRelease(bytes: Int64)
    }

    let version: OperatingSystemVersion
    let build: String
    let url: URL
    let source: Source

    var id: String { build }
    var title: String { "macOS \(Self.releaseVersion(version)) (\(build))" }

    var downloadSize: Int64? {
        if case .catalogRelease(let bytes) = source { return bytes }
        return nil
    }

    var requiredDownloadHost: String? {
        if case .catalogRelease = source { return Self.appleDownloadHost }
        return nil
    }

    var hasValidDownloadURL: Bool {
        guard VMRestoreImageDownload.permitsDownload(from: url, requiredHost: requiredDownloadHost) else {
            return false
        }
        if case .catalogRelease = source {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
            let path = components.percentEncodedPath
            return url.lastPathComponent == Self.filename(version, build: build) && url.query == nil
                && url.fragment == nil && path.range(of: #"\A/[A-Za-z0-9._/-]+\z"#, options: .regularExpression) != nil
                && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        }
        return true
    }

    func matches(_ info: VMRestoreImageInfo) -> Bool {
        build == info.build && version.majorVersion == info.version.majorVersion
            && version.minorVersion == info.version.minorVersion && version.patchVersion == info.version.patchVersion
    }

    @MainActor
    static func lookup() async throws -> Self {
        let image = try await VZMacOSRestoreImage.latestSupported
        let info = try VMRestoreImageInfo.supportedInfo(for: image)
        let offer = Self(version: info.version, build: info.build, url: image.url, source: .latestSupported)
        guard offer.hasValidDownloadURL else { throw AgentVMError("Apple did not provide a secure restore image URL.") }
        return offer
    }

    private static let appleDownloadHost = "updates.cdn-apple.com"

    private static func filename(_ version: OperatingSystemVersion, build: String) -> String {
        "UniversalMac_\(releaseVersion(version))_\(build)_Restore.ipsw"
    }

    private static func releaseVersion(_ version: OperatingSystemVersion) -> String {
        let majorMinor = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion == 0 ? majorMinor : "\(majorMinor).\(version.patchVersion)"
    }
}
