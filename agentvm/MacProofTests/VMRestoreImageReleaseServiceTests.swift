import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMRestoreImageReleaseServiceTests {
    @Test func acceptsOnlyAppleCDNArchiveLinksForTheExpectedVirtualMac() throws {
        let releases = [
            release("14.6.1", "23G93"),
            release("14.6.1", "23G93"),
            release("14.6", "23G80"),
            release("15.6.1", "24G90"),
            release("13.6", "22G120", identifier: "Mac17,2"),
            release("13.6", "22G120", origin: "https://updates.cdn-apple.com.example.test"),
            release("13.6", "22G120", origin: "http://updates.cdn-apple.com"),
            release("13.6", "22G120", origin: "https://user@updates.cdn-apple.com"),
            release("13.6", "22G120", origin: "https://updates.cdn-apple.com:444"),
            release("13.6", "22G120", filename: "anything-else.ipsw"),
            release("13.6", "22G120", filename: "UniversalMac_13.6_22G120_Restore.ipsw?redirect=elsewhere"),
            release("13.6", "22G120", filename: "../UniversalMac_13.6_22G120_Restore.ipsw"),
            release("13.6", "22G120", size: 0),
            release("13.6", "22G5118a"),
            release("11.6", "20G165"),
        ]
        let result = try VMRestoreImageReleaseService.decode(payload(releases), checkedAt: .now)
        #expect(result.offers.map(\.build) == ["24G90", "23G93", "23G80"])
        #expect(result.latestPerMajor.map(\.build) == ["24G90", "23G93"])
        #expect(result.offers.allSatisfy { $0.requiredDownloadHost == "updates.cdn-apple.com" })
        let otherHost = URL(string: "https://www.apple.com/robots.txt")
        #expect(VMRestoreImageDownload.permitsDownload(from: otherHost, requiredHost: "updates.cdn-apple.com") == false)
    }

    @Test func rejectsWrongDeviceEmptyAndOversizedResponses() throws {
        let row = release("14.6.1", "23G93")
        let wrong = try payload([row], identifier: "Mac17,2")
        let empty = try payload([])
        let oversized = Data(repeating: 32, count: 256 * 1024 + 1)
        for data in [wrong, empty, oversized] {
            #expect(throws: AgentVMError.self) { try VMRestoreImageReleaseService.decode(data, checkedAt: .now) }
        }
    }

    @Test func restoresTheLastSuccessWithoutAnotherRequest() throws {
        let suite = "local.agentctl.AgentVM.ipsw-catalog-test-\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        #expect(VMRestoreImageReleaseService.cached(in: preferences) == nil)
        let checked = Date(timeIntervalSinceReferenceDate: 100)
        let data = try payload([release("14.6.1", "23G93")])
        let result = try VMRestoreImageReleaseService.decode(data, checkedAt: checked)
        VMRestoreImageReleaseService.save(result, in: preferences)
        let cached = try #require(VMRestoreImageReleaseService.cached(in: preferences))
        #expect(cached.offers.map(\.url) == result.offers.map(\.url))
        #expect(cached.checkedAt == checked)
    }

    @Test(.enabled(if: VMRestoreImageReleaseServiceTests.liveCatalogEnabled, "Use AgentVM Prepare Proof."))
    func fetchesTheLiveVirtualMacCatalog() async throws {
        let catalog = try await VMRestoreImageReleaseService.fetch()
        #expect(catalog.offers.isEmpty == false)
        #expect(catalog.offers.allSatisfy { $0.hasValidDownloadURL && $0.url.host == "updates.cdn-apple.com" })
        let majors = catalog.latestPerMajor.map(\.version.majorVersion)
        #expect(Set(majors).count == majors.count)
    }

    nonisolated private static var liveCatalogEnabled: Bool {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "prepare"
    }

    private func payload(_ releases: [[String: Any]], identifier: String = "VirtualMac2,1") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["identifier": identifier, "firmwares": releases])
    }

    private func release(
        _ version: String, _ build: String, identifier: String = "VirtualMac2,1",
        origin: String = "https://updates.cdn-apple.com", filename: String? = nil, size: Int64 = 14_790_601_661
    ) -> [String: Any] {
        let name = filename ?? "UniversalMac_\(version)_\(build)_Restore.ipsw"
        return [
            "identifier": identifier, "version": version, "buildid": build, "filesize": size,
            "url": "\(origin)/fixture/\(name)", "signed": false,
        ]
    }
}

enum VMRestoreImageCatalogFixture {
    static let sonoma = VMRestoreImageOffer(
        version: OperatingSystemVersion(majorVersion: 14, minorVersion: 6, patchVersion: 1), build: "23G93",
        url: URL(string: "https://updates.cdn-apple.com/fixture/UniversalMac_14.6.1_23G93_Restore.ipsw")!,
        source: .catalogRelease(bytes: 14_790_601_661))
    static let goldenGate = VMRestoreImageOffer(
        version: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0), build: "26C62",
        url: URL(string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.3_26C62_Restore.ipsw")!,
        source: .catalogRelease(bytes: 25_967_679_363))
}
