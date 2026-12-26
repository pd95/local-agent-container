import Foundation
import Testing

@testable import AgentVM

struct GuestHomebrewPackageTests {
    @Test func requiresTheTrustedInstallerSigner() {
        let signature = """
            Status: signed by a developer certificate issued by Apple for distribution
            Certificate Chain:
             1. Developer ID Installer: Patrick Linnane (927JGANW46)
             2. Developer ID Certification Authority
            """
        #expect(GuestHomebrewPackage.isTrustedSignature(signature))
        let wrongTeam = signature.replacingOccurrences(of: "927JGANW46", with: "OTHERTEAM")
        let untrusted = signature.replacingOccurrences(of: "Status: signed", with: "Status: untrusted")
        let wrongLeaf = signature.replacingOccurrences(of: "1. Developer", with: "2. Developer")
        #expect(!GuestHomebrewPackage.isTrustedSignature(wrongTeam))
        #expect(!GuestHomebrewPackage.isTrustedSignature(untrusted))
        #expect(!GuestHomebrewPackage.isTrustedSignature(wrongLeaf))
    }

    @Test func verifiesASingleSupportedComponentAndItsVersion() throws {
        let guest = try #require(GuestMacOSVersion("27.3"))
        let metadata = """
            <pkg-info identifier="sh.brew.homebrew" version="7.0.17" install-location="/" minimumSystemVersion="15.0"/>
            """
        let component = Data(metadata.utf8)
        let distribution = """
            <installer-gui-script>
              <options hostArchitectures="arm64" rootVolumeOnly="true"/>
              <allowed-os-versions><os-version min="15.0.0"/></allowed-os-versions>
              <pkg-ref id="sh.brew.homebrew"/>
              <choice id="sh.brew.homebrew"><pkg-ref id="sh.brew.homebrew"/></choice>
              <pkg-ref id="sh.brew.homebrew" version="7.0.17">#Homebrew.pkg</pkg-ref>
            </installer-gui-script>
            """
        let release = GuestHomebrewPackage.release
        #expect(release(Data(distribution.utf8), component, guest) == "7.0.17")
        let mismatch = distribution.replacingOccurrences(of: "7.0.17", with: "7.0.16")
        #expect(release(Data(mismatch.utf8), component, guest) == nil)
        let extra = distribution.replacingOccurrences(
            of: "</installer-gui-script>", with: "<pkg-ref id=\"other\"/></installer-gui-script>")
        #expect(release(Data(extra.utf8), component, guest) == nil)
        let wrongTarget = metadata.replacingOccurrences(of: "install-location=\"/\"", with: "install-location=\"/tmp\"")
        #expect(release(Data(distribution.utf8), Data(wrongTarget.utf8), guest) == nil)
        let legacy = try #require(GuestMacOSVersion("14"))
        #expect(release(Data(distribution.utf8), component, legacy) == nil)
    }

    @Test func acceptsTheVerifiedRuntimeVersion() {
        #expect(GuestHomebrewPackage.version(from: "Homebrew 7.0.17\n") == "7.0.17")
        #expect(GuestHomebrewPackage.version(from: "Homebrew 7.0.4\n") == "7.0.4")
        #expect(GuestHomebrewPackage.version(from: "Homebrew 7.0.3\n") == nil)
        #expect(GuestHomebrewPackage.version(from: "Homebrew 7.0.17 (shallow clone)\n") == nil)
        #expect(GuestHomebrewPackage.version(from: "Homebrew >=4.3.0 (shallow or no git repository)\n") == nil)
    }

    @Test func verifiesANewerStableVersionOnlyAfterFreshInstallation() {
        let package = "7.0.17"
        let exact = "Homebrew 7.0.17\n"
        let newer = "Homebrew 7.0.22\n"
        let verify = GuestHomebrewPackage.installedVersion
        #expect(verify(exact, package, package, true) == package)
        #expect(verify(exact, package, package, false) == package)
        #expect(verify(newer, package, package, true) == "7.0.22")
        #expect(verify(newer, package, package, false) == nil)
        #expect(verify(newer, package, "7.0.16", true) == nil)
        #expect(verify(newer, package, nil, true) == nil)
        for output in ["Homebrew 7.0.16", "Homebrew 7.0.22-rc.1", "Homebrew 7.0.x", ""] {
            #expect(verify(output, package, package, true) == nil)
        }
    }

    @Test func aReceiptAloneCannotVerifyTheRunningTool() throws {
        let receipt = try PropertyListSerialization.data(
            fromPropertyList: ["pkgid": GuestHomebrewPackage.receipt, "pkg-version": "7.0.17"],
            format: .xml, options: 0)
        let inventory = GuestToolInstallation.homebrewStatus(output: nil, receipt: receipt, requireRuntime: false)
        #expect(inventory == .installed(version: "7.0.17", build: nil, supported: true))
        let installed = GuestToolInstallation.homebrewStatus(output: nil, receipt: receipt, requireRuntime: true)
        #expect(installed == .unavailable)
    }
}
