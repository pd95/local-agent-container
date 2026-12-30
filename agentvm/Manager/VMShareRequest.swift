import Foundation

struct VMShareRequest: Codable, Sendable {
    let boot: UUID
    let revision: UUID
    let session: GuestShutdown.Session
    let folder: VMSharedFolder
    let save: Bool

    func validate(against running: VMBoot, in library: VMLibrary) throws {
        guard let workspace = running.workspace, boot == running.id, workspace.boot == boot,
            revision == workspace.revision, session == workspace.session, session == running.shutdownSession,
            running.liveGuestBuild()?.supportsWorkspace == true, running.unconfirmedShare == nil,
            let current = running.activeShares
        else { throw AgentVMError("The VM or its shared folders changed. Check Shared Folders and try again.") }
        guard folder.project != nil else { throw AgentVMError("Choose a workspace project.") }
        try VMSharedFolder.validateNames(current + [folder])
        try folder.validateProject(in: library, alongside: current)
    }
}

struct VMShareReply: Codable, Sendable {
    var problem: String?
}

extension VMSharedFolder {
    func validateProject(in library: VMLibrary, alongside others: [VMSharedFolder]) throws {
        let source = try resolve()
        let root = Self.physicalDirectory(library.root) ?? library.root.resolvingSymlinksInPath()
        func overlaps(_ other: String) -> Bool {
            let a = source.pathComponents
            let b = URL(filePath: other, directoryHint: .isDirectory).pathComponents
            return a.starts(with: b) || b.starts(with: a)
        }
        guard !overlaps(root.path) else {
            throw AgentVMError("Choose a project outside the AgentVM library that does not contain the library.")
        }
        guard !others.contains(where: { overlaps($0.path) }) else {
            throw AgentVMError("Choose a folder outside existing shares. Overlapping folders can bypass Read Only.")
        }
    }
}

extension VMRuntime {
    func addShare(_ folder: VMSharedFolder, save: Bool, selected: VMBoot?) async throws {
        let saved = record.sharedFolders ?? []
        guard record.isCloneSource, record.supportsSharedFolders else {
            throw AgentVMError("Choose an ordinary VM with macOS 13 or later.")
        }
        guard folder.project == nil || record.supportsAgentVMGuest else {
            throw AgentVMError("Workspace projects require macOS 15 or later. Use Shared Folders in Manager.")
        }
        try folder.validateProject(in: library, alongside: saved)
        guard let selected else {
            guard save else { throw AgentVMError("Start the VM before sharing for this boot only.") }
            try updateSharedFolders(saved + [folder], replacing: saved)
            return
        }
        guard let workspace = selected.workspace, let current = status(), current.id == selected.id,
            let path = current.guestUpdateControl
        else {
            throw AgentVMError("Wait for Guest to connect or update AgentVM-Guest. You can also share after shutdown.")
        }
        let request = VMShareRequest(
            boot: selected.id, revision: workspace.revision, session: workspace.session, folder: folder, save: save)
        try request.validate(against: current, in: library)
        let approval = VMGuestUpdateController.Approval(vm: record.id, action: .addShare(request))
        let reply = try await GuestSocketIO.perform {
            Result {
                let deadline = ContinuousClock.now + .seconds(3)
                let peer = try VMGuestCommandLocal.connectPeer(
                    path: path, endpoint: VMGuestUpdateController.endpoint, deadline: deadline)
                defer { close(peer) }
                let limit = VMGuestUpdateController.maximumBytes
                guard GuestSocketIO.writeMessage(approval, on: peer, deadline: deadline, limit: limit),
                    let reply = GuestSocketIO.readMessage(VMShareReply.self, on: peer, deadline: deadline)
                else { return nil as VMShareReply? }
                return reply
            }
        }.get()
        if let problem = reply?.problem { throw AgentVMError(problem) }
        guard let running = status(), running.id == selected.id, running.activeShares?.contains(folder) == true else {
            let savedRecord = try? library.read(VMRecord.self, from: directory.appending(path: "vm.json"))
            if savedRecord?.sharedFolders?.contains(folder) == true {
                throw AgentVMError("Saved for future starts. Check Shared Folders for this boot before trying again.")
            }
            throw AgentVMError("Could not confirm sharing. Check Shared Folders before trying again.")
        }
    }
}
