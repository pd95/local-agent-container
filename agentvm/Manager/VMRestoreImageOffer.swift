import Foundation
import Virtualization

struct VMRestoreImageOffer: Identifiable, Sendable {
    enum Source: Sendable {
        case latestSupported
        case selectedRelease(bytes: Int64)
    }

    let version: OperatingSystemVersion
    let build: String
    let url: URL
    let source: Source

    var id: String { build }
    var title: String { "macOS \(Self.releaseVersion(version)) (\(build))" }

    var downloadSize: Int64? {
        if case .selectedRelease(let bytes) = source { return bytes }
        return nil
    }

    var requiredDownloadHost: String? {
        if case .selectedRelease = source { return Self.appleDownloadHost }
        return nil
    }

    var hasValidDownloadURL: Bool {
        guard VMRestoreImageDownload.permitsDownload(from: url, requiredHost: requiredDownloadHost) else {
            return false
        }
        if case .selectedRelease = source {
            return url.lastPathComponent == Self.filename(version, build: build) && url.query == nil
                && url.fragment == nil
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

    // These releases have Apple CDN archives with a VirtualMac2,1 build manifest.
    static let selectedReleases = [
        release(
            27, 3, build: "26C62", bytes: 25_967_679_363,
            folder: "2026FallFCS/4686dae0-e307-41d0-91de-505318423d84"),
        release(
            26, 6, 2, build: "25G83", bytes: 19_772_231_540,
            folder: "2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D"),
        release(
            15, 6, 1, build: "24G90", bytes: 16_814_137_790,
            folder: "2025SummerFCS/fullrestores/093-10809/CFD6DD38-DAF0-40DA-854F-31AAD1294C6F"),
        release(
            14, 6, 1, build: "23G93", bytes: 14_790_601_661,
            folder: "2024SummerFCS/fullrestores/062-52859/932E0A8F-6644-4759-82DA-F8FA8DEA806A"),
        release(
            13, 6, build: "22G120", bytes: 12_893_555_341,
            folder: "2023FallFCS/fullrestores/042-55833/C0830847-A2F8-458F-B680-967991820931"),
        release(
            12, 6, build: "21G115", bytes: 14_081_739_387,
            folder: "2022FallFCS/fullrestores/012-40537/0EC7C669-13E9-49FB-BD64-9EECC1D174B2"),
    ]

    private static func release(
        _ major: Int, _ minor: Int, _ patch: Int = 0, build: String, bytes: Int64, folder: String
    ) -> Self {
        let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
        let base = URL(string: "https://\(appleDownloadHost)")!
        let url = base.appending(path: folder, directoryHint: .isDirectory)
            .appending(path: filename(version, build: build))
        return Self(version: version, build: build, url: url, source: .selectedRelease(bytes: bytes))
    }

    private static func filename(_ version: OperatingSystemVersion, build: String) -> String {
        "UniversalMac_\(releaseVersion(version))_\(build)_Restore.ipsw"
    }

    private static func releaseVersion(_ version: OperatingSystemVersion) -> String {
        let majorMinor = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion == 0 ? majorMinor : "\(majorMinor).\(version.patchVersion)"
    }
}
