import Foundation
import Testing

@testable import AgentVM

struct GuestBuildTests {
    private let opened = GuestBuild(identity: Data([0x01]), revision: "0123456789ab")
    private let different = GuestBuild(identity: Data([0x02]), revision: "0123456789ab")

    @Test func freshInstallHasNoInstalledBuild() {
        let comparison = GuestBuildComparison(
            opened: opened, installed: nil, hasInstallation: false, isFromSetupShare: true)
        #expect(comparison.action == .install)
        #expect(comparison.replacement == nil)
        #expect(!comparison.matchesInstallation)
    }

    @Test func sameSignedBuildOpensInstalledApp() {
        let installed = GuestBuild(identity: opened.identity)
        let comparison = GuestBuildComparison(
            opened: opened, installed: installed, hasInstallation: true, isFromSetupShare: true)
        #expect(comparison.action == .openInstalled)
        #expect(comparison.replacement == nil)
        #expect(comparison.matchesInstallation)
    }

    @Test func differentBuildWithSameRevisionCanOnlyBeReplacedFromSetupShare() {
        let shared = GuestBuildComparison(
            opened: opened, installed: different, hasInstallation: true, isFromSetupShare: true)
        let other = GuestBuildComparison(
            opened: opened, installed: different, hasInstallation: true, isFromSetupShare: false)
        #expect(shared.action == .replace)
        #expect(shared.replacement == opened)
        #expect(other.replacement == nil)
        #expect(other.action == .openInstalled)
        #expect(!shared.matchesInstallation)
        #expect(opened.details != different.details)
    }

    @Test func unverifiableCopyCannotReplaceExistingInstallation() {
        let comparison = GuestBuildComparison(
            opened: opened, installed: nil, hasInstallation: true, isFromSetupShare: true)
        #expect(comparison.action == .openInstalled)
        #expect(comparison.replacement == nil)
        let missingShare = GuestBuildComparison(
            opened: nil, installed: opened, hasInstallation: true, isFromSetupShare: true)
        #expect(missingShare.replacement == nil)
        #expect(!comparison.matchesInstallation)
    }

    @Test func revisionDisplaysOnlyBoundedGitMetadata() {
        #expect(GuestBuild.parseRevision(Data("0123456789ab+\n".utf8)) == "0123456789ab+")
        #expect(GuestBuild.parseRevision(Data("0123456789ab\t".utf8)) == nil)
        #expect(GuestBuild.parseRevision(Data(repeating: 0x61, count: 67)) == nil)
    }

    @Test func readableVersionsKeepDiagnosticsSeparateAndDecodeLegacyReports() throws {
        let legacy = try JSONDecoder().decode(
            GuestBuild.self, from: Data(#"{"identity":"AQ==","revision":"0123456789ab+"}"#.utf8))
        #expect(legacy.label == "Version unavailable")
        #expect(legacy.details == "Git 0123456789ab+ · ID 01")
        var current = legacy
        current.version = "0.8.2"
        current.buildNumber = "52"
        #expect(current.label == "0.8.2 (Build 52)")
        let roundTrip = try JSONDecoder().decode(GuestBuild.self, from: JSONEncoder().encode(current))
        #expect(roundTrip == current)
        current.buildNumber = "52\n"
        #expect(current.label == "0.8.2 (Build unknown)")
        current.version = "0.8.2+"
        #expect(current.label == "Version unavailable")
    }

    @Test func promptsOnlyForDifferentGuestInputsWhenBothFingerprintsAreAvailable() {
        let fingerprint = String(repeating: "a", count: 64)
        var installed = opened
        installed.fingerprint = fingerprint
        installed.version = "0.8.2"
        installed.buildNumber = "52"
        var offered = different
        offered.version = "0.8.2"
        offered.buildNumber = "53"
        offered.revision = "f0123456789a"
        offered.fingerprint = fingerprint
        #expect(installed.label != offered.label)
        #expect(!installed.needsUpdate(from: offered))
        let comparison = GuestBuildComparison(
            opened: offered, installed: installed, hasInstallation: true, isFromSetupShare: true)
        #expect(!comparison.matchesInstallation)
        #expect(comparison.replacement == nil)
        offered.fingerprint = String(repeating: "b", count: 64)
        #expect(installed.needsUpdate(from: offered))
        #expect(different.needsUpdate(from: installed))
        #expect(GuestBuild.parseFingerprint(Data((fingerprint + "\n").utf8)) == fingerprint)
        #expect(GuestBuild.parseFingerprint(Data(fingerprint.utf8)) == nil)
    }
}
