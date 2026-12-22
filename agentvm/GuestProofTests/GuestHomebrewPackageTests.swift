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
}
