import Foundation

struct VMShareStatus {
    let folder: VMSharedFolder
    let saved: Bool
    let boot: VMBoot?

    var attached: Bool { boot?.activeShares?.contains(folder) == true }

    var actions: [VMShareRequest.Action] {
        guard folder.project != nil, let boot, boot.workspace != nil, boot.unconfirmedShare == nil,
            boot.liveGuestBuild()?.supportsWorkspace == true, boot.shutdown == nil
        else { return [] }
        if attached { return saved ? [.disconnect, .remove] : [.disconnect] }
        return saved ? [.reconnect, .remove] : []
    }

    func explanation(for action: VMShareRequest.Action) -> String {
        let warning =
            "The project mapping is removed immediately. Save and close files first. Open writes may fail. "
            + "The Mac folder stays in place."
        switch action {
        case .disconnect:
            return warning + (saved ? " The project will return on the next start." : " This share ends now.")
        case .remove:
            let detail = attached ? warning : "The Mac folder stays in place."
            return detail + " Future starts will omit this project."
        case .reconnect:
            return "Grant \(access) again for this boot. Reopen the project in Guest to use the new connection."
        case .add: return ""
        }
    }

    static func all(for record: VMRecord, boot: VMBoot?) -> [Self] {
        let saved = record.sharedFolders ?? []
        var shares = saved.map { Self(folder: $0, saved: true, boot: boot) }
        let current = (boot?.activeShares ?? []) + (boot?.disconnectedShares ?? [])
        for folder in current + [boot?.unconfirmedShare].compactMap({ $0 }) {
            if !saved.contains(folder) { shares.append(Self(folder: folder, saved: false, boot: boot)) }
        }
        return shares
    }

    var path: String? {
        guard let boot, boot.unconfirmedShare != folder, boot.activeShares?.contains(folder) == true
        else { return nil }
        guard let project = folder.project else { return mountPath }
        guard let report = boot.liveProjects(), report.states[project.id] == .ready else { return nil }
        return report.root + "/" + project.name
    }

    var mountPath: String {
        GuestDeveloperToolsJob.guestVolume.path + "/" + (boot?.mountName(for: folder) ?? folder.mountName)
    }
    var lifetime: String {
        if saved { return "Saved" }
        return attached ? "This boot only" : "Not saved"
    }
    var access: String { folder.readOnly ? "Read Only" : "Read & Write" }

    var status: String {
        guard let boot else { return "On next start" }
        if boot.unconfirmedShare == folder { return "Access unconfirmed. Shut down to review sharing." }
        guard boot.activeShares?.contains(folder) == true else {
            if boot.disconnectedShares?.contains(folder) == true {
                return "Disconnected · Workspace link cleanup pending"
            }
            return "Disconnected for this boot"
        }
        guard let project = folder.project else { return "Attached · My Shared Files" }
        if !boot.guestIsConnected() { return "Attached · Waiting for Guest" }
        if let report = boot.liveGuestBuild(), report.supportsWorkspace != true {
            return "Attached · Update AgentVM-Guest for workspace links."
        }
        switch boot.liveProjects()?.states[project.id] {
        case .ready: return "Workspace link verified"
        case .collision: return "Attached · Item already exists at ~/workspace/\(folder.name). Rename after shutdown."
        case .blocked: return "Attached · Check ownership and access to ~/workspace in Guest."
        case .unavailable: return "Attached · Guest cannot see the folder yet. Check again or restart."
        case nil: return "Attached · Checking workspace link"
        }
    }

    func printStatus() {
        print("\(folder.name) · \(access) · \(lifetime) · \(status)")
        print("  Mac: \(folder.path)")
        if let path { print("  Guest: \(path)") }
        if folder.project != nil && path == nil && (boot == nil || (attached && boot?.unconfirmedShare != folder)) {
            print("  Planned link: ~/workspace/\(folder.name)")
        }
        if folder.project != nil && attached && boot?.unconfirmedShare != folder {
            print("  My Shared Files: \(mountPath)")
        }
    }
}

@MainActor
enum VMShareCommand {
    static func run(_ args: [String], library: VMLibrary) async throws {
        guard args.count >= 3, args[1] == "--name" else {
            throw AgentVMError("Specify the VM with --name NAME. See agentctl vm --help for share commands.")
        }
        let record = try VMCommand.findVM(named: args[2], in: library.records(), library: library)
        let runtime = VMRuntime(library: library, record: record)
        let options = Array(args.dropFirst(3))
        switch args[0] {
        case "list" where options.isEmpty:
            list(runtime)
        case "verify" where options.count == 4 && options[0] == "--share-name" && options[2] == "--file":
            let count = try await VMShareVerification.check(runtime, share: options[1], relative: options[3])
            print("Saved bytes match for \(options[3]) after \(count) Guest read(s).")
        case "add":
            let selection = try parseAdd(options)
            let boot = runtime.status()
            try await runtime.addShare(selection.folder, save: selection.save, selected: boot)
            if let boot {
                try await showLiveResult(runtime, boot: boot, selection: selection)
            } else {
                VMShareStatus(folder: selection.folder, saved: true, boot: nil).printStatus()
            }
        case "disconnect", "remove", "reconnect":
            try await change(args[0], options: options, in: runtime)
        default:
            throw AgentVMError("See agentctl vm --help for share commands.")
        }
    }

    private static func change(_ command: String, options: [String], in runtime: VMRuntime) async throws {
        guard options.count >= 2, options[0] == "--share-name",
            options.count == 2 || (options.count == 3 && options[2] == "--confirm")
        else { throw AgentVMError("Use vm share \(command) --name NAME --share-name NAME. See vm --help.") }
        let name = options[1]
        let saved = runtime.record.sharedFolders ?? []
        guard let boot = runtime.status() else {
            guard command == "remove", options.count == 2 else {
                throw AgentVMError("This operation requires a running VM. Use remove without --confirm when stopped.")
            }
            guard let folder = saved.first(where: { $0.name == name }) else {
                throw AgentVMError("Choose a saved folder from vm share list. This-boot shares end at shutdown.")
            }
            try runtime.updateSharedFolders(saved.filter { $0.id != folder.id }, replacing: saved)
            print("Removed “\(folder.name)” from future starts. Mac files are intact.")
            return
        }
        let rows = VMShareStatus.all(for: runtime.record, boot: boot)
        let action: VMShareRequest.Action
        switch command {
        case "disconnect": action = .disconnect
        case "reconnect": action = .reconnect
        default: action = .remove
        }
        guard let share = rows.first(where: { $0.folder.name == name && $0.actions.contains(action) }) else {
            throw AgentVMError("Check vm share list. Live changes require a connected Guest and an eligible project.")
        }
        guard options.count == 3 else {
            throw AgentVMError(share.explanation(for: action) + " Repeat with --confirm to \(command) “\(name)”.")
        }
        try await runtime.changeShare(share.folder, action: action, selected: boot)
        if action == .reconnect {
            try await showLiveResult(runtime, boot: boot, selection: (folder: share.folder, save: true))
        } else {
            let saved = share.saved ? "Saved for next start." : ""
            let future = action == .remove ? "Removed from future starts." : saved
            print("Disconnected “\(name)”. \(future) Mac files are intact.")
            if runtime.status()?.disconnectedShares?.contains(share.folder) == true {
                print("Workspace link cleanup pending. Check vm share list.")
            }
        }
    }

    static func list(_ runtime: VMRuntime) {
        let shares = VMShareStatus.all(for: runtime.record, boot: runtime.status())
        if shares.isEmpty { print("No shared folders.") }
        for share in shares { share.printStatus() }
    }

    static func parseAdd(_ options: [String]) throws -> (folder: VMSharedFolder, save: Bool) {
        var path: String?
        var name: String?
        var write = false
        var save = true
        var rest = options[...]
        while let option = rest.popFirst() {
            switch option {
            case "--folder" where path == nil: path = rest.popFirst()
            case "--share-name" where name == nil:
                guard let value = rest.popFirst() else { throw AgentVMError("Provide a share name.") }
                name = value
            case "--read-write" where !write: write = true
            case "--this-boot" where save: save = false
            default: throw AgentVMError("Check the share options with agentctl vm --help.")
            }
        }
        guard let path, !path.isEmpty else { throw AgentVMError("Provide a Mac folder with --folder PATH.") }
        var folder = try VMSharedFolder(
            directory: URL(filePath: path, directoryHint: .isDirectory), name: name, readOnly: !write)
        folder.workspace = true
        try VMSharedFolder.validateNames([folder])
        return (folder, save)
    }

    private static func showLiveResult(
        _ runtime: VMRuntime, boot: VMBoot, selection: (folder: VMSharedFolder, save: Bool)
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while true {
            guard let current = runtime.status(), current.id == boot.id,
                current.activeShares?.contains(selection.folder) == true
            else { throw AgentVMError("The boot changed after sharing. Check vm share list before trying again.") }
            let status = VMShareStatus(folder: selection.folder, saved: selection.save, boot: current)
            let collision = current.liveProjects()?.states[selection.folder.id] == .collision
            if status.path != nil || .now >= deadline || collision {
                status.printStatus()
                if status.path == nil {
                    print("Workspace link unverified. Check vm share list before using the project.")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }
}
