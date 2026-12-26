import Darwin
import Foundation

enum GuestXcodeMCPAuthorization {
    static let argument = "--authorize-xcode-mcp"
    private typealias Input = GuestXcodeMCP.AuthorizationInput
    private typealias Failure = GuestXcodeMCP.AuthorizationFailure

    static func apply(_ change: GuestXcodeMCP.Change, password: String, executable: String) -> String? {
        let failure = "Could not confirm guest authorization. Check Xcode MCP status."
        let worker = Process()
        let input = Pipe()
        worker.executableURL = URL(filePath: executable)
        worker.arguments = [argument]
        worker.standardInput = input
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        do {
            let data = try JSONEncoder().encode(Input(change: change, password: password))
            guard data.count <= 2048 else { return Failure.invalidInput.message }
            try worker.run()
            defer { if worker.isRunning { worker.terminate() } }
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
            let deadline = ContinuousClock.now + .seconds(30)
            while worker.isRunning, .now < deadline { Thread.sleep(forTimeInterval: 0.1) }
            guard !worker.isRunning, worker.terminationReason == .exit else { return failure }
            if worker.terminationStatus == 0 { return nil }
            return Failure(rawValue: worker.terminationStatus)?.message ?? failure
        } catch {
            return failure
        }
    }

    @MainActor
    static func run() -> Int32 {
        guard GuestInstall.isInstalled, let data = try? FileHandle.standardInput.read(upToCount: 2049),
            data.count <= 2048, let input = try? JSONDecoder().decode(Input.self, from: data),
            GuestAdministratorValidation.supportsPassword(input.password),
            input.change.expected.canChange, input.change.policy.permission != input.change.expected.permission
        else { return Failure.invalidInput.rawValue }
        guard input.change.administrator == NSUserName(),
            input.change.expected.session.guestBoot == GuestBoot.id,
            input.change.expected.session.effectiveUser == GuestBoot.consoleUser
        else { return Failure.accountChanged.rawValue }
        let path = input.change.expected.developerDirectory
        guard path.hasPrefix("/Applications/"), path.hasSuffix(".app/Contents/Developer"), !path.contains("'")
        else { return Failure.invalidInput.rawValue }
        let sudo = Process()
        let pipe = Pipe()
        let errors = Pipe()
        sudo.executableURL = URL(filePath: "/usr/bin/sudo")
        sudo.arguments = input.arguments
        sudo.currentDirectoryURL = URL(filePath: "/")
        sudo.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        sudo.standardInput = pipe
        sudo.standardOutput = FileHandle.nullDevice
        sudo.standardError = errors
        let writer = pipe.fileHandleForWriting
        let reader = errors.fileHandleForReading.fileDescriptor
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0, fcntl(reader, F_SETFL, O_NONBLOCK) == 0
        else { return Failure.pipeUnavailable.rawValue }
        guard GuestBoot.consoleUser == input.change.expected.session.effectiveUser else {
            return Failure.accountChanged.rawValue
        }
        do {
            try sudo.run()
        } catch {
            return Failure.launchFailed.rawValue
        }
        let failure: Failure
        do {
            try input.sendPassword(to: writer)
            let deadline = ContinuousClock.now + .seconds(20)
            var diagnostic = GuestXcodeMCP.SudoDiagnostic()
            while sudo.isRunning, .now < deadline {
                drain(reader, into: &diagnostic)
                Thread.sleep(forTimeInterval: 0.1)
            }
            if !sudo.isRunning {
                guard sudo.terminationReason == .exit else { return Failure.interrupted.rawValue }
                if sudo.terminationStatus == 0 { return 0 }
                drain(reader, into: &diagnostic)
                return Failure.fromSudo(sudo.terminationStatus, diagnostic: diagnostic).rawValue
            }
            failure = .timedOut
        } catch {
            failure = .writeFailed
        }
        if sudo.isRunning {
            sudo.terminate()
            let deadline = ContinuousClock.now + .seconds(3)
            while sudo.isRunning, .now < deadline { Thread.sleep(forTimeInterval: 0.1) }
            if sudo.isRunning { _ = kill(sudo.processIdentifier, SIGKILL) }
        }
        return failure.rawValue
    }

    private static func drain(_ descriptor: Int32, into diagnostic: inout GuestXcodeMCP.SudoDiagnostic) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<4 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            diagnostic.append(buffer.prefix(count))
        }
    }
}
