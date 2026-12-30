import Darwin
import Foundation
import Testing

@testable import AgentVM

#if DEBUG
    @MainActor
    struct VMGuestXcodeMCPProof {
        struct Configuration: Decodable {
            let vmID: UUID
            let developerDirectory: String
            let nodePath: String
        }

        let name = "AgentVM Proof — Guest Xcode MCP"
        let shareName = "Guest Xcode MCP Proof"
        let cli = VMGuestCommandProofTests()
        let files = FileManager.default

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "guest-xcode-mcp"))
        func buildsAndTestsOfflineThenReconnectsAfterRestart() async throws {
            let (config, runtime, share) = try proofTarget()
            let build = cli.checkout.appending(path: "agentvm/.build")
            let library = runtime.library
            let token = UUID().uuidString
            let fixture = try share.resolve().appending(path: token)
            try files.copyItem(at: cli.checkout.appending(path: "agentvm/tests/fixtures/GuestXcodeMCP"), to: fixture)
            defer { try? files.removeItem(at: fixture) }
            try Data(token.utf8).write(to: fixture.appending(path: "host-marker"))
            let guestFixture = GuestSharedFiles.volume.path + "/\(share.mountName)/\(token)"
            let work = build.appending(path: "guest-xcode-mcp-proof-\(token)")
            try files.createDirectory(
                at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let socketFolder = try privateSocketDirectory()
            defer { try? files.removeItem(at: socketFolder) }
            let socket = socketFolder.appending(path: "mcp.sock")
            let guestTool = ["/usr/bin/env", "DEVELOPER_DIR=\(config.developerDirectory)", "/usr/bin/xcrun"]
            let exec = ["exec", "--name", name, "--"]
            let relayConfig = try configureRelay(
                exec + guestTool + ["mcpbridge"], in: library, work: work, socket: socket)
            try await verifyOfflineBuild(
                runtime, config: config, guestTool: guestTool, token: token, guestFixture: guestFixture,
                fixture: fixture, work: work, socket: socket, relayConfig: relayConfig)
        }

        func proofTarget() throws -> (Configuration, VMRuntime, VMSharedFolder) {
            let build = cli.checkout.appending(path: "agentvm/.build")
            let settings = build.appending(path: "guest-xcode-mcp-proof.json")
            try #require(
                files.fileExists(atPath: settings.path), "Configure the proof as described in agentvm/TESTING.md.")
            let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: settings))
            try #require(config.developerDirectory.hasPrefix("/") && config.nodePath.hasPrefix("/"))

            let library = VMLibrary.configured()
            let records = try library.records()
            let named = records.filter { $0.name == name && $0.temporaryTest != true }
            let record = try #require(named.count == 1 ? named.first : nil, "Select one disposable VM named \(name).")
            try #require(
                record.id == config.vmID, "Use the named proof VM’s UUID in the configuration: \(record.id).")
            try #require(files.isExecutableFile(atPath: config.nodePath), "Configure the absolute Mac Node.js path.")
            let runtime = VMRuntime(library: library, record: record)
            try #require(!VMFileLock.isHeld(at: runtime.lock), "Shut down the selected disposable VM first.")
            let shares = record.sharedFolders ?? []
            let share = try #require(shares.count == 1 ? shares.first : nil, "Configure a dedicated proof share.")
            try #require(share.name == shareName && share.readOnly == false)
            return (config, runtime, share)
        }

        private func verifyOfflineBuild(
            _ runtime: VMRuntime, config: Configuration, guestTool: [String], token: String, guestFixture: String,
            fixture: URL, work: URL, socket: URL, relayConfig: URL
        ) async throws {
            let progress = RestoreProofProgress()
            progress.title = "Starting the offline Xcode proof guest…"
            progress.detail = "Sign in and open AgentVM-Guest in the disposable VM if needed."
            progress.show()
            defer { progress.close() }

            let first = UUID()
            let restarted = UUID()
            do {
                try await start(runtime, boot: first, tools: guestTool, marker: token, guestFixture: guestFixture)
                let relay = try launchNode(
                    config, script: "mcp/host-relay.mjs", arguments: [relayConfig.path],
                    log: work.appending(path: "relay.stderr"))
                defer { if relay.isRunning { relay.terminate() } }
                try await awaitFile(socket, process: relay, seconds: 10)
                let clientLog = work.appending(path: "client.log")
                let worker = try launchNode(
                    config, script: "agentvm/tests/guest-xcode-mcp-proof.mjs",
                    arguments: [
                        socket.path, work.path, fixture.path, "\(guestFixture)/GuestXcodeMCP.xcodeproj", token,
                    ], log: clientLog)
                defer { if worker.isRunning { worker.terminate() } }
                do {
                    try await finishApproval(
                        "first", boot: first, runtime: runtime, work: work, worker: worker, progress: progress)
                    progress.title = "Building and testing in guest Xcode…"
                    try await awaitFile(work.appending(path: "ready-to-stop.json"), process: worker, seconds: 240)
                    try requireOffline(runtime, boot: first, headless: true)
                    try await stop(runtime, boot: first, progress: progress)
                    try await awaitFile(work.appending(path: "stream-ended.json"), process: worker, seconds: 15)
                    try #require(runtime.hasCleanShutdown(bootID: first))

                    progress.title = "Starting a fresh offline guest boot…"
                    progress.detail = "Sign in if macOS asks. The proof will open a new Xcode MCP session."
                    try await start(
                        runtime, boot: restarted, tools: guestTool, marker: token, guestFixture: guestFixture)
                    try Data().write(to: work.appending(path: "restart-ready"), options: .atomic)
                    try await finishApproval(
                        "restarted", boot: restarted, runtime: runtime, work: work, worker: worker, progress: progress)
                    let deadline = ContinuousClock.now + .seconds(15)
                    while worker.isRunning, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                    try #require(!worker.isRunning, "The Xcode MCP client did not exit.")
                    try #require(worker.terminationStatus == 0)
                    try requireOffline(runtime, boot: restarted, headless: true)
                    try await stop(runtime, boot: restarted, progress: progress)
                    try #require(runtime.hasCleanShutdown(bootID: restarted))
                } catch {
                    let diagnostics = (try? Data(contentsOf: clientLog)).map {
                        String(decoding: $0.suffix(3000), as: UTF8.self)
                    }
                    throw AgentVMError("\(error.localizedDescription)\n\(diagnostics ?? "")\nProof files: \(work.path)")
                }
            } catch {
                if let boot = runtime.status(), boot.id == first || boot.id == restarted {
                    do {
                        // A cancelled proof still owns this boot. Give cleanup its own bounded wait.
                        try await Task { @MainActor in
                            try await stop(runtime, boot: boot.id, forceIfNeeded: true)
                        }.value
                    } catch {
                        Issue.record("Could not stop the proof boot: \(error.localizedDescription)")
                    }
                }
                throw error
            }
        }

        private func start(
            _ runtime: VMRuntime, boot: UUID, tools: [String], marker: String, guestFixture: String
        ) async throws {
            let started = try await runtime.start(
                showConsole: false, offline: true, bootID: boot, guestCommands: true, requiresGuestCommands: true)
            try #require(started.id == boot)
            try await VMGuestCommandClient.wait(for: runtime, boot: started, seconds: 100)
            try requireOffline(runtime, boot: boot)
            let exec = ["exec", "--name", name, "--"]
            let markerRead = try await cli.command(
                exec + ["/bin/cat", "\(guestFixture)/host-marker"], in: runtime.library)
            try #require(
                markerRead.status == 0 && markerRead.text == marker, "The guest share does not match the Mac fixture.")
            let bridge = try await cli.command(exec + tools + ["--find", "mcpbridge"], in: runtime.library)
            try #require(bridge.status == 0, "The selected guest Xcode has no mcpbridge. \(bridge.diagnostics)")
            let status = try await cli.command(exec + tools + ["mcp-server", "status"], in: runtime.library)
            try #require(
                status.status == 0 && status.text.split(whereSeparator: \.isNewline).contains("Permission: enabled"),
                "Enable ordinary Xcode MCP approval in the selected guest. \(status.text) \(status.diagnostics)")
            try requireOffline(runtime, boot: boot)
        }

        private func requireOffline(_ runtime: VMRuntime, boot: UUID, headless: Bool = false) throws {
            let status = try #require(runtime.status())
            try #require(status.id == boot && status.networkConnected == false && status.networkAttached == false)
            try #require(status.guestCommandReadiness == .ready)
            if headless { try #require(status.consoleVisible == false) }
        }

        func stop(
            _ runtime: VMRuntime, boot: UUID, progress: RestoreProofProgress? = nil, forceIfNeeded: Bool = false
        ) async throws {
            guard let current = runtime.status(), current.id == boot else { return }
            progress?.title = "Waiting for guest macOS to shut down…"
            progress?.detail = "If macOS asks for confirmation, open the proof console and confirm Shut Down."
            let assisted = progress != nil && !forceIfNeeded
            if current.shutdown == nil { try runtime.request(.stop, boot: current) }
            let deadline = ContinuousClock.now + .seconds(assisted ? 150 : 75)
            var requestedConsole = false
            while VMFileLock.isHeld(at: runtime.lock), .now < deadline {
                if let status = runtime.status() {
                    try #require(status.id == boot, "The selected VM started a different boot during shutdown.")
                    if assisted || status.shutdown == .forceAvailable, status.consoleVisible == false,
                        progress != nil, !requestedConsole
                    {
                        try runtime.request(.console, boot: status)
                        requestedConsole = true
                    }
                    if forceIfNeeded, status.shutdown == .forceAvailable {
                        try runtime.request(.forceStop, boot: status)
                    }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            try #require(!VMFileLock.isHeld(at: runtime.lock), "The selected proof runner did not release the VM.")
        }

        private func finishApproval(
            _ phase: String, boot: UUID, runtime: VMRuntime, work: URL, worker: Process, progress: RestoreProofProgress
        ) async throws {
            progress.title = "Waiting for guest Xcode approval…"
            progress.detail =
                "If prompted, open the proof console and click the hammer in the guest’s menu bar to approve access."
            try await awaitFile(work.appending(path: "\(phase)-open.json"), process: worker, seconds: 260)
            progress.title = "Close the proof VM console to continue."
            progress.detail = "The guest stays running with networking disconnected."
            let deadline = ContinuousClock.now + .seconds(80)
            while runtime.status()?.consoleVisible == true, worker.isRunning, .now < deadline {
                try requireOffline(runtime, boot: boot)
                try await Task.sleep(for: .milliseconds(250))
            }
            try requireOffline(runtime, boot: boot, headless: true)
            try Data().write(to: work.appending(path: "\(phase)-headless"), options: .atomic)
        }

        func awaitFile(_ path: URL, process: Process, seconds: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !files.fileExists(atPath: path.path), process.isRunning, .now < deadline {
                try await Task.sleep(for: .milliseconds(150))
            }
            try #require(files.fileExists(atPath: path.path), "The proof did not reach \(path.lastPathComponent).")
        }

        func privateSocketDirectory() throws -> URL {
            var template = Array("/tmp/avm-xcode.XXXXXX".utf8CString)
            return try template.withUnsafeMutableBufferPointer { buffer in
                guard let path = mkdtemp(buffer.baseAddress) else {
                    throw AgentVMError("Could not create a private relay socket directory.")
                }

                return URL(filePath: String(cString: path), directoryHint: .isDirectory)
            }
        }

        func configureRelay(
            _ arguments: [String], in library: VMLibrary, work: URL, socket: URL
        ) throws -> URL {
            let runner = try #require(Bundle.main.executableURL)
            let server: [String: Any] = [
                "name": "guest-xcode",
                "command": "/bin/bash",
                "args": [cli.checkout.appending(path: "agentctl").path, "vm"] + arguments,
                "inherited_env": ["AGENTVM_STATE_DIR": library.root.path, "AGENTVM_RUNNER": runner.path],
            ]
            let config: [String: Any] = [
                "socket_path": socket.path, "nonce": UUID().uuidString, "container": "guest-xcode-proof",
                "servers": [server], "log_path": work.appending(path: "relay.log").path,
            ]
            let path = work.appending(path: "relay.json")
            try JSONSerialization.data(withJSONObject: config).write(to: path, options: .atomic)
            return path
        }

        func launchNode(
            _ config: Configuration, script: String, arguments: [String], log: URL
        ) throws -> Process {
            try Data().write(to: log)
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            let process = Process()
            process.executableURL = URL(filePath: config.nodePath)
            process.arguments = [cli.checkout.appending(path: script).path] + arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = handle
            process.standardError = handle
            process.environment = runnerEnvironment()
            try process.run()
            return process
        }
    }
#endif
