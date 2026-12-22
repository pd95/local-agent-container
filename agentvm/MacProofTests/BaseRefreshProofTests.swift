import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct BaseRefreshProofTests {
    private enum Publication {
        case revision, separateBase

        var workspace: AssistedRestoreCheckpoint.Workspace {
            self == .revision ? .baseRefresh : .baseFork
        }

        var actionLabel: String {
            self == .revision ? "Save as New Revision" : "Save as New Base"
        }
    }

    private struct Observation: Codable {
        let vm: String
        let pid: Int32
        let bootID: UUID
        let marker: String
        let instruction: String
    }

    private let output = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build", directoryHint: .isDirectory)

    @Test(.enabled(if: MacOSRestoreProof.isEnabled("base-refresh"), "Run the AgentVM Base Refresh Proof scheme."))
    func verifiesPublicationKeepsExistingClonePinned() async throws {
        try await verifyPublication(.revision)
    }

    @Test(.enabled(if: MacOSRestoreProof.isEnabled("base-refresh"), "Run the AgentVM Base Refresh Proof scheme."))
    func verifiesSeparateBaseKeepsOriginalCurrentAndExistingClonePinned() async throws {
        try await verifyPublication(.separateBase)
    }

    private func verifyPublication(_ publication: Publication) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (workspace, leases) = try await seed.workingCopy(for: publication.workspace)
        defer { for lease in leases.reversed() { lease.release() } }
        var checkpoint = try #require(try workspace.reservation())
        var proof = checkpoint.refreshProof ?? .init()
        let library = workspace.library
        let bases = VMBaseStore(library: library)
        let model = ManagerModel(library: library)
        model.reload()
        let window = managerWindow(model: model, publication: publication)
        defer { window.close() }

        if let base = proof.original {
            let disk = bases.directory(base.id).appending(path: "disk.asif")
            try #require(try VMFileIdentity(of: disk) == proof.originalDisk)
            let existing: VMRecord
            if let saved = proof.existingClone {
                existing = saved
            } else {
                existing = try await clone(base, name: "Revision 1 Existing VM", model: model)
                proof.existingClone = existing
                try save(proof, in: workspace, checkpoint: &checkpoint)
            }
            try #require(existing.baseRevisionID == base.id)
            if let current = proof.current, let new = proof.newClone {
                try verifyCatalog(original: base, saved: current, publication: publication, store: bases)
                try #require(new.baseRevisionID == current.id && new.id != existing.id)
                if proof.verifiedPrevious {
                    model.selection = new.id
                    try await observe(
                        new, in: library, marker: "2", instruction: "Confirm the Desktop folder is named 2.")
                    try workspace.removeVerifiedRefresh(matching: checkpoint)
                    return
                }
                model.selection = existing.id
                try await observe(
                    existing, in: library, marker: "1", instruction: "Confirm the Desktop still has folder 1.")
                proof.verifiedPrevious = true
            } else if proof.existingCloneBooted {
                try await publishRefresh(
                    of: base, publication: publication, model: model, workspace: workspace,
                    checkpoint: &checkpoint, proof: &proof)
            } else {
                model.selection = existing.id
                try await observe(
                    existing, in: library, marker: "1", instruction: "Confirm the Desktop folder is named 1.")
                proof.existingCloneBooted = true
            }
            try #require(try VMFileIdentity(of: disk) == proof.originalDisk)
        } else {
            let source = try #require(try workspace.preparedVM(matching: checkpoint))
            let revisions = try bases.revisions()
            if let saved = revisions.first {
                try #require(
                    revisions.count == 1 && saved.name == "Revision Proof Base" && saved.sourceVMID == source.id)
            } else {
                model.selection = source.id
                let account = VMGuestAccount(fullName: "AgentVM Proof", username: "agentvmproof")
                let provisioning = VMGuestProvisioning(password: UUID().uuidString + "aA7!", proofAccount: account)
                try await observe(
                    source, in: library, marker: "1", instruction: "Create a Desktop folder named 1.",
                    provisioning: provisioning)
                try await model.saveBase(from: source, name: "Revision Proof Base")
            }
            let base = try #require(try bases.currentRevisions().first)
            proof.original = base
            proof.originalDisk = try VMFileIdentity(of: bases.directory(base.id).appending(path: "disk.asif"))
            try save(proof, in: workspace, checkpoint: &checkpoint)
            proof.existingClone = try await clone(base, name: "Revision 1 Existing VM", model: model)
        }
        try save(proof, in: workspace, checkpoint: &checkpoint)
    }

    private func save(
        _ proof: AssistedRestoreCheckpoint.RefreshProof, in workspace: AssistedRestoreCheckpoint,
        checkpoint: inout AssistedRestoreCheckpoint.Record
    ) throws {
        checkpoint.refreshProof = proof
        try workspace.save(checkpoint)
    }

    private func publishRefresh(
        of base: VMBaseRevision, publication: Publication, model: ManagerModel, workspace: AssistedRestoreCheckpoint,
        checkpoint: inout AssistedRestoreCheckpoint.Record, proof: inout AssistedRestoreCheckpoint.RefreshProof
    ) async throws {
        let library = model.library
        let store = VMBaseStore(library: library)
        let saved: VMBaseRevision
        if let draftID = proof.draftID,
            let published = try store.revisions().first(where: { $0.sourceVMID == draftID })
        {
            saved = published
        } else {
            model.selection = base.id
            let draft: VMRecord
            if let saved = model.refreshDraft(for: base) {
                draft = saved
            } else {
                draft = try await VMCloneStore(library: library).createRefresh(from: base, networkOnStart: false)
            }
            model.reload()
            model.selection = draft.id
            try #require(draft.baseRevisionID == nil && draft.refreshSourceRevisionID == base.id)
            try #require(proof.draftID == nil || proof.draftID == draft.id)
            proof.draftID = draft.id
            try save(proof, in: workspace, checkpoint: &checkpoint)
            try await observe(
                draft, in: library, marker: "2", instruction: "Rename the Desktop folder from 1 to 2.")
            model.reload()
            saved = try await waitForPublication(of: draft, publication: publication, in: store)
        }
        try verifyCatalog(original: base, saved: saved, publication: publication, store: store)
        let donor = try #require(try library.records().first { $0.id == proof.draftID })
        try #require(saved.sourceVMID == donor.id && donor.isCloneSource)
        proof.current = saved
        try save(proof, in: workspace, checkpoint: &checkpoint)
        let name = publication == .revision ? "Revision 2 New VM" : "Separate Base New VM"
        proof.newClone = try await clone(saved, name: name, model: model)
    }

    private func verifyCatalog(
        original: VMBaseRevision, saved: VMBaseRevision, publication: Publication, store: VMBaseStore
    ) throws {
        let current = try store.currentRevisions()
        switch publication {
        case .revision:
            try #require(saved.lineage?.predecessorID == original.id && saved.number == 2)
            try #require(saved.familyID == original.familyID && current == [saved])
        case .separateBase:
            try #require(saved.originRevisionID == original.id && saved.number == 1)
            try #require(saved.familyID == saved.id && saved.name != original.name)
            try #require(Set(current.map(\.id)) == [original.id, saved.id])
        }
    }

    private func waitForPublication(
        of draft: VMRecord, publication: Publication, in store: VMBaseStore
    ) async throws -> VMBaseRevision {
        print("Choose \(publication.actionLabel) in the AgentVM proof Manager window.")
        let deadline = ContinuousClock.now + .seconds(80)
        while ContinuousClock.now < deadline {
            if let saved = try VMBaseStore.publishedRevision(from: draft, in: store.revisions()),
                try store.library.records().contains(where: { $0.id == draft.id && $0.isCloneSource })
            {
                return saved
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("\(publication.actionLabel) was not confirmed in the proof Manager.")
    }

    private func clone(_ base: VMBaseRevision, name: String, model: ManagerModel) async throws -> VMRecord {
        if let existing = model.records.first(where: { $0.name == name }) {
            try #require(existing.baseRevisionID == base.id)
            return existing
        }
        var options = VMCloneOptions(base: base)
        options.name = name
        try await model.createClone(from: base, options: options)
        let record = try #require(model.records.first { $0.id == model.selection })
        try #require(record.baseRevisionID == base.id)
        return record
    }

    private func observe(
        _ record: VMRecord, in library: VMLibrary, marker: String, instruction: String,
        provisioning: VMGuestProvisioning? = nil
    ) async throws {
        let runtime = VMRuntime(library: library, record: record)
        let bootID = UUID()
        let child = try runtime.spawn(bootID: bootID, showConsole: true, offline: true, provisioning: provisioning)
        let state = output.appending(path: "base-refresh-proof-state.json")
        let evidence = output.appending(path: "base-refresh-observed-\(bootID)")
        defer {
            try? FileManager.default.removeItem(at: state)
            try? FileManager.default.removeItem(at: evidence)
        }
        do {
            let boot = try await runtime.waitForBoot(child, id: bootID)
            try #require(!boot.networkConnected)
            let observation = Observation(
                vm: record.name, pid: child.processIdentifier, bootID: bootID, marker: marker,
                instruction: "\(instruction) Then shut down from the guest’s Apple menu.")
            try JSONEncoder().encode(observation).write(to: state, options: .atomic)
            let deadline = ContinuousClock.now + .seconds(180)
            while child.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            try #require(!child.isRunning, "The guest did not shut down before the proof deadline.")
            try #require(child.terminationReason == .exit && child.terminationStatus == 0)
            try #require(runtime.hasCleanShutdown(bootID: bootID), "The proof needs a clean guest shutdown.")
            let observed = try String(contentsOf: evidence, encoding: .utf8)
            try #require(observed == "\(marker)\n", "Confirm the observed desktop marker for this boot.")
        } catch {
            try await VMGuestSetupCoordinator.stopOwnedRunner(child)
            throw error
        }
    }

    private func managerWindow(model: ManagerModel, publication: Publication) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 550),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = publication == .revision ? "AgentVM Revision Proof" : "AgentVM Separate Base Proof"
        window.contentView = NSHostingView(rootView: ManagerView(model: model))
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }
}
