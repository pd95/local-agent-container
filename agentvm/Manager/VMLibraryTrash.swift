import Foundation

struct VMLibraryTrash: Sendable {
    enum Item: Identifiable, Sendable {
        case vm(VMRecord)
        case base(VMBaseRevision)

        var id: UUID {
            switch self {
            case .vm(let vm): vm.id
            case .base(let base): base.id
            }
        }
    }

    struct Candidate: Identifiable, Sendable {
        let item: Item
        let directory: VMBaseTest.Directory

        var id: UUID { item.id }
        var displayName: String {
            switch item {
            case .vm(let record): "“\(record.name)”"
            case .base(let base): "“\(base.name)” \(base.revisionTitle)"
            }
        }
    }

    let library: VMLibrary
    var moveToTrash: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    func candidate(for item: Item) throws -> Candidate {
        let directory =
            switch item {
            case .vm(let record): library.instance(record.id)
            case .base(let revision): VMBaseStore(library: library).directory(revision.id)
            }
        return Candidate(item: item, directory: try verifyDirectory(directory))
    }

    func move(_ candidate: Candidate) throws {
        switch candidate.item {
        case .vm(let record): try vm(record, identity: candidate.directory)
        case .base(let revision): try base(revision, identity: candidate.directory)
        }
    }

    private func vm(_ expected: VMRecord, identity: VMBaseTest.Directory) throws {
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

    private func base(_ expected: VMBaseRevision, identity: VMBaseTest.Directory) throws {
        let store = VMBaseStore(library: library)
        let directory = store.directory(expected.id)
        try requireUnchanged(directory, identity: identity)
        let tests = VMBaseTestStore(library: library)
        let test = try tests.lockOperation(expected.id)
        defer { test.release() }
        let revision = try claim(store.leaseURL(expected.id), busy: "A VM is being created from this base.")
        defer { revision.release() }
        let catalog = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { catalog.release() }
        try requireUnchanged(directory, identity: identity)
        guard try store.revision(expected.id) == expected else {
            throw AgentVMError("This base changed. Select it again before moving it to Trash.")
        }
        if let journal = try tests.journal(expected.id), journal.phase != .passed {
            throw AgentVMError("Finish or discard this base’s Test Run before moving the base to Trash.")
        }
        let records = try library.records()
        let dependents = records.filter { $0.baseRevisionID == expected.id }
        guard dependents.isEmpty else {
            let names = dependents.map(\.name).joined(separator: ", ")
            throw AgentVMError("Move the VMs that use this base to Trash first: \(names).")
        }
        let revisions = try store.revisions()
        if let refresh = records.first(where: {
            $0.refreshSourceRevisionID == expected.id && VMBaseStore.publishedRevision(from: $0, in: revisions) == nil
        }) {
            throw AgentVMError("Save a new revision or move “\(refresh.name)” to Trash first.")
        }
        let family = revisions.filter { $0.familyID == expected.familyID }
        if family.count > 1, VMBaseStore.currentRevisions(in: family).contains(expected) {
            throw AgentVMError("Move this base’s previous revisions to Trash before removing its current revision.")
        }
        try moveToTrash(directory)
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
