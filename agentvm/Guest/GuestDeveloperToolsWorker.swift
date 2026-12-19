import AppKit
import Darwin
import Foundation
import Security

@MainActor
enum GuestDeveloperToolsWorker {
    static let authorizeArgument = "--authorize-developer-tools"
    static let installArgument = "--install-developer-tools"
    private static let installerShare = GuestDeveloperToolsJob.guestVolume
        .appending(path: GuestDeveloperToolsJob.shareName, directoryHint: .isDirectory)
    private static let mountedApp = GuestDeveloperToolsJob.guestVolume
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
        do {
            let report: GuestDeveloperToolsReport
            switch arguments[0] {
            case authorizeArgument where arguments.count == 2:
                report = try authorize(id)
            case installArgument where arguments.count == 8:
                report = try install(id, arguments: Array(arguments.dropFirst(2)))
            default:
                throw GuestDeveloperToolsError("Invalid Developer Tools request.")
            }
            try publish(report, savingToGuest: arguments[0] == authorizeArgument)
            exit(EXIT_SUCCESS)
        } catch {
            let failed = GuestDeveloperToolsReport(jobID: id, phase: .failed, message: describe(error))
            try? publish(failed, savingToGuest: arguments[0] == authorizeArgument)
            exit(EXIT_SUCCESS)
        }
    }

    private static func authorize(_ id: UUID) throws -> GuestDeveloperToolsReport {
        let uid = geteuid()
        guard uid != 0, consoleUser(matches: uid), GuestInstall.isInstalled else {
            throw GuestDeveloperToolsError("Open the installed AgentVM-Guest in the signed-in macOS desktop.")
        }
        let request = try GuestDeveloperToolsJob.read(from: installerShare, id: id)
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
                let archive = try copyVerified(media, into: folder)
                let installer = GuestAppleToolInstallers(commands: .init(work: folder))
                xcode = try installer.prepareXcode(archive, format: media.format)
            } catch {
                xcodeFailure = describe(error)
            }
        }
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
            "$worker" \(installArgument) \(requestArguments) "$work" \(candidate) \(xcodeHash)
            """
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
        var scriptError: NSDictionary?
        let result = script.executeAndReturnError(&scriptError)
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
        try verifyInstallerMount()
        let request = try GuestDeveloperToolsJob.read(from: installerShare, id: id)
        guard request.digest == planDigest else {
            throw GuestDeveloperToolsError("The approved installer request changed.")
        }
        let lease = try claimJob(id, boot: boot)
        defer {
            try? FileManager.default.removeItem(at: progressFile(id))
            close(lease)
        }
        let installer = GuestAppleToolInstallers(commands: .init(work: work))
        var report = GuestDeveloperToolsReport(jobID: id, phase: .installing)
        for media in request.job.media {
            report.currentTool = media.tool
            try JSONEncoder().encode(report).write(to: progressFile(id), options: .atomic)
            do {
                let result: GuestDeveloperToolsReport.Result
                switch media.tool {
                case .commandLineTools:
                    let archive = try copyVerified(media, into: work)
                    result = try installer.installCLT(archive, format: media.format)
                case .xcode:
                    guard arguments[4].hasPrefix("/"), arguments[5] != "-" else {
                        throw GuestDeveloperToolsError("Xcode could not be prepared by the guest user.")
                    }
                    result = try installer.installXcode(URL(filePath: arguments[4]), codeHash: arguments[5], owner: uid)
                }
                report.results.append(result)
            } catch {
                report.results.append(.init(tool: media.tool, failure: describe(error)))
            }
        }
        report.currentTool = nil
        report.phase = report.results.contains(where: { $0.failure != nil }) ? .failed : .complete
        return report
    }

    private static func copyVerified(_ media: GuestDeveloperToolsJob.Media, into work: URL) throws -> URL {
        let (file, size) = try GuestDeveloperToolsJob.openFile(installerShare.appending(path: media.fileName))
        defer { try? file.close() }
        guard size == media.bytes else { throw GuestDeveloperToolsError("The selected installer size changed.") }
        let destination = work.appending(path: media.fileName)
        let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw GuestDeveloperToolsError("Could not stage the Apple installer inside the guest.")
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        guard try GuestDeveloperToolsJob.digest(of: file, bytes: size, copyingTo: output) == media.digest else {
            throw GuestDeveloperToolsError("The selected installer changed before installation.")
        }
        try output.close()
        return destination
    }

    private static func verifyInstallerMount() throws {
        var volume = statfs()
        var folder = statfs()
        var info = stat()
        guard statfs(GuestDeveloperToolsJob.guestVolume.path, &volume) == 0,
            statfs(installerShare.path, &folder) == 0, lstat(installerShare.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR, memcmp(&volume.f_fsid, &folder.f_fsid, MemoryLayout<fsid_t>.size) == 0
        else { throw GuestDeveloperToolsError("The Apple installer is not on the AgentVM VirtioFS share.") }
        let type = mountText(volume.f_fstypename)
        let mount = mountText(volume.f_mntonname)
        guard type == "AppleVirtIOFS", mount == GuestDeveloperToolsJob.guestVolume.path else {
            throw GuestDeveloperToolsError("Unexpected installer mount (\(type) at \(mount)).")
        }
    }

    private static func mountText<Value>(_ bytes: Value) -> String {
        withUnsafeBytes(of: bytes) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func verifyAsGuestUser(_ installed: GuestDeveloperToolsReport) -> GuestDeveloperToolsReport {
        guard installed.results.contains(where: { $0.version != nil && $0.failure == nil }) else { return installed }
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
                        let xcodebuild = "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
                        let readiness = try commands.run(xcodebuild, ["-checkFirstLaunchStatus"], acceptFailure: true)
                        switch readiness.status {
                        case 0:
                            _ = try commands.run(xcodebuild, ["-version"])
                        case 69:
                            // xcodebuild uses EX_UNAVAILABLE when first-launch tasks are pending.
                            report.results[index].needsFirstLaunch = true
                        default:
                            throw GuestDeveloperToolsError("Xcode’s first-launch check failed (\(readiness.status)).")
                        }
                    }
                } catch {
                    report.results[index].failure = describe(error)
                    report.phase = .failed
                }
            }
        } catch {
            report.phase = .failed
            report.message = "The installed tools could not be verified from the guest account."
        }
        return report
    }

    private static func verifyCLT(_ commands: GuestDeveloperToolsCommand) throws {
        let compiler = "/Library/Developer/CommandLineTools/usr/bin/clang"
        let sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
        let source = commands.work.appending(path: "verify.c")
        let binary = commands.work.appending(path: "verify-clt")
        try Data("int main(void) { return 0; }\n".utf8).write(to: source, options: .withoutOverwriting)
        _ = try commands.run(compiler, ["-isysroot", sdk, source.path, "-o", binary.path])
        _ = try commands.run(binary.path, [])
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
            throw GuestDeveloperToolsError("Update AgentVM-Guest from the VM’s setup share before installing tools.")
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

    private static func consoleUser(matches uid: uid_t) -> Bool {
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
