import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMCloneOfflineProofTests {
    private struct ConsoleEvent: Encodable {
        let processID: Int32
        let name: String
        let phase: String
    }

    private var eventURL: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/direct-clone-proof-console.json")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func bootsIndependentCopiesFromTheSavedGuest() async throws {
        let progress = RestoreProofProgress()
        progress.title = "Preparing the direct clone proof…"
        progress.detail = "Using a disposable copy of the saved restore."
        progress.show()
        defer { progress.close() }

        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        guard unlink(eventURL.path) == 0 || errno == ENOENT else {
            throw AgentVMError("Could not clear the direct clone proof’s console cue.")
        }
        defer { _ = unlink(eventURL.path) }
        let account = VMGuestAccount(
            fullName: "Direct Clone Proof", username: "cloneproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .directClone, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let library = work.library
        let source = try #require(try work.preparedVM(matching: checkpoint))
        var records = [source]
        var revisions: [VMBaseRevision] = []
        var runners: [Process] = []

        do {
            let runtime = VMRuntime(library: library, record: source)
            let setup = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
                password: UUID().uuidString + "aA7!"
            ) { progress.title = $0.rawValue }
            let prepared = try #require(setup)
            runners.append(prepared)
            try await stopCleanly(runtime, process: prepared, progress: progress)

            let clones = VMCloneStore(library: library)
            let standalone = try await clone(source, as: "Standalone Copy Proof", with: clones)
            records.append(standalone)
            try verifyCopy(standalone, of: source, in: library)
            let standaloneRunner = try await boot(standalone, in: library, runners: &runners, progress: progress)
            try await VMGuestSetupCoordinator.stopOwnedRunner(standaloneRunner)

            let bases = VMBaseStore(library: library)
            let base = try bases.save(source: source, name: "Direct Clone Proof Base")
            revisions.append(base)
            var options = VMCloneOptions(base: base)
            options.name = "Overlay Source Proof"
            let overlay = try await clones.createVM(from: base, options: options)
            records.append(overlay)
            let overlayRuntime = VMRuntime(library: library, record: overlay)
            let overlayRunner = try await boot(overlay, in: library, runners: &runners, progress: progress)
            try await stopCleanly(overlayRuntime, process: overlayRunner, progress: progress)

            let copy = try await clone(overlay, as: "Overlay Copy Proof", with: clones)
            records.append(copy)
            try verifyCopy(copy, of: overlay, in: library)
            let original = try await boot(overlay, in: library, runners: &runners, progress: progress)
            let twin = try await boot(copy, in: library, runners: &runners, progress: progress)
            try #require(original.isRunning && twin.isRunning)
            let originalBoot = try #require(overlayRuntime.status())
            let twinBoot = try #require(VMRuntime(library: library, record: copy).status())
            #expect(originalBoot.id != twinBoot.id)
            #expect(!originalBoot.networkConnected && originalBoot.guestIsConnected())
            #expect(!twinBoot.networkConnected && twinBoot.guestIsConnected())
        } catch {
            try await stopOwned(runners)
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: revisions, workspace: .directClone)
            throw error
        }
        try await stopOwned(runners)
        try work.removeCloneWorkspace(
            matching: checkpoint, records: records, revisions: revisions, workspace: .directClone)
    }

    private func clone(_ source: VMRecord, as name: String, with store: VMCloneStore) async throws -> VMRecord {
        var options = VMCloneOptions(vm: source)
        options.name = name
        return try await store.createVM(from: source, options: options)
    }

    private func verifyCopy(_ copy: VMRecord, of source: VMRecord, in library: VMLibrary) throws {
        #expect(copy.id != source.id && copy.baseRevisionID == source.baseRevisionID)
        #expect(copy.guestAccount == nil && copy.networkOnStart == false)
        let original = library.instance(source.id)
        let cloned = library.instance(copy.id)
        for file in ["disk.asif", "hardware", "auxiliary"] {
            let oldIdentity = try VMFileIdentity(of: original.appending(path: file))
            let newIdentity = try VMFileIdentity(of: cloned.appending(path: file))
            #expect(oldIdentity.inode != newIdentity.inode)
        }
        for file in ["identity", "mac-address"] {
            let oldValue = try Data(contentsOf: original.appending(path: file))
            let newValue = try Data(contentsOf: cloned.appending(path: file))
            #expect(oldValue != newValue)
        }
        let expected = Set(["disk.asif", "hardware", "auxiliary", "identity", "mac-address", "vm.json"])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: cloned.path)) == expected)
    }

    private func boot(
        _ record: VMRecord, in library: VMLibrary, runners: inout [Process], progress: RestoreProofProgress
    ) async throws -> Process {
        progress.title = "Booting \(record.name)…"
        let runtime = VMRuntime(library: library, record: record)
        let id = UUID()
        let process = try runtime.spawn(bootID: id, showConsole: true)
        runners.append(process)
        try publishConsole(of: runtime, process: process, phase: "boot")
        let boot = try await runtime.waitForBoot(process, id: id)
        try #require(!boot.networkConnected)
        let deadline = ContinuousClock.now + .seconds(50)
        while process.isRunning, ContinuousClock.now < deadline {
            if let running = runtime.status(), running.id == id, running.guestIsConnected() {
                try #require(!running.networkConnected)
                return process
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("AgentVM-Guest did not reconnect in \(record.name).")
    }

    private func stopCleanly(_ runtime: VMRuntime, process: Process, progress: RestoreProofProgress) async throws {
        progress.title = "Shutting down \(runtime.record.name)…"
        progress.detail = "Waiting for a normal macOS shutdown."
        let boot = try #require(runtime.status())
        try runtime.request(.console, boot: boot)
        try runtime.request(.stop, boot: boot)
        try publishConsole(of: runtime, process: process, phase: "shutdown")
        let deadline = ContinuousClock.now + .seconds(75)
        progress.shutdownDeadline = deadline
        defer { progress.shutdownDeadline = nil }
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(250)) }
        try #require(process.isRunning == false, "The disposable guest did not finish shutting down.")
        try #require(process.terminationReason == .exit && process.terminationStatus == EXIT_SUCCESS)
        try #require(!VMFileLock.isHeld(at: runtime.lock))
        try #require(runtime.hasCleanShutdown(bootID: boot.id))
    }

    private func publishConsole(of runtime: VMRuntime, process: Process, phase: String) throws {
        let event = ConsoleEvent(processID: process.processIdentifier, name: runtime.record.name, phase: phase)
        try runtime.library.write(event, to: eventURL)
    }

    private func stopOwned(_ runners: [Process]) async throws {
        var firstError: (any Error)?
        for runner in runners.reversed() {
            do {
                try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }
}
