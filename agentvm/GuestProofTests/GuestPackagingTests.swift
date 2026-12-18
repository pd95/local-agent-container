import Foundation
import Security
import Testing

struct GuestPackagingTests {
    @Test func embedsOnlyTheSignedGuestApplicationInTheSetupShare() throws {
        let resources = try #require(Bundle.main.resourceURL)
        let setup = resources.appending(path: "AgentVM Setup", directoryHint: .isDirectory)
        let applications = try FileManager.default.contentsOfDirectory(at: setup, includingPropertiesForKeys: nil)
        #expect(applications.map(\.lastPathComponent) == ["AgentVM-Guest.app"])
        let app = try #require(applications.first)
        #expect(Bundle(url: app)?.bundleIdentifier == "local.agentctl.AgentVM.Guest")
        var code: SecStaticCode?
        try #require(SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess)
        let signedApp = try #require(code)
        #expect(SecStaticCodeCheckValidity(signedApp, [], nil) == errSecSuccess)
    }
}
