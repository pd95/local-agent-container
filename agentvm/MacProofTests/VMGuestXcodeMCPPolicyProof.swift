import Foundation
import Testing

@testable import AgentVM

#if DEBUG
    extension VMGuestXcodeMCPProof {
        @Test func requiresAnExplicitGuestWideApprovalChoice() throws {
            let ordinary = try VMGuestXcodeMCP.parse(["--approval", "ordinary"][...])
            let broad = try VMGuestXcodeMCP.parse(["--approval", "all-agents", "--confirm-all-agents"][...])
            #expect(ordinary == .ordinary && broad == .allAgents)
            for args in [
                ["--approval", "all-agents"], ["--approval", "ordinary", "--confirm-all-agents"],
                ["--approval", "all-agents", "--confirm-all-agents", "--approval", "ordinary"],
            ] {
                #expect(throws: AgentVMError.self) { try VMGuestXcodeMCP.parse(args[...]) }
            }
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "guest-xcode-policy"))
        func preparesSelectedGuestForXcodePolicy() async throws {
            let (config, runtime, _) = try proofTarget()
            let target = try VMAdministratorKeychain.Subject(vm: runtime.record).target(in: runtime.library)
            try #require(
                try VMAdministratorKeychain(target: target).savedUsername() != nil,
                "Save the proof guest administrator first.")
            let progress = RestoreProofProgress()
            progress.title = "Starting the offline proof VM…"
            progress.detail = "If needed, sign in to the guest and open AgentVM-Guest."
            progress.show()
            defer { progress.close() }
            let id = UUID()
            do {
                try await bootForPolicy(runtime, id: id, commands: true, expected: .ordinary)
                let boot = try #require(runtime.status())
                try #require(boot.id == id && boot.shutdown == nil)
                progress.title = "Checking AgentVM-Guest in the proof VM…"
                progress.detail = "If prompted, choose Replace & Connect in AgentVM-Guest, then close the console."
                try await updateGuestIfNeeded(config, runtime: runtime, boot: boot)
                try await stop(runtime, boot: id, progress: progress)
                try #require(runtime.hasCleanShutdown(bootID: id))
            } catch {
                await Task { @MainActor in
                    do {
                        try await stop(runtime, boot: id, progress: progress)
                    } catch {
                        Issue.record("Could not stop the proof VM. \(error.localizedDescription)")
                    }
                }.value
                throw error
            }
        }

        private func updateGuestIfNeeded(_ config: Configuration, runtime: VMRuntime, boot: VMBoot) async throws {
            try #require(boot.guestCommandReadiness == .ready, "Restart the proof guest with commands enabled.")
            let app = "/Volumes/My Shared Files/AgentVM Setup/AgentVM-Guest.app"
            let exec = ["exec", "--name", name, "--"]
            // The Debug executable is a launcher. The resource seal covers its Swift dylib and build revision.
            let seal = "Contents/_CodeSignature/CodeResources"
            let resources = try #require(Bundle.main.resourceURL)
            let current = try Data(contentsOf: resources.appending(path: "AgentVM Setup/AgentVM-Guest.app/\(seal)"))
            let read = exec + ["/bin/cat"]
            let mounted = try await cli.command(read + ["\(app)/\(seal)"], in: runtime.library)
            try #require(
                mounted.status == 0 && !mounted.output.isEmpty,
                "Could not read the setup copy. \(mounted.diagnostics)")
            try #require(mounted.output == current, "The setup share does not match this proof build.")
            let path = "Applications/AgentVM-Guest.app/\(seal)"
            let installed = try await cli.command(read + [path], in: runtime.library)
            try #require(
                installed.status == 0 && !installed.output.isEmpty,
                "Could not read installed Guest. \(installed.diagnostics)")
            let status = try await readPolicy(runtime, id: boot.id)
            try requireOrdinary(status, config: config)
            if installed.output != current {
                try runtime.request(.console, boot: boot)
                let opened = try await cli.command(exec + ["/usr/bin/open", "-n", app], in: runtime.library)
                try #require(opened.status == 0, "\(opened.diagnostics)")
                let updated = try await readPolicy(runtime, id: boot.id, replacing: status.session)
                try requireOrdinary(updated, config: config)
            }
        }

        private func requireOrdinary(_ status: GuestXcodeMCP, config: Configuration) throws {
            try #require(status.developerDirectory == config.developerDirectory)
            try #require(status.permission == .ordinary, "Expected ordinary approval. Guest reports \(status.summary).")
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "guest-xcode-policy"))
        func verifiesHeadlessApprovalRestartCloneAndRestoration() async throws {
            let (config, runtime, share) = try proofTarget()
            let target = try VMAdministratorKeychain.Subject(vm: runtime.record).target(in: runtime.library)
            let username = try VMAdministratorKeychain(target: target).savedUsername()
            try #require(username != nil, "Save the proof guest administrator first.")
            let progress = RestoreProofProgress()
            progress.title = "Checking the disposable guest’s ordinary approval…"
            progress.detail = "Update AgentVM-Guest from AgentVM Setup if needed. Close the console after setup."
            progress.show()
            defer { progress.close() }
            var boot = UUID()
            var needsRestore = false
            do {
                try await bootForPolicy(runtime, id: boot, commands: false, expected: .ordinary)
                let current = try #require(runtime.status())
                let source = try #require(current.liveXcodeMCP())
                try #require(source.developerDirectory == config.developerDirectory)
                let proof = try VMGuestXcodeMCP(runtime: runtime, boot: current, policy: .allAgents)
                try #require(proof.request.change.administrator == username)
                progress.title = "Enabling all-agent access on the proof VM…"
                needsRestore = true
                try await changePolicy(.allAgents, in: runtime)
                try await stop(runtime, boot: boot, progress: progress)
                try #require(runtime.hasCleanShutdown(bootID: boot))
                for step in ["Opening a new workspace", "Opening another workspace after restart"] {
                    boot = UUID()
                    progress.title = step
                    progress.detail = "The guest stays offline. No Xcode approval should be needed."
                    try await bootForPolicy(runtime, id: boot, commands: true, expected: .allAgents)
                    try await checkWorkspace(config, runtime: runtime, share: share, policy: .allAgents)
                    try await stop(runtime, boot: boot, progress: progress)
                    try #require(runtime.hasCleanShutdown(bootID: boot))
                }
                try await checkClone(runtime, source: source, progress: progress)
                boot = UUID()
                try await bootForPolicy(runtime, id: boot, commands: true, expected: .allAgents)
                progress.title = "Restoring ordinary approval…"
                try await changePolicy(.ordinary, in: runtime)
                needsRestore = false
                progress.title = "Checking that a new workspace requires approval…"
                progress.detail = "Leave the new request unanswered. The proof expects Xcode to ask for approval."
                try await checkWorkspace(config, runtime: runtime, share: share, policy: .ordinary)
                try await stop(runtime, boot: boot, progress: progress)
                try #require(runtime.hasCleanShutdown(bootID: boot))
            } catch {
                let failure = error
                await Task { @MainActor in
                    if needsRestore {
                        do {
                            if runtime.status()?.id == boot, runtime.status()?.shutdown != nil {
                                try await stop(runtime, boot: boot, progress: progress, forceIfNeeded: true)
                            }
                            if !VMFileLock.isHeld(at: runtime.lock) {
                                boot = UUID()
                                try await bootForPolicy(runtime, id: boot, commands: false, expected: nil)
                            }
                            _ = try await readPolicy(runtime, id: boot)
                            try await changePolicy(.ordinary, in: runtime)
                            try #require(runtime.status()?.liveXcodeMCP()?.permission == .ordinary)
                        } catch {
                            Issue.record("Check the proof guest’s Xcode MCP permission. \(error.localizedDescription)")
                        }
                    }
                    do {
                        try await stop(runtime, boot: boot, progress: progress, forceIfNeeded: true)
                    } catch {
                        Issue.record("Could not stop the proof VM. \(error.localizedDescription)")
                    }
                }.value
                throw failure
            }
        }

        private func bootForPolicy(
            _ runtime: VMRuntime, id: UUID, commands: Bool, expected: GuestXcodeMCP.Permission?
        ) async throws {
            let boot = try await runtime.start(
                showConsole: false, offline: true, bootID: id, guestCommands: commands,
                requiresGuestCommands: commands)
            if commands { try await VMGuestCommandClient.wait(for: runtime, boot: boot, seconds: 100) }
            let status = try await readPolicy(runtime, id: id)
            let ready = try #require(runtime.status())
            try #require((ready.guestCommandSocket != nil) == commands && ready.consoleVisible == false)
            if let expected {
                try #require(status.permission == expected, "Guest Xcode MCP reports \(status.summary).")
            }
            let cliStatus = try await cli.command(["status", "--name", runtime.record.name], in: runtime.library)
            try #require(cliStatus.status == 0 && cliStatus.text.contains("Xcode MCP: \(status.permission.title)"))
        }

        private func readPolicy(
            _ runtime: VMRuntime, id: UUID, replacing previous: GuestExecWire.Session? = nil
        ) async throws -> GuestXcodeMCP {
            let deadline = ContinuousClock.now + .seconds(120)
            while .now < deadline {
                let current = try #require(runtime.status())
                try #require(current.id == id && !current.networkConnected && current.networkAttached == false)
                if let status = current.liveXcodeMCP(), status.session.appSession != previous?.appSession {
                    if let previous {
                        try #require(status.session.guestBoot == previous.guestBoot)
                        try #require(status.session.effectiveUser == previous.effectiveUser)
                    }
                    return status
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            throw AgentVMError("Check the installed AgentVM-Guest and selected Xcode in the proof console.")
        }

        private func changePolicy(_ policy: GuestXcodeMCP.Policy, in runtime: VMRuntime) async throws {
            var arguments = ["xcode-mcp", "--name", runtime.record.name, "--approval", policy.rawValue]
            if policy == .allAgents { arguments.append("--confirm-all-agents") }
            let result = try await cli.command(arguments, in: runtime.library, seconds: 85)
            try #require(result.status == 0, "\(result.diagnostics)")
            try #require(runtime.status()?.liveXcodeMCP()?.permission == policy.permission)
        }

        private func checkClone(
            _ runtime: VMRuntime, source: GuestXcodeMCP, progress: RestoreProofProgress
        ) async throws {
            progress.title = "Inspecting approval on a disposable clone…"
            var options = VMCloneOptions(vm: runtime.record)
            options.name = "AgentVM Proof — Xcode MCP Clone \(UUID().uuidString)"
            let store = VMCloneStore(library: runtime.library)
            let clone = try await store.createVM(from: runtime.record, options: options)
            let copy = VMRuntime(library: runtime.library, record: clone)
            let trash = VMLibraryTrash(library: runtime.library)
            let candidate = try trash.candidate(for: .vm(clone))
            let id = UUID()
            do {
                try await bootForPolicy(copy, id: id, commands: true, expected: .disabled)
                let sample = try #require(copy.status()?.liveXcodeMCP())
                try #require(clone.id != runtime.record.id && !clone.allowsGuestCommandsOnStart)
                try #require(sample.session.effectiveUser == source.session.effectiveUser)
                try #require(sample.session.guestBoot != source.session.guestBoot)
                try #require(sample.session.appSession != source.session.appSession)
                try #require(sample.installation == source.installation)
                let args = ["exec", "--name", clone.name, "--"]
                let selection = try await cli.command(args + ["/usr/bin/xcode-select", "-p"], in: copy.library)
                try #require(selection.status == 0)
                try #require(selection.text.trimmingCharacters(in: .newlines) == source.developerDirectory)
                let command = [
                    "/usr/bin/env", "DEVELOPER_DIR=\(source.developerDirectory)", "/usr/bin/xcrun",
                    "mcp-server", "status",
                ]
                let result = try await cli.command(args + command, in: copy.library)
                try #require(result.status == 0, "\(result.diagnostics)")
                let permissions = result.text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Permission:") }
                try #require(permissions == ["Permission: disabled"])
                let verified = try #require(copy.status())
                try #require(verified.id == id && verified.networkAttached == false && verified.consoleVisible == false)
                try #require(verified.liveXcodeMCP() == sample)
                try await stop(copy, boot: id, progress: progress)
                try #require(copy.hasCleanShutdown(bootID: id))
            } catch {
                try await Task { @MainActor in
                    try await stop(copy, boot: id, forceIfNeeded: true)
                    let report = trash.moveAndForget(candidate)
                    try #require(report.moveFailure == nil && report.credentialFailures.isEmpty)
                }.value
                throw error
            }
            let report = trash.moveAndForget(candidate)
            try #require(report.moveFailure == nil && report.credentialFailures.isEmpty)
        }

        private func checkWorkspace(
            _ config: Configuration, runtime: VMRuntime, share: VMSharedFolder, policy: GuestXcodeMCP.Policy
        ) async throws {
            let token = UUID().uuidString
            let fixture = try share.resolve().appending(path: token)
            try files.copyItem(at: cli.checkout.appending(path: "agentvm/tests/fixtures/GuestXcodeMCP"), to: fixture)
            defer { try? files.removeItem(at: fixture) }
            let project = "/Volumes/My Shared Files/\(share.mountName)/\(token)/GuestXcodeMCP.xcodeproj"
            let work = cli.checkout.appending(path: "agentvm/.build/guest-xcode-policy-\(token)")
            try files.createDirectory(
                at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let folder = try privateSocketDirectory()
            defer { try? files.removeItem(at: folder) }
            let socket = folder.appending(path: "mcp.sock")
            let arguments = [
                "exec", "--name", name, "--", "/usr/bin/env", "DEVELOPER_DIR=\(config.developerDirectory)",
                "/usr/bin/xcrun", "mcpbridge",
            ]
            let settings = try configureRelay(arguments, in: runtime.library, work: work, socket: socket)
            let relay = try launchNode(
                config, script: "mcp/host-relay.mjs", arguments: [settings.path],
                log: work.appending(path: "relay.stderr"))
            defer { if relay.isRunning { relay.terminate() } }
            try await awaitFile(socket, process: relay, seconds: 10)
            let log = work.appending(path: "client.log")
            let worker = try launchNode(
                config, script: "agentvm/tests/guest-xcode-mcp-proof.mjs",
                arguments: [socket.path, work.path, fixture.path, project, token, policy.rawValue], log: log)
            defer { if worker.isRunning { worker.terminate() } }
            let deadline = ContinuousClock.now + .seconds(160)
            while worker.isRunning, .now < deadline {
                let status = try #require(runtime.status())
                try #require(status.consoleVisible == false && status.networkAttached == false)
                try await Task.sleep(for: .milliseconds(250))
            }
            try #require(!worker.isRunning, "The headless workspace check timed out.")
            try #require(worker.terminationStatus == 0, "Review \(log.path) for the workspace result.")
        }
    }
#endif
