import Foundation
import Virtualization

struct VMRestoreImageInfo {
    let version: OperatingSystemVersion
    let build: String

    var offersGuestAccount: Bool { version.majorVersion >= 27 }
    var title: String { "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(build))" }

    @MainActor
    static func load(_ location: URL) async throws -> Self {
        let image = try await VZMacOSRestoreImage.image(from: location)
        guard image.mostFeaturefulSupportedConfiguration != nil else {
            throw AgentVMError("This Mac does not support the selected restore image.")
        }
        return Self(version: image.operatingSystemVersion, build: image.buildVersion)
    }
}
