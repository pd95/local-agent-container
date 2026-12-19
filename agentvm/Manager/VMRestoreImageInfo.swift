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
    static func supportedInfo(for image: VZMacOSRestoreImage) throws -> Self {
        guard let configuration = image.mostFeaturefulSupportedConfiguration else {
            throw AgentVMError("This Mac does not support the selected restore image.")
        }
        let resources = VMResourceMinimum(
            cpuCount: configuration.minimumSupportedCPUCount, memoryBytes: configuration.minimumSupportedMemorySize)
        return try Self(
            version: image.operatingSystemVersion, build: image.buildVersion, resourceBounds: .host(minimum: resources))
    }
}
