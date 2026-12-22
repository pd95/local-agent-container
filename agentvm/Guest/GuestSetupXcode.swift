import Darwin
import Foundation

enum GuestSetupXcode {
    static let application = URL(filePath: "/Applications/Xcode.app", directoryHint: .isDirectory)

    static func isReady(_ step: GuestSetupPlan.Entry) async -> Bool {
        await Task.detached(priority: .utility) {
            var info = stat()
            guard let expectedBuild = step.build, lstat(application.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFDIR
            else { return false }
            let work = FileManager.default.temporaryDirectory.appending(path: "avm-xcode-ready-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(
                    at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: work) }
                let commands = GuestDeveloperToolsCommand(work: work)
                let (version, build) = try GuestAppleToolInstallers(commands: commands).verifyXcode(application)
                guard version == step.version, build == expectedBuild else { return false }
                let xcodebuild = application.appending(path: "Contents/Developer/usr/bin/xcodebuild")
                let result = try commands.run(
                    xcodebuild.path, ["-checkFirstLaunchStatus"], timeout: .seconds(5), acceptFailure: true)
                return result.status == 0
            } catch {
                return false
            }
        }.value
    }
}
