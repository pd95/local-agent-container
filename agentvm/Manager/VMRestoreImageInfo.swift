import Foundation
import Virtualization

struct VMRestoreImageInfo: Sendable {
    let version: OperatingSystemVersion
    let build: String
    let resourceBounds: VMResourceBounds

    var offersGuestAccount: Bool { version.majorVersion >= 27 }
    var title: String { "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(build))" }

    @MainActor
    static func load(_ location: URL) async throws -> Self {
        let image = try await VZMacOSRestoreImage.image(from: location)
        return try supportedInfo(for: image)
    }

    @MainActor
    fileprivate static func supportedInfo(for image: VZMacOSRestoreImage) throws -> Self {
        guard let configuration = image.mostFeaturefulSupportedConfiguration else {
            throw AgentVMError("This Mac does not support the selected restore image.")
        }
        let resources = VMResourceMinimum(
            cpuCount: configuration.minimumSupportedCPUCount, memoryBytes: configuration.minimumSupportedMemorySize)
        return try Self(
            version: image.operatingSystemVersion, build: image.buildVersion, resourceBounds: .host(minimum: resources))
    }
}

struct VMLatestRestoreImage: Sendable {
    let info: VMRestoreImageInfo
    let url: URL

    @MainActor
    static func lookup() async throws -> Self {
        let image = try await VZMacOSRestoreImage.latestSupported
        guard permitsDownload(from: image.url) else {
            throw AgentVMError("Apple did not provide a secure restore image URL.")
        }
        return Self(info: try VMRestoreImageInfo.supportedInfo(for: image), url: image.url)
    }

    static func permitsDownload(from url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else { return false }
        return url.user == nil && url.password == nil
    }
}
