import Foundation
import Testing

@testable import AgentVM

struct GuestDeveloperToolTests {
    @Test(arguments: ["xip", "aea", "dmg", "pkg"])
    func routesLocalInstallersToBuiltInApps(_ suffix: String) throws {
        try withDirectory { directory in
            let tool: GuestDeveloperTool = ["xip", "aea"].contains(suffix) ? .xcode : .commandLineTools
            let file = directory.appending(path: "Installer.\(suffix)")
            try Data("selection fixture".utf8).write(to: file)
            let installer = try tool.installer(at: file)
            let appNames = [
                "xip": "Archive Utility.app", "aea": "Archive Utility.app",
                "dmg": "DiskImageMounter.app", "pkg": "Installer.app",
            ]
            #expect(installer.systemApp.lastPathComponent == appNames[suffix])
            #expect(installer.systemApp.path.hasPrefix("/System/Library/CoreServices/"))
            #expect(FileManager.default.fileExists(atPath: installer.systemApp.path))
            let other: GuestDeveloperTool = tool == .xcode ? .commandLineTools : .xcode
            #expect(throws: GuestDeveloperToolsError.self) { try other.installer(at: file) }
        }
    }

    @Test func rejectsMissingEmptyAndLinkedInstallers() throws {
        try withDirectory { directory in
            let missing = directory.appending(path: "missing.xip")
            #expect(throws: GuestDeveloperToolsError.self) { try GuestDeveloperTool.xcode.installer(at: missing) }
            let empty = directory.appending(path: "empty.xip")
            try Data().write(to: empty)
            #expect(throws: GuestDeveloperToolsError.self) { try GuestDeveloperTool.xcode.installer(at: empty) }
            let real = directory.appending(path: "real.xip")
            try Data("fixture".utf8).write(to: real)
            let linked = directory.appending(path: "linked.xip")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
            #expect(throws: GuestDeveloperToolsError.self) { try GuestDeveloperTool.xcode.installer(at: linked) }
        }
    }

    @Test func checksAnActualXcodeBundleAndItsMinimumMacOS() throws {
        try withDirectory { root in
            let minimum = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 0)
            let older = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0)
            #expect(GuestToolInstallation.findXcode(in: [root], macOS: minimum) == .notDetected)
            let bundle = root.appending(path: "Xcode.app/Contents", directoryHint: .isDirectory)
            let executable = bundle.appending(path: "MacOS/Xcode")
            try FileManager.default.createDirectory(at: executable, withIntermediateDirectories: true)
            #expect(GuestToolInstallation.findXcode(in: [root], macOS: minimum) == .unavailable)
            try writePlist(
                [
                    "CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27.3",
                    "LSMinimumSystemVersion": "26.6",
                ],
                at: bundle.appending(path: "Info.plist"))
            try writePlist(["ProductBuildVersion": "27C47"], at: bundle.appending(path: "version.plist"))
            #expect(GuestToolInstallation.findXcode(in: [root], macOS: minimum) == .unavailable)
            try FileManager.default.removeItem(at: executable)
            try Data("fixture".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            #expect(
                GuestToolInstallation.findXcode(in: [root], macOS: minimum)
                    == .installed(version: "27.3", build: "27C47", supported: true))
            #expect(
                GuestToolInstallation.findXcode(in: [root], macOS: older)
                    == .installed(version: "27.3", build: "27C47", supported: false))
        }
    }

    @Test func recognizesOnlyTheStandaloneCommandLineToolsReceipt() throws {
        let fields = ["pkgid": "com.apple.pkg.CLTools_Executables", "pkg-version": "27.3.0.0.1796019205"]
        let receipt = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        #expect(GuestToolInstallation.cltVersion(from: receipt) == "27.3.0.0.1796019205")
        let other = try PropertyListSerialization.data(
            fromPropertyList: ["pkgid": "com.apple.dt.Xcode", "pkg-version": "27.3"], format: .xml, options: 0)
        #expect(GuestToolInstallation.cltVersion(from: other) == nil)
    }

    private func writePlist(_ value: [String: String], at url: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: url)
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
