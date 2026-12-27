import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct VMLibraryTrashTests {
    @Test(arguments: [false, true])
    func detectsSharesContainingTheActiveLibrary(readOnly: Bool) throws {
        try withFixture { library, _, _, source in
            let parent = library.root.deletingLastPathComponent()
            let alias = library.root.appending(path: "alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: library.root)
            let sibling = parent.appending(path: library.root.lastPathComponent + "-project")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: sibling) }
            for url in [library.root, parent, alias, URL(filePath: "/")] {
                let share = try VMSharedFolder(directory: url, name: "Proof", readOnly: readOnly || url.path == "/")
                #expect(share.containsLibrary(library))
            }
            for url in [sibling, library.instance(source.id)] {
                let share = try VMSharedFolder(directory: url, readOnly: readOnly)
                #expect(!share.containsLibrary(library))
            }
        }
    }

    @Test(arguments: ["private-setup.lock", "launch.lock", "runner.lock"])
    func refusesToTrashABusyVMWithoutABootStatus(lock: String) throws {
        try withFixture { library, trash, base, source in
            let runtime = VMRuntime(library: library, record: source)
            let held = try VMFileLock(at: runtime.directory.appending(path: lock))
            defer { held.release() }
            #expect(throws: AgentVMError.self) { try move(.vm(source), with: trash) }
            #expect(try library.records() == [source])
            #expect(try VMBaseStore(library: library).revision(base.id) == base)
        }
    }

    @Test func protectsPinnedBasesButAllowsTheirOriginalVMToBeTrashed() throws {
        try withFixture { library, trash, base, source in
            let clone = try publishVM("Dependent clone", base: base.id, in: library)
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            try move(.vm(source), with: trash)
            #expect(try library.records() == [clone])
            #expect(try VMBaseStore(library: library).revision(base.id) == base)
            try move(.vm(clone), with: trash)
            try move(.base(base), with: trash)
            #expect(try library.records().isEmpty)
            #expect(try VMBaseStore(library: library).revisions().isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func keepsAVMWhenAnotherVMUsesItsFolder(shareChild: Bool) throws {
        try withFixture { library, trash, _, source in
            let candidate = try trash.candidate(for: .vm(source))
            let directory = library.instance(source.id)
            try VMHardware.newIdentity().write(to: directory)
            let shared = shareChild ? directory.appending(path: "Project") : directory
            if shareChild { try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false) }
            let alias = library.root.appending(path: "Share alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: shared)
            let other = try publishVM("Other VM", base: nil, in: library)
            let share = try VMSharedFolder(directory: alias, name: "Project Files")
            try VMRuntime(library: library, record: other).updateSharedFolders([share], replacing: [])

            let report = trash.moveAndForget(candidate) { _ in
                Issue.record("Credentials were forgotten for a VM that could not be moved.")
            }
            #expect(report.moveFailure?.contains("“Other VM” shares “Project Files”") == true)
            #expect(FileManager.default.fileExists(atPath: shared.path))
            #expect(!FileManager.default.fileExists(atPath: trashedPath(source.id, in: library).path))
        }
    }

    @Test func preflightsSharedFoldersForTheWholeBaseFamilyBeforeMovingAnyRevision() throws {
        try withFixture { library, trash, base, source in
            let current = try publishRevision(after: base, in: library)
            let candidate = try trash.candidate(for: .base(current))
            let store = VMBaseStore(library: library)
            let folder = store.directory(current.id).appending(path: "Project")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let share = try VMSharedFolder(directory: folder)
            let runtime = VMRuntime(library: library, record: source)
            try runtime.updateSharedFolders([share], replacing: [])
            let sharing = try #require(try library.records().first { $0.id == source.id })

            #expect(throws: AgentVMError.self) { try trash.move(candidate) }
            #expect(Set(try store.revisions().map(\.id)) == [base.id, current.id])
            #expect(FileManager.default.fileExists(atPath: folder.path))
            #expect(!FileManager.default.fileExists(atPath: trashedPath(base.id, in: library).path))

            let sibling = library.basesDirectory.appending(path: "\(current.id.uuidString)-shared")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
            let unrelated = try VMSharedFolder(directory: sibling)
            try VMRuntime(library: library, record: sharing).updateSharedFolders([unrelated], replacing: [share])
            try trash.move(candidate)
            #expect(try store.revisions().isEmpty)
            #expect(FileManager.default.fileExists(atPath: sibling.path))
        }
    }

    @Test func protectsABaseWithACloneLeaseOrUnfinishedTest() throws {
        try withFixture { library, trash, base, _ in
            let store = VMBaseStore(library: library)
            let lease = try VMFileLock(at: store.leaseURL(base.id))
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            lease.release()
            let tests = VMBaseTestStore(library: library)
            let operation = try tests.lockOperation(base.id)
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            operation.release()
            let journal = library.root.appending(path: "base-tests/\(base.id.uuidString).json")
            var test = VMBaseTest(baseID: base.id, vmID: UUID(), bootID: UUID(), phase: .needsGuest)
            try library.write(test, to: journal)
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            test.phase = .passed
            try library.write(test, to: journal)
            try move(.base(base), with: trash)
            #expect(try store.revisions().isEmpty)
        }
    }

    @Test func currentBaseMovesEveryRevisionButHistoricalSelectionMovesOnlyOne() throws {
        try withFixture { library, trash, base, _ in
            let second = try publishRevision(after: base, in: library)
            let current = try publishRevision(after: second, in: library)
            let store = VMBaseStore(library: library)
            let old = try trash.candidate(for: .base(second, scope: .revision))
            #expect(old.revisionCount == 1)
            try trash.move(old)
            #expect(Set(try store.revisions().map(\.id)) == [base.id, current.id])

            let family = try trash.candidate(for: .base(current))
            #expect(family.ids == [base.id, current.id])
            try trash.move(family)
            #expect(try store.revisions().isEmpty)
            for id in [base.id, second.id, current.id] {
                #expect(FileManager.default.fileExists(atPath: trashedPath(id, in: library).path))
            }
        }
    }

    @Test func aPinnedOlderRevisionBlocksTheWholeFamilyBeforeAnyMove() throws {
        try withFixture { library, trash, base, _ in
            let current = try publishRevision(after: base, in: library)
            let clone = try publishVM("Older revision clone", base: base.id, in: library)
            #expect(throws: AgentVMError.self) { try move(.base(current), with: trash) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, current.id])
            #expect(!FileManager.default.fileExists(atPath: trashedPath(current.id, in: library).path))
            try move(.vm(clone), with: trash)
            let lease = try VMFileLock(at: VMBaseStore(library: library).leaseURL(base.id))
            defer { lease.release() }
            #expect(throws: AgentVMError.self) { try move(.base(current), with: trash) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, current.id])
        }
    }

    @Test func rejectsTheConfirmedFamilyWhenANewerRevisionAppears() throws {
        try withFixture { library, trash, base, _ in
            let second = try publishRevision(after: base, in: library)
            let confirmed = try trash.candidate(for: .base(second))
            let current = try publishRevision(after: second, in: library)
            #expect(throws: AgentVMError.self) { try trash.move(confirmed) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, second.id, current.id])
            #expect(!FileManager.default.fileExists(atPath: trashedPath(base.id, in: library).path))
        }
    }

    @Test func aTrashErrorReportsPriorMovesAndLeavesTheCurrentRevisionAvailableForRetry() throws {
        try withFixture { library, trash, base, _ in
            let current = try publishRevision(after: base, in: library)
            let interrupted = VMLibraryTrash(library: library) { url in
                if url.lastPathComponent == current.id.uuidString { throw AgentVMError("Trash unavailable") }
                return try trash.moveToTrash(url)
            }
            let confirmed = try interrupted.candidate(for: .base(current))
            let error = #expect(throws: AgentVMError.self) { try interrupted.move(confirmed) }
            #expect(error?.localizedDescription.contains("Moved 1 of 2 revisions") == true)
            #expect(error?.localizedDescription.contains("Still in the library: Revision 2") == true)
            #expect(try VMBaseStore(library: library).currentRevisions() == [current])
            #expect(FileManager.default.fileExists(atPath: trashedPath(base.id, in: library).path))
            try move(.base(current), with: trash)
            #expect(try VMBaseStore(library: library).revisions().isEmpty)
        }
    }

    @Test func protectsARevisionThatStillProvesARefreshWasPublished() throws {
        try withFixture { library, trash, base, _ in
            var refresh = try publishVM("Finished refresh", base: nil, in: library)
            refresh.refreshSourceRevisionID = base.id
            try library.write(refresh, to: library.instance(refresh.id).appending(path: "vm.json"))
            let second = try publishRevision(after: base, source: refresh.id, in: library)
            let current = try publishRevision(after: second, in: library)
            #expect(throws: AgentVMError.self) { try move(.base(second, scope: .revision), with: trash) }
            #expect(throws: AgentVMError.self) { try move(.base(current), with: trash) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, second.id, current.id])
        }
    }

    @Test func forgetsOnlyRevisionsConfirmedMovedToTrash() throws {
        try withFixture { library, trash, base, _ in
            let current = try publishRevision(after: base, in: library)
            let interrupted = VMLibraryTrash(library: library) { url in
                if url.lastPathComponent == current.id.uuidString { throw AgentVMError("Trash unavailable") }
                return try trash.moveToTrash(url)
            }
            let candidate = try interrupted.candidate(for: .base(current))
            var forgotten: [VMAdministratorKeychain.Target] = []
            let result = interrupted.moveAndForget(candidate) { target in
                #expect(FileManager.default.fileExists(atPath: trashedPath(base.id, in: library).path))
                forgotten.append(target)
            }
            #expect(result.moveFailure != nil)
            #expect(result.credentialFailures.isEmpty)
            #expect(forgotten == [.baseRevision(base.id)])
        }
    }

    @Test(arguments: [false, true])
    func keychainFailureDoesNotStopTrashAndRetryRequiresTheOriginalTrashItem(_ putBack: Bool) throws {
        try withFixture { library, trash, base, _ in
            let current = try publishRevision(after: base, in: library)
            let candidate = try trash.candidate(for: .base(current))
            let result = trash.moveAndForget(candidate) { target in
                if target == .baseRevision(base.id) { throw VMAdministratorKeychain.Failure.unavailable }
            }
            #expect(result.moveFailure == nil)
            #expect(result.credentialFailures.count == 1)
            let retry = try #require(result.credentialRetries.first)
            #expect(retry.target == .baseRevision(base.id))
            #expect(try VMBaseStore(library: library).revisions().isEmpty)
            if putBack {
                try FileManager.default.moveItem(at: trashedPath(base.id, in: library), to: retry.original)
                #expect(throws: VMLibraryTrash.CredentialRetryFailure.self) {
                    try trash.retryCredentialCleanup(retry) { _ in Issue.record("Credentials were forgotten") }
                }
            } else {
                var forgotten: VMAdministratorKeychain.Target?
                try trash.retryCredentialCleanup(retry) { forgotten = $0 }
                #expect(forgotten == retry.target)
            }
        }
    }

    @Test func aVMWithUnreadableIdentityMovesToTrashWithoutGuessingItsCredentials() throws {
        try withFixture { library, trash, _, source in
            let candidate = try trash.candidate(for: .vm(source))
            let report = trash.moveAndForget(candidate) { _ in Issue.record("Credentials were guessed") }
            #expect(report.moveFailure == nil)
            #expect(report.credentialFailures.count == 1)
            #expect(report.credentialRetries.isEmpty)
            #expect(try library.records().isEmpty)
            #expect(FileManager.default.fileExists(atPath: trashedPath(source.id, in: library).path))
        }
    }

    @Test func doesNotSaveAdministratorCredentialsWhileTrashOwnsTheLibrary() throws {
        try withFixture { library, _, base, _ in
            let lock = try VMFileLock(at: library.root.appending(path: "publish.lock"))
            defer { lock.release() }
            #expect(throws: AgentVMError.self) {
                try VMAdministratorKeychain.Subject(base: base).save(
                    .init(username: "proof", password: "disposable"), in: library)
            }
        }
    }

    @Test func refusesToResolveCredentialsInADifferentDirectoryThanTheOneApproved() throws {
        try withFixture { library, _, base, source in
            try VMHardware.newIdentity().write(to: library.instance(source.id))
            let otherDirectory = VMBaseStore(library: library).directory(base.id)
            let otherIdentity = try #require(try VMBaseTest.Directory.identity(at: otherDirectory))
            let subject = VMAdministratorKeychain.Subject(vm: source)
            #expect(throws: VMAdministratorKeychain.Failure.self) {
                _ = try subject.target(in: library, directoryIdentity: otherIdentity)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func forgetsOnlyDeletedVMAndBaseRevisionCredentialsInMacKeychain() throws {
        try #require(VMAdministratorKeychain.accessGroup != nil)
        try withFixture { library, trash, base, source in
            let current = try publishRevision(after: base, in: library)
            let identity = VMHardware.newIdentity()
            try identity.write(to: library.instance(source.id))
            let vmTarget = try VMAdministratorKeychain.Subject(vm: source).target(in: library)
            let targets: [VMAdministratorKeychain.Target] = [
                vmTarget, .baseRevision(base.id), .baseRevision(current.id), .baseRevision(UUID()),
            ]
            let stores = targets.map(VMAdministratorKeychain.init(target:))
            defer { for store in stores { try? store.forget() } }
            for store in stores {
                try store.save(.init(username: "trashproof", password: "disposable"))
            }

            let vm = trash.moveAndForget(try trash.candidate(for: .vm(source)))
            #expect(vm.moveFailure == nil && vm.credentialFailures.isEmpty)
            #expect(try stores[0].savedUsername() == nil)
            #expect(try stores[1].savedUsername() != nil)
            let family = trash.moveAndForget(try trash.candidate(for: .base(current)))
            #expect(family.moveFailure == nil && family.credentialFailures.isEmpty)
            #expect(try stores[1].savedUsername() == nil)
            #expect(try stores[2].savedUsername() == nil)
            #expect(try stores[3].savedUsername() != nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func deletesTheWholeBaseFromManagerAndForgetsItsCredentials() async throws {
        try #require(VMAdministratorKeychain.accessGroup != nil)
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "avm-trash-ui-\(UUID().uuidString)")
        let library = VMLibrary(root: folder)
        defer { try? files.removeItem(at: folder) }
        try library.prepare()
        let name = "Base Trash Proof"
        let first = VMBaseRevision(
            id: UUID(), name: name, sourceVMID: UUID(), release: "27.3", build: "fixture",
            diskGiB: 1, cpuCount: 2, memoryGiB: 4)
        try write(first, in: library)
        let second = try publishRevision(after: first, in: library)
        let baseStore = VMBaseStore(library: library)
        let finderTrash = try files.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        let destinations = try [first, second].map { revision in
            let directory = baseStore.directory(revision.id)
            let identity = try #require(try VMBaseTest.Directory.identity(at: directory))
            let destination = finderTrash.appending(path: directory.lastPathComponent)
            try #require(try VMBaseTest.Directory.identity(at: destination) == nil)
            return (destination, identity)
        }
        defer {
            for (destination, identity) in destinations
            where (try? VMBaseTest.Directory.identity(at: destination)) == identity {
                try? files.removeItem(at: destination)
            }
        }
        let stores = [first, second].map { VMAdministratorKeychain(target: .baseRevision($0.id)) }
        defer { for store in stores { try? store.forget() } }
        for store in stores { try store.save(.init(username: "trashproof", password: "disposable")) }

        let content = NSHostingController(rootView: ManagerView(library: library))
        let window = NSWindow(contentViewController: content)
        window.title = "AgentVM Base Trash Proof"
        window.setContentSize(NSSize(width: 850, height: 610))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        let deadline = ContinuousClock.now + .seconds(90)
        while ContinuousClock.now < deadline {
            if try baseStore.revisions().isEmpty, try stores.allSatisfy({ try $0.savedUsername() == nil }) {
                for (destination, identity) in destinations {
                    try #require(try VMBaseTest.Directory.identity(at: destination) == identity)
                    try files.removeItem(at: destination)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The disposable base and its saved credentials were not removed through Manager.")
    }

    @Test func aTrashFailureLeavesTheItemInTheLibrary() throws {
        try withFixture { library, _, _, source in
            let unavailable = VMLibraryTrash(library: library) { _ in throw AgentVMError("Trash unavailable") }
            #expect(throws: AgentVMError.self) { try move(.vm(source), with: unavailable) }
            let remaining = try library.records()
            #expect(remaining == [source])
        }
    }

    @Test(arguments: [false, true])
    func makingARunningTemporaryClonePermanentPreservesItsFilesAndSettings(_ delete: Bool) throws {
        try withFixture { library, trash, base, _ in
            let runtime = try temporaryClone(of: base, in: library, delete: delete)
            let candidate = try trash.candidate(for: .vm(runtime.record))
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }
            let disk = runtime.directory.appending(path: "disk.asif")
            let identity = try VMFileIdentity(of: disk)

            try trash.makePermanent(candidate)
            let saved = try library.read(VMRecord.self, from: runtime.directory.appending(path: "vm.json"))
            var expected = runtime.record
            expected.temporaryClone = nil
            expected.deleteOnCleanShutdown = nil
            #expect(saved == expected)
            let boot = UUID()
            try runtime.recordCleanShutdown(bootID: boot)
            let retired = try trash.retireTemporaryClone(candidate, after: boot, holding: lease) { _ in
                Issue.record("The permanent VM's credentials were forgotten")
            }
            #expect(retired == nil)
            #expect(try VMFileIdentity(of: disk) == identity)
        }
    }

    @Test func permanentlyDisposesOnlyTheOptedInCloneAfterItsOwnCleanShutdown() throws {
        try withFixture { library, trash, base, source in
            let runtime = try temporaryClone(of: base, in: library, delete: true)
            let folder = library.root.appending(path: "external-share")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = folder.appending(path: "keep.txt")
            try Data("keep".utf8).write(to: file)
            var clone = runtime.record
            clone.sharedFolders = [try VMSharedFolder(directory: folder)]
            try library.write(clone, to: runtime.directory.appending(path: "vm.json"))
            let candidate = try trash.candidate(for: .vm(clone))
            let target = try VMAdministratorKeychain.Subject(vm: clone).target(in: library)
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }
            let boot = UUID()
            try runtime.recordCleanShutdown(bootID: UUID())
            #expect(throws: AgentVMError.self) {
                try trash.retireTemporaryClone(candidate, after: boot, holding: lease) { _ in
                    Issue.record("Forgot credentials for an unverified stop")
                }
            }
            try runtime.recordCleanShutdown(bootID: boot)
            var forgotten: VMAdministratorKeychain.Target?
            let retired = try trash.retireTemporaryClone(candidate, after: boot, holding: lease) {
                #expect(!FileManager.default.fileExists(atPath: runtime.directory.path))
                forgotten = $0
            }
            #expect(retired?.credentialFailures.isEmpty == true && forgotten == target)
            #expect(!FileManager.default.fileExists(atPath: trashedPath(clone.id, in: library).path))
            #expect(try library.records() == [source])
            #expect(try VMBaseStore(library: library).revision(base.id) == base)
            #expect(try Data(contentsOf: file) == Data("keep".utf8))
        }
    }

    @Test func temporaryCloneRetirementRequiresARealLeaseAndThisBootsCleanReceipt() throws {
        try withFixture { library, trash, base, _ in
            let runtime = try temporaryClone(of: base, in: library)
            let candidate = try trash.candidate(for: .vm(runtime.record))
            let wrong = try VMFileLock(at: library.root.appending(path: "wrong.lock"))
            defer { wrong.release() }
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }
            let boot = UUID()
            let target = try VMAdministratorKeychain.Subject(vm: runtime.record).target(in: library)
            try runtime.recordCleanShutdown(bootID: UUID())
            #expect(throws: AgentVMError.self) {
                try trash.retireTemporaryClone(candidate, after: boot, holding: lease)
            }
            try runtime.recordCleanShutdown(bootID: boot)
            #expect(throws: AgentVMError.self) {
                try trash.retireTemporaryClone(candidate, after: boot, holding: wrong)
            }
            let failedMove = VMLibraryTrash(library: library) { _ in throw AgentVMError("Trash unavailable") }
            #expect(throws: AgentVMError.self) {
                try failedMove.retireTemporaryClone(candidate, after: boot, holding: lease) { _ in
                    Issue.record("A credential was forgotten after the failed move")
                }
            }
            #expect(try library.records().contains(runtime.record))

            var forgotten: VMAdministratorKeychain.Target?
            let retired = try trash.retireTemporaryClone(candidate, after: boot, holding: lease) {
                #expect(FileManager.default.fileExists(atPath: trashedPath(runtime.record.id, in: library).path))
                forgotten = $0
            }
            #expect(retired?.credentialFailures.isEmpty == true)
            #expect(forgotten == target)
            #expect(try !library.records().contains(runtime.record))
            #expect(try VMBaseStore(library: library).revision(base.id) == base)
        }
    }

    @Test func temporaryCloneRetirementRefusesAReplacedDirectory() throws {
        try withFixture { library, trash, base, _ in
            let runtime = try temporaryClone(of: base, in: library)
            let candidate = try trash.candidate(for: .vm(runtime.record))
            let moved = library.root.appending(path: "original")
            let files = FileManager.default
            try files.moveItem(at: runtime.directory, to: moved)
            try files.copyItem(at: moved, to: runtime.directory)
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }
            let boot = UUID()
            try runtime.recordCleanShutdown(bootID: boot)
            #expect(throws: AgentVMError.self) {
                try trash.retireTemporaryClone(candidate, after: boot, holding: lease) { _ in
                    Issue.record("A credential was forgotten after replacement")
                }
            }
            #expect(try library.records().contains(runtime.record))
            #expect(files.fileExists(atPath: moved.path))
        }
    }

    @Test func temporaryClonesRequirePromotionBeforeUpgrade() throws {
        try withFixture { library, trash, base, _ in
            let runtime = try temporaryClone(of: base, in: library)
            let updated = try publishRevision(after: base, in: library)
            #expect(VMBaseUpgrade(source: runtime.record, revisions: [base, updated]) == nil)
            try trash.makePermanent(trash.candidate(for: .vm(runtime.record)))
            let saved = try library.read(VMRecord.self, from: runtime.directory.appending(path: "vm.json"))
            #expect(VMBaseUpgrade(source: saved, revisions: [base, updated])?.targets == [updated])
        }
    }

    @Test(arguments: [false, true])
    func temporaryCloneRetirementKeepsAFolderSharedWithAnotherVM(_ delete: Bool) throws {
        try withFixture { library, trash, base, source in
            let runtime = try temporaryClone(of: base, in: library, delete: delete)
            let folder = runtime.directory.appending(path: "Shared with another VM")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            var updated = source
            updated.sharedFolders = [try VMSharedFolder(directory: folder)]
            try library.write(updated, to: library.instance(source.id).appending(path: "vm.json"))

            let candidate = try trash.candidate(for: .vm(runtime.record))
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }
            let boot = UUID()
            try runtime.recordCleanShutdown(bootID: boot)
            #expect(throws: AgentVMError.self) {
                try trash.retireTemporaryClone(candidate, after: boot, holding: lease) { _ in
                    Issue.record("Credentials were forgotten for the retained VM")
                }
            }
            #expect(FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func savingASharedFolderCannotRaceWithTemporaryCloneRetirement() throws {
        try withFixture { library, _, base, source in
            let temporary = try temporaryClone(of: base, in: library)
            let folder = temporary.directory.appending(path: "Project")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let share = try VMSharedFolder(directory: folder)
            let runtime = VMRuntime(library: library, record: source)
            let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"))
            defer { publish.release() }
            #expect(throws: AgentVMError.self) {
                try runtime.updateSharedFolders([share], replacing: [])
            }
            #expect(try library.records().contains(source))
        }
    }

    @Test func requestsAFullRecaptureAndKeepsHostCodexPayloadOutOfTrash() throws {
        try withFixture { library, trash, base, source in
            var replacement = try publishVM("Replacement", base: base.id, in: library)
            replacement.copyCodexOnUpgrade = true
            replacement.upgradeSourceVMID = source.id
            let vm = library.instance(replacement.id)
            try library.write(replacement, to: vm.appending(path: "vm.json"))
            let transfer = vm.appending(path: "codex-migration")
            let payload = transfer.appending(path: "capture/payload")
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try Data("synthetic sign-in".utf8).write(to: payload.appending(path: "file-0"))
            let legacy = #"{"captured":true,"imported":false,"skipped":false,"outcome":"complete"}"#
            try Data(legacy.utf8).write(to: transfer.appending(path: "status.json"))
            let migration = VMCodexMigration(library: library, replacement: replacement)
            let phase = migration.phase(records: [replacement, source], boots: [:])
            #expect(phase == .pending(.export, .oldCapture))

            try move(.vm(replacement), with: trash)
            let discarded = library.root.appending(path: "fixture-trash/\(replacement.id.uuidString)")
            #expect(FileManager.default.fileExists(atPath: discarded.path))
            #expect(!FileManager.default.fileExists(atPath: discarded.appending(path: "codex-migration/capture").path))
            #expect(try library.records() == [source])
        }
    }

    @Test(arguments: [false, true])
    func refusesAReplacementWithIdenticalMetadata(isBase: Bool) throws {
        try withFixture { library, trash, base, source in
            let item: VMLibraryTrash.Item = isBase ? .base(base) : .vm(source)
            let candidate = try trash.candidate(for: item)
            let directory = isBase ? VMBaseStore(library: library).directory(base.id) : library.instance(source.id)
            let original = library.root.appending(path: "moved-original")
            let files = FileManager.default
            try files.moveItem(at: directory, to: original)
            try files.copyItem(at: original, to: directory)
            #expect(throws: AgentVMError.self) { try trash.move(candidate) }
            #expect(files.fileExists(atPath: directory.path))
            #expect(files.fileExists(atPath: original.path))
            let trashedItems = try files.contentsOfDirectory(atPath: library.root.appending(path: "fixture-trash").path)
            #expect(trashedItems.isEmpty)
        }
    }

    private func move(_ item: VMLibraryTrash.Item, with trash: VMLibraryTrash) throws {
        try trash.move(trash.candidate(for: item))
    }

    private func trashedPath(_ id: UUID, in library: VMLibrary) -> URL {
        library.root.appending(path: "fixture-trash/\(id.uuidString)")
    }

    private func publishRevision(after base: VMBaseRevision, source: UUID = UUID(), in library: VMLibrary) throws
        -> VMBaseRevision
    {
        let revision = VMBaseRevision(
            id: UUID(), name: base.name, sourceVMID: source, release: base.release, build: base.build,
            diskGiB: base.diskGiB, cpuCount: base.cpuCount, memoryGiB: base.memoryGiB,
            lineage: .init(familyID: base.familyID, predecessorID: base.id, number: base.number + 1))
        try write(revision, in: library)
        return revision
    }

    private func write(_ revision: VMBaseRevision, in library: VMLibrary) throws {
        let directory = VMBaseStore(library: library).directory(revision.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try library.write(revision, to: directory.appending(path: "base.json"))
    }

    private func withFixture(
        _ test: (VMLibrary, VMLibraryTrash, VMBaseRevision, VMRecord) throws -> Void
    ) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "avm-trash-\(UUID().uuidString)")
        let library = VMLibrary(root: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try library.prepare()
        let holding = folder.appending(path: "fixture-trash")
        try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: false)
        let trash = VMLibraryTrash(library: library) { url in
            let destination = holding.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        let source = try publishVM("Source", base: nil, in: library)
        let base = VMBaseRevision(
            id: UUID(), name: "Saved base", sourceVMID: source.id, release: "27.3", build: "fixture",
            diskGiB: 1, cpuCount: 2, memoryGiB: 4)
        try write(base, in: library)
        try test(library, trash, base, source)
    }

    private func publishVM(_ name: String, base: UUID?, in library: VMLibrary) throws -> VMRecord {
        let id = UUID()
        let stage = library.root.appending(path: "stage-\(id.uuidString)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        return try library.publish(
            VMRecord(
                id: id, name: name, release: "27.3", build: "fixture", diskGiB: 1, cpuCount: 2, memoryGiB: 4,
                baseRevisionID: base),
            from: stage)
    }

    private func temporaryClone(
        of base: VMBaseRevision, in library: VMLibrary, delete: Bool = false
    ) throws -> VMRuntime {
        var clone = try publishVM("Temporary clone", base: base.id, in: library)
        clone.temporaryClone = true
        clone.deleteOnCleanShutdown = delete ? true : nil
        let runtime = VMRuntime(library: library, record: clone)
        try VMHardware.newIdentity().write(to: runtime.directory)
        for file in ["hardware", "auxiliary", "disk.asif"] {
            try Data(file.utf8).write(to: runtime.directory.appending(path: file))
        }
        try library.write(clone, to: runtime.directory.appending(path: "vm.json"))
        return runtime
    }
}
