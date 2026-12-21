import Foundation

struct VMLibraryTrash: Sendable {
    enum BaseScope: Sendable { case family, revision }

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

    let library: VMLibrary
    var moveToTrash: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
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
        try requireLibrary(candidate.libraryDirectory)
        switch candidate.selection {
        case .vm(let record, let identity):
            try vm(record, identity: identity, root: candidate.libraryDirectory)
        case .base(let revision, let scope, let targets):
            try base(revision, scope: scope, targets: targets, root: candidate.libraryDirectory)
        }
    }

    private func vm(_ expected: VMRecord, identity: VMBaseTest.Directory, root: VMBaseTest.Directory) throws {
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
        guard try library.records().first(where: { $0.id == expected.id }) == expected else {
            throw AgentVMError("This VM changed. Select it again before moving it to Trash.")
        }
        guard !VMFileLock.isHeld(at: library.attemptLock(expected.id)) else {
            throw AgentVMError("Wait for the restore to finish before moving this VM to Trash.")
        }
        if migrationLease != nil { try migration.clearCaptureForDeletion() }
        try moveToTrash(runtime.directory)
    }

    private func base(
        _ expected: VMBaseRevision, scope: BaseScope, targets: [BaseTarget], root: VMBaseTest.Directory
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
            try requireUnchanged(store.directory(revision.id), identity: target.directory)
            if let journal = try tests.journal(revision.id), journal.phase != .passed {
                throw AgentVMError("Finish or discard the Test Run for \(revision.revisionTitle) before deleting.")
            }
            if let dependent = records.first(where: { $0.baseRevisionID == revision.id }) {
                throw AgentVMError("Move “\(dependent.name)” to Trash before deleting \(revision.revisionTitle).")
            }
        }
        try requireNoRefreshDependency(targets, records: records, revisions: revisions)
        try moveBaseDirectories(targets, in: store)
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

    private func moveBaseDirectories(_ targets: [BaseTarget], in store: VMBaseStore) throws {
        var moved = 0
        do {
            for target in targets {
                let directory = store.directory(target.revision.id)
                try requireUnchanged(directory, identity: target.directory)
                try moveToTrash(directory)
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
