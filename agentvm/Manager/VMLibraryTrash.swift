import Darwin
import Foundation

struct VMLibraryTrash: Sendable {
    enum BaseScope: Sendable { case family, revision }
    private typealias DirectoryMove = (Item, URL, VMBaseTest.Directory) throws -> Void

    enum Item: Identifiable, Sendable {
        case vm(VMRecord)
        case base(VMBaseRevision, scope: BaseScope = .family)

        var id: UUID {
            switch self {
            case .vm(let vm): vm.id
            case .base(let base, _): base.id
            }
        }
    }

    struct BaseTarget: Sendable {
        let revision: VMBaseRevision
        let directory: VMBaseTest.Directory
    }

    struct Candidate: Identifiable, Sendable {
        enum Selection: Sendable {
            case vm(VMRecord, VMBaseTest.Directory)
            case base(VMBaseRevision, BaseScope, [BaseTarget])
        }

        let selection: Selection
        let libraryDirectory: VMBaseTest.Directory

        var id: UUID {
            switch selection {
            case .vm(let vm, _): vm.id
            case .base(let base, _, _): base.id
            }
        }

        var ids: Set<UUID> {
            switch selection {
            case .vm(let vm, _): [vm.id]
            case .base(_, _, let targets): Set(targets.map(\.revision.id))
            }
        }

        var revisionCount: Int {
            if case .base(_, _, let targets) = selection { return targets.count }
            return 0
        }

        var displayName: String {
            switch selection {
            case .vm(let record, _): "“\(record.name)”"
            case .base(let base, .family, let targets) where targets.count > 1: "“\(base.name)” and all revisions"
            case .base(let base, _, _): "“\(base.name)” \(base.revisionTitle)"
            }
        }
    }

    struct CredentialRetry: Equatable, Sendable {
        let subject: VMAdministratorKeychain.Subject
        let target: VMAdministratorKeychain.Target
        let original: URL
        let trashLocation: URL
        let directory: VMBaseTest.Directory
        let libraryDirectory: VMBaseTest.Directory
    }

    enum CredentialRetryFailure: LocalizedError {
        case itemChanged

        var errorDescription: String? {
            "The item is no longer at its verified location in Finder Trash. Its saved credentials were kept."
        }
    }

    struct DeletionReport: Sendable {
        var moveFailure: String?
        var credentialFailures: [String] = []
        var credentialRetries: [CredentialRetry] = []
    }

    let library: VMLibrary
    var moveToTrash: @Sendable (URL) throws -> URL? = { url in
        var location: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &location)
        return location as URL?
    }

    func candidate(for item: Item) throws -> Candidate {
        let root = try libraryIdentity()
        switch item {
        case .vm(let record):
            let directory = try verifyDirectory(library.instance(record.id))
            return Candidate(selection: .vm(record, directory), libraryDirectory: root)
        case .base(let base, let scope):
            let store = VMBaseStore(library: library)
            let revisions = try revisionsToTrash(base, scope: scope, in: store.revisions())
            let targets = try revisions.map {
                try BaseTarget(revision: $0, directory: verifyDirectory(store.directory($0.id)))
            }
            return Candidate(selection: .base(base, scope, targets), libraryDirectory: root)
        }
    }

    func move(_ candidate: Candidate) throws {
        try move(candidate) { _, directory, _ in _ = try moveToTrash(directory) }
    }

    func moveAndForget(
        _ candidate: Candidate,
        forget: (VMAdministratorKeychain.Target) throws -> Void = {
            try VMAdministratorKeychain(target: $0).forget()
        }
    ) -> DeletionReport {
        var report = DeletionReport()
        do {
            try move(candidate) { item, directory, identity in
                try moveAndForget(
                    item, from: directory, identity: identity, root: candidate.libraryDirectory,
                    report: &report, forget: forget)
            }
        } catch {
            report.moveFailure = error.localizedDescription
        }
        return report
    }

    func makePermanent(_ candidate: Candidate) throws {
        guard case .vm(let expected, let identity) = candidate.selection, expected.temporaryClone == true else {
            throw AgentVMError("Select a temporary VM to make permanent.")
        }
        let runtime = VMRuntime(library: library, record: expected)
        try requireLibrary(candidate.libraryDirectory)
        try requireUnchanged(runtime.directory, identity: identity)
        let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launch.release() }
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"))
        defer { publish.release() }
        try requireLibrary(candidate.libraryDirectory)
        try requireUnchanged(runtime.directory, identity: identity)
        let recordFile = runtime.directory.appending(path: "vm.json")
        guard try library.read(VMRecord.self, from: recordFile) == expected else {
            throw AgentVMError("The temporary VM changed. Select it again before making it permanent.")
        }
        var permanent = expected
        permanent.temporaryClone = nil
        permanent.deleteOnCleanShutdown = nil
        try library.write(permanent, to: recordFile)
    }

    func retireTemporaryClone(
        _ candidate: Candidate, after bootID: UUID, holding runnerLease: VMFileLock,
        forget: (VMAdministratorKeychain.Target) throws -> Void = {
            try VMAdministratorKeychain(target: $0).forget()
        }
    ) throws -> DeletionReport? {
        guard case .vm(let expected, let identity) = candidate.selection,
            expected.temporaryClone == true, expected.temporaryTest != true, expected.baseRevisionID != nil,
            expected.refreshSourceRevisionID == nil, expected.upgradeSourceVMID == nil
        else { return nil }
        let runtime = VMRuntime(library: library, record: expected)
        try verifyRunningDirectory(candidate, holding: runnerLease)
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { publish.release() }
        try verifyRunningDirectory(candidate, holding: runnerLease)
        let recordFile = runtime.directory.appending(path: "vm.json")
        let current = try library.read(VMRecord.self, from: recordFile)
        var permanent = expected
        permanent.temporaryClone = nil
        permanent.deleteOnCleanShutdown = nil
        if current == permanent { return nil }
        guard current == expected, runtime.hasCleanShutdown(bootID: bootID) else {
            throw AgentVMError("AgentVM kept the temporary VM because it could not verify this shutdown.")
        }
        try requireNoSharedFolder(in: runtime.directory, for: library.records())
        var report = DeletionReport()
        if expected.deleteOnCleanShutdown == true {
            let subject = VMAdministratorKeychain.Subject(vm: expected)
            let target = try subject.target(in: library, matching: expected, directoryIdentity: identity)
            let directory = runtime.directory
            let retired = directory.deletingLastPathComponent().appending(path: ".retired-\(UUID().uuidString)")
            try requireUnchanged(directory, identity: identity)
            guard renamex_np(directory.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
                throw AgentVMError("Could not retire the temporary VM. It is still in the library.")
            }
            do {
                try requireUnchanged(retired, identity: identity)
                try FileManager.default.removeItem(at: retired)
            } catch {
                throw AgentVMError("Temporary VM removal failed. Check \(retired.path). Saved credentials were kept.")
            }
            do {
                try forget(target)
            } catch {
                report.credentialFailures.append("“\(expected.name)” — \(error.localizedDescription)")
            }
            return report
        }
        try moveAndForget(
            .vm(expected), from: runtime.directory, identity: identity, root: candidate.libraryDirectory,
            report: &report, forget: forget)
        return report
    }

    func verifyRunningDirectory(_ candidate: Candidate, holding runnerLease: VMFileLock) throws {
        guard case .vm(let record, let identity) = candidate.selection else {
            throw AgentVMError("AgentVM could not verify the VM directory.")
        }
        let runtime = VMRuntime(library: library, record: record)
        try requireLibrary(candidate.libraryDirectory)
        try requireUnchanged(runtime.directory, identity: identity)
        guard runnerLease.holds(runtime.lock) else {
            throw AgentVMError("AgentVM could not verify the temporary VM’s runner.")
        }
    }

    private func moveAndForget(
        _ item: Item, from directory: URL, identity: VMBaseTest.Directory, root: VMBaseTest.Directory,
        report: inout DeletionReport, forget: (VMAdministratorKeychain.Target) throws -> Void
    ) throws {
        let subject: VMAdministratorKeychain.Subject
        let expected: VMRecord?
        switch item {
        case .vm(let vm): (subject, expected) = (.init(vm: vm), vm)
        case .base(let base, _): (subject, expected) = (.init(base: base), nil)
        }
        let resolved = Result {
            try subject.target(in: library, matching: expected, directoryIdentity: identity)
        }
        try requireUnchanged(directory, identity: identity)
        let trashLocation = try moveToTrash(directory)
        do {
            try forget(resolved.get())
        } catch {
            report.credentialFailures.append("“\(subject.name)” — \(error.localizedDescription)")
            if let target = try? resolved.get(), let trashLocation {
                report.credentialRetries.append(
                    .init(
                        subject: subject, target: target, original: directory, trashLocation: trashLocation,
                        directory: identity, libraryDirectory: root))
            }
        }
    }

    func retryCredentialCleanup(
        _ retry: CredentialRetry,
        forget: (VMAdministratorKeychain.Target) throws -> Void = {
            try VMAdministratorKeychain(target: $0).forget()
        }
    ) throws {
        try requireLibrary(retry.libraryDirectory)
        let catalog = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { catalog.release() }
        try requireLibrary(retry.libraryDirectory)
        guard try VMBaseTest.Directory.identity(at: retry.original) == nil,
            (try? VMBaseTest.Directory.identity(at: retry.trashLocation)) == retry.directory,
            (try? retry.subject.target(at: retry.trashLocation, directoryIdentity: retry.directory)) == retry.target
        else { throw CredentialRetryFailure.itemChanged }
        try forget(retry.target)
    }

    private func move(_ candidate: Candidate, using operation: DirectoryMove) throws {
        try requireLibrary(candidate.libraryDirectory)
        switch candidate.selection {
        case .vm(let record, let identity):
            try vm(record, identity: identity, root: candidate.libraryDirectory, using: operation)
        case .base(let revision, let scope, let targets):
            try base(revision, scope: scope, targets: targets, root: candidate.libraryDirectory, using: operation)
        }
    }

    private func vm(
        _ expected: VMRecord, identity: VMBaseTest.Directory, root: VMBaseTest.Directory,
        using operation: DirectoryMove
    ) throws {
        guard expected.temporaryTest != true else {
            throw AgentVMError("Discard a temporary test VM from its base’s Test Run controls.")
        }
        let runtime = VMRuntime(library: library, record: expected)
        try requireUnchanged(runtime.directory, identity: identity)
        let setup = try claim(runtime.privateSetupLock, busy: "Finish guest setup before moving this VM to Trash.")
        defer { setup.release() }
        let busy = "Shut down this VM and wait for it to stop before moving it to Trash."
        let launch = try claim(runtime.directory.appending(path: "launch.lock"), busy: busy)
        defer { launch.release() }
        let runner = try claim(runtime.lock, busy: busy)
        defer { runner.release() }
        let migration = VMCodexMigration(library: library, replacement: expected)
        let migrationLease =
            try expected.copyCodexOnUpgrade == true
            ? claim(migration.lock, busy: "Finish the Codex transfer before moving this VM to Trash.") : nil
        defer { migrationLease?.release() }
        let catalog = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { catalog.release() }
        try requireLibrary(root)
        try requireUnchanged(runtime.directory, identity: identity)
        let records = try library.records()
        guard records.first(where: { $0.id == expected.id }) == expected else {
            throw AgentVMError("This VM changed. Select it again before moving it to Trash.")
        }
        guard !VMFileLock.isHeld(at: library.attemptLock(expected.id)) else {
            throw AgentVMError("Wait for the restore to finish before moving this VM to Trash.")
        }
        try requireNoSharedFolder(in: runtime.directory, for: records.filter { $0.id != expected.id })
        if migrationLease != nil { try migration.clearCaptureForDeletion() }
        try operation(.vm(expected), runtime.directory, identity)
    }

    private func base(
        _ expected: VMBaseRevision, scope: BaseScope, targets: [BaseTarget], root: VMBaseTest.Directory,
        using operation: DirectoryMove
    ) throws {
        let store = VMBaseStore(library: library)
        let tests = VMBaseTestStore(library: library)
        let order = targets.map(\.revision).sorted { $0.id.uuidString < $1.id.uuidString }
        var leases: [VMFileLock] = []
        defer { for lease in leases.reversed() { lease.release() } }
        for revision in order { leases.append(try tests.lockOperation(revision.id)) }
        for revision in order {
            let busy = "Wait for the operation on \(revision.revisionTitle) before deleting this base."
            leases.append(try claim(store.leaseURL(revision.id), busy: busy))
        }
        let catalog = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { catalog.release() }
        try requireLibrary(root)
        let revisions = try store.revisions()
        guard try revisionsToTrash(expected, scope: scope, in: revisions) == targets.map(\.revision) else {
            throw AgentVMError("The base revisions changed. Review them before deleting this base.")
        }
        let records = try library.records()
        for target in targets {
            let revision = target.revision
            let directory = store.directory(revision.id)
            try requireUnchanged(directory, identity: target.directory)
            if let journal = try tests.journal(revision.id), journal.phase != .passed {
                throw AgentVMError("Finish or discard the Test Run for \(revision.revisionTitle) before deleting.")
            }
            if let dependent = records.first(where: { $0.baseRevisionID == revision.id }) {
                throw AgentVMError("Move “\(dependent.name)” to Trash before deleting \(revision.revisionTitle).")
            }
            try requireNoSharedFolder(in: directory, for: records)
        }
        try requireNoRefreshDependency(targets, records: records, revisions: revisions)
        try moveRevisions(targets, in: store, using: operation)
    }

    private func requireNoSharedFolder(in directory: URL, for records: [VMRecord]) throws {
        guard let path = VMSharedFolder.physicalDirectory(directory)?.path else {
            throw AgentVMError("Could not verify this item’s folder before moving it to Trash.")
        }
        for vm in records {
            if let share = vm.sharedFolders?.first(where: { $0.path == path || $0.path.hasPrefix(path + "/") }) {
                throw AgentVMError(
                    "“\(vm.name)” shares “\(share.name)” from inside this item. "
                        + "Change or remove that share before moving this item to Trash.")
            }
        }
    }

    private func revisionsToTrash(
        _ expected: VMBaseRevision, scope: BaseScope, in revisions: [VMBaseRevision]
    ) throws -> [VMBaseRevision] {
        let family = revisions.filter { $0.familyID == expected.familyID }
        let isCurrent = VMBaseStore.currentRevisions(in: family).contains(expected)
        guard family.contains(expected), isCurrent == (scope == .family) else {
            throw AgentVMError("The base revisions changed. Review them before deleting this base.")
        }
        guard scope == .family else { return [expected] }
        let previous = family.filter { $0.id != expected.id }.sorted { $0.number < $1.number }
        return previous + [expected]
    }

    private func requireNoRefreshDependency(
        _ targets: [BaseTarget], records: [VMRecord], revisions: [VMBaseRevision]
    ) throws {
        let ids = Set(targets.map(\.revision.id))
        let remaining = revisions.filter { !ids.contains($0.id) }
        for record in records {
            guard let source = record.refreshSourceRevisionID else { continue }
            if ids.contains(source), let revision = revisions.first(where: { $0.id == source }) {
                throw AgentVMError(
                    "Finish or delete the refresh VM “\(record.name)” before deleting \(revision.revisionTitle).")
            }
            if let completed = VMBaseStore.publishedRevision(from: record, in: revisions),
                ids.contains(completed.id), VMBaseStore.publishedRevision(from: record, in: remaining) == nil
            {
                throw AgentVMError(
                    "Move the refresh VM “\(record.name)” to Trash before deleting \(completed.revisionTitle).")
            }
        }
    }

    private func moveRevisions(_ targets: [BaseTarget], in store: VMBaseStore, using operation: DirectoryMove) throws {
        var moved = 0
        do {
            for target in targets {
                let directory = store.directory(target.revision.id)
                try requireUnchanged(directory, identity: target.directory)
                try operation(.base(target.revision, scope: .revision), directory, target.directory)
                moved += 1
            }
        } catch {
            let affected = targets.dropFirst(moved)
            let intact = affected.filter {
                (try? VMBaseTest.Directory.identity(at: store.directory($0.revision.id))) == $0.directory
            }
            if moved == 0, intact.count == affected.count { throw error }
            var message = "Moved \(moved) of \(targets.count) revisions to Finder Trash."
            if !intact.isEmpty {
                let titles = intact.map(\.revision.revisionTitle).joined(separator: ", ")
                message += " Still in the library: \(titles)."
            }
            if intact.count != affected.count {
                message += " Some revisions could not be verified. Check Finder Trash and the library before retrying."
            }
            throw AgentVMError("\(message) \(error.localizedDescription)")
        }
    }

    private func libraryIdentity() throws -> VMBaseTest.Directory {
        guard let identity = try VMBaseTest.Directory.identity(at: library.root) else {
            throw AgentVMError("This AgentVM library is no longer available.")
        }
        return identity
    }

    private func requireLibrary(_ expected: VMBaseTest.Directory) throws {
        guard try libraryIdentity() == expected else {
            throw AgentVMError("The AgentVM library changed. Select the item again before moving it to Trash.")
        }
    }

    private func requireUnchanged(_ directory: URL, identity: VMBaseTest.Directory) throws {
        guard try verifyDirectory(directory) == identity else {
            throw AgentVMError("This library item changed. Select it again before moving it to Trash.")
        }
    }

    private func verifyDirectory(_ directory: URL) throws -> VMBaseTest.Directory {
        try library.requireOwnedDirectory(library.root)
        try library.requireOwnedDirectory(directory.deletingLastPathComponent())
        guard let identity = try VMBaseTest.Directory.identity(at: directory) else {
            throw AgentVMError("This item is no longer in the AgentVM library.")
        }
        return identity
    }

    private func claim(_ url: URL, busy: String) throws -> VMFileLock {
        do {
            return try VMFileLock(at: url)
        } catch {
            if VMFileLock.isHeld(at: url) { throw AgentVMError(busy) }
            throw error
        }
    }
}
