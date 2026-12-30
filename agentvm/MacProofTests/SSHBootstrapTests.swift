import Darwin
import Foundation
import Testing
import Virtualization

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct SSHBootstrapTests {
    #if DEBUG
        @Test func usesTheAutomaticGuestMountBeforeLogin() {
            let volume = "/Volumes/My Shared Files"
            let executable = volume + "/AgentVM Setup/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest"
            #expect(GuestSharedFiles.volume.path == volume)
            #expect(GuestSharedFiles.setupExecutable.path == executable)
            #expect(GuestInstallerWire.directory.path == volume + "/AgentVM Setup/installers")
            #expect(GuestDeveloperToolsJob.guestShare.path == volume + "/AgentVM Installers")
            let nonce = UUID()
            let command = VMSetupSSHClient.bootstrapCommand(username: "proof", nonce: nonce)
            #expect(command.contains("exec '\(executable)' --private-guest-setup arm '\(nonce)'"))
            #expect(command.contains("'\(executable)' --private-guest-setup install '\(nonce)'"))
        }

        @Test func discoversOnlyUnexpiredEthernetLeasesForTheExactMAC() {
            let leases = """
                {
                    ip_address=192.168.77.20
                    hw_address=1,a:2:b:3:c:4
                    lease=0x100
                }
                {
                    ip_address=192.168.77.21
                    hw_address=1,0a:02:0b:03:0c:04
                    lease=0x0f
                }
                {
                    ip_address=192.168.77.22
                    hw_address=0,0a:02:0b:03:0c:04
                    lease=0x100
                }
                {
                    ip_address=192.168.77.23
                    hw_address=1,0a:02:0b:03:0c:05
                    lease=0x100
                }
                """
            let addresses = VMPrivateSetupNetwork.leasedAddresses(
                for: "0a:02:0b:03:0c:04", in: leases, now: Date(timeIntervalSince1970: 16))
            #expect(addresses == [0xc0a8_4d14])
        }

        @Test func restrictsAutomaticSetupToShellSafeShortNames() {
            #expect(GuestSSHBootstrapRequest.supportsUsername("setup-user_2"))
            let invalid = [
                "", "-setup", "2setup", "user name", "user'", "usér", "user@guest", String(repeating: "a", count: 33),
            ]
            for username in invalid {
                #expect(GuestSSHBootstrapRequest.supportsUsername(username) == false)
            }
        }
    #endif

    @Test(.enabled(if: SSHBootstrapTests.automaticSetupEnabled, "Run through AgentVM Automatic Setup Proof."))
    func resumesAutomaticSetupWithoutPasswordAfterRetirement() async throws {
        let progress = RestoreProofProgress()
        progress.title = "Preparing automatic guest setup…"
        progress.detail = "This check uses a disposable copy of the saved restore."
        progress.show()
        defer { progress.close() }
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Automatic Guest Proof", username: "proofoperator", installGuestAutomatically: true)
        var (store, leases) = try await seed.workingCopy(for: .automaticGuest, guestAccount: account)
        var checkpoint = try #require(try store.reservation())
        var record = try #require(try store.preparedVM(matching: checkpoint))
        var runtime = VMRuntime(library: store.library, record: record)
        defer { for lock in leases.reversed() { lock.release() } }
        if FileManager.default.fileExists(atPath: runtime.guestSetupJournal.path) {
            try store.removeVerifiedLibrary(matching: checkpoint)
            for lock in leases.reversed() { lock.release() }
            (store, leases) = try await seed.workingCopy(for: .automaticGuest, guestAccount: account)
            checkpoint = try #require(try store.reservation())
            record = try #require(try store.preparedVM(matching: checkpoint))
            runtime = VMRuntime(library: store.library, record: record)
        }
        let mac = VZMACAddress.randomLocallyAdministered().string
        try Data(mac.utf8).write(to: runtime.directory.appending(path: "mac-address"), options: .atomic)
        let coordinator = VMGuestSetupCoordinator(runtime: runtime)
        let install = try await coordinator.runAutomaticSetup(password: UUID().uuidString + "aA7!", until: .retired) {
            progress.title = $0.rawValue
        }
        #expect(install == nil)
        let retired = try #require(try runtime.readGuestSetupJournal())
        try #require(retired.phase == .retired && retired.provesRetirement)
        // Simulate an interruption after the helper's clean shutdown but before the host saves retirement.
        var interrupted = retired
        interrupted.phase = .installing
        interrupted.retirement = nil
        try runtime.library.write(interrupted, to: runtime.guestSetupJournal)
        #expect(try runtime.startRequirement() == .verifyGuestSetup)
        let recovered = try await coordinator.runAutomaticSetup(password: nil, until: .retired) {
            progress.title = $0.rawValue
        }
        #expect(recovered == nil)
        // A verification attempt consumes the old clean-shutdown record before startup.
        try runtime.clearCleanShutdown()
        let resumed = try await coordinator.runAutomaticSetup(password: nil) { progress.title = $0.rawValue }
        let process = try #require(resumed)
        do {
            let verified = try #require(try runtime.readGuestSetupJournal())
            try #require(verified.provesCompletion)
            let boot = try await runtime.start(showConsole: true)
            #expect(boot.id == verified.coldBootID)
            #expect(boot.privateSetupEnded == true && boot.privateSetupEndpoint == nil)
            #expect(boot.networkConnected == false && boot.guestIsConnected())
            #if DEBUG
                try runtime.request(.clipboardProof, boot: boot)
                let deadline = ContinuousClock.now + .seconds(8)
                while process.isRunning, ContinuousClock.now < deadline,
                    runtime.status()?.clipboardProofPassed == nil
                {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(
                    runtime.status()?.clipboardProofPassed == true, "The guest did not confirm clipboard delivery.")
            #endif
            try await Task.sleep(for: .seconds(30))
        } catch {
            try await stopOwnedRunner(process)
            throw error
        }
        try await stopOwnedRunner(process)
        try store.removeVerifiedLibrary(matching: checkpoint)
    }

    @Test(.enabled(if: SSHBootstrapTests.networkProofEnabled, "Run through AgentVM SSH Bootstrap Proof."))
    func identifiesAndDetachesAHostOnlyConnection() async throws {
        let progress = RestoreProofProgress()
        progress.title = "Checking temporary setup networking…"
        progress.detail = "The restored seed stays stopped. This check uses a disposable copy with Remote Login off."
        progress.show()
        defer { progress.close() }
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (store, seedLeases) = try await seed.workingCopy(for: .sshNetwork)
        defer { for lock in seedLeases.reversed() { lock.release() } }
        let reservation = try store.reservation()
        let checkpoint = try #require(reservation)
        let prepared = try store.preparedVM(matching: checkpoint)
        let record = try #require(prepared)
        let runtime = VMRuntime(library: store.library, record: record)
        let mac = VZMACAddress.randomLocallyAdministered().string
        try Data(mac.utf8).write(to: runtime.directory.appending(path: "mac-address"), options: .atomic)
        let bootID = UUID()
        try store.library.write(VMPrivateSetupTicket(bootID: bootID, proof: .network), to: runtime.privateSetupTicket)
        let process = try runtime.spawn(bootID: bootID, showConsole: false, privateNetworkProof: .network)
        do {
            _ = try await runtime.waitForBoot(process, id: bootID)
            let endpoint = try await verifyPrivateLink(runtime, bootID: bootID, progress: progress)
            print("Verified \(endpoint.guestAddress) for \(endpoint.macAddress). The runner detached it on schedule.")
        } catch {
            try await stopOwnedRunner(process)
            throw error
        }
        try await stopOwnedRunner(process)
        try store.removeVerifiedLibrary(matching: checkpoint)
    }

    #if DEBUG
        @Test(.enabled(if: SSHBootstrapTests.automaticSetupEnabled, "Use AgentVM Automatic Setup Proof."))
        func verifiesGuestInternetAcrossLiveNetworkChanges() async throws {
            let progress = RestoreProofProgress()
            progress.title = "Preparing the guest traffic proof…"
            progress.detail = "Using a disposable copy of the saved restore."
            progress.show()
            defer { progress.close() }
            let seed = try AssistedRestoreCheckpoint()
            defer { seed.operationLock.release() }
            let account = VMGuestAccount(
                fullName: "Automatic Guest Proof", username: "proofoperator", installGuestAutomatically: true)
            let (store, leases) = try await seed.workingCopy(for: .automaticGuest, guestAccount: account)
            defer { for lease in leases.reversed() { lease.release() } }
            let checkpoint = try #require(try store.reservation())
            let record = try #require(try store.preparedVM(matching: checkpoint))
            let runtime = VMRuntime(library: store.library, record: record)
            do {
                let setup = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
                    password: UUID().uuidString + "aA7!"
                ) { progress.title = $0.rawValue }
                if let setup { try await VMGuestSetupCoordinator.stopOwnedRunner(setup) }
                progress.title = "Booting with networking connected…"
                try await verifyOnlineBoot(runtime, progress: progress)
            } catch {
                try store.removeVerifiedLibrary(matching: checkpoint)
                throw error
            }
            try store.removeVerifiedLibrary(matching: checkpoint)
        }

        private func verifyOnlineBoot(_ runtime: VMRuntime, progress: RestoreProofProgress) async throws {
            let id = UUID()
            let runner = try runtime.spawn(bootID: id, showConsole: true)
            do {
                let boot = try await runtime.waitForBoot(runner, id: id)
                try #require(boot.networkConnected)
                let guestDeadline = ContinuousClock.now + .seconds(35)
                while runtime.status()?.guestIsConnected() != true, runner.isRunning,
                    ContinuousClock.now < guestDeadline
                {
                    try await Task.sleep(for: .milliseconds(250))
                }
                try #require(runtime.status()?.guestIsConnected() == true)
                progress.title = "Checking guest HTTPS before and after disconnect…"
                try runtime.request(.connectivityProof, boot: boot)
                let deadline = ContinuousClock.now + .seconds(65)
                while runner.isRunning, ContinuousClock.now < deadline {
                    if let observed = runtime.status(), observed.id == id {
                        if let error = observed.connectivityProofError {
                            print("Completed guest samples: \(observed.connectivityProof ?? [])")
                            throw AgentVMError(error)
                        }
                        if let samples = observed.connectivityProof, samples.count == 3 {
                            #expect(samples.map(\.transfer.statusCode) == [200, 0, 200])
                            #expect(Set(samples.map(\.bootID)).count == 1)
                            #expect(observed.networkConnected && observed.guestIsConnected())
                            let offline = samples[1]
                            print("Guest HTTPS: 200 → curl exit \(offline.transfer.exitCode) → 200 on the same boot.")
                            if let fallback = offline.defaultRouteTransfer {
                                print("Detached guest default route curl exit: \(fallback.exitCode).")
                            }
                            break
                        }
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
                try #require(runtime.status()?.connectivityProof?.count == 3, "The guest traffic proof did not finish.")
            } catch {
                try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
                throw error
            }
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
        }
    #endif

    #if DEBUG
        @Test func rejectsOrdinaryAndUnreservedBootsBeforeOpeningAQuarantinedDisk() throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "avm-ssh-gate-\(UUID().uuidString)")
            let library = VMLibrary(root: root)
            try library.prepare()
            defer { try? FileManager.default.removeItem(at: root) }
            let record = VMRecord(
                id: UUID(), name: "Private Setup Gate", release: "27.3", build: "proof", diskGiB: 1,
                cpuCount: 4, memoryGiB: 8)
            let runtime = VMRuntime(library: library, record: record)
            try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
            try Data().write(to: runtime.bootstrapQuarantine, options: .withoutOverwriting)
            let bootID = UUID()
            #expect(throws: AgentVMError.self) {
                try runtime.checkPrivateSetupBoot(nil, bootID: bootID, provisioning: nil)
            }
            #expect(throws: AgentVMError.self) {
                try runtime.checkPrivateSetupBoot(.install, bootID: bootID, provisioning: nil)
            }
            try library.write(VMPrivateSetupTicket(bootID: UUID(), proof: .install), to: runtime.privateSetupTicket)
            #expect(throws: AgentVMError.self) {
                try runtime.checkPrivateSetupBoot(.install, bootID: bootID, provisioning: nil)
            }
            try library.write(VMPrivateSetupTicket(bootID: bootID, proof: .install), to: runtime.privateSetupTicket)
            #expect(throws: AgentVMError.self) {
                try runtime.checkPrivateSetupBoot(.install, bootID: bootID, provisioning: nil)
            }
        }

        @Test(.enabled(if: SSHBootstrapTests.networkProofEnabled, "Run through AgentVM SSH Bootstrap Proof."))
        func installsGuestAndProvesSSHRetiredAfterColdBoot() async throws {
            let progress = RestoreProofProgress()
            progress.title = "Preparing temporary SSH proof…"
            progress.detail = "This check uses a disposable copy of the saved restore."
            progress.show()
            defer { progress.close() }
            let seed = try AssistedRestoreCheckpoint()
            defer { seed.operationLock.release() }
            let (store, checkpoint, record, seedLeases) = try await freshBootstrapCopy(seed)
            defer { for lock in seedLeases.reversed() { lock.release() } }
            let runtime = VMRuntime(library: store.library, record: record)
            let mac = VZMACAddress.randomLocallyAdministered().string
            try Data(mac.utf8).write(to: runtime.directory.appending(path: "mac-address"), options: .atomic)
            let account = VMGuestAccount(fullName: "AgentVM Bootstrap Proof", username: "setupuser2")
            let coordinator = VMGuestSetupCoordinator(runtime: runtime)
            try await coordinator.run(account: account, password: UUID().uuidString + "aA7!") { phase in
                progress.title = phase.rawValue
            }
            try store.removeVerifiedLibrary(matching: checkpoint)
        }

        private func freshBootstrapCopy(_ seed: AssistedRestoreCheckpoint) async throws -> (
            AssistedRestoreCheckpoint, AssistedRestoreCheckpoint.Record, VMRecord, [VMFileLock]
        ) {
            var (store, leases) = try await seed.workingCopy(for: .sshBootstrap)
            var reservation = try store.reservation()
            var checkpoint = try #require(reservation)
            var prepared = try store.preparedVM(matching: checkpoint)
            var record = try #require(prepared)
            if try VMRuntime(library: store.library, record: record).hasBootstrapQuarantine() {
                try store.removeVerifiedLibrary(matching: checkpoint)
                for lock in leases.reversed() { lock.release() }
                (store, leases) = try await seed.workingCopy(for: .sshBootstrap)
                reservation = try store.reservation()
                checkpoint = try #require(reservation)
                prepared = try store.preparedVM(matching: checkpoint)
                record = try #require(prepared)
            }
            return (store, checkpoint, record, leases)
        }
    #endif

    private func verifyPrivateLink(
        _ runtime: VMRuntime, bootID: UUID, progress: RestoreProofProgress
    ) async throws -> VMPrivateSetupEndpoint {
        let mac = try String(contentsOf: runtime.directory.appending(path: "mac-address"), encoding: .utf8)
        var observed: VMPrivateSetupEndpoint?
        let deadline = ContinuousClock.now + .seconds(45)
        progress.shutdownDeadline = deadline
        while ContinuousClock.now < deadline {
            if let boot = runtime.status() {
                try #require(boot.id == bootID && !boot.networkConnected)
                if let error = boot.privateSetupError { throw AgentVMError(error) }
                if let endpoint = boot.privateSetupEndpoint {
                    try #require(endpoint.macAddress == mac && endpoint.hostAddress != endpoint.guestAddress)
                    let assigned = try VMPrivateSetupNetwork.hasHostAddress(endpoint)
                    try #require(assigned)
                    observed = endpoint
                    progress.detail = "The guest responded. Waiting for the runner to detach its network."
                }
                if boot.privateSetupEnded == true {
                    try #require(boot.privateSetupEndpoint == nil)
                    let endpoint = try #require(observed, "The runner detached before the guest address responded.")
                    if try !VMPrivateSetupNetwork.hasHostAddress(endpoint) { return endpoint }
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The runner did not publish that its private network was detached.")
    }

    private func stopOwnedRunner(_ process: Process) async throws {
        if process.isRunning { process.terminate() }
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(!process.isRunning, "The disposable network proof runner is still active.")
    }

    nonisolated private static var networkProofEnabled: Bool {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "ssh-network"
    }

    nonisolated private static var automaticSetupEnabled: Bool {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"
    }
}
