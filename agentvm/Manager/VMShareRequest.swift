import Foundation

struct VMShareRequest: Codable, Sendable {
    let boot: UUID
    let revision: UUID
    let session: GuestShutdown.Session
    let folder: VMSharedFolder
    enum Action: Codable, Sendable, Equatable {
        case add(save: Bool)
        case disconnect, remove, reconnect
    }

    let action: Action
    var rememberAccess: Bool?
    var revealInFinder: Bool?

    func validate(against running: VMBoot, saved: [VMSharedFolder], in library: VMLibrary) throws {
        guard let workspace = running.workspace, boot == running.id, workspace.boot == boot,
            revision == workspace.revision, session == workspace.session, session == running.shutdownSession,
            running.liveGuestBuild()?.supportsWorkspace == true, running.unconfirmedShare == nil,
            let current = running.activeShares
        else { throw AgentVMError("The VM or its shared folders changed. Check Shared Folders and try again.") }
        guard folder.project != nil else { throw AgentVMError("Choose a workspace project.") }
        if revealInFinder == true {
            guard case .add = action else { throw AgentVMError("Only a new console share can open Finder.") }
        }
        let attached = current.contains(folder)
        let remembered = saved.contains(folder)
        switch action {
        case .add, .reconnect:
            if action == .reconnect {
                guard remembered, !attached else { throw AgentVMError("Choose a disconnected saved project.") }
            } else {
                guard !remembered else {
                    throw AgentVMError("This project is already saved. Choose Reconnect Project.")
                }
                let retired = running.retiredProjects ?? []
                guard running.mountIDs?[folder.id] == nil, !retired.contains(where: { $0.id == folder.id }) else {
                    throw AgentVMError("Choose the project again to get a new connection.")
                }
            }
            let others = current + saved.filter { !current.contains($0) && $0 != folder }
            try VMSharedFolder.validateNames(others + [folder])
            try folder.validateProject(in: library, alongside: others)
        case .disconnect:
            guard attached else { throw AgentVMError("This project is no longer connected.") }
        case .remove:
            guard remembered else { throw AgentVMError("Use Disconnect for a project shared only for this boot.") }
        }
        if attached, action == .disconnect || action == .remove {
            guard (running.retiredProjects?.count ?? 0) < GuestWorkspace.limit else {
                throw AgentVMError("Wait for Guest to finish cleaning up earlier projects.")
            }
        }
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
    func addShare(
        _ folder: VMSharedFolder, save: Bool, selected: VMBoot?, rememberAccess: Bool = false,
        revealInFinder: Bool = false
    ) async throws {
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
            try updateSharedFolders(
                saved + [folder], replacing: saved, rememberAccess: rememberAccess ? folder.readOnly : nil)
            return
        }
        try await changeShare(
            folder, action: .add(save: save), selected: selected, rememberAccess: rememberAccess,
            revealInFinder: revealInFinder)
    }

    func changeShare(
        _ folder: VMSharedFolder, action: VMShareRequest.Action, selected: VMBoot, rememberAccess: Bool = false,
        revealInFinder: Bool = false
    ) async throws {
        guard let workspace = selected.workspace, let current = status(), current.id == selected.id,
            let path = current.guestUpdateControl
        else {
            throw AgentVMError("Wait for Guest to connect or update AgentVM-Guest. You can also share after shutdown.")
        }
        let request = VMShareRequest(
            boot: selected.id, revision: workspace.revision, session: workspace.session, folder: folder, action: action,
            rememberAccess: rememberAccess ? true : nil, revealInFinder: revealInFinder ? true : nil)
        try request.validate(against: current, saved: record.sharedFolders ?? [], in: library)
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
        guard let running = status(), running.id == selected.id, running.unconfirmedShare == nil,
            let active = running.activeShares, running.workspace?.revision != workspace.revision,
            let savedRecord = try? library.read(VMRecord.self, from: directory.appending(path: "vm.json"))
        else { throw AgentVMError("Could not confirm the change. Check Shared Folders before trying again.") }
        let saved = savedRecord.sharedFolders?.contains(folder) == true
        let attached = active.contains(folder)
        switch action {
        case .add(let save) where attached && saved == save: return
        case .reconnect where attached && saved: return
        case .disconnect where !attached && saved == (record.sharedFolders?.contains(folder) == true): return
        case .remove where !attached && !saved: return
        default:
            let now = attached ? "Attached" : "Disconnected"
            let future = saved ? "saved for future starts" : "not saved"
            throw AgentVMError("\(now), \(future). Check Shared Folders before trying again.")
        }
    }
}
