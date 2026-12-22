import Darwin
import Foundation
import Security

struct GuestCodexArchiveInstaller {
    private static let maximumBytes = 768 * 1024 * 1024
    let commands: GuestDeveloperToolsCommand

    func install(_ archive: GuestInstallerFile) throws -> GuestDeveloperToolsReport.Result {
        let command = GuestCodexCommand()
        let previous = try command.selection()
        let source = try archive.checkedURL()
        let member = GuestCodexReleaseArchive.executable
        var entries = Data()
        try streamTar(["-tzf", source.path], limit: 256) { entries.append($0) }
        guard GuestCodexReleaseArchive.matchesListing(entries) else {
            throw GuestDeveloperToolsError("Choose the official Apple silicon Codex CLI archive.")
        }
        let candidate = try command.makeOfflineCandidate()
        defer { try? FileManager.default.removeItem(at: candidate) }
        try extract(member, from: try archive.checkedURL(), to: candidate)
        _ = try archive.checkedURL()
        try Self.verifyExecutable(candidate)
        let version = try command.version(of: candidate, using: commands)
        try command.installOffline(candidate, replacing: previous)
        return .init(tool: .codex, version: version)
    }

    private func extract(_ member: String, from source: URL, to destination: URL) throws {
        let descriptor = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o700)
        guard descriptor >= 0 else { throw GuestDeveloperToolsError("Could not stage the Codex executable.") }
        let destinationFile = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? destinationFile.close() }
        try streamTar(["-xOzf", source.path, "--", member], limit: Self.maximumBytes) {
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

    static func verifyExecutable(_ candidate: URL) throws {
        let (file, _) = try GuestDeveloperToolsJob.openFile(candidate)
        defer { try? file.close() }
        let header = try file.read(upToCount: 16)
        // Little-endian 64-bit Mach-O, CPU_TYPE_ARM64, MH_EXECUTE.
        guard let header, header.count == 16,
            header.prefix(8).elementsEqual([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]),
            header.suffix(4).elementsEqual([2, 0, 0, 0])
        else {
            throw GuestDeveloperToolsError("The Codex archive must contain an Apple silicon executable.")
        }

        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expression =
            #"identifier "codex" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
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
