import Foundation
import Security
import Testing

@testable import AgentVM

struct GuestPackagingTests {
    @Test func embedsOnlyTheSignedGuestApplicationInTheSetupShare() throws {
        let resources = try #require(Bundle.main.resourceURL)
        let setup = resources.appending(path: "AgentVM Setup", directoryHint: .isDirectory)
        let applications = try FileManager.default.contentsOfDirectory(at: setup, includingPropertiesForKeys: nil)
        #expect(applications.map(\.lastPathComponent) == ["AgentVM-Guest.app"])
        let app = try #require(applications.first)
        #expect(Bundle(url: app)?.bundleIdentifier == "local.agentctl.AgentVM.Guest")
        let revision = try Data(contentsOf: app.appending(path: "Contents/Resources/GuestBuildRevision.txt"))
        #expect(revision == Data([10]) || GuestBuild.parseRevision(revision) != nil)
        let fingerprint = try Data(contentsOf: app.appending(path: "Contents/Resources/GuestBuildFingerprint.txt"))
        #expect(GuestBuild.parseFingerprint(fingerprint) != nil)
        var code: SecStaticCode?
        try #require(SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess)
        let signedApp = try #require(code)
        #expect(SecStaticCodeCheckValidity(signedApp, [], nil) == errSecSuccess)
    }
}
