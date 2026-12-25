import Darwin
import Foundation
import Security

struct GuestCodexArchiveInstaller {
    private typealias Archive = GuestCodexReleaseArchive
    let commands: GuestDeveloperToolsCommand

    func install(
        _ archive: GuestInstallerFile, expectedVersion: String? = nil
    ) throws -> GuestDeveloperToolsReport.Result {
        let command = GuestCodexCommand()
        let previous = try command.selection()
        let source = try archive.checkedURL()
        var entries = Data()
        try streamTar(["-tvzf", source.path], limit: Archive.maximumListingBytes) { entries.append($0) }
        let candidate = try command.makeOfflineCandidate()
        defer { try? FileManager.default.removeItem(at: candidate) }
        let legacy = Data(" \(Archive.executable)\n".utf8)
        if entries.split(separator: 10).count == 1, entries.suffix(legacy.count) == legacy {
            var listing = Data()
            try streamTar(["-tzf", source.path], limit: 256) { listing.append($0) }
            guard Archive.matchesListing(listing) else {
                throw GuestDeveloperToolsError("Choose the official Apple silicon Codex archive.")
            }
            try extract(Archive.executable, from: try archive.checkedURL(), to: candidate)
            _ = try archive.checkedURL()
            try Self.verifyExecutable(candidate)
            let version = try command.version(of: candidate, using: commands)
            guard expectedVersion == nil || expectedVersion == version else {
                throw GuestDeveloperToolsError("The selected Codex version changed.")
            }
            try command.installOffline(candidate, replacing: previous)
            return .init(tool: .codex, version: version)
        }
        let members = try Archive.members(entries)
        try extractPackage(members, from: try archive.checkedURL(), to: candidate)
        _ = try archive.checkedURL()
        return try publish(candidate, command: command, previous: previous, expectedVersion: expectedVersion)
    }

    func installOnline(_ package: URL, replacing previous: String?) throws -> GuestDeveloperToolsReport.Result {
        let command = GuestCodexCommand()
        let candidate = try command.makeOfflineCandidate()
        defer { try? FileManager.default.removeItem(at: candidate) }
        try FileManager.default.copyItem(at: package, to: candidate)
        return try publish(candidate, command: command, previous: previous)
    }

    private struct Manifest: Decodable {
        let layoutVersion: Int
        let version: String
        let target: String
        let variant: String
        let entrypoint: String
        let execServer: String?
        let resourcesDir: String
        let pathDir: String
    }

    private func publish(
        _ candidate: URL, command: GuestCodexCommand, previous: String?, expectedVersion: String? = nil
    ) throws -> GuestDeveloperToolsReport.Result {
        let manifest = candidate.appending(path: "codex-package.json")
        let (input, size) = try GuestDeveloperToolsJob.openFile(manifest)
        defer { try? input.close() }
        guard size <= 16_384, let data = try input.read(upToCount: Int(size)),
            let package = try? JSONDecoder().decode(Manifest.self, from: data),
            package.layoutVersion == 1, package.target == "aarch64-apple-darwin", package.variant == "codex",
            package.entrypoint == "bin/codex", package.pathDir == "codex-path",
            package.resourcesDir == "codex-resources"
        else { throw GuestDeveloperToolsError("The Codex package manifest is invalid.") }
        let binary = candidate.appending(path: "bin/codex")
        try Self.verifyExecutable(binary)
        let helper = candidate.appending(path: "bin/codex-code-mode-host")
        try Self.verifyExecutable(helper, identifier: "codex-code-mode-host")
        try Self.verifyExecutable(candidate.appending(path: "codex-path/rg"), identifier: "com.openai.codex.rg")
        let server = candidate.appending(path: Archive.serverPath)
        let present = FileManager.default.fileExists(atPath: server.path)
        if try Archive.requiresServerCheck(declared: package.execServer, present: present) {
            try Self.verifyExecutable(server, identifier: "codex-exec-server")
        }
        try verifyVoice(in: candidate)
        let version = try command.version(of: binary, using: commands)
        guard version == package.version, expectedVersion == nil || expectedVersion == version else {
            throw GuestDeveloperToolsError("The Codex package version does not match.")
        }
        try command.installPackage(candidate, replacing: previous)
        return .init(tool: .codex, version: version)
    }

    private func verifyVoice(in candidate: URL) throws {
        let voice = candidate.appending(path: "codex-resources/voice")
        let files = FileManager.default
        guard files.fileExists(atPath: voice.path) else { return }
        let host = voice.appending(path: "bin/codex-voice-host")
        try Self.verifyExecutable(host, identifier: "com.openai.codex.voice-host")
        for directory in ["lib", "plugins"] {
            let folder = voice.appending(path: directory)
            for name in try files.contentsOfDirectory(atPath: folder.path) {
                let identifier = "com.openai.codex.voice.\(name)"
                try Self.verifyExecutable(folder.appending(path: name), identifier: identifier, type: 6)
            }
        }
    }

    private func extractPackage(_ members: [Archive.Member], from source: URL, to destination: URL) throws {
        let files = FileManager.default
        try files.createDirectory(
            at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var index = 0
        var remaining = 0
        var output: FileHandle?
        defer { try? output?.close() }
        try streamTar(["-xOzf", source.path], limit: Archive.maximumBytes) { data in
            var offset = 0
            while offset < data.count {
                if remaining == 0 {
                    guard index < members.count else {
                        throw GuestDeveloperToolsError("Unexpected Codex archive data.")
                    }
                    let member = members[index]
                    let target = destination.appending(path: member.path)
                    try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let mode: mode_t = member.signed ? 0o700 : 0o600
                    let fd = open(target.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode)
                    guard fd >= 0 else { throw GuestDeveloperToolsError("Could not stage the Codex package.") }
                    output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    remaining = member.bytes
                    index += 1
                }
                let count = min(remaining, data.count - offset)
                try output?.write(contentsOf: data[offset..<(offset + count)])
                remaining -= count
                offset += count
                if remaining == 0 {
                    try output?.close()
                    output = nil
                }
            }
        }
        guard remaining == 0, index == members.count else {
            throw GuestDeveloperToolsError("Incomplete Codex package.")
        }
    }

    private func extract(_ member: String, from source: URL, to destination: URL) throws {
        let descriptor = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o700)
        guard descriptor >= 0 else { throw GuestDeveloperToolsError("Could not stage the Codex executable.") }
        let destinationFile = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? destinationFile.close() }
        try streamTar(["-xOzf", source.path, "--", member], limit: Archive.maximumBytes) {
            try destinationFile.write(contentsOf: $0)
        }
    }

    private func streamTar(_ arguments: [String], limit: Int, consume: (Data) throws -> Void) throws {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        let input = pipe.fileHandleForReading
        defer { try? input.close() }
        let deadline = ContinuousClock.now + .seconds(90)
        let bytes = try readTarOutput(from: input.fileDescriptor, limit: limit, until: deadline, consume: consume)
        while process.isRunning, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        guard !process.isRunning, process.terminationReason == .exit, process.terminationStatus == 0, bytes > 0 else {
            throw GuestDeveloperToolsError("Could not expand the Codex archive.")
        }
    }

    private func readTarOutput(
        from descriptor: Int32, limit: Int, until deadline: ContinuousClock.Instant, consume: (Data) throws -> Void
    ) throws -> Int {
        var bytes = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while ContinuousClock.now < deadline {
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 250)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { break }
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { return bytes }
            guard count > 0 else { break }
            bytes += count
            guard bytes <= limit else {
                throw GuestDeveloperToolsError("The Codex archive contents exceed the expected size.")
            }
            try consume(Data(buffer.prefix(count)))
        }
        throw GuestDeveloperToolsError("Could not finish reading the Codex archive.")
    }

    static func verifyExecutable(_ candidate: URL, identifier: String = "codex", type: UInt8 = 2) throws {
        let (file, _) = try GuestDeveloperToolsJob.openFile(candidate)
        defer { try? file.close() }
        let header = try file.read(upToCount: 16)
        // Little-endian 64-bit Mach-O, CPU_TYPE_ARM64, MH_EXECUTE.
        guard let header, header.count == 16,
            header.prefix(8).elementsEqual([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]),
            header.suffix(4).elementsEqual([type, 0, 0, 0])
        else {
            throw GuestDeveloperToolsError("The Codex archive must contain an Apple silicon executable.")
        }

        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expression =
            #"identifier "\#(identifier)" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate).union(.noNetworkAccess)
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
            let requirement,
            SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess,
            let code, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else {
            throw GuestDeveloperToolsError("The Codex archive does not contain a valid OpenAI-signed executable.")
        }
    }
}
