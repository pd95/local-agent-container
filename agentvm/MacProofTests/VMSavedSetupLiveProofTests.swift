import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMSavedSetupLiveProofTests {
    private struct Checkpoint: Codable {
        let library: URL
        let vmID: UUID
        let directory: VMBaseTest.Directory
        let media: URL
        let mediaDirectory: VMBaseTest.Directory
    }

    private static let name = "AgentVM Proof — Saved Setup"
    private nonisolated static let workspace =
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build", directoryHint: .isDirectory)
    private nonisolated static let prepareCue = workspace.appending(path: "prepare-saved-setup-proof")
    private nonisolated static let runCue = workspace.appending(path: "run-saved-setup-proof")
    private static let checkpointFile = workspace.appending(path: "saved-setup-proof.json")
    private static let unattendedName = "AgentVM Proof — Unattended Use"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func opensUnattendedSetupFromSavedSeed() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Unattended Use Proof", username: "unattendedproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .unattendedSetup, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        var record = try #require(try work.preparedVM(matching: checkpoint))
        let source = VMRuntime(library: work.library, record: record)
        let plan = try VMSetupPlan(id: record.id, installers: nil, reviewsUnattendedUse: true)
        try #require(record.setupPlan == nil && record.supportsAgentVMGuest)
        let locks = try source.lockStoppedRecord(busy: "The unattended setup proof VM is running.")
        do {
            defer { for lock in locks.reversed() { lock.release() } }
            record.name = Self.unattendedName
            record.networkOnStart = false
            record.setupPlan = plan
            var progress = VMSetupProgress(plan: plan, supportsGuest: true)
            progress.restart = VMSetupRestart()
            try work.library.write(progress, to: source.directory.appending(path: VMSetupProgress.filename))
            try work.library.write(record, to: source.directory.appending(path: "vm.json"))
        }
        let runtime = VMRuntime(library: work.library, record: record)
        let boot = try await runtime.startWithGuestSetup(
            showConsole: true, offline: true, password: "agentvmtest1234"
        ).boot
        try #require(!boot.networkConnected)
        try #require(try runtime.setupSnapshot(boot: boot).unattendedUse == .pending)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func verifiesRestartAfterUnattendedSetup() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.unattendedSetup)
        let checkpoint = try #require(try work.reservation())
        let record = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: record)
        try #require(record.name == Self.unattendedName)
        try #require(runtime.hasCleanShutdown())
        let progress = try runtime.setupSnapshot(boot: nil)
        try #require(progress.unattendedUse == .configured)
        try #require(progress.restart?.verified == true && progress.isComplete)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func removesStoppedUnattendedSetupProof() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.unattendedSetup)
        let checkpoint = try #require(try work.reservation())
        let record = try #require(try work.preparedVM(matching: checkpoint))
        try #require(record.name == Self.unattendedName)
        try work.removeVerifiedLibrary(matching: checkpoint)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: VMSavedSetupLiveProofTests.prepareCue.path)))
    func preparesSavedSetupProofVM() async throws {
        let files = FileManager.default
        try files.removeItem(at: Self.prepareCue)
        try #require(!files.fileExists(atPath: Self.checkpointFile.path), "A saved setup proof is already waiting.")
        let library = VMLibrary.configured(environment: [:])
        try library.checkNameAvailability(Self.name)
        let cache = VMRestoreImageCache(library: library)
        let images = try await cache.availableImages()
        let image = try #require(images.first { $0.info.offersGuestAccount })
        let media = Self.workspace.appending(path: "saved-setup-proof-\(UUID().uuidString)")
        try files.createDirectory(at: media, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let mediaIdentity = try #require(try VMBaseTest.Directory.identity(at: media))
        var keepMedia = false
        defer {
            if !keepMedia, (try? VMBaseTest.Directory.identity(at: media)) == mediaIdentity {
                try? files.removeItem(at: media)
            }
        }
        let attachment = media.appending(path: "Read Me.txt")
        try Data("Additional Files can be marked done after opening this file.".utf8)
            .write(to: attachment, options: .withoutOverwriting)

        let account = VMGuestAccount(
            fullName: "AgentVM Setup Proof", username: "setupplanproof", installGuestAutomatically: true)
        let options = VMCreation(
            image: image.url, name: Self.name, diskGiB: 80, guestAccount: account,
            networkOnStart: false, installers: .init(tools: [:], additionalFiles: [attachment]), savesSetupPlan: true)
        let attempt = try library.begin(options)
        let restore = VMRestore(library: library)
        let progress = RestoreProofProgress()
        progress.title = "Restoring a test VM in the regular AgentVM library…"
        progress.detail = "Using the cached \(image.info.title) restore image."
        progress.show()
        defer { progress.close() }
        let observation = Task {
            while !Task.isCancelled {
                progress.restoreFraction = restore.progress
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(200))
            restore.cancel()
        }
        defer {
            observation.cancel()
            timeout.cancel()
        }
        let record: VMRecord
        do {
            record = try await restore.run(attempt)
        } catch {
            try library.discard(attempt.id)
            throw error
        }
        let runtime = VMRuntime(library: library, record: record)
        let identity = try #require(try VMBaseTest.Directory.identity(at: runtime.directory))
        let checkpoint = Checkpoint(
            library: library.root, vmID: record.id, directory: identity, media: media, mediaDirectory: mediaIdentity)
        do {
            try JSONEncoder().encode(checkpoint).write(to: Self.checkpointFile, options: .withoutOverwriting)
            keepMedia = true
        } catch {
            try await cleanup(runtime, identity: identity)
            throw error
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: VMSavedSetupLiveProofTests.runCue.path)))
    func remountsPendingFilesAndPreservesCompletionAcrossReboots() async throws {
        let files = FileManager.default
        try files.removeItem(at: Self.runCue)
        let checkpoint = try readCheckpoint()
        let library = VMLibrary.configured(environment: [:])
        try #require(library.root == checkpoint.library)
        try #require(checkpoint.media.deletingLastPathComponent().path == Self.workspace.path)
        try #require(checkpoint.media.lastPathComponent.hasPrefix("saved-setup-proof-"))
        try #require(try VMBaseTest.Directory.identity(at: checkpoint.media) == checkpoint.mediaDirectory)
        let records = try library.records()
        let record = try #require(records.first { $0.id == checkpoint.vmID && $0.name == Self.name })
        try #require(record.guestAccount?.username == "setupplanproof")
        try #require(record.guestAccount?.installGuestAutomatically == true)
        try #require(record.setupPlan?.id == checkpoint.vmID)
        try #require(record.setupPlan?.installers?.additionalFiles == [checkpoint.media.appending(path: "Read Me.txt")])
        let runtime = VMRuntime(library: library, record: record)
        try #require(try VMBaseTest.Directory.identity(at: runtime.directory) == checkpoint.directory)
        let progress = RestoreProofProgress()
        progress.title = "Starting the saved-setup proof VM…"
        progress.detail = "Using the prepared test VM from the regular AgentVM library."
        progress.show()
        defer { progress.close() }
        let verification = Task {
            _ = try await runtime.startWithGuestSetup(
                showConsole: true, offline: true, password: UUID().uuidString + "aA9!"
            ) { progress.title = $0.rawValue }
            try await prove(runtime, progress: progress)
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(220))
            verification.cancel()
        }
        defer { timeout.cancel() }
        let result = await verification.result
        try await cleanup(runtime, identity: checkpoint.directory)
        try #require(try VMBaseTest.Directory.identity(at: checkpoint.media) == checkpoint.mediaDirectory)
        try files.removeItem(at: checkpoint.media)
        try files.removeItem(at: Self.checkpointFile)
        try result.get()
    }

    private func readCheckpoint() throws -> Checkpoint {
        let (file, size) = try GuestDeveloperToolsJob.openFile(Self.checkpointFile)
        defer { try? file.close() }
        var info = stat()
        try #require(fstat(file.fileDescriptor, &info) == 0 && info.st_uid == geteuid() && info.st_mode & 0o022 == 0)
        try #require((1...4096).contains(size))
        let data = try #require(try file.read(upToCount: 4097))
        try #require(data.count <= 4096)
        return try JSONDecoder().decode(Checkpoint.self, from: data)
    }

    private func prove(_ runtime: VMRuntime, progress: RestoreProofProgress) async throws {
        let first = try #require(runtime.status())
        try #require(first.additionalInstallerFiles == true && !first.networkConnected)
        let plan = try runtime.setupSnapshot(boot: first)
        #expect(plan[.guest]?.status == .complete)
        #expect(plan[.administrator]?.status == .complete)
        #expect(plan[.additionalFiles]?.status == .pending)
        try await stop(runtime)

        progress.title = "Checking the saved plan after reboot…"
        progress.restoreFraction = nil
        progress.detail = "In AgentVM-Guest, mark the files done and choose Keep Current Settings."
        let second = try await runtime.startWithGuestSetup(showConsole: true, offline: true).boot
        try #require(second.id != first.id && second.additionalInstallerFiles == true)
        try #require(try runtime.setupSnapshot(boot: second)[.additionalFiles]?.status == .pending)
        let deadline = ContinuousClock.now + .seconds(100)
        while ContinuousClock.now < deadline {
            if try runtime.setupSnapshot(boot: second).restart?.baselineGuestBoot != nil { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        let awaitingRestart = try runtime.setupSnapshot(boot: second)
        try #require(awaitingRestart.setupStepsComplete, "The guest did not acknowledge Additional Files.")
        try #require(awaitingRestart.restart?.baselineGuestBoot != nil && !awaitingRestart.isComplete)
        try await stop(runtime)

        progress.title = "Verifying the completed plan on another boot…"
        let third = try await runtime.startWithGuestSetup(showConsole: false, offline: true).boot
        #expect(third.id != second.id && third.additionalInstallerFiles != true)
        let reconnect = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < reconnect, try !runtime.setupSnapshot(boot: third).isComplete {
            try await Task.sleep(for: .milliseconds(250))
        }
        #expect(try runtime.setupSnapshot(boot: third).isComplete)
    }

    private func stop(_ runtime: VMRuntime) async throws {
        if let boot = runtime.status() { try runtime.request(.stop, boot: boot) }
        let deadline = ContinuousClock.now + .seconds(30)
        while VMFileLock.isHeld(at: runtime.lock), ContinuousClock.now < deadline {
            if let boot = runtime.status(), boot.shutdown == .forceAvailable {
                try runtime.request(.forceStop, boot: boot)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock), "The saved-setup test VM did not stop.")
    }

    private func cleanup(_ runtime: VMRuntime, identity: VMBaseTest.Directory) async throws {
        try #require(try VMBaseTest.Directory.identity(at: runtime.directory) == identity)
        try await stop(runtime)
        let trash = VMLibraryTrash(library: runtime.library) {
            try FileManager.default.removeItem(at: $0)
            return nil
        }
        let candidate = try trash.candidate(for: .vm(runtime.record))
        guard case .vm(_, let candidateIdentity) = candidate.selection else {
            throw AgentVMError("The saved setup proof does not identify a VM.")
        }
        try #require(candidateIdentity == identity)
        try trash.move(candidate)
    }
}
