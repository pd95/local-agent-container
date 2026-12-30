import Darwin
import Foundation

struct GuestDeveloperToolsCommand {
    let work: URL

    func run(
        _ tool: String, _ arguments: [String], timeout: Duration? = .seconds(60), acceptFailure: Bool = false
    ) throws -> (status: Int32, output: String) {
        let log = work.appending(path: "command-\(UUID().uuidString).log")
        let descriptor = open(log.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw GuestDeveloperToolsError("Could not create an installer log.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: log)
        }
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = work
        process.environment = [
            "PATH": "/usr/bin:/usr/sbin:/bin:/sbin", "LC_ALL": "C",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
        ]
        if tool == GuestSetupXcode.executable.path {
            let developer = GuestSetupXcode.application.appending(path: "Contents/Developer")
            process.environment?["DEVELOPER_DIR"] = developer.path
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        if let timeout {
            let deadline = ContinuousClock.now + timeout
            while process.isRunning, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.1) }
        } else {
            process.waitUntilExit()
        }
        if process.isRunning {
            process.terminate()
            let stop = ContinuousClock.now + .seconds(3)
            while process.isRunning, ContinuousClock.now < stop { Thread.sleep(forTimeInterval: 0.1) }
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            throw GuestDeveloperToolsError("\(process.executableURL?.lastPathComponent ?? "Installer") timed out.")
        }
        let end = try handle.seekToEnd()
        let limit: UInt64 = 65_536
        try handle.seek(toOffset: end > limit ? end - limit : 0)
        let data = try handle.read(upToCount: Int(limit)) ?? Data()
        let output = String(decoding: data, as: UTF8.self)
        let result = process.terminationStatus
        guard process.terminationReason == .exit, acceptFailure || result == 0 else {
            let lastLine = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            let name = process.executableURL?.lastPathComponent ?? "Installer"
            let diagnostic = lastLine.isEmpty ? "Exit status \(result)." : String(lastLine.prefix(160))
            throw GuestDeveloperToolsError("\(name) failed. \(diagnostic)")
        }
        return (result, output)
    }
}
