import Darwin
import Foundation
import Testing
import Virtualization

@testable import AgentVM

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
        try store.library.write(bootID, to: ticket)
        let process = try runtime.spawn(bootID: bootID, showConsole: false, privateNetworkProof: true)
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
