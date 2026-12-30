import AppKit
import Darwin
import Foundation
import Security

@MainActor
enum GuestDeveloperToolsWorker {
    static let managedArgument = "--authorize-managed-installer"
    static let installArgument = "--install-developer-tools"
    static func installerShare(for id: UUID) -> URL {
        GuestInstallerWire.directory.appending(path: id.uuidString)
    }
    nonisolated static let mountedApp = GuestDeveloperToolsJob.guestVolume
        .appending(path: "AgentVM Setup/AgentVM-Guest.app", directoryHint: .isDirectory)

    static func progressFile(_ id: UUID) -> URL {
        URL(filePath: "/private/var/run/local.agentctl.developer-tools-\(id.uuidString).json")
    }

    static func resultFile(_ id: UUID) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/AgentVM-Guest/DeveloperTools")
            .appending(path: "\(id.uuidString).json")
    }

    static func run(_ arguments: [String]) -> Never {
        guard arguments.count >= 2, let id = UUID(uuidString: arguments[1]) else { exit(EXIT_FAILURE) }
        if arguments[0] == managedArgument, arguments.count == 2 {
            authorize(id)
            exit(EXIT_SUCCESS)
        }
        do {
            guard arguments[0] == installArgument, arguments.count == 9, arguments.last == "managed"
            else {
                throw GuestDeveloperToolsError("Invalid Developer Tools request.")
            }
            let report = try install(id, arguments: Array(arguments.dropFirst(2)))
            try publish(report, savingToGuest: false)
            exit(EXIT_SUCCESS)
        } catch {
            let failed = GuestDeveloperToolsReport(jobID: id, phase: .failed, message: describe(error))
            try? publish(failed, savingToGuest: false)
            exit(EXIT_SUCCESS)
        }
    }

    private static func authorize(_ id: UUID) {
        let uid = geteuid()
        guard uid != 0, consoleUser(matches: uid), GuestInstall.isInstalled,
            let lease = lockAuthorization(id, exclusiveCreation: true)
        else { return }
        defer { close(lease) }
        if let saved = GuestDeveloperToolsController.readReport(resultFile(id), id: id, owner: uid),
            saved.phase.isFinished
        {
            return
        }
        let report: GuestDeveloperToolsReport
        do {
            let installerShare = installerShare(for: id)
            try GuestDeveloperToolsJob.verifyInstallerMount(at: installerShare)
            let request = try GuestDeveloperToolsJob.read(from: installerShare, id: id)
            guard !request.job.selectedTools.isEmpty else {
                throw GuestDeveloperToolsError("No tools were selected to install.")
            }
            report = try performRequest(id, request: request, uid: uid)
        } catch {
            report = .init(jobID: id, phase: .failed, message: describe(error))
        }
        try? publish(report, savingToGuest: true)
    }

    private static func performRequest(
        _ id: UUID, request: (job: GuestDeveloperToolsJob, digest: String), uid: uid_t
    ) throws -> GuestDeveloperToolsReport {
        if let job = request.job.onlineJobID {
            guard let tool = request.job.requestedOnlineTools.first,
                request.job.matchesOnline(job: job, tool: tool)
            else { throw GuestDeveloperToolsError("Check the approved online installation in Manager.") }
            _ = try pinnedExecutable()
            return installOnline(tool, id: id, owner: uid)
        }
        guard request.job.needsAdministrator else {
            throw GuestDeveloperToolsError("The local installer request is invalid.")
        }
        return try installLocal(id, request: request, uid: uid)
    }

    private static func installOnline(_ tool: GuestDeveloperTool, id: UUID, owner: uid_t) -> GuestDeveloperToolsReport {
        let work = FileManager.default.temporaryDirectory.appending(path: "avm-user-tools-\(UUID().uuidString)")
        var retainWork = false
        defer { if !retainWork { try? FileManager.default.removeItem(at: work) } }
        do {
            try FileManager.default.createDirectory(
                at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let progress = GuestDeveloperToolsReport(
                jobID: id, phase: .installing, currentTool: tool, currentToolIsOnline: true)
            try publish(progress, savingToGuest: true)
            guard consoleUser(matches: owner) else {
                throw GuestDeveloperToolsError("Sign in as the original guest user to continue setup.")
            }
            let installer = GuestOnlineToolInstaller(commands: .init(work: work))
            let result = try installer.install(tool)
            return .init(jobID: id, phase: .complete, results: [result])
        } catch {
            retainWork = error is GuestOnlineInstallUncertain
            let failed = GuestDeveloperToolsReport.Result(tool: tool, failure: describe(error))
            return .init(jobID: id, phase: retainWork ? .interrupted : .failed, results: [failed])
        }
    }

    static func withIdleAuthorization(_ id: UUID, _ action: () -> Void) -> Bool {
        guard let fd = lockAuthorization(id, exclusiveCreation: false) else { return false }
        defer { close(fd) }
        action()
        return true
    }

    private static func lockAuthorization(_ id: UUID, exclusiveCreation: Bool) -> Int32? {
        let path = "/private/var/tmp/local.agentctl.developer-tools-\(id.uuidString).lock"
        let flags = O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
        let fd = open(path, exclusiveCreation ? flags | O_EXCL : flags, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o077 == 0, flock(fd, LOCK_EX | LOCK_NB) == 0
        else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func installLocal(
        _ id: UUID, request: (job: GuestDeveloperToolsJob, digest: String), uid: uid_t
    ) throws -> GuestDeveloperToolsReport {
        let boot = try kernelBootID()
        let executable = try pinnedExecutable()
        var stage: (directory: URL, device: dev_t, inode: ino_t)?
        var retainStage = false
        defer {
            var info = stat()
            if !retainStage, let stage, lstat(stage.directory.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFDIR, info.st_uid == uid,
                info.st_dev == stage.device, info.st_ino == stage.inode
            {
                try? FileManager.default.removeItem(at: stage.directory)
            }
        }
        var xcode: (path: URL, codeHash: String)?
        var xcodeFailure: String?
        if let media = request.job.media.first(where: { $0.tool == .xcode }) {
            do {
                try publish(.init(jobID: id, phase: .installing, currentTool: .xcode), savingToGuest: true)
                let folder = FileManager.default.temporaryDirectory.appending(path: "avm-xcode-\(UUID().uuidString)")
                var info = stat()
                guard mkdir(folder.path, 0o700) == 0, lstat(folder.path, &info) == 0,
                    info.st_uid == uid, info.st_mode & S_IFMT == S_IFDIR
                else { throw GuestDeveloperToolsError("Could not create a private Xcode expansion folder.") }
                stage = (folder, info.st_dev, info.st_ino)
                let archive = try GuestInstallerFile(media, in: installerShare(for: id))
                let installer = GuestAppleToolInstallers(commands: .init(work: folder))
                xcode = try installer.prepareXcode(archive, format: media.format)
            } catch {
                xcodeFailure = describe(error)
            }
        }
        try requireCurrentInstall(request, boot: boot, user: uid)
        try publish(.init(jobID: id, phase: .approval), savingToGuest: true)
        let candidate = shellQuote(xcode?.path.path ?? "-")
        let xcodeHash = xcode?.codeHash ?? "-"
        let requestArguments = "\(id.uuidString) \(request.digest) \(uid) \(boot.uuidString)"
        let command = """
            set -eu
            work=$(/usr/bin/mktemp -d /private/var/tmp/agentvm-tools.XXXXXXXX)
            trap '/bin/rm -rf "$work"' 0
            app="$work/AgentVM-Guest.app"
            /bin/cp -RP '\(mountedApp.path)' "$app"
            worker="$app/Contents/MacOS/AgentVM-Guest"
            [ -d "$app" ] && [ ! -L "$app" ] && [ -f "$worker" ] && [ ! -L "$worker" ]
            /usr/bin/codesign --verify --strict -R='cdhash H"\(executable.codeHash)"' "$app"
            actual=$(/usr/bin/shasum -a 256 "$worker")
            [ "${actual%% *}" = '\(executable.digest)' ]
            "$worker" \(installArgument) \(requestArguments) "$work" \(candidate) \(xcodeHash) managed
            """
        let (result, scriptError) = try promptForLocalInstall(command)
        if (scriptError?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -128 {
            return .init(jobID: id, phase: .cancelled)
        }
        if let scriptError {
            retainStage = true
            let error = scriptError[NSAppleScript.errorMessage] as? String ?? "macOS could not confirm the install."
            return .init(jobID: id, phase: .interrupted, message: describe(GuestDeveloperToolsError(error)))
        }
        guard let string = result.stringValue, string.utf8.count <= 2048,
            var report = try? JSONDecoder().decode(GuestDeveloperToolsReport.self, from: Data(string.utf8)),
            report.jobID == id, report.isValid, report.phase.isFinished
        else {
            throw GuestDeveloperToolsError("Administrator authorization could not finish. Check this guest’s console.")
        }
        if let xcodeFailure, let index = report.results.firstIndex(where: { $0.tool == .xcode && $0.failure != nil }) {
            report.results[index].failure = xcodeFailure
        }
        return verifyAsGuestUser(report)
    }

    private static func promptForLocalInstall(_ command: String) throws -> (NSAppleEventDescriptor, NSDictionary?) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let source = """
            with timeout of 3800 seconds
                do shell script "\(escaped)" with administrator privileges without altering line endings
            end timeout
            """
        guard let script = NSAppleScript(source: source) else {
            throw GuestDeveloperToolsError("Could not start the macOS administrator prompt.")
        }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        return (result, error)
    }

    private static func install(_ id: UUID, arguments: [String]) throws -> GuestDeveloperToolsReport {
        let planDigest = arguments[0]
        let work = URL(filePath: arguments[3], directoryHint: .isDirectory)
        var info = stat()
        guard geteuid() == 0, let uid = uid_t(arguments[1]), uid != 0, consoleUser(matches: uid),
            let boot = UUID(uuidString: arguments[2]), try kernelBootID() == boot,
            GuestDeveloperToolsJob.isDigest(planDigest), work.deletingLastPathComponent().path == "/private/var/tmp",
            work.lastPathComponent.hasPrefix("agentvm-tools."), lstat(work.path, &info) == 0,
            info.st_uid == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700
        else { throw GuestDeveloperToolsError("The approved guest administrator or installer workspace changed.") }
        let installerShare = installerShare(for: id)
        try GuestDeveloperToolsJob.verifyInstallerMount(at: installerShare)
        let request = try GuestDeveloperToolsJob.read(from: installerShare, id: id)
        guard request.digest == planDigest, request.job.needsAdministrator else {
            throw GuestDeveloperToolsError("The approved installer request changed.")
        }
        _ = try pinnedExecutable()
        try requireCurrentInstall(request, boot: boot, user: uid)
        let lease = try claimJob(id, boot: boot)
        defer {
            try? FileManager.default.removeItem(at: progressFile(id))
            close(lease)
        }
        let commands = GuestDeveloperToolsCommand(work: work)
        let installer = GuestAppleToolInstallers(commands: commands)
        var report = GuestDeveloperToolsReport(jobID: id, phase: .installing)
        if let installed = request.job.resumeXcode {
            guard arguments.count == 7,
                try installer.verifiedBuild(codeHash: installed.codeHash, elevated: true) == installed
            else { throw GuestDeveloperToolsError("The installed Xcode changed. Check First Launch before retrying.") }
            let result = finishXcode(installed, installer: installer, report: &report) {
                try requireCurrentInstall(request, boot: boot, user: uid)
            }
            report.results.append(result)
        }
        for media in request.job.administratorMedia {
            report.currentTool = media.tool
            try JSONEncoder().encode(report).write(to: progressFile(id), options: .atomic)
            do {
                let result: GuestDeveloperToolsReport.Result
                switch media.tool {
                case .commandLineTools:
                    let archive = try GuestInstallerFile(media, in: installerShare)
                    result = try installer.installCLT(archive, format: media.format)
                case .xcode:
                    guard arguments[4].hasPrefix("/"), arguments[5] != "-" else {
                        throw GuestDeveloperToolsError("Xcode could not be prepared by the guest user.")
                    }
                    let installed = try installer.installXcode(
                        URL(filePath: arguments[4]), codeHash: arguments[5], owner: uid
                    ) {
                        try requireCurrentInstall(request, boot: boot, user: uid)
                    }
                    if request.job.xcodeAgreement != nil {
                        result = finishXcode(installed, installer: installer, report: &report) {
                            try requireCurrentInstall(request, boot: boot, user: uid)
                        }
                    } else {
                        result = .init(tool: .xcode, version: installed.version, build: installed.build)
                    }
                case .homebrew:
                    let archive = try GuestInstallerFile(media, in: installerShare)
                    result = try GuestHomebrewInstaller(commands: commands).install(archive, owner: uid)
                case .codex:
                    throw GuestDeveloperToolsError("Install Codex CLI from the signed-in guest account.")
                }
                report.results.append(result)
            } catch let error as GuestInstallerMountUncertain {
                report.results.append(.init(tool: media.tool, failure: describe(error)))
                report.phase = .interrupted
                break
            } catch {
                report.results.append(.init(tool: media.tool, failure: describe(error)))
            }
        }
        report.currentTool = nil
        report.xcodeStep = nil
        if report.phase == .installing {
            report.phase = report.results.contains(where: { $0.failure != nil }) ? .failed : .complete
        }
        return report
    }

    private static func finishXcode(
        _ build: GuestXcodeBuild, installer: GuestAppleToolInstallers, report: inout GuestDeveloperToolsReport,
        authorize: () throws -> Void
    ) -> GuestDeveloperToolsReport.Result {
        let executable = GuestSetupXcode.executable
        var result = GuestDeveloperToolsReport.Result(
            tool: .xcode, version: build.version, build: build.build, xcodeBuild: build)
        func publishStep(_ step: GuestXcodeSetup.Step) throws {
            report.currentTool = .xcode
            report.xcodeStep = step
            var progress = report
            progress.results.append(result)
            try JSONEncoder().encode(progress).write(to: progressFile(report.jobID), options: .atomic)
        }
        do {
            try publishStep(.checking)
            try GuestXcodeSetup.complete(
                build, verify: { try installer.verifiedBuild(codeHash: build.codeHash, elevated: true) },
                progress: publishStep, authorize: authorize,
                runtimeVersion: {
                    try installer.commands.run(executable.path, ["-version"], timeout: .seconds(300)).output
                },
                run: { arguments in
                    _ = try installer.commands.run(executable.path, arguments, timeout: .seconds(900))
                })
        } catch {
            result.failure = describe(error)
            result.needsFirstLaunch = true
        }
        return result
    }

    private static func verifyAsGuestUser(_ installed: GuestDeveloperToolsReport) -> GuestDeveloperToolsReport {
        guard installed.phase != .interrupted,
            installed.results.contains(where: { $0.version != nil && $0.failure == nil })
        else { return installed }
        let work = FileManager.default.temporaryDirectory.appending(path: "avm-verify-\(UUID().uuidString)")
        var report = installed
        do {
            try FileManager.default.createDirectory(
                at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: work) }
            let commands = GuestDeveloperToolsCommand(work: work)
            for index in report.results.indices where report.results[index].failure == nil {
                do {
                    switch report.results[index].tool {
                    case .commandLineTools:
                        try verifyCLT(commands)
                    case .xcode:
                        let xcodebuild = GuestSetupXcode.executable.path
                        if let expected = report.results[index].xcodeBuild {
                            let installer = GuestAppleToolInstallers(commands: commands)
                            let actual = try installer.verifiedBuild(codeHash: expected.codeHash, elevated: false)
                            guard actual == expected else {
                                throw GuestDeveloperToolsError("Xcode changed. Check First Launch in Guest.")
                            }
                        }
                        let readiness = try commands.run(
                            xcodebuild, ["-checkFirstLaunchStatus"], timeout: .seconds(180), acceptFailure: true)
                        switch readiness.status {
                        case 0:
                            _ = try commands.run(xcodebuild, ["-version"])
                        case 69:
                            // xcodebuild uses EX_UNAVAILABLE when first-launch tasks are pending.
                            report.results[index].needsFirstLaunch = true
                            if report.results[index].xcodeBuild != nil {
                                throw GuestDeveloperToolsError("Xcode still needs setup. Check First Launch or retry.")
                            }
                        default:
                            throw GuestDeveloperToolsError("Xcode’s first-launch check failed (\(readiness.status)).")
                        }
                    case .homebrew:
                        let version = try GuestHomebrewInstaller(commands: commands)
                            .verifyVersion(report.results[index])
                        report.results[index].freshHomebrewPackage = nil
                        report.results[index].version = version
                    case .codex:
                        throw GuestDeveloperToolsError("Codex CLI was not installed from the online source.")
                    }
                } catch {
                    report.results[index].failure = describe(error)
                    report.phase = .failed
                }
            }
        } catch {
            report.phase = .failed
            report.message = "The installed tools could not be verified from the guest account."
            for index in report.results.indices where report.results[index].failure == nil {
                report.results[index].failure = report.message
            }
        }
        return report
    }

    static func verifyCLT(_ commands: GuestDeveloperToolsCommand) throws {
        let source = commands.work.appending(path: "verify.c")
        let binary = commands.work.appending(path: "verify-clt")
        try Data("int main(void) { return 0; }\n".utf8).write(to: source, options: .withoutOverwriting)
        let arguments = ["-isysroot", GuestToolInstallation.cltSDK, source.path, "-o", binary.path]
        _ = try commands.run(GuestToolInstallation.cltCompiler, arguments)
        _ = try commands.run(binary.path, [])
    }

    private static func requireCurrentInstall(
        _ request: (job: GuestDeveloperToolsJob, digest: String), boot: UUID, user: uid_t
    ) throws {
        guard let session = request.job.nativeSession, session.guestBoot == boot, session.user == user,
            consoleUser(matches: user),
            GuestInstallerWire.nativeInstallIsCurrent(request.job.id, manifest: request.digest, session: session)
        else { throw GuestDeveloperToolsError("The installation changed or ended. Review it again in Manager.") }
    }

    private static func claimJob(_ id: UUID, boot: UUID) throws -> Int32 {
        let base = "/private/var/run/local.agentctl.developer-tools"
        let descriptor = open(base + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw GuestDeveloperToolsError("Could not lock the guest installer.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o077 == 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0
        else {
            close(descriptor)
            throw GuestDeveloperToolsError("Another Developer Tools installation is running.")
        }
        let name = "\(base)-\(boot.uuidString)-\(id.uuidString).claim"
        let claim = open(name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard claim >= 0 else {
            close(descriptor)
            throw GuestDeveloperToolsError("This boot already used the approved installer request.")
        }
        close(claim)
        return descriptor
    }

    private static func pinnedExecutable() throws -> (codeHash: String, digest: String) {
        var selfCode: SecCode?
        var mountedCode: SecStaticCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
            SecStaticCodeCreateWithPath(mountedApp as CFURL, [], &mountedCode) == errSecSuccess, let mountedCode,
            SecStaticCodeCheckValidity(mountedCode, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
        else { throw GuestDeveloperToolsError("Open the current AgentVM-Guest from the VM’s setup share.") }
        let identity = try signingIdentity(mountedCode)
        let codeHash = identity.map { String(format: "%02x", $0) }.joined()
        var requirement: SecRequirement?
        let text = "identifier \"local.agentctl.AgentVM.Guest\" and cdhash H\"\(codeHash)\""
        guard identity.count == 20, SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecCodeCheckValidity(selfCode, [], requirement) == errSecSuccess
        else {
            throw GuestDeveloperToolsError("Choose Update Guest… in Manager to match the signed installer build.")
        }
        let url = mountedApp.appending(path: "Contents/MacOS/AgentVM-Guest")
        let (file, size) = try GuestDeveloperToolsJob.openFile(url)
        defer { try? file.close() }
        return (codeHash, try GuestDeveloperToolsJob.digest(of: file, bytes: size))
    }

    private static func signingIdentity(_ code: SecStaticCode) throws -> Data {
        var details: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details)
        guard status == errSecSuccess, let details = details as? [String: Any],
            details[kSecCodeInfoIdentifier as String] as? String == "local.agentctl.AgentVM.Guest",
            let hash = details[kSecCodeInfoUnique as String] as? Data
        else { throw GuestDeveloperToolsError("Could not verify the AgentVM-Guest installer helper.") }
        return hash
    }

    nonisolated static func consoleUser(matches uid: uid_t) -> Bool {
        var info = stat()
        return stat("/dev/console", &info) == 0 && info.st_uid == uid
    }

    private static func kernelBootID() throws -> UUID {
        var bytes = [CChar](repeating: 0, count: 64)
        var length = bytes.count
        let status = sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0)
        let value = String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard status == 0, let uuid = UUID(uuidString: value) else {
            throw GuestDeveloperToolsError("Could not identify the guest boot.")
        }
        return uuid
    }

    private static func publish(_ report: GuestDeveloperToolsReport, savingToGuest: Bool) throws {
        let data = try JSONEncoder().encode(report)
        if savingToGuest, geteuid() != 0 { try data.write(to: resultFile(report.jobID), options: .atomic) }
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func describe(_ error: any Error) -> String {
        let text = error.localizedDescription.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(decoding: String(String.UnicodeScalarView(text)).utf8.prefix(160), as: UTF8.self)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
