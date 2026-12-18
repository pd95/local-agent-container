import Darwin
import Foundation
import Testing
import Virtualization

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct SSHBootstrapTests {
    #if DEBUG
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
        let ticket = store.library.root.appending(path: ".private-network-boot.json")
        try store.library.write(VMPrivateSetupTicket(bootID: bootID, proof: .network), to: ticket)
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
        @Test(.enabled(if: SSHBootstrapTests.networkProofEnabled, "Run through AgentVM SSH Bootstrap Proof."))
        func installsGuestAndProvesSSHRetiredAfterColdBoot() async throws {
            let progress = RestoreProofProgress()
            progress.title = "Preparing temporary SSH proof…"
            progress.detail = "AgentVM restores access only to the disposable copy."
            progress.show()
            defer { progress.close() }
            let seed = try AssistedRestoreCheckpoint()
            defer { seed.operationLock.release() }
            let (store, checkpoint, record, seedLeases) = try await freshBootstrapCopy(seed)
            defer { for lock in seedLeases.reversed() { lock.release() } }
            let runtime = VMRuntime(library: store.library, record: record)
            let mac = VZMACAddress.randomLocallyAdministered().string
            try Data(mac.utf8).write(to: runtime.directory.appending(path: "mac-address"), options: .atomic)
            try Data().write(to: runtime.bootstrapQuarantine, options: .withoutOverwriting)
            let installBoot = UUID()
            let request = GuestSSHBootstrapRequest(
                vmID: record.id, bootID: installBoot, nonce: UUID(), username: "setupuser2")
            let result = runtime.bootstrapResult
            let pins = runtime.directory.appending(path: "SSH Setup Pins", directoryHint: .isDirectory)
            for directory in [result, pins] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try store.library.write(request, to: result.appending(path: GuestSSHBootstrapRequest.requestFilename))
            let password = UUID().uuidString + "aA7!"
            let account = VMGuestAccount(
                fullName: "AgentVM Bootstrap Proof", username: request.username, remoteLogin: true)
            try authorize(.install, bootID: installBoot, in: store.library)
            let provisioning = VMGuestProvisioning(password: password, proofAccount: account)
            let first = try runtime.spawn(
                bootID: installBoot, showConsole: false,
                provisioning: provisioning, privateNetworkProof: .install)
            let retirement: GuestSSHBootstrapReceipt
            do {
                progress.title = "Waiting for the private guest…"
                let endpoint = try await waitForEndpoint(runtime, process: first, bootID: installBoot, mac: mac)
                let client = VMSetupSSHClient(
                    runtime: runtime, bootID: installBoot, endpoint: endpoint, username: request.username,
                    pinDirectory: pins)
                progress.title = "Installing AgentVM-Guest…"
                try await client.enrollHostKey()
                try await client.installAndArm(request, password: password)
                progress.title = "Verifying Remote Login is off…"
                retirement = try await waitForRetirement(result: result, request: request, process: first)
                try #require(retirement.installed && retirement.remoteLoginOff)
                let refused = try await client.refusedConnection()
                try #require(refused, "The first boot did not refuse SSH connections after retirement.")
                try await waitForCleanExit(first, runtime: runtime, bootID: installBoot)
            } catch {
                try await stopOwnedRunner(first)
                throw error
            }
            progress.title = "Checking the next guest boot…"
            let verifyBoot = UUID()
            try authorize(.verify, bootID: verifyBoot, in: store.library, priorRetirement: retirement)
            let second = try runtime.spawn(bootID: verifyBoot, showConsole: false, privateNetworkProof: .verify)
            do {
                let endpoint = try await waitForEndpoint(runtime, process: second, bootID: verifyBoot, mac: mac)
                let client = VMSetupSSHClient(
                    runtime: runtime, bootID: verifyBoot, endpoint: endpoint, username: request.username,
                    pinDirectory: pins)
                let refused = try await client.refusedConnection()
                try #require(refused, "Remote Login accepted a connection after reboot.")
                try await waitForGuestContact(runtime, bootID: verifyBoot, process: second)
            } catch {
                try await stopOwnedRunner(second)
                throw error
            }
            try await stopOwnedRunner(second)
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

        private func authorize(
            _ proof: VMPrivateSetupProof, bootID: UUID, in library: VMLibrary,
            priorRetirement: GuestSSHBootstrapReceipt? = nil
        ) throws {
            let file = library.root.appending(path: ".private-network-boot.json")
            let ticket = VMPrivateSetupTicket(bootID: bootID, proof: proof, priorRetirement: priorRetirement)
            try library.write(ticket, to: file)
        }

        private func waitForEndpoint(
            _ runtime: VMRuntime, process: Process, bootID: UUID, mac: String
        ) async throws -> VMPrivateSetupEndpoint {
            let deadline = ContinuousClock.now + .seconds(70)
            var waiting: String?
            while ContinuousClock.now < deadline {
                if let boot = runtime.status() {
                    try #require(boot.id == bootID && !boot.networkConnected)
                    if let error = boot.privateSetupError { throw AgentVMError(error) }
                    waiting = boot.privateSetupWaiting ?? waiting
                    if let endpoint = boot.privateSetupEndpoint {
                        try #require(endpoint.macAddress == mac)
                        return endpoint
                    }
                } else if !process.isRunning {
                    let log = try String(contentsOf: runtime.logFile, encoding: .utf8)
                    throw AgentVMError(log.isEmpty ? "The private setup runner did not start." : log)
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw AgentVMError(waiting ?? "The SSH proof did not find its own host-only endpoint.")
        }

        private func waitForRetirement(
            result: URL, request: GuestSSHBootstrapRequest, process: Process
        ) async throws -> GuestSSHBootstrapReceipt {
            let url = result.appending(path: GuestSSHBootstrapRequest.receiptFilename)
            let deadline = ContinuousClock.now + .seconds(20)
            while process.isRunning, ContinuousClock.now < deadline {
                if let data = try readRetirement(at: url) {
                    let receipt = try JSONDecoder().decode(GuestSSHBootstrapReceipt.self, from: data)
                    try #require(receipt.request == request)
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

        private func waitForCleanExit(_ process: Process, runtime: VMRuntime, bootID: UUID) async throws {
            let deadline = ContinuousClock.now + .seconds(45)
            while process.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            try #require(!process.isRunning, "The guest did not shut down after retiring temporary SSH.")
            try #require(process.terminationReason == .exit && process.terminationStatus == 0)
            try #require(runtime.hasCleanShutdown(bootID: bootID))
        }

        private func waitForGuestContact(_ runtime: VMRuntime, bootID: UUID, process: Process) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while process.isRunning, ContinuousClock.now < deadline {
                if let boot = runtime.status(), boot.id == bootID, boot.guestIsConnected() {
                    try #require(!boot.networkConnected)
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("The installed AgentVM-Guest did not connect on the cold boot.")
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
                    let assigned = try isAssigned(endpoint.hostAddress)
                    try #require(assigned)
                    observed = endpoint
                    progress.detail = "The guest responded. Waiting for the runner to detach its network."
                }
                if boot.privateSetupEnded == true {
                    try #require(boot.privateSetupEndpoint == nil)
                    let endpoint = try #require(observed, "The runner detached before the guest address responded.")
                    if try !isAssigned(endpoint.hostAddress) { return endpoint }
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The runner did not publish that its private network was detached.")
    }

    private func isAssigned(_ address: String) throws -> Bool {
        var expected = in_addr()
        guard inet_pton(AF_INET, address, &expected) == 1 else { return false }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw AgentVMError("Could not inspect the Mac’s network interfaces.") }
        guard let list else { return false }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0.pointee.ifa_next }).contains { interface in
            guard let ip = interface.pointee.ifa_addr, ip.pointee.sa_family == AF_INET else { return false }
            return ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr == expected.s_addr
            }
        }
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
}
