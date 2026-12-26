import Darwin
import Foundation

enum GuestSetupXcode {
    static let application = URL(filePath: "/Applications/Xcode.app", directoryHint: .isDirectory)

    static func isReady(_ step: GuestSetupPlan.Entry) async -> Bool {
        guard case .xcode(let version, let build, true) = await checkFirstLaunch(expected: step.signedXcode)
        else { return false }
        return version == step.version && build == step.build
    }

    static func checkFirstLaunch(expected: GuestXcodeBuild? = nil) async -> GuestInstallationQueue.Observation {
        await Task.detached(priority: .utility) {
            var info = stat()
            guard lstat(application.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFDIR
            else { return GuestInstallationQueue.Observation.unknown }
            let work = FileManager.default.temporaryDirectory.appending(path: "avm-xcode-ready-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(
                    at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: work) }
                let commands = GuestDeveloperToolsCommand(work: work)
                let installer = GuestAppleToolInstallers(commands: commands)
                let (version, build) = try installer.verifyXcode(application, codeHash: expected?.codeHash)
                guard let build else { return .unknown }
                if let expected, expected.version != version || expected.build != build { return .unknown }
                let xcodebuild = application.appending(path: "Contents/Developer/usr/bin/xcodebuild")
                let result = try commands.run(
                    xcodebuild.path, ["-checkFirstLaunchStatus"], timeout: .seconds(5), acceptFailure: true)
                guard result.status == 0 || result.status == 69 else { return .unknown }
                return .xcode(version: version, build: build, ready: result.status == 0)
            } catch {
                return .unknown
            }
        }.value
    }
}
