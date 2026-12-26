import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct RestoreTests {
    @Test(arguments: [
        (["--install-guest"], "Use --guest-user NAME together with --password-stdin."),
        (["--install-guest", "--enable-ssh"], "Choose automatic guest installation or permanent Remote Login."),
    ])
    func rejectsConflictingOrIncompleteAutomaticSetupArguments(_ flags: [String], error: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "avm-invalid-\(UUID().uuidString)")
        let command = Process()
        guard let executable = Bundle.main.executableURL else {
            throw AgentVMError("Could not locate the AgentVM executable under test.")
        }
        command.executableURL = executable
        command.arguments = ["--command", "create"] + flags
        command.environment = ["AGENTVM_STATE_DIR": root.path]
        let log = Pipe()
        command.standardError = log
        try command.run()
        try await waitForExit(command, seconds: 5)
        let message = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(command.terminationStatus != 0)
        #expect(message.contains(error))
        #expect(FileManager.default.fileExists(atPath: root.path) == false)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "automatic-guest", "Run AgentVM Automatic Setup Proof."))
    func createsAndStartsWithAutomaticGuestSetupFromRestoreImage() async throws {
        let image = try #require(Self.proofImage, "A local macOS 27 restore image is required.")
        let library = try disposableLibrary()
        let identity = try automaticProofDirectoryIdentity(library.root)
        var removed = false
        defer {
            if !removed { print("Retained the automatic setup proof at \(library.root.path)") }
        }
        let model = ManagerModel(library: library)
        let window = proofManagerWindow(library: library, model: model)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        var options = VMCreation()
        options.image = image
        options.name = "Automatic Guest Setup Proof"
        options.diskGiB = 80
        options.networkOnStart = false
        options.guestAccount = VMGuestAccount(
            fullName: "Guest Setup Proof", username: "createguest", installGuestAutomatically: true)

        let started = await model.create(options, replacing: nil, password: UUID().uuidString + "aA7!")
        let detail = model.notice ?? model.startupFailures.values.first ?? "Setup did not finish."
        let runner = try #require(started, "\(detail)")
        let record: VMRecord
        do {
            record = try #require(model.records.first)
            let runtime = VMRuntime(library: library, record: record)
            let boot = try #require(runtime.status())
            let journal = try #require(try runtime.readGuestSetupJournal())
            #expect(model.selection == record.id)
            #expect(model.attempts.isEmpty)
            #expect(record.networkOnStart == false)
            #expect(journal.provesCompletion && journal.coldBootID == boot.id)
            #expect(boot.guestIsConnected())
            #expect(boot.networkConnected == false && boot.privateSetupEnded == true)
            try await Task.sleep(for: .seconds(15))
        } catch {
            window.close()
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            throw error
        }
        window.close()
        try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
        try removeAutomaticProof(library, record: record, identity: identity)
        removed = true
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "automatic-guest", "Run AgentVM Automatic Setup Proof."))
    func createsVMWithRequiredSoftwareAndFinishesSetup() async throws {
        let image = try #require(Self.proofImage, "A local macOS 27 restore image is required.")
        let library = try disposableLibrary()
        let identity = try automaticProofDirectoryIdentity(library.root)
        let archive = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "inputs/installers/codex-package-aarch64-apple-darwin.tar.gz")
        let item = try await Task.detached {
            try VMInstallerLibrary(library: library).importInstaller(archive, tool: .codex)
        }.value
        var draft = GuestInstallationQueue(vm: UUID())
        try draft.edit(.install(item), revision: draft.revision)
        var options = VMCreation()
        options.image = image
        options.name = "AgentVM Proof — Required Software"
        options.diskGiB = 80
        options.networkOnStart = false
        options.savesSetupPlan = true
        options.software = draft
        options.guestAccount = VMGuestAccount(
            fullName: "Guest Setup Proof", username: "createguest", installGuestAutomatically: true)
        let model = ManagerModel(library: library)
        let started = await model.create(options, replacing: nil, password: UUID().uuidString + "aA7!")
        let detail = model.notice ?? model.startupFailures.values.first ?? "Setup did not finish."
        let runner = try #require(started, "\(detail)")
        let record = try #require(model.records.first)
        let runtime = VMRuntime(library: library, record: record)
        do {
            let boot = try #require(runtime.status())
            try #require(boot.hasVerifiedGuestSetup(try runtime.readGuestSetupJournal()))
            try #require(!boot.networkConnected && boot.guestCommandSocket == nil)
            let required = try #require(record.setupPlan?.softwareJobs)
            let baseline = try await waitForRequiredSoftware(runtime, boot: boot, required: required, item: item)
            try runtime.request(.stop, boot: boot)
            try await runtime.waitForCleanShutdown(bootID: boot.id)
            let restarted = try await runtime.startWithGuestSetup(
                showConsole: false, offline: true, guestCommands: false
            ).boot
            try #require(restarted.id != boot.id)
            let deadline = ContinuousClock.now + .seconds(90)
            while .now < deadline {
                let current = try #require(runtime.status())
                if try runtime.setupSnapshot(boot: current).isComplete, let session = current.liveGuestBuild()?.session
                {
                    try #require(session.guestBoot != baseline && current.id == restarted.id)
                    try #require(try runtime.installationQueue.read().jobs.first?.state == .verified)
                    try runtime.request(.stop, boot: current)
                    try await runtime.waitForCleanShutdown(bootID: current.id)
                    try removeAutomaticProof(library, record: record, identity: identity)
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("Setup did not finish after the required restart.")
        } catch {
            if runner.isRunning { try await VMGuestSetupCoordinator.stopOwnedRunner(runner) }
            try await VMGuestCommandProofTests().retireUnavailableGuest(runtime)
            try removeAutomaticProof(library, record: record, identity: identity)
            throw error
        }
    }

    private func waitForRequiredSoftware(
        _ runtime: VMRuntime, boot: VMBoot, required: Set<UUID>, item: GuestInstallerItem
    ) async throws -> UUID {
        let deadline = ContinuousClock.now + .seconds(90)
        while .now < deadline {
            let current = try #require(runtime.status())
            try #require(current.id == boot.id && current.privateSetupEnded == true)
            let queue = try runtime.installationQueue.read()
            let job = try #require(queue.jobs.first)
            try #require(required == [job.id] && job.media == item)
            if job.state == .failed || job.state == .interrupted { throw AgentVMError(job.title) }
            let plan = try runtime.setupSnapshot(boot: current)
            if job.state == .verified, queue.setupJobs == nil, let baseline = plan.restart?.baselineGuestBoot {
                try #require(job.observedVersion == item.version && job.boot == boot.id)
                try #require(plan[.software]?.status == .complete && !plan.isComplete)
                return baseline
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The required installation or setup restart checkpoint did not complete.")
    }

    private func removeAutomaticProof(_ library: VMLibrary, record: VMRecord, identity: (dev_t, ino_t)) throws {
        let root = library.root
        let runtime = VMRuntime(library: library, record: record)
        let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launch.release() }
        let disk = try VMFileLock(at: runtime.lock)
        defer { disk.release() }
        let publish = try VMFileLock(at: root.appending(path: "publish.lock"))
        defer { publish.release() }
        let marker = try String(contentsOf: root.appending(path: ".proof-owner"), encoding: .utf8)
        guard marker == root.lastPathComponent, try automaticProofDirectoryIdentity(root) == identity,
            try library.records() == [record], try library.attempts().isEmpty,
            try VMBaseStore(library: library).revisions().isEmpty
        else { throw AgentVMError("The automatic setup proof library changed at \(root.path).") }
        let retired = root.deletingLastPathComponent().appending(path: "avm-retired-\(UUID().uuidString)")
        guard renamex_np(root.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not retire the proof library at \(root.path).")
        }
        guard try automaticProofDirectoryIdentity(retired) == identity else {
            throw AgentVMError("The retired proof library changed at \(retired.path).")
        }
        try FileManager.default.removeItem(at: retired)
    }

    private func automaticProofDirectoryIdentity(_ root: URL) throws -> (dev_t, ino_t) {
        try VMLibrary(root: root).requireOwnedDirectory(root)
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw AgentVMError("Could not verify the proof directory at \(root.path).")
        }
        return (info.st_dev, info.st_ino)
    }

    @Test func rejectsInvalidSettingsBeforeCreatingTheLibrary() async throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        guard let executable = Bundle.main.executableURL else {
            throw AgentVMError("Could not locate the AgentVM executable under test.")
        }
        let command = Process()
        command.executableURL = executable
        command.arguments = ["--command", "create"]
        command.environment = ["AGENTVM_STATE_DIR": library.root.path]
        command.standardError = Pipe()
        try command.run()
        try await waitForExit(command, seconds: 5)
        #expect(command.terminationStatus != 0)
        #expect(!FileManager.default.fileExists(atPath: library.root.path))
    }

    @Test func keepsAnInterruptedRestoreOutOfTheVMList() throws {
        try withLibrary { library in
            let attempt = try library.begin(VMCreation())
            #expect(try library.records().isEmpty)
            #expect(try library.attempts().first?.status == .failed)
            try library.discard(attempt.id)
            #expect(try library.attempts().isEmpty)
        }
    }

    @Test func preventsAnExistingNameFromBeingReplaced() throws {
        try withLibrary { library in
            let original = try library.begin(VMCreation())
            let contender = try library.begin(VMCreation())
            let firstStage = try stage(original, in: library)
            let secondStage = try stage(contender, in: library)
            let published = try library.publish(record(original, name: "Test VM"), from: firstStage)
            #expect(throws: AgentVMError.self) {
                try library.publish(record(contender, name: "TEST VM"), from: secondStage)
            }
            #expect(try library.records() == [published])
            #expect(FileManager.default.fileExists(atPath: secondStage.path))
        }
    }

    @Test func ignoresTheStatusOfAnExitedRunner() throws {
        try withLibrary { library in
            let attempt = try library.begin(VMCreation())
            let record = try library.publish(
                record(attempt, name: "Status Proof"), from: stage(attempt, in: library))
            let runtime = VMRuntime(library: library, record: record)
            let old = VMBoot(id: UUID(), networkConnected: false)
            let replacementLock = try VMFileLock(at: runtime.lock)
            defer { replacementLock.release() }
            try library.write(old, to: runtime.statusFile)
            #expect(runtime.status() == nil)
            #expect(throws: AgentVMError.self) { try runtime.request(.stop, boot: old) }
        }
    }

    @Test func expiresGuestContactWithoutAnotherRunnerWrite() throws {
        try withLibrary { library in
            let attempt = try library.begin(VMCreation())
            let record = try library.publish(
                record(attempt, name: "Guest Status Proof"), from: stage(attempt, in: library))
            let runtime = VMRuntime(library: library, record: record)
            let boot = VMBoot(id: UUID(), networkConnected: false, lastGuestContact: 100, guestSetupCompleted: true)
            try FileManager.default.createDirectory(at: runtime.session(boot.id), withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let session = try VMFileLock(at: runtime.session(boot.id).appending(path: "session.lock"))
            defer {
                session.release()
                runner.release()
            }
            try library.write(boot, to: runtime.statusFile)
            #expect(runtime.status(atUptime: 101)?.lastGuestContact == 100)
            let expired = try #require(runtime.status(atUptime: 106))
            #expect(expired.lastGuestContact == nil)
            #expect(expired.id == boot.id && expired.guestSetupCompleted == true)
        }
    }

    @Test func cancelsWithoutPublishingAPartialDisk() async throws {
        let library = try disposableLibrary()
        defer { removeFixture(library) }
        let image = library.root.appending(path: "placeholder.ipsw")
        try Data().write(to: image)
        var options = VMCreation()
        options.image = image
        let attempt = try library.begin(options)
        _ = try stage(attempt, in: library)
        let restore = VMRestore(library: library)
        restore.cancel()
        await #expect(throws: AgentVMError.self) { try await restore.run(attempt) }
        #expect(try library.records().isEmpty)
        #expect(try library.attempts().first?.status == .cancelled)
        #expect(
            !FileManager.default.fileExists(
                atPath: library.attemptDirectory(attempt.id).appending(path: "partial").path))
    }

    @Test func inheritedInstallerLockSurvivesCoordinatorExit() async throws {
        let library = try disposableLibrary()
        let child = Process()
        defer {
            if child.isRunning {
                child.terminate()
                Issue.record("The lease-test child was still running. Retained \(library.root.path).")
            } else {
                removeFixture(library)
            }
        }
        let attempt = try library.begin(VMCreation())
        let parent = try library.lockAttempt(attempt.id)
        let lease = try parent.childLease()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["1"]
        child.standardInput = lease
        try child.run()
        try lease.close()
        parent.release()
        #expect(VMFileLock.isHeld(at: library.attemptLock(attempt.id)))
        #expect(throws: AgentVMError.self) { try library.discard(attempt.id) }
        try await waitForExit(child, seconds: 5)
        #expect(child.terminationStatus == 0)
        try library.discard(attempt.id)
        #expect(try library.attempts().isEmpty)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "prepare", "Run through the AgentVM Prepare Proof scheme."))
    func preparesVMForAssistedRestart() async throws {
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        let store = try AssistedRestoreCheckpoint()
        defer { store.operationLock.release() }
        let library = store.library

        var reservation = try store.reservation()
        if let saved = reservation, let record = try store.preparedVM(matching: saved) {
            let identity = try store.machineIdentifier(of: record.id)
            try store.save(.init(vmID: record.id, machineIdentifier: identity))
            return
        }

        var options = VMCreation()
        guard let image = Self.proofImage else { throw AgentVMError("Select a readable proof restore image.") }
        options.image = image
        options.name = "AgentVM Live Restore Proof"
        let attempts = try library.attempts()
        guard attempts.count <= 1, try library.records().isEmpty,
            attempts.allSatisfy({ $0.options.name == options.name })
        else {
            throw AgentVMError("The proof library contains unexpected data at \(library.root.path).")
        }
        var attempt: VMCreationAttempt
        if let saved = attempts.first {
            attempt = saved
            attempt.options = options
        } else {
            guard reservation == nil else { throw AgentVMError("The reserved restore attempt is missing.") }
            attempt = try library.begin(options)
        }
        if reservation == nil {
            let saved = AssistedRestoreCheckpoint.Record(vmID: attempt.id, machineIdentifier: nil)
            try store.save(saved)
            reservation = saved
        }
        guard reservation?.vmID == attempt.id else {
            throw AgentVMError("The pending restore is different from the reserved proof VM.")
        }
        let record = try await restore(attempt, in: library, with: progress)
        let records = try library.records()
        try #require(records == [record])
        try #require(record.cpuCount == options.cpuCount)
        try #require(record.memoryGiB == options.memoryGiB)
        try #require(record.diskGiB == options.diskGiB)
        try store.save(.init(vmID: record.id, machineIdentifier: store.machineIdentifier(of: record.id)))
        print("Prepared a stopped VM for the assisted proof at \(library.root.path).")
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "verify", "Run through the AgentVM Assisted Proof scheme."))
    func verifiesPreparedVMAtSetupAssistant() async throws {
        try await verifyPreparedVM(guestApp: false)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "guest", "Run through the AgentVM Guest Proof scheme."))
    func installsGuestAppAndReconnectsOffline() async throws {
        try await verifyPreparedVM(guestApp: true)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "account", "Run through the AgentVM Account Proof scheme."))
    func provisionsGuestAccountWithAndWithoutRemoteLogin() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        try await verifyGuestAccount(from: seed, remoteLogin: false)
        try await verifyGuestAccount(from: seed, remoteLogin: true)
    }

    @Test(.enabled(if: RestoreTests.hasProvisioningImages, "Requires cached macOS 27.3 and 26.6.2 restore images."))
    func determinesProvisioningEligibilityFromRestoreImages() async throws {
        let images = Self.provisioningImages
        let supported = try await VMRestoreImageInfo.load(images[0])
        let manual = try await VMRestoreImageInfo.load(images[1])
        #expect(supported.offersGuestAccount)
        #expect(manual.offersGuestAccount == false)
        let bounds = manual.resourceBounds
        try bounds.validate(cpu: bounds.cpuCount.lowerBound, memory: bounds.memoryGiB.lowerBound)
        #expect(throws: AgentVMError.self) {
            try bounds.validate(cpu: bounds.cpuCount.lowerBound - 1, memory: bounds.memoryGiB.lowerBound)
        }
    }

    private func verifyGuestAccount(from seed: AssistedRestoreCheckpoint, remoteLogin: Bool) async throws {
        let progress = RestoreProofProgress()
        let setting = remoteLogin ? "On" : "Off"
        progress.title = "Preparing guest account proof…"
        progress.detail = "This copy requests Remote Login \(setting)."
        progress.show()
        defer { progress.close() }
        let account = VMGuestAccount(fullName: "AgentVM Proof", username: "agentvmproof", remoteLogin: remoteLogin)
        let (store, leases) = try await seed.workingCopy(
            for: remoteLogin ? .remoteLogin : .account, guestAccount: account)
        defer { for lock in leases.reversed() { lock.release() } }
        let reservation = try store.reservation()
        let checkpoint = try #require(reservation)
        let prepared = try store.preparedVM(matching: checkpoint)
        let record = try #require(prepared)
        try #require(record.guestAccount == account)
        let runtime = VMRuntime(library: store.library, record: record)
        let manager = proofManagerWindow(library: store.library)
        defer {
            manager.close()
            manager.contentViewController = nil
        }
        progress.title = "Guest account proof · Remote Login \(setting)"
        if try runtime.needsGuestAccount() {
            progress.detail =
                "In AgentVM Proof Manager, choose Finish Guest Setup and enter a password you’ll use in the guest."
        } else {
            progress.detail =
                "In AgentVM Proof Manager, start the saved copy and sign in with the password from the earlier run."
        }
        let startupDeadline = ContinuousClock.now + .seconds(300)
        progress.shutdownDeadline = startupDeadline
        while runtime.status() == nil, ContinuousClock.now < startupDeadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        let boot = try #require(runtime.status(), "The proof VM did not start. Its working copy was kept.")
        try #require(boot.startupWarning == nil)
        try #require(runtime.needsGuestAccount() == false)
        progress.detail =
            "Sign in as agentvmproof and check System Settings → General → Sharing. "
            + "Confirm Remote Login is \(setting), then choose Apple menu → Shut Down in the guest."
        let shutdownDeadline = ContinuousClock.now + .seconds(300)
        progress.shutdownDeadline = shutdownDeadline
        while VMFileLock.isHeld(at: runtime.lock), ContinuousClock.now < shutdownDeadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock), "The proof VM is still running. Its working copy was kept.")
        try #require(runtime.hasCleanShutdown())
        try store.removeVerifiedLibrary(matching: checkpoint)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "base", "Run through the AgentVM Base Proof scheme."))
    func savesBaseAndBootsPersistentClone() async throws {
        try await verifyBaseWorkflow(testRun: false)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "test-run", "Run through the AgentVM Test Run Proof scheme."))
    func verifiesTheSavedBaseAndRemovesItsTestVM() async throws {
        try await verifyBaseWorkflow(testRun: true)
    }

    private func verifyBaseWorkflow(testRun: Bool) async throws {
        let progress = RestoreProofProgress()
        progress.title = "Preparing the proof copy…"
        progress.detail = "The VM saved by AgentVM Prepare Proof will stay stopped."
        progress.show()
        defer { progress.close() }
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (store, seedLeases) = try await seed.workingCopy(for: testRun ? .testRun : .base)
        defer { for lock in seedLeases.reversed() { lock.release() } }
        let reservation = try store.reservation()
        var checkpoint = try #require(reservation, "Run AgentVM Prepare Proof first.")
        let library = store.library
        let bases = VMBaseStore(library: library)
        var proof = checkpoint.baseProof ?? .init(runID: UUID())
        checkpoint.baseProof = proof
        try store.save(checkpoint)
        let revisions = try bases.revisions()
        let savedBase = revisions.first
        try #require(revisions.count <= 1)
        if let savedBase {
            try #require(savedBase.name == proof.baseName && savedBase.sourceVMID == checkpoint.vmID)
        }
        let existingClone = try library.records().first { $0.id != checkpoint.vmID && $0.temporaryTest != true }
        if let existingClone {
            let existingBase = try #require(savedBase)
            try #require(existingClone.name == proof.cloneName && existingClone.baseRevisionID == existingBase.id)
        }
        let testStore = VMBaseTestStore(library: library)
        let reservedTest = testRun ? try savedBase.flatMap { try testStore.journal($0.id) } : nil
        let testVM = try reservedTest.flatMap { try testStore.runtime(for: $0) }
        let prepared = try store.preparedVM(matching: checkpoint, cloneID: existingClone?.id ?? testVM?.record.id)
        let source = try #require(prepared)
        let identity = try #require(checkpoint.machineIdentifier)
        if let expected = proof.baseID { try #require(savedBase?.id == expected) }
        if let expected = proof.cloneID { try #require(existingClone?.id == expected) }
        let manager = proofManagerWindow(library: library)
        defer {
            manager.close()
            manager.contentViewController = nil
        }
        let original = VMRuntime(library: library, record: source)
        if let sourceFiles = proof.sourceFiles {
            try #require(original.hasCleanShutdown())
            try #require(proofFileStamps(in: original.directory) == sourceFiles)
        } else {
            try #require(savedBase == nil)
            let task =
                testRun
                ? "Choose Apple menu → Shut Down once AgentVM-Guest has connected."
                : "In the source VM, create a folder named “Base proof marker” on the Desktop. "
                    + "Then choose Apple menu → Shut Down in the guest."
            try await runBaseProofBoot(original, progress: progress, source: true, guestTask: task)
            proof.sourceFiles = try proofFileStamps(in: original.directory)
            checkpoint.baseProof = proof
            try store.save(checkpoint)
        }
        let base: VMBaseRevision
        if let savedBase {
            base = savedBase
        } else {
            progress.title = "Saving the base…"
            progress.detail = "AgentVM is copying the stopped source."
            let baseName = proof.baseName
            base = try await Task.detached {
                try bases.save(source: source, name: baseName)
            }.value
        }
        try #require(original.hasCleanShutdown())
        try #require(proofFileStamps(in: original.directory) == proof.sourceFiles)
        let baseDirectory = bases.directory(base.id)
        let baseFiles = try proofFileStamps(in: baseDirectory)
        if let storedBaseFiles = proof.baseFiles { try #require(baseFiles == storedBaseFiles) }
        proof.baseID = base.id
        proof.baseFiles = baseFiles
        checkpoint.baseProof = proof
        try store.save(checkpoint)
        if testRun {
            try #require(existingClone == nil)
            let update: (VMBaseTest.Phase) -> Void = {
                progress.title = $0.title
                progress.detail = "Checking the saved base with a disposable VM."
            }
            switch reservedTest?.phase {
            case .passed:
                break
            case .preparing, .failed:
                try await testStore.discard(base.id, expectedRunID: reservedTest?.vmID)
                try await testStore.run(base, onPhase: update)
            case .starting, .connecting, .stopping, .needsGuest, .retiring:
                do {
                    try await testStore.checkAgain(base.id, onPhase: update)
                } catch {
                    let current = try? testStore.journal(base.id)
                    if current?.vmID == reservedTest?.vmID, current?.phase != .retiring {
                        try? await testStore.discard(base.id, expectedRunID: current?.vmID)
                    }
                    throw error
                }
            case nil:
                try await testStore.run(base, onPhase: update)
            }
            let testLease = try testStore.lockOperation(base.id)
            defer { testLease.release() }
            try #require(testStore.journal(base.id)?.phase == .passed)
            try #require(library.records() == [source])
            try #require(proofFileStamps(in: original.directory) == proof.sourceFiles)
            try #require(proofFileStamps(in: baseDirectory) == proof.baseFiles)
            try store.removeVerifiedLibrary(matching: checkpoint, base: base)
            return
        }
        let clone: VMRecord
        if let existingClone {
            clone = existingClone
        } else {
            progress.title = "Creating the clone…"
            progress.detail = "AgentVM is preparing a private disk for the saved base."
            var options = VMCloneOptions(base: base)
            options.name = proof.cloneName
            clone = try await VMCloneStore(library: library).createVM(from: base, options: options)
        }
        let runtime = VMRuntime(library: library, record: clone)
        if proof.originalOverlay == nil {
            try #require(!FileManager.default.fileExists(atPath: runtime.guestSetupReceipt.path))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock) && runtime.status() == nil)
        try #require(clone.baseRevisionID == base.id && clone.networkOnStart == false)
        try #require(clone.cpuCount == base.cpuCount && clone.memoryGiB == base.memoryGiB)
        try #require(clone.diskGiB == base.diskGiB)
        try #require(store.machineIdentifier(of: clone.id) != identity)
        let sourceMAC = try Data(contentsOf: original.directory.appending(path: "mac-address"))
        let cloneMAC = try Data(contentsOf: runtime.directory.appending(path: "mac-address"))
        try #require(sourceMAC != cloneMAC)
        let overlayURL = runtime.directory.appending(path: "disk.asif")
        try verifyProofOverlay(at: overlayURL, base: baseDirectory.appending(path: "disk.asif"))
        let resumed = proof.originalOverlay != nil
        let initialOverlay = try proof.originalOverlay ?? VMFileIdentity(of: overlayURL)
        proof.cloneID = clone.id
        proof.originalOverlay = initialOverlay
        checkpoint.baseProof = proof
        try store.save(checkpoint)
        let instruction =
            resumed
            ? "In the clone, confirm the Desktop has “Base proof marker” or “Clone only” from the earlier run. "
                + "If needed rename it to “Clone only”, then shut down from the Apple menu."
            : "In the clone, confirm the Desktop has “Base proof marker”, rename it to “Clone only”, "
                + "and shut down from the Apple menu."
        try await runBaseProofBoot(runtime, progress: progress, source: false, guestTask: instruction)
        try #require(original.hasCleanShutdown())
        try #require(store.machineIdentifier(of: source.id) == identity)
        try #require(proofFileStamps(in: original.directory) == proof.sourceFiles)
        try #require(proofFileStamps(in: baseDirectory) == proof.baseFiles)
        try #require(VMFileIdentity(of: overlayURL) != initialOverlay)
        try store.removeVerifiedLibrary(matching: checkpoint, base: base, clone: clone)
    }

    private func runBaseProofBoot(
        _ runtime: VMRuntime, progress: RestoreProofProgress, source: Bool, guestTask: String
    ) async throws {
        progress.title = source ? "Starting the source VM…" : "Starting the persistent clone…"
        progress.detail = "Wait for the guest console to open."
        let id = UUID()
        let provisioning =
            source
            ? VMGuestProvisioning(
                password: UUID().uuidString + "aA7!",
                proofAccount: VMGuestAccount(fullName: "AgentVM Proof", username: "agentvmproof"))
            : nil
        let child = try runtime.spawn(
            bootID: id, showConsole: true, offline: source ? true : nil, provisioning: provisioning)
        try await runProofVM(
            runtime, process: child, id: id, number: source ? 1 : 2, progress: progress,
            guestApp: true, guestTask: guestTask)
    }

    private func proofFileStamps(in directory: URL) throws -> [VMFileIdentity] {
        try ["disk.asif", "auxiliary", "hardware"].map { try VMFileIdentity(of: directory.appending(path: $0)) }
    }

    private func verifyProofOverlay(at overlayURL: URL, base baseURL: URL) throws {
        _ = try VMCloneStore.openStack(at: overlayURL, baseDisk: baseURL)
    }

    private func verifyPreparedVM(guestApp: Bool) async throws {
        let progress = RestoreProofProgress()
        progress.title = "Preparing the proof copy…"
        progress.detail = "The VM saved by AgentVM Prepare Proof will stay stopped."
        progress.show()
        defer { progress.close() }
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (store, seedLeases) = try await seed.workingCopy(for: guestApp ? .guest : .setup)
        defer { for lock in seedLeases.reversed() { lock.release() } }
        guard let prepared = try store.reservation(), let identity = prepared.machineIdentifier,
            let restored = try store.preparedVM(matching: prepared)
        else {
            throw AgentVMError("Run preparesVMForAssistedRestart in the AgentVM Prepare Proof scheme first.")
        }
        let library = store.library
        let manager = guestApp ? proofManagerWindow(library: library) : nil
        defer {
            manager?.close()
            manager?.contentViewController = nil
        }
        var runner: Process?
        let runtime = VMRuntime(library: library, record: restored)
        if guestApp, FileManager.default.fileExists(atPath: runtime.guestSetupReceipt.path) {
            print("Resuming a guest app proof. This run verifies reconnection with the previously installed app.")
        }
        defer {
            if runner?.isRunning == true || VMFileLock.isHeld(at: runtime.lock) {
                Issue.record("The proof runner still owns data at \(library.root.path).")
            }
        }
        for bootNumber in 1...2 {
            progress.title = "Starting boot \(bootNumber) of 2…"
            progress.detail = "Wait for the guest console to open."
            progress.restoreFraction = nil
            progress.shutdownDeadline = nil
            let id = UUID()
            let child = try runtime.spawn(bootID: id, showConsole: true, offline: true)
            runner = child
            do {
                try await runProofVM(
                    runtime, process: child, id: id, number: bootNumber, progress: progress, guestApp: guestApp)
            } catch {
                progress.title = "Boot \(bootNumber) proof failed"
                progress.detail = error.localizedDescription
                progress.shutdownDeadline = nil
                let auxiliary = describeAuxiliaryStorage(at: runtime.directory.appending(path: "auxiliary"))
                throw AgentVMError(
                    "Restored VM boot \(bootNumber), pid \(child.processIdentifier): \(error.localizedDescription) "
                        + auxiliary)
            }
        }
        try #require(store.machineIdentifier(of: restored.id) == identity)
        try store.removeVerifiedLibrary(matching: prepared)
    }

    private func proofManagerWindow(library: VMLibrary, model: ManagerModel? = nil) -> NSWindow {
        let content = ManagerView(model: model ?? ManagerModel(library: library)).frame(minWidth: 580, minHeight: 380)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = "AgentVM Proof Manager"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 700, height: 450))
        if let screen = window.screen ?? NSScreen.main {
            let frame = screen.visibleFrame
            window.setFrameTopLeftPoint(NSPoint(x: frame.minX + 24, y: frame.maxY - 220))
        }
        window.orderBack(nil)
        return window
    }

    private func restore(
        _ attempt: VMCreationAttempt, in library: VMLibrary, with progress: RestoreProofProgress
    ) async throws -> VMRecord {
        let operation = VMRestore(library: library)
        let observe = Task {
            while !Task.isCancelled {
                if let fraction = operation.progress {
                    progress.title = "Restoring macOS…"
                    progress.restoreFraction = fraction
                }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
            }
        }
        defer { observe.cancel() }
        return try await operation.run(attempt)
    }

    private func describeAuxiliaryStorage(at file: URL) -> String {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return "Auxiliary storage stat errno: \(errno)." }
        let descriptor = open(file.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return "Auxiliary storage open errno: \(errno)." }
        defer { close(descriptor) }
        let contention = flock(descriptor, LOCK_EX | LOCK_NB) == 0 ? 0 : errno
        return "Auxiliary inode \(info.st_ino), size \(info.st_size), flock errno \(contention) after runner exit."
    }

    private func runProofVM(
        _ runtime: VMRuntime, process: Process, id: UUID, number: Int, progress: RestoreProofProgress,
        guestApp: Bool, guestTask: String? = nil
    ) async throws {
        do {
            let boot = try await runtime.waitForBoot(process, id: id)
            try #require(!boot.networkConnected)
            progress.title = "Boot \(number) of 2"
            if guestApp {
                try await waitForGuest(runtime, id: id, process: process, number: number, progress: progress)
                let standardTask =
                    "Check AgentVM-Guest and Network in AgentVM Proof Manager. "
                    + "Then choose Apple menu → Shut Down in the guest."
                progress.detail = guestTask ?? standardTask
            } else {
                progress.detail =
                    "When macOS Setup Assistant appears, click inside the guest, press Command-Q, and choose Shut Down."
            }
            let deadline = ContinuousClock.now + .seconds(300)
            progress.shutdownDeadline = deadline
            try await waitForExit(process, until: deadline) {
                if let status = runtime.status(), status.id == id {
                    try #require(!status.networkConnected, "Keep guest networking disconnected throughout the proof.")
                }
            }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                let log = try String(contentsOf: runtime.logFile, encoding: .utf8)
                throw AgentVMError("The proof runner exited unsuccessfully. \(log)")
            }
        } catch {
            // Setup Assistant may need confirmation. Stop only the child this fixture created.
            if process.isRunning { process.terminate() }
            try await waitForExit(process, seconds: 5)
            throw error
        }
        guard !VMFileLock.isHeld(at: runtime.lock), runtime.status() == nil else {
            throw AgentVMError("The disposable VM runner still owns the disk at \(runtime.directory.path).")
        }
        try #require(runtime.hasCleanShutdown(), "The VM runner did not record a clean guest shutdown.")
        progress.title = "Clean shutdown detected"
        progress.detail = number == 1 ? "Starting the same VM again." : "Both boots shut down cleanly."
        progress.shutdownDeadline = nil
    }

    private func waitForGuest(
        _ runtime: VMRuntime, id: UUID, process: Process, number: Int, progress: RestoreProofProgress
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(300)
        progress.shutdownDeadline = deadline
        progress.detail =
            number == 1
            ? "Once Finder opens, go to My Shared Files → AgentVM Setup → AgentVM-Guest. "
                + "Select Open at login, then choose Install & Connect."
            : "Sign in to the same guest account. Wait for AgentVM-Guest to connect with the VM network disconnected."
        while process.isRunning, ContinuousClock.now < deadline {
            if let status = runtime.status(), status.id == id {
                try #require(!status.networkConnected, "This proof requires the guest IP network to stay disconnected.")
                if status.guestIsConnected() {
                    try #require(status.guestSetupCompleted == true)
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("AgentVM-Guest did not connect on boot \(number).")
    }

    private func waitForExit(_ process: Process, seconds: Int) async throws {
        try await waitForExit(process, until: .now + .seconds(seconds))
    }

    private func waitForExit(
        _ process: Process, until deadline: ContinuousClock.Instant, check: () throws -> Void = {}
    ) async throws {
        while process.isRunning, ContinuousClock.now < deadline {
            try check()
            try await Task.sleep(for: .milliseconds(150))
        }
        guard !process.isRunning else { throw AgentVMError("The disposable process did not exit.") }
    }

    nonisolated private static var assistedAction: String? {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"]
    }

    nonisolated private static var proofImage: URL? {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["AGENTVM_PROOF_IPSW"] {
            return FileManager.default.isReadableFile(atPath: path) ? URL(filePath: path) : nil
        }
        let library = VMLibrary.configured(environment: environment)
        let cached = library.root.appending(path: "installers/macOS-26C62.ipsw")
        return [cached, provisioningImages[0]].first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    nonisolated private static var provisioningImages: [URL] {
        let file = URL(filePath: #filePath)
        let reference = (0..<5).reduce(file) { parent, _ in parent.deletingLastPathComponent() }
        let installers = reference.appending(path: "agentvm/.agentvm/installers")
        return ["UniversalMac_27.3_26C62_Restore.ipsw", "UniversalMac_26.6.2_25G83_Restore.ipsw"].map {
            installers.appending(path: $0)
        }
    }

    nonisolated private static var hasProvisioningImages: Bool {
        provisioningImages.allSatisfy { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    private func stage(_ attempt: VMCreationAttempt, in library: VMLibrary) throws -> URL {
        let url = library.attemptDirectory(attempt.id).appending(path: "partial")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func record(_ attempt: VMCreationAttempt, name: String) -> VMRecord {
        VMRecord(id: attempt.id, name: name, release: "27.3", build: "proof", diskGiB: 160, cpuCount: 4, memoryGiB: 8)
    }

    private func withLibrary(_ body: (VMLibrary) throws -> Void) throws {
        let library = try disposableLibrary()
        defer { removeFixture(library) }
        try body(library)
    }

    private func disposableLibrary() throws -> VMLibrary {
        let directory = URL(filePath: "/tmp").resolvingSymlinksInPath().appending(path: "avm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try Data(directory.lastPathComponent.utf8).write(to: directory.appending(path: ".proof-owner"))
        return VMLibrary(root: directory)
    }

    private func removeFixture(_ library: VMLibrary) {
        do {
            let root = library.root
            let marker = try String(contentsOf: root.appending(path: ".proof-owner"), encoding: .utf8)
            guard marker == root.lastPathComponent else { throw AgentVMError("Disposable library ownership changed.") }
            try FileManager.default.removeItem(at: root)
        } catch {
            Issue.record("Could not clean up the disposable proof library: \(error)")
        }
    }
}
