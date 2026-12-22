import Foundation

@MainActor
struct VMGuestSetupCoordinator {
    enum Phase: String {
        case starting = "Starting private guest setup…"
        case installing = "Installing AgentVM-Guest…"
        case retiring = "Turning off temporary SSH…"
        case verifying = "Restarting and checking Remote Login…"
    }

    enum Milestone { case retired, verified }

    private struct Installation {
        let request: GuestSSHBootstrapRequest
        let provisioning: VMGuestProvisioning
        let journal: VMGuestSetupJournal?
    }

    let runtime: VMRuntime
    private var pinDirectory: URL {
        runtime.directory.appending(path: "SSH Setup Pins", directoryHint: .isDirectory)
    }

    #if DEBUG
        func run(account: VMGuestAccount, password: String, progress: (Phase) -> Void) async throws {
            try runtime.library.requireOwnedDirectory(runtime.directory)
            let operation = try VMFileLock(at: runtime.privateSetupLock)
            defer { operation.release() }
            guard runtime.automaticSetupAccount == nil, GuestSSHBootstrapRequest.supportsUsername(account.username),
                !account.remoteLogin
            else {
                throw AgentVMError("Automatic setup requires a supported account name and temporary SSH only.")
            }
            var temporaryAccount = account
            temporaryAccount.remoteLogin = true
            _ = try temporaryAccount.startOptions(password: password, automaticLogin: true)
            let installation = Installation(
                request: makeRequest(username: account.username),
                provisioning: VMGuestProvisioning(password: password, proofAccount: temporaryAccount), journal: nil)
            let retirement = try await install(installation, progress: progress)
            _ = try await verify(retirement, journal: nil, progress: progress)
        }
    #endif

    func runAutomaticSetup(
        password: String?, until milestone: Milestone = .verified, installers: VMInstallerSelection? = nil,
        resumeSetupPlan: Bool = false,
        progress: (Phase) -> Void
    ) async throws -> Process? {
        try runtime.library.requireOwnedDirectory(runtime.directory)
        let operation = try VMFileLock(at: runtime.privateSetupLock)
        defer { operation.release() }
        guard let account = runtime.automaticSetupAccount else {
            throw AgentVMError("This VM has no automatic guest setup request.")
        }
        let saved = try runtime.readGuestSetupJournal()
        if saved?.provesCompletion == true { return nil }

        let journal: VMGuestSetupJournal
        if let saved, saved.phase == .retired, saved.provesRetirement {
            journal = saved
        } else if let saved, saved.phase == .installing, saved.firstBootClaimed {
            journal = try recoverRetirement(saved)
        } else {
            guard saved == nil || (saved?.phase == .installing && saved?.firstBootClaimed == false) else {
                throw AgentVMError("This VM may have started with temporary SSH and needs isolated recovery.")
            }
            guard let password else { throw AgentVMError("Enter the guest password to finish automatic setup.") }
            _ = try account.startOptions(password: password, automaticLogin: true, temporaryRemoteLogin: true)
            let request = makeRequest(username: account.username)
            let pending = VMGuestSetupJournal(
                phase: .installing, machineIdentifier: try runtime.guestSetupMachineIdentifier(), request: request)
            let installation = Installation(
                request: request, provisioning: VMGuestProvisioning(password: password), journal: pending)
            let retirement = try await install(installation, progress: progress)
            guard var claimed = try runtime.readGuestSetupJournal(), claimed.phase == .installing,
                claimed.firstBootClaimed, claimed.request == request,
                try runtime.recordedFirstStartup()?.bootID == request.bootID
            else { throw AgentVMError("Could not verify the provisioned guest account.") }
            claimed.retirement = retirement
            claimed.phase = .retired
            try runtime.library.write(claimed, to: runtime.guestSetupJournal)
            journal = claimed
        }
        guard milestone == .verified, let retirement = journal.retirement else { return nil }
        return try await verify(
            retirement, journal: journal, installers: installers, resumeSetupPlan: resumeSetupPlan, progress: progress)
    }

    private func recoverRetirement(_ saved: VMGuestSetupJournal) throws -> VMGuestSetupJournal {
        let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launch.release() }
        let disk = try VMFileLock(at: runtime.lock)
        defer { disk.release() }
        guard try runtime.readGuestSetupJournal() == saved,
            let receipt = try runtime.recoverableGuestRetirement(saved)
        else { throw AgentVMError("This VM may have started with temporary SSH and needs isolated recovery.") }
        var retired = saved
        retired.phase = .retired
        retired.retirement = receipt
        try runtime.library.write(retired, to: runtime.guestSetupJournal)
        return retired
    }

    private func makeRequest(username: String) -> GuestSSHBootstrapRequest {
        GuestSSHBootstrapRequest(vmID: runtime.record.id, bootID: UUID(), nonce: UUID(), username: username)
    }

    private func pins(for journal: VMGuestSetupJournal?) -> URL {
        let directory = journal.map { runtime.privateSetupDirectory(for: $0.request) } ?? runtime.directory
        return directory.appending(path: "SSH Setup Pins", directoryHint: .isDirectory)
    }

    private func install(_ installation: Installation, progress: (Phase) -> Void) async throws
        -> GuestSSHBootstrapReceipt
    {
        let request = installation.request
        progress(.starting)
        return try await withPrivateBoot(
            VMPrivateSetupTicket(bootID: request.bootID, proof: .install), installation: installation
        ) { process, endpoint in
            let client = VMSetupSSHClient(
                runtime: runtime, bootID: request.bootID, endpoint: endpoint, username: request.username,
                pinDirectory: pins(for: installation.journal))
            progress(.installing)
            try await client.enrollHostKey()
            try await client.installAndArm(request, password: installation.provisioning.password)
            progress(.retiring)
            let receipt = try await waitForRetirement(installation, process: process)
            guard receipt.remoteLoginOff, try await client.refusedConnection() else {
                throw AgentVMError("The first boot did not refuse SSH connections after retirement.")
            }
            try await waitForCleanExit(process, bootID: request.bootID)
            guard receipt.installed else {
                throw AgentVMError("AgentVM-Guest did not install before SSH retirement.")
            }
            return receipt
        }
    }

    private func verify(
        _ retirement: GuestSSHBootstrapReceipt, journal: VMGuestSetupJournal?, installers: VMInstallerSelection? = nil,
        resumeSetupPlan: Bool = false,
        progress: (Phase) -> Void
    ) async throws -> Process? {
        progress(.verifying)
        let verify = VMPrivateSetupTicket(bootID: UUID(), proof: .verify, priorRetirement: retirement)
        return try await withPrivateBoot(verify, installers: installers, resumeSetupPlan: resumeSetupPlan) {
            process, endpoint in
            let client = VMSetupSSHClient(
                runtime: runtime, bootID: verify.bootID, endpoint: endpoint, username: retirement.request.username,
                pinDirectory: pins(for: journal))
            guard try await client.refusedConnection() else {
                throw AgentVMError("Remote Login accepted a connection after reboot.")
            }
            try await waitForGuestContact(bootID: verify.bootID, process: process)
            guard var journal else {
                try await Self.stopOwnedRunner(process)
                return nil
            }
            try await detachSetupNetwork(endpoint, bootID: verify.bootID, process: process)
            journal.coldBootID = verify.bootID
            journal.phase = .verified
            try runtime.library.write(journal, to: runtime.guestSetupJournal)
            return process
        }
    }

    private func withPrivateBoot<T>(
        _ ticket: VMPrivateSetupTicket, installation: Installation? = nil,
        installers: VMInstallerSelection? = nil, resumeSetupPlan: Bool = false,
        body: (Process, VMPrivateSetupEndpoint) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launch.release() }
        let mac = try String(contentsOf: runtime.directory.appending(path: "mac-address"), encoding: .utf8)
        do {
            let disk = try VMFileLock(at: runtime.lock)
            defer { disk.release() }
            if let installation { try prepare(installation) }
            try runtime.library.write(ticket, to: runtime.privateSetupTicket)
        }
        let staged: VMDeveloperToolsRun.Staged? =
            if let installers {
                try await runtime.stageInstallers(installers, bootID: ticket.bootID, requirement: .verifyGuestSetup)
            } else if resumeSetupPlan {
                try await runtime.stageSavedSetup(bootID: ticket.bootID, requirement: .verifyGuestSetup)
            } else { nil }
        let process: Process
        do {
            try Task.checkCancellation()
            process = try runtime.spawn(
                bootID: ticket.bootID, showConsole: false, provisioning: installation?.provisioning,
                privateNetworkProof: ticket.proof, developerTools: staged != nil)
        } catch {
            try? staged?.remove()
            throw error
        }
        do {
            let endpoint = try await waitForEndpoint(process, bootID: ticket.bootID, mac: mac)
            launch.release()
            return try await body(process, endpoint)
        } catch {
            try await Self.stopOwnedRunner(process)
            try? staged?.remove()
            throw error
        }
    }

    private func prepare(_ installation: Installation) throws {
        let request = installation.request
        let result = runtime.privateSetupResult(for: installation.journal)
        var directories = [result, pins(for: installation.journal)]
        if let journal = installation.journal {
            try runtime.library.write(journal, to: runtime.guestSetupJournal)
            directories.insert(runtime.privateSetupDirectory(for: request), at: 0)
        } else {
            try Data().write(to: runtime.bootstrapQuarantine, options: .withoutOverwriting)
        }
        for directory in directories {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try runtime.library.write(
            request, to: result.appending(path: GuestSSHBootstrapRequest.requestFilename))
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

    private func waitForRetirement(_ installation: Installation, process: Process) async throws
        -> GuestSSHBootstrapReceipt
    {
        let deadline = ContinuousClock.now + .seconds(40)
        while process.isRunning, ContinuousClock.now < deadline {
            if let receipt = try runtime.readGuestSSHRetirement(for: installation.journal) {
                guard receipt.request == installation.request else {
                    throw AgentVMError("The SSH retirement receipt changed.")
                }
                return receipt
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentVMError("The guest did not confirm temporary SSH retirement.")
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

    private func detachSetupNetwork(_ endpoint: VMPrivateSetupEndpoint, bootID: UUID, process: Process) async throws {
        guard let boot = runtime.status(), boot.id == bootID else {
            throw AgentVMError("The isolated verification boot has ended.")
        }
        try runtime.request(.detachPrivateSetup, boot: boot)
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline {
            if let boot = runtime.status(), boot.id == bootID, !boot.networkConnected,
                boot.privateSetupEnded == true, boot.privateSetupEndpoint == nil,
                try !VMPrivateSetupNetwork.hasHostAddress(endpoint)
            {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentVMError("The VM’s private setup network did not detach.")
    }

    static func stopOwnedRunner(_ process: Process) async throws {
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
