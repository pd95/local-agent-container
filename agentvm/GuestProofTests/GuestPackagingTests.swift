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
        let guest = try #require(Bundle(url: app))
        #expect(guest.bundleIdentifier == "local.agentctl.AgentVM.Guest")
        let version = try #require(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
        let build = try #require(Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
        #expect(guest.infoDictionary?["CFBundleShortVersionString"] as? String == version)
        #expect(guest.infoDictionary?["CFBundleVersion"] as? String == build)
        #expect(guest.infoDictionary?["LSUIElement"] as? Bool == true)
        #expect(guest.infoDictionary?["NSAppleEventsUsageDescription"] as? String != nil)
        let signed = try #require(GuestBuild.signed(at: app))
        #expect(signed.label == "\(version) (Build \(build))")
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
