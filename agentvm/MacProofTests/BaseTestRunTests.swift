import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct BaseTestRunTests {
    @Test func rejectsTheWrongBootAndRequiresTheMatchingCleanShutdown() async throws {
        try await withFixture { store, test, record in
            let runtime = VMRuntime(library: store.library, record: record)
            let wrongBoot = VMBoot(id: UUID(), networkConnected: false)
            #expect(throws: AgentVMError.self) { try store.validate(wrongBoot, for: test) }
            let online = VMBoot(id: test.bootID, networkConnected: true)
            #expect(throws: AgentVMError.self) { try store.validate(online, for: test) }
            let offline = VMBoot(id: test.bootID, networkConnected: false)
            try store.validate(offline, for: test)
            try runtime.recordCleanShutdown(bootID: UUID())
            #expect(!test.stoppedCleanly(in: runtime))
            await #expect(throws: AgentVMError.self) { try await store.checkAgain(test.baseID) }
            let retained = try store.library.records()
            #expect(retained == [record])
            try runtime.recordCleanShutdown(bootID: test.bootID)
            let late = try #require(try store.journal(test.baseID))
            #expect(late.phase == .stopping && late.message != nil)
            #expect(late.stoppedCleanly(in: runtime))
            let lock = try VMFileLock(at: runtime.lock)
            #expect(!late.stoppedCleanly(in: runtime))
            lock.release()
            let beforeCompletion = Date()
            try await store.checkAgain(test.baseID)
            #expect(try store.library.records().isEmpty)
            let journal = try store.journal(test.baseID)
            let passed = try #require(journal)
            #expect(passed.phase == .passed)
            let timestamp = try #require(passed.completedAt)
            #expect(timestamp >= beforeCompletion && timestamp <= Date())
        }
    }

    @Test func opensOnlyTheDisplayedTestConsoleWhileTheOperationIsLocked() async throws {
        try await withFixture { store, test, record in
            let runtime = VMRuntime(library: store.library, record: record)
            let session = runtime.session(test.bootID)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let sessionLease = try VMFileLock(at: session.appending(path: "session.lock"))
            let operation = try store.lockOperation(test.baseID)
            defer {
                operation.release()
                sessionLease.release()
                runner.release()
            }
            try store.library.write(VMBoot(id: test.bootID, networkConnected: false), to: runtime.statusFile)
            let stale = VMBaseTest(baseID: test.baseID, vmID: test.vmID, bootID: UUID())
            #expect(throws: AgentVMError.self) { try store.openConsole(for: stale) }
            #expect(throws: AgentVMError.self) { try store.request(.stop, for: test.baseID) }
            try store.openConsole(for: test)
            #expect(FileManager.default.fileExists(atPath: session.appending(path: "console").path))
        }
    }

    @Test func excludesSimultaneousRunsAndCleanupOfAnActiveRunner() async throws {
        try await withFixture { store, test, record in
            let library = store.library
            let lease = try VMFileLock(at: testDirectory(library).appending(path: "\(test.baseID.uuidString).lock"))
            await #expect(throws: AgentVMError.self) { try await store.discard(test.baseID) }
            lease.release()
            let runtime = VMRuntime(library: library, record: record)
            let runner = try VMFileLock(at: runtime.lock)
            await #expect(throws: AgentVMError.self) { try await store.discard(test.baseID) }
            runner.release()
            let retained = try library.records()
            #expect(retained == [record])
            try await store.discard(test.baseID)
            #expect(try library.records().isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func resumesAnInterruptedRetirement(alreadyRenamed: Bool) async throws {
        try await withFixture { store, test, record in
            let library = store.library
            var retiring = test
            retiring.phase = .retiring
            retiring.passedBeforeRetirement = false
            try library.write(retiring, to: journal(for: test, in: library))
            let retired = testDirectory(library).appending(path: ".retired-\(test.vmID.uuidString)")
            if alreadyRenamed {
                try FileManager.default.moveItem(at: library.instance(record.id), to: retired)
                try FileManager.default.removeItem(at: retired.appending(path: "vm.json"))
            }
            try await store.discard(test.baseID)
            #expect(!FileManager.default.fileExists(atPath: retired.path))
            #expect(try library.records().isEmpty)
            let journal = try store.journal(test.baseID)
            #expect(journal == nil)
        }
    }

    @Test func refusesToDiscardAnOrdinaryVM() async throws {
        try await withFixture(temporary: false) { store, test, record in
            await #expect(throws: AgentVMError.self) { try await store.discard(test.baseID) }
            let retained = try store.library.records()
            #expect(retained == [record])
        }
    }

    @Test func cancellationWhileWaitingForStartupKeepsTheReservation() async throws {
        try await withFixture { store, test, record in
            var starting = test
            starting.phase = .starting
            try store.library.write(starting, to: journal(for: test, in: store.library))
            #expect(throws: AgentVMError.self) { try store.authorizeBoot(of: record, bootID: test.bootID) }
            let lease = try store.lockOperation(test.baseID)
            try store.authorizeBoot(of: record, bootID: test.bootID)
            #expect(throws: AgentVMError.self) { try store.authorizeBoot(of: record, bootID: UUID()) }
            lease.release()
            let task = Task { try await store.checkAgain(test.baseID) }
            task.cancel()
            _ = await task.result
            let saved = try store.journal(test.baseID)
            #expect(saved?.phase == .starting)
            #expect(saved?.bootID == test.bootID)
        }
    }

    @Test(arguments: [false, true])
    func savesOptionalDetailsBeforeRevealingTheConsoleForShutdown(hasDetails: Bool) async throws {
        try await withFixture { originalStore, test, record in
            var store = originalStore
            store.guestTimeout = .seconds(2)
            store.shutdownConsoleGrace = .milliseconds(10)
            store.shutdownTimeout = .seconds(2)
            let runtime = VMRuntime(library: store.library, record: record)
            let session = runtime.session(test.bootID)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let sessionLease = try VMFileLock(at: session.appending(path: "session.lock"))
            defer {
                sessionLease.release()
                runner.release()
            }
            var connecting = test
            connecting.phase = .connecting
            try store.library.write(connecting, to: journal(for: test, in: store.library))
            let details =
                hasDetails
                ? GuestDetails(
                    macOSVersion: "27.3.0", macOSBuild: "26C62", availableBytes: 100_000,
                    xcode: .notDetected, commandLineTools: .detected, homebrew: .unavailable) : nil
            let boot = VMBoot(
                id: test.bootID, networkConnected: false, lastGuestContact: ProcessInfo.processInfo.systemUptime,
                guestDetails: details)
            try store.library.write(boot, to: runtime.statusFile)
            let operation = Task { try await store.checkAgain(test.baseID) }
            defer { operation.cancel() }
            let console = session.appending(path: VMRuntime.Request.console.rawValue)
            let deadline = ContinuousClock.now + .seconds(1)
            while !FileManager.default.fileExists(atPath: console.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(FileManager.default.fileExists(atPath: console.path))
            let stopping = try store.journal(test.baseID)
            #expect(stopping?.phase == .stopping)
            #expect(stopping?.guestDetails == details)
            try runtime.recordCleanShutdown(bootID: test.bootID)
            sessionLease.release()
            runner.release()
            try await operation.value
            let passed = try store.journal(test.baseID)
            #expect(passed?.phase == .passed)
            #expect(passed?.guestDetails == details)
        }
    }

    @Test func malformedOptionalDetailsDoNotPreventJournalRecovery() async throws {
        try await withFixture { store, test, _ in
            let path = journal(for: test, in: store.library)
            let encoded = try Data(contentsOf: path)
            var values = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            values["guestDetails"] = "invalid"
            try JSONSerialization.data(withJSONObject: values).write(to: path, options: .atomic)
            #expect(try store.journal(test.baseID) == test)
        }
    }

    @Test(arguments: [false, true])
    func removesOnlyAnEmptyStageWithoutARecordedInode(hasContents: Bool) async throws {
        try await withFixture { store, test, record in
            let library = store.library
            try FileManager.default.removeItem(at: library.instance(record.id))
            let stage = library.root.appending(path: ".cloning-\(test.vmID.uuidString)")
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
            var interrupted = test
            interrupted.phase = .preparing
            interrupted.directory = nil
            try library.write(interrupted, to: journal(for: test, in: library))
            if hasContents {
                let marker = stage.appending(path: "data")
                try Data("unknown".utf8).write(to: marker)
                await #expect(throws: AgentVMError.self) { try await store.discard(test.baseID) }
                #expect(FileManager.default.fileExists(atPath: marker.path))
            } else {
                try await store.discard(test.baseID)
                #expect(!FileManager.default.fileExists(atPath: stage.path))
            }
        }
    }

    private func withFixture(
        temporary: Bool = true, body: (VMBaseTestStore, VMBaseTest, VMRecord) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "avm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        try FileManager.default.createDirectory(at: testDirectory(library), withIntermediateDirectories: false)
        let id = UUID()
        let baseID = UUID()
        let stage = root.appending(path: "fixture")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        for file in ["identity", "hardware", "auxiliary", "disk.asif"] {
            try Data(file.utf8).write(to: stage.appending(path: file))
        }
        let record = try library.publish(
            VMRecord(
                id: id, name: "Test VM", release: "27.3", build: "proof", diskGiB: 1, cpuCount: 4, memoryGiB: 8,
                baseRevisionID: baseID, networkOnStart: false, temporaryTest: temporary ? true : nil),
            from: stage)
        let test = try VMBaseTest(
            baseID: baseID, vmID: id, bootID: UUID(), phase: .stopping,
            directory: VMBaseTest.Directory.identity(at: library.instance(id)))
        try library.write(test, to: journal(for: test, in: library))
        try await body(VMBaseTestStore(library: library), test, record)
    }

    private func testDirectory(_ library: VMLibrary) -> URL {
        library.root.appending(path: "base-tests", directoryHint: .isDirectory)
    }

    private func journal(for test: VMBaseTest, in library: VMLibrary) -> URL {
        testDirectory(library).appending(path: "\(test.baseID.uuidString).json")
    }
}
