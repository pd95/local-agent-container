import Foundation
import Testing

@testable import AgentVM

struct GuestXcodeReleasesTests {
    @Test func filtersAgainstGuestMacOSAndApplesUpperRanges() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            entry("26.6", build: "17F113", minimum: "26.2"),
            entry("27.3", build: "27C47", minimum: "26.6"),
            entry("16.4", build: "16F6", minimum: "15.3"),
            entry("16.2", build: "16C5032a", minimum: "14.5"),
            entry("27.4", build: "27D1", minimum: "26.6", kind: "beta"),
            entry("28.0", build: "28A1", minimum: "26.6"),
        ])
        for (guest, expected) in [
            ("15.0", ["16.2"]), ("15.6", ["16.4", "16.2"]), ("26.1.3", ["16.4"]),
            ("26.5", ["26.6"]), ("26.6", ["27.3", "26.6"]), ("27.3", ["27.3"]),
        ] {
            let macOS = try #require(GuestMacOSVersion(guest))
            #expect(try GuestXcodeReleases.decode(data, for: macOS).map(\.version) == expected)
        }
    }

    @Test func linksOnlyExplicitAppleSiliconDownloadsOnTheAppleArchiveHost() throws {
        let guest = try #require(GuestMacOSVersion("27.3"))
        let root = "https://download.developer.apple.com/Developer_Tools/Xcode_27.3/"
        let downloads = [
            link(root + "Xcode_27.3_Universal.xip", architectures: ["x86_64", "arm64"]),
            link(root + "Xcode_27.3_Apple_silicon.xip", architectures: ["arm64"]),
            link(root + "Xcode_27.3.aea", architectures: ["arm64"]),
            link(root + "Xcode_27.3_Intel.xip", architectures: ["x86_64"]),
            link(root + "Xcode_27.3_Unknown.xip"),
            link(root + "Xcode_27.3_1.xip", architectures: ["arm64"], kind: "Simulator Runtime"),
            link(root + "Xcode%252F..%252Ffile.xip", architectures: ["arm64"]),
            link(
                "https://download.developer.apple.com@evil.example/Developer_Tools/Xcode_27.3/Xcode.xip",
                architectures: ["arm64"]),
            link(
                "https://download.developer.apple.com.evil.example/Developer_Tools/Xcode_27.3/Xcode.xip",
                architectures: ["arm64"]),
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            entry("27.3", build: "27C47", minimum: "26.6", links: Array(downloads.prefix(1))),
            entry("27.3", build: "27C47", minimum: "26.6", links: Array(downloads.dropFirst())),
        ])
        let matching = try GuestXcodeReleases.decode(data, for: guest)
        #expect(matching.count == 1)
        let expected = [root + "Xcode_27.3_Apple_silicon.xip", root + "Xcode_27.3.aea"]
        #expect(matching.first?.downloads.map(\.url.absoluteString) == expected)
    }

    @Test func keepsAnAppleSearchWhenAReleaseHasNoSafeArchive() throws {
        let apple = "https://download.developer.apple.com/Developer_Tools/"
        let mismatched = [
            link(apple + "Xcode_16.3/Xcode_16.3.xip", architectures: ["arm64"]),
            link(apple + "Xcode_16.3/Xcode_16.4.xip", architectures: ["arm64"]),
            link(apple + "Xcode_16.4/Xcode_16.3.xip", architectures: ["arm64"]),
            link(apple + "Xcode_16.4/Xcode_16.4_beta.xip", architectures: ["arm64"]),
            link("https://example.org/Xcode_16.4.xip"),
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            entry("16.4", build: "16F6", minimum: "15.3", links: mismatched)
        ])
        let macOS = try #require(GuestMacOSVersion("15.6"))
        let choice = try #require(try GuestXcodeReleases.decode(data, for: macOS).first)
        #expect(choice.downloads.isEmpty)
        #expect(GuestXcodeReleases.appleSearch(for: .xcode, version: choice.version).host == "developer.apple.com")
        let clt = GuestXcodeReleases.appleSearch(for: .commandLineTools, version: choice.version)
        #expect(clt.host == "developer.apple.com")
        let query = URLComponents(url: clt, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        #expect(query == "Command Line Tools for Xcode 16.4")
    }

    @Test func skipsBuildOnlyVersionsWithoutLosingValidReleaseLinks() throws {
        let url = "https://download.developer.apple.com/Developer_Tools/Xcode_27/Xcode_27.xip"
        let data = try JSONSerialization.data(withJSONObject: [
            entry(nil, build: "27C47", minimum: "26.6"),
            entry("27.1", build: "27A2", minimum: nil),
            entry("27.0", build: "27A1", minimum: "26.6", links: [link(url, architectures: ["arm64"])]),
        ])
        let guest = try #require(GuestMacOSVersion("27.3"))
        let choices = try GuestXcodeReleases.decode(data, for: guest)
        #expect(choices.map(\.version) == ["27.0"])
        #expect(choices.first?.downloads.first?.url.absoluteString == url)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "prepare"))
    func discoversCurrentAppleLinksFromTheLiveReleaseList() async throws {
        let guest = try #require(GuestMacOSVersion("27.3"))
        let choices = try await GuestXcodeReleases.fetch(for: guest)
        let first = try #require(choices.first)
        #expect(!first.downloads.isEmpty)
        #expect(first.downloads.allSatisfy { $0.url.host == "download.developer.apple.com" })
    }

    private func entry(
        _ version: String?, build: String, minimum: String?, kind: String = "release", links: [[String: Any]] = []
    ) -> [String: Any] {
        var release = ["build": build]
        release["number"] = version
        var minimumOS = ["build": "25G1"]
        minimumOS["number"] = minimum
        return [
            "version": release, "releaseKind": ["name": kind],
            "supportedOSRange": ["minimum": minimumOS], "links": links,
        ]
    }

    private func link(_ url: String, architectures: [String]? = nil, kind: String = "Xcode") -> [String: Any] {
        var entry: [String: Any] = ["url": url, "kind": ["name": kind]]
        entry["architectures"] = architectures
        return entry
    }
}
