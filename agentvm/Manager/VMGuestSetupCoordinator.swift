#if DEBUG
    import Darwin
    import Foundation

    @MainActor
    struct VMGuestSetupCoordinator {
        enum Phase: String {
            case starting = "Starting private guest setup…"
            case installing = "Installing AgentVM-Guest…"
            case retiring = "Turning off temporary SSH…"
            case verifying = "Checking the next guest boot…"
        }

        let runtime: VMRuntime
        private var pinDirectory: URL {
            runtime.directory.appending(path: "SSH Setup Pins", directoryHint: .isDirectory)
        }

        func run(account: VMGuestAccount, password: String, progress: (Phase) -> Void) async throws {
            try runtime.library.requireOwnedDirectory(runtime.directory)
            let operation = try VMFileLock(at: runtime.privateSetupLock)
            defer { operation.release() }
            guard GuestSSHBootstrapRequest.supportsUsername(account.username), !account.remoteLogin else {
                throw AgentVMError("Automatic setup requires a supported account name and temporary SSH only.")
            }
            var temporaryAccount = account
            temporaryAccount.remoteLogin = true
            _ = try temporaryAccount.startOptions(password: password, automaticLogin: true)
            let mac = try String(contentsOf: runtime.directory.appending(path: "mac-address"), encoding: .utf8)
            let request = GuestSSHBootstrapRequest(
                vmID: runtime.record.id, bootID: UUID(), nonce: UUID(), username: account.username)
            let provisioning = VMGuestProvisioning(password: password, proofAccount: temporaryAccount)
            progress(.starting)
            let retirement = try await withPrivateBoot(
                VMPrivateSetupTicket(bootID: request.bootID, proof: .install), mac: mac, provisioning: provisioning,
                request: request
            ) { process, endpoint in
                let client = VMSetupSSHClient(
                    runtime: runtime, bootID: request.bootID, endpoint: endpoint, username: account.username,
                    pinDirectory: pinDirectory)
                progress(.installing)
                try await client.enrollHostKey()
                try await client.installAndArm(request, password: password)
                progress(.retiring)
                let receipt = try await waitForRetirement(request, process: process)
                guard receipt.remoteLoginOff, try await client.refusedConnection() else {
                    throw AgentVMError("The first boot did not refuse SSH connections after retirement.")
                }
                try await waitForCleanExit(process, bootID: request.bootID)
                guard receipt.installed else {
                    throw AgentVMError("AgentVM-Guest did not install before SSH retirement.")
                }
                return receipt
            }

            progress(.verifying)
            let verify = VMPrivateSetupTicket(bootID: UUID(), proof: .verify, priorRetirement: retirement)
            try await withPrivateBoot(verify, mac: mac) { process, endpoint in
                let client = VMSetupSSHClient(
                    runtime: runtime, bootID: verify.bootID, endpoint: endpoint, username: account.username,
                    pinDirectory: pinDirectory)
                guard try await client.refusedConnection() else {
                    throw AgentVMError("Remote Login accepted a connection after reboot.")
                }
                try await waitForGuestContact(bootID: verify.bootID, process: process)
                try await stopOwnedRunner(process)
            }
        }

        private func withPrivateBoot<T>(
            _ ticket: VMPrivateSetupTicket, mac: String, provisioning: VMGuestProvisioning? = nil,
            request: GuestSSHBootstrapRequest? = nil, body: (Process, VMPrivateSetupEndpoint) async throws -> T
        ) async throws -> T {
            try Task.checkCancellation()
            let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
            defer { launch.release() }
            do {
                let disk = try VMFileLock(at: runtime.lock)
                defer { disk.release() }
                if let request { try prepare(request) }
                try runtime.library.write(ticket, to: runtime.privateSetupTicket)
            }
            let process = try runtime.spawn(
                bootID: ticket.bootID, showConsole: false, provisioning: provisioning,
                privateNetworkProof: ticket.proof)
            do {
                let endpoint = try await waitForEndpoint(process, bootID: ticket.bootID, mac: mac)
                launch.release()
                return try await body(process, endpoint)
            } catch {
                try await stopOwnedRunner(process)
                throw error
            }
        }

        private func prepare(_ request: GuestSSHBootstrapRequest) throws {
            try Data().write(to: runtime.bootstrapQuarantine, options: .withoutOverwriting)
            for directory in [runtime.bootstrapResult, pinDirectory] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try runtime.library.write(
                request, to: runtime.bootstrapResult.appending(path: GuestSSHBootstrapRequest.requestFilename))
        }

        private func waitForEndpoint(_ process: Process, bootID: UUID, mac: String) async throws
            -> VMPrivateSetupEndpoint
        {
            let deadline = ContinuousClock.now + .seconds(70)
            var waiting: String?
            while process.isRunning, ContinuousClock.now < deadline {
                if let boot = runtime.status() {
                    guard boot.id == bootID, !boot.networkConnected else {
                        throw AgentVMError("The expected isolated VM boot changed.")
                    }
                    if let error = boot.privateSetupError { throw AgentVMError(error) }
                    waiting = boot.privateSetupWaiting ?? waiting
                    if let endpoint = boot.privateSetupEndpoint {
                        guard endpoint.macAddress == mac else {
                            throw AgentVMError("The private setup address belongs to a different network device.")
                        }
                        return endpoint
                    }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            if !process.isRunning {
                _ = try await runtime.waitForBoot(process, id: bootID)
            }
            throw AgentVMError(waiting ?? "The SSH setup could not find its own host-only endpoint.")
        }

        private func waitForRetirement(_ request: GuestSSHBootstrapRequest, process: Process) async throws
            -> GuestSSHBootstrapReceipt
        {
            let url = runtime.bootstrapResult.appending(path: GuestSSHBootstrapRequest.receiptFilename)
            let deadline = ContinuousClock.now + .seconds(40)
            while process.isRunning, ContinuousClock.now < deadline {
                if let data = try readRetirement(at: url) {
                    let receipt = try JSONDecoder().decode(GuestSSHBootstrapReceipt.self, from: data)
                    guard receipt.request == request else { throw AgentVMError("The SSH retirement receipt changed.") }
                    return receipt
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw AgentVMError("The guest did not confirm temporary SSH retirement.")
        }

        private func readRetirement(at url: URL) throws -> Data? {
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if descriptor == -1, errno == ENOENT { return nil }
            guard descriptor >= 0 else { throw AgentVMError("Could not read the guest SSH retirement receipt.") }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                0 < info.st_size, info.st_size <= 4096, let data = try file.read(upToCount: 4097), data.count <= 4096
            else { throw AgentVMError("The guest SSH retirement receipt is invalid.") }
            return data
        }

        private func waitForCleanExit(_ process: Process, bootID: UUID) async throws {
            let deadline = ContinuousClock.now + .seconds(45)
            while process.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            guard !process.isRunning, process.terminationReason == .exit, process.terminationStatus == 0,
                runtime.hasCleanShutdown(bootID: bootID)
            else { throw AgentVMError("The guest did not shut down cleanly after retiring temporary SSH.") }
        }

        private func waitForGuestContact(bootID: UUID, process: Process) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while process.isRunning, ContinuousClock.now < deadline {
                if let boot = runtime.status(), boot.id == bootID, !boot.networkConnected, boot.guestIsConnected() {
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("The installed AgentVM-Guest did not connect on the isolated cold boot.")
        }

        private func stopOwnedRunner(_ process: Process) async throws {
            if process.isRunning { process.terminate() }
            await Task { @MainActor in
                let deadline = ContinuousClock.now + .seconds(5)
                while process.isRunning, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }.value
            guard !process.isRunning else { throw AgentVMError("The private setup runner is still active.") }
        }
    }
#endif
