import Darwin
import Foundation

struct VMBaseTest: Codable, Equatable {
    enum Phase: String, Codable {
        case preparing, starting, connecting, stopping, needsGuest, failed, retiring, passed

        var title: String {
            switch self {
            case .preparing: "Preparing test VM…"
            case .starting: "Starting macOS…"
            case .connecting: "Waiting for AgentVM-Guest…"
            case .stopping: "Waiting for the test VM to shut down…"
            case .needsGuest: "AgentVM-Guest didn’t connect"
            case .failed: "Test didn’t finish"
            case .retiring: "Removing the test VM…"
            case .passed: "Test passed"
            }
        }
    }

    struct Directory: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        static func identity(at url: URL) throws -> Self? {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                if errno == ENOENT { return nil }
                throw AgentVMError("Could not inspect the test VM directory.")
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                throw AgentVMError("The test VM directory does not belong to this library.")
            }
            return Self(device: info.st_dev, inode: info.st_ino)
        }
    }

    let baseID: UUID
    let vmID: UUID
    let bootID: UUID
    var phase: Phase = .preparing
    var directory: Directory?
    var message: String?
    var passedBeforeRetirement: Bool?
    var completedAt: Date?
    var guestDetails: GuestDetails?

    func stoppedCleanly(in runtime: VMRuntime) -> Bool {
        phase == .stopping && runtime.record.id == vmID && runtime.record.baseRevisionID == baseID
            && !VMFileLock.isHeld(at: runtime.lock) && runtime.hasCleanShutdown(bootID: bootID)
    }
}

extension VMBaseTest {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        baseID = try values.decode(UUID.self, forKey: .baseID)
        vmID = try values.decode(UUID.self, forKey: .vmID)
        bootID = try values.decode(UUID.self, forKey: .bootID)
        phase = try values.decode(Phase.self, forKey: .phase)
        directory = try values.decodeIfPresent(Directory.self, forKey: .directory)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        passedBeforeRetirement = try values.decodeIfPresent(Bool.self, forKey: .passedBeforeRetirement)
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
        if let report = try? values.decode(GuestDetails.self, forKey: .guestDetails), report.isValid {
            guestDetails = report
        }
    }
}

struct VMBaseTestStore: Sendable {
    let library: VMLibrary
    var guestTimeout: Duration = .seconds(90)
    var shutdownTimeout: Duration = .seconds(60)
    var shutdownConsoleGrace: Duration = .seconds(5)

    private var tests: URL { library.root.appending(path: "base-tests", directoryHint: .isDirectory) }

    private func journalURL(_ baseID: UUID) -> URL {
        tests.appending(path: "\(baseID.uuidString).json")
    }

    private func operationURL(_ baseID: UUID) -> URL {
        tests.appending(path: "\(baseID.uuidString).lock")
    }

    private func stageURL(_ run: VMBaseTest) -> URL {
        library.root.appending(path: ".cloning-\(run.vmID.uuidString)", directoryHint: .isDirectory)
    }

    private func retiredURL(_ run: VMBaseTest) -> URL {
        tests.appending(path: ".retired-\(run.vmID.uuidString)", directoryHint: .isDirectory)
    }

    func isBusy(_ baseID: UUID) -> Bool {
        VMFileLock.isHeld(at: operationURL(baseID))
    }

    func authorizeBoot(of record: VMRecord, bootID: UUID) throws {
        guard let baseID = record.baseRevisionID, isBusy(baseID), let test = try journal(baseID),
            test.vmID == record.id, test.bootID == bootID, test.phase == .starting,
            try runtime(for: test)?.record == record
        else {
            throw AgentVMError("This boot is not reserved by an active base test.")
        }
    }

    func journal(_ baseID: UUID) throws -> VMBaseTest? {
        guard try VMBaseTest.Directory.identity(at: tests) != nil else { return nil }
        let file = journalURL(baseID)
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor == -1, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw AgentVMError("Could not open the base test record.") }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            0 < info.st_size, info.st_size <= 16_384,
            let data = try input.read(upToCount: 16_385), data.count <= 16_384,
            let run = try? JSONDecoder().decode(VMBaseTest.self, from: data), run.baseID == baseID
        else {
            throw AgentVMError("The base test record is invalid.")
        }
        return run
    }

    func runtime(for run: VMBaseTest) throws -> VMRuntime? {
        let folder = library.instance(run.vmID)
        guard let identity = try VMBaseTest.Directory.identity(at: folder) else { return nil }
        guard identity == run.directory else { throw AgentVMError("The test VM directory changed.") }
        try library.requireOwnedDirectory(folder.deletingLastPathComponent())
        let metadata = folder.appending(path: "vm.json")
        let record: VMRecord
        do {
            _ = try VMFileIdentity(of: metadata)
            record = try library.read(VMRecord.self, from: metadata)
        } catch {
            if try VMBaseTest.Directory.identity(at: folder) == nil { return nil }
            throw error
        }
        guard record.id == run.vmID, record.temporaryTest == true, record.baseRevisionID == run.baseID else {
            throw AgentVMError("The saved VM is not the temporary VM for this test.")
        }
        return VMRuntime(library: library, record: record)
    }

    @MainActor
    func run(_ base: VMBaseRevision, onPhase: (VMBaseTest.Phase) -> Void = { _ in }) async throws {
        let lease = try lockOperation(base.id)
        defer { lease.release() }
        guard try VMBaseStore(library: library).currentRevisions().contains(base) else {
            throw AgentVMError("Select the current base revision before starting a Test Run.")
        }
        if let reason = base.testRunIneligibility { throw AgentVMError(reason) }
        if let previous = try journal(base.id), previous.phase != .passed {
            throw AgentVMError("Finish or discard the previous test before starting another.")
        }
        var test = VMBaseTest(baseID: base.id, vmID: UUID(), bootID: UUID())
        try advance(&test, to: .preparing, onPhase: onPhase)
        do {
            _ = try await VMCloneStore(library: library).createVM(
                from: base, options: VMCloneOptions(base: base), testRunID: test.vmID
            ) { location in
                test.directory = try VMBaseTest.Directory.identity(at: location)
                try save(test)
            }
            guard let runtime = try runtime(for: test) else {
                throw AgentVMError("The test VM disappeared before startup.")
            }
            try advance(&test, to: .starting, onPhase: onPhase)
            let boot = try await runtime.start(showConsole: false, offline: true, bootID: test.bootID)
            try validate(boot, for: test)
            try await checkGuest(&test, runtime: runtime, onPhase: onPhase)
        } catch {
            reportFailure(error, for: &test)
            throw error
        }
    }

    @MainActor
    func checkAgain(_ baseID: UUID, onPhase: (VMBaseTest.Phase) -> Void = { _ in }) async throws {
        let lease = try lockOperation(baseID)
        defer { lease.release() }
        guard var test = try journal(baseID) else { throw AgentVMError("There is no test to check.") }
        do {
            switch test.phase {
            case .starting:
                guard let runtime = try runtime(for: test) else { throw AgentVMError("The test VM is missing.") }
                try await waitForReservedBoot(test, runtime: runtime)
                try await checkGuest(&test, runtime: runtime, onPhase: onPhase)
            case .needsGuest, .connecting:
                guard let runtime = try runtime(for: test) else { throw AgentVMError("The test VM is missing.") }
                try await checkGuest(&test, runtime: runtime, onPhase: onPhase)
            case .stopping:
                guard let runtime = try runtime(for: test) else { throw AgentVMError("The test VM is missing.") }
                if let boot = runtime.status() {
                    try validate(boot, for: test)
                    try requestShutdown(runtime, boot: boot)
                }
                try await waitForShutdown(&test, runtime: runtime, onPhase: onPhase)
            case .retiring:
                try await remove(&test, onPhase: onPhase)
            default:
                throw AgentVMError("This test cannot be checked again. Discard it to start a new test.")
            }
        } catch {
            reportFailure(error, for: &test)
            throw error
        }
    }

    func request(_ request: VMRuntime.Request, for baseID: UUID) throws {
        let lease = try lockOperation(baseID)
        defer { lease.release() }
        guard let test = try journal(baseID) else {
            throw AgentVMError("The test VM is no longer running.")
        }
        try requestLive(request, for: test)
    }

    func openConsole(for expected: VMBaseTest) throws {
        guard let current = try journal(expected.baseID),
            current.vmID == expected.vmID, current.bootID == expected.bootID
        else { throw AgentVMError("This test run has ended.") }
        try requestLive(.console, for: current)
    }

    private func requestLive(_ request: VMRuntime.Request, for test: VMBaseTest) throws {
        guard let runtime = try runtime(for: test), let boot = runtime.status() else {
            throw AgentVMError("The test VM is no longer running.")
        }
        try validate(boot, for: test)
        try runtime.request(request, boot: boot)
    }

    @MainActor
    func discard(_ baseID: UUID, expectedRunID: UUID? = nil) async throws {
        let lease = try lockOperation(baseID)
        defer { lease.release() }
        guard var test = try journal(baseID), test.phase != .passed else { return }
        guard expectedRunID == nil || expectedRunID == test.vmID else {
            throw AgentVMError("A different test run now owns this base.")
        }
        if test.phase != .retiring {
            test.passedBeforeRetirement = false
        }
        do {
            try await remove(&test)
        } catch {
            reportFailure(error, for: &test)
            throw error
        }
    }

    func validate(_ boot: VMBoot, for test: VMBaseTest) throws {
        guard boot.id == test.bootID else { throw AgentVMError("This is not the boot that started the test.") }
        guard !boot.networkConnected else { throw AgentVMError("The test VM must stay disconnected from the network.") }
    }

    private func waitForReservedBoot(_ test: VMBaseTest, runtime: VMRuntime) async throws {
        let deadline = ContinuousClock.now + .seconds(55)
        let grace = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let boot = runtime.status() {
                try validate(boot, for: test)
                return
            }
            if ContinuousClock.now >= grace, !VMFileLock.isHeld(at: runtime.lock) { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The test VM hasn’t reported that it started. Check again if it is still starting.")
    }

    @MainActor
    private func checkGuest(
        _ test: inout VMBaseTest, runtime: VMRuntime, onPhase: (VMBaseTest.Phase) -> Void
    ) async throws {
        try advance(&test, to: .connecting, onPhase: onPhase)
        let deadline = ContinuousClock.now + guestTimeout
        while ContinuousClock.now < deadline {
            guard let boot = runtime.status() else {
                if !VMFileLock.isHeld(at: runtime.lock) {
                    throw AgentVMError("The test VM stopped before Guest connected.")
                }
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            try validate(boot, for: test)
            if boot.guestIsConnected() {
                test.guestDetails = boot.guestDetails
                try advance(&test, to: .stopping, onPhase: onPhase)
                try requestShutdown(runtime, boot: boot)
                try await waitForShutdown(&test, runtime: runtime, onPhase: onPhase)
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        try advance(&test, to: .needsGuest, onPhase: onPhase)
        if let boot = runtime.status(), boot.id == test.bootID, !boot.networkConnected {
            try? runtime.request(.console, boot: boot)
        }
        throw AgentVMError("Sign in to macOS and open AgentVM-Guest if it doesn’t open at login.")
    }

    private func requestShutdown(_ runtime: VMRuntime, boot: VMBoot) throws {
        do {
            try runtime.request(.stop, boot: boot)
        } catch {
            if runtime.status() != nil { throw error }
        }
    }

    @MainActor
    private func waitForShutdown(
        _ test: inout VMBaseTest, runtime: VMRuntime, onPhase: (VMBaseTest.Phase) -> Void
    ) async throws {
        let deadline = ContinuousClock.now + shutdownTimeout
        let revealAfter = ContinuousClock.now + shutdownConsoleGrace
        var revealedConsole = false
        while VMFileLock.isHeld(at: runtime.lock), ContinuousClock.now < deadline {
            if let boot = runtime.status() {
                try validate(boot, for: test)
                if !revealedConsole, ContinuousClock.now >= revealAfter {
                    try? runtime.request(.console, boot: boot)
                    revealedConsole = true
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        if VMFileLock.isHeld(at: runtime.lock) {
            if !revealedConsole, let boot = runtime.status(), boot.id == test.bootID, !boot.networkConnected {
                try? runtime.request(.console, boot: boot)
            }
            throw AgentVMError("Open the console and shut down from the guest if macOS asks for confirmation.")
        }
        guard runtime.hasCleanShutdown(bootID: test.bootID) else {
            throw AgentVMError("The test VM did not shut down cleanly.")
        }
        test.passedBeforeRetirement = true
        try await remove(&test, onPhase: onPhase)
    }

    @MainActor
    private func remove(
        _ test: inout VMBaseTest, onPhase: (VMBaseTest.Phase) -> Void = { _ in }
    ) async throws {
        let retired = retiredURL(test)
        try retire(&test, at: retired, onPhase: onPhase)
        let expected = test.directory
        try await Task.detached {
            if let identity = try VMBaseTest.Directory.identity(at: retired) {
                guard identity == expected else { throw AgentVMError("The retired test VM directory changed.") }
                try FileManager.default.removeItem(at: retired)
            }
        }.value
        if test.passedBeforeRetirement == true {
            test.completedAt = Date()
            try advance(&test, to: .passed, onPhase: onPhase)
        } else {
            try FileManager.default.removeItem(at: journalURL(test.baseID))
        }
    }

    private func retire(_ test: inout VMBaseTest, at retired: URL, onPhase: (VMBaseTest.Phase) -> Void) throws {
        let runtime = try runtime(for: test)
        let stage = stageURL(test)
        if runtime != nil, try VMBaseTest.Directory.identity(at: stage) != nil {
            throw AgentVMError("Both a partial and published test VM exist. Cleanup stopped.")
        }
        let original = runtime?.directory ?? stage
        let originalIdentity = try VMBaseTest.Directory.identity(at: original)
        let retiredIdentity = try VMBaseTest.Directory.identity(at: retired)
        if let retiredIdentity {
            guard test.phase == .retiring, originalIdentity == nil, retiredIdentity == test.directory else {
                throw AgentVMError("The previous test retirement could not be verified.")
            }
            return
        }
        guard let originalIdentity else {
            guard test.phase == .retiring || test.passedBeforeRetirement != true else {
                throw AgentVMError("The verified test VM disappeared before it could be removed.")
            }
            try advance(&test, to: .retiring, onPhase: onPhase)
            return
        }
        if runtime == nil, test.directory == nil, test.passedBeforeRetirement != true {
            let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"))
            defer { publish.release() }
            guard try VMBaseTest.Directory.identity(at: stage) == originalIdentity, rmdir(stage.path) == 0 else {
                throw AgentVMError("An unverified partial test VM is still present at \(stage.path).")
            }
            try advance(&test, to: .retiring, onPhase: onPhase)
            return
        }
        guard originalIdentity == test.directory else { throw AgentVMError("The test VM directory changed.") }
        if let runtime {
            let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
            defer { launch.release() }
            let runner = try VMFileLock(at: runtime.lock)
            defer { runner.release() }
            if test.passedBeforeRetirement == true, !runtime.hasCleanShutdown(bootID: test.bootID) {
                throw AgentVMError("The test VM’s clean shutdown could not be verified for removal.")
            }
            try rename(&test, original: original, retired: retired, onPhase: onPhase)
        } else {
            try rename(&test, original: original, retired: retired, onPhase: onPhase)
        }
    }

    private func rename(
        _ test: inout VMBaseTest, original: URL, retired: URL, onPhase: (VMBaseTest.Phase) -> Void
    ) throws {
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"))
        defer { publish.release() }
        guard try VMBaseTest.Directory.identity(at: original) == test.directory else {
            throw AgentVMError("The test VM directory changed.")
        }
        if original == library.instance(test.vmID), try runtime(for: test) == nil {
            throw AgentVMError("The published test VM changed before cleanup.")
        }
        try advance(&test, to: .retiring, onPhase: onPhase)
        guard renamex_np(original.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not retire the test VM: \(String(cString: strerror(errno)))")
        }
    }

    func lockOperation(_ baseID: UUID) throws -> VMFileLock {
        try library.prepare()
        try FileManager.default.createDirectory(
            at: tests, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try library.requireOwnedDirectory(tests)
        return try VMFileLock(at: operationURL(baseID))
    }

    private func advance(
        _ test: inout VMBaseTest, to phase: VMBaseTest.Phase, onPhase: (VMBaseTest.Phase) -> Void
    ) throws {
        test.phase = phase
        test.message = nil
        try save(test)
        onPhase(phase)
    }

    private func reportFailure(_ error: any Error, for test: inout VMBaseTest) {
        if test.phase == .preparing { test.phase = .failed }
        test.message = error.localizedDescription
        do {
            try save(test)
        } catch {
            NSLog("Could not save the base test result: %@", error.localizedDescription)
        }
    }

    private func save(_ test: VMBaseTest) throws {
        try library.write(test, to: journalURL(test.baseID))
    }
}
