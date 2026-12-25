import Foundation

enum GuestXcodeMCPProbe {
    static func read(session: GuestExecWire.Session, verifySignature: Bool = false) -> GuestXcodeMCP? {
        let files = FileManager.default
        let work = files.temporaryDirectory.appending(path: "avm-mcp-status-\(UUID().uuidString)")
        do {
            try files.createDirectory(
                at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: work) }
            let commands = GuestDeveloperToolsCommand(work: work)
            let selected = try commands.run("/usr/bin/xcode-select", ["-p"], timeout: .seconds(3))
            let path = selected.output.trimmingCharacters(in: .newlines)
            let developer = URL(filePath: path, directoryHint: .isDirectory)
            let app = developer.deletingLastPathComponent().deletingLastPathComponent()
            let installation = GuestToolInstallation.xcodeInstallation(
                at: app, macOS: ProcessInfo.processInfo.operatingSystemVersion)
            guard path.hasSuffix(".app/Contents/Developer"),
                case .installed(let version, let build, true) = installation,
                let release = GuestMacOSVersion(version), release.major >= 27
            else {
                return GuestXcodeMCP(
                    session: session, developerDirectory: path, version: nil, build: nil, permission: .unsupported,
                    serverRunning: nil)
            }
            let args = ["DEVELOPER_DIR=\(path)", "/usr/bin/xcrun"]
            let bridge = try commands.run("/usr/bin/env", args + ["--find", "mcpbridge"], timeout: .seconds(3))
            guard bridge.output.trimmingCharacters(in: .newlines).hasPrefix(path + "/") else { return nil }
            if verifySignature {
                guard app.deletingLastPathComponent().path == "/Applications",
                    app.resolvingSymlinksInPath().path == app.path,
                    path.rangeOfCharacter(from: CharacterSet(charactersIn: "'\n\r")) == nil
                else { return nil }
                let verified = try GuestAppleToolInstallers(commands: commands).verifyXcode(app, timeout: .seconds(20))
                guard verified.version == version, verified.build == build else { return nil }
            }
            let status = try commands.run("/usr/bin/env", args + ["mcp-server", "status"], timeout: .seconds(3))
            let result = GuestXcodeMCP.parse(status.output)
            return GuestXcodeMCP(
                session: session, developerDirectory: path, version: version, build: build,
                permission: result.permission, serverRunning: result.running)
        } catch {
            return nil
        }
    }
}
