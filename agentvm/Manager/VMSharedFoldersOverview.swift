import AppKit
import SwiftUI

struct VMSharedFoldersOverview: View {
    struct Draft {
        let original: [VMSharedFolder]
        var folders: [VMSharedFolder]
        var additions: Set<UUID> = []
        var lastAdded: VMSharedFolder? { folders.last { additions.contains($0.id) } }

        mutating func selected(_ id: UUID, replacing prior: UUID?) {
            if let prior, additions.remove(prior) == nil { return }
            additions.insert(id)
        }
    }

    let record: VMRecord
    let library: VMLibrary
    let editable: Bool
    let boot: VMBoot?
    @Binding var draft: Draft?
    let apply: (Draft) throws -> Void
    let reload: () -> Void

    @State private var problem: String?
    @State private var choosing = false
    @State private var selection: LiveSelection?
    @State private var confirmation: LiveAction?
    @State private var busy = false

    private struct LiveAction {
        let runtime: VMRuntime
        let share: VMShareStatus
        let action: VMShareRequest.Action

        var title: String {
            let name = share.folder.name
            switch action {
            case .disconnect: return "Disconnect “\(name)” for this boot?"
            case .remove: return "Remove “\(name)” from this VM?"
            case .reconnect: return "Reconnect “\(name)”?"
            case .add: return "Share “\(name)”?"
            }
        }
    }

    struct LiveSelection: Identifiable {
        let folder: VMSharedFolder
        let boot: VMBoot
        let runtime: VMRuntime
        var id: UUID { folder.id }

        init(directory: URL, boot: VMBoot, runtime: VMRuntime) throws {
            var folder = try VMSharedFolder(directory: directory)
            folder.readOnly = runtime.record.newFolderReadOnly
            folder.workspace = true
            self.folder = folder
            self.boot = boot
            self.runtime = runtime
        }
    }

    private var canAddLive: Bool {
        guard let boot, boot.shutdown == nil, boot.unconfirmedShare == nil, boot.workspace != nil,
            boot.liveGuestBuild()?.supportsWorkspace == true, boot.guestUpdateControl != nil
        else { return false }
        return !busy && record.temporaryClone != true && record.isCloneSource && record.supportsAgentVMGuest
    }

    private var saved: [VMSharedFolder] { record.sharedFolders ?? [] }

    var body: some View {
        if editable {
            VStack(alignment: .leading, spacing: 10) {
                VMSharedFoldersEditor(
                    library: library, supported: record.supportsSharedFolders, folders: editingFolders,
                    workspaceSupported: record.supportsAgentVMGuest, newFolderReadOnly: record.newFolderReadOnly,
                    onFolderSelected: { draft?.selected($0, replacing: $1) })
                if let draft {
                    HStack {
                        Button("Cancel", action: discardDraft)
                        Button("Apply") { applyDraft(draft) }
                            .buttonStyle(.borderedProminent)
                            .disabled(VMSharedFolder.nameError(in: draft.folders) != nil)
                    }
                }
                if let problem {
                    Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            ScrollViewReader { proxy in
                savedFolders
                    .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder], onCompletion: choose)
                    .onChange(of: selection?.id) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
            }
            .alert(
                confirmation?.title ?? "Shared Folders",
                isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                presenting: confirmation
            ) { choice in
                Button("Cancel", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
                if choice.action == .reconnect {
                    Button("Reconnect") { submit(choice) }
                } else {
                    Button(choice.action == .remove ? "Remove" : "Disconnect", role: .destructive) { submit(choice) }
                }
            } message: { choice in
                Text(
                    "\(choice.runtime.record.name)\n\(choice.share.folder.path)\n\n"
                        + choice.share.explanation(for: choice.action))
            }
        }
    }

    private var savedFolders: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Shared Folders").font(.headline)
                Spacer()
                if boot != nil, record.supportsAgentVMGuest {
                    Button("Add Folder…", systemImage: "plus") { choosing = true }
                        .disabled(!canAddLive || selection != nil)
                }
            }
            .fileDropTarget(enabled: canAddLive && !choosing && selection == nil, accept: choose)
            if let selection {
                LiveShareReview(selected: selection, reload: reload, dismiss: { self.selection = nil })
                    .id(selection.id)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            if boot != nil, record.supportsAgentVMGuest, !canAddLive, record.temporaryClone != true {
                Text("To share now, connect or update AgentVM-Guest and finish setup.").foregroundStyle(.secondary)
            }
            if !record.supportsSharedFolders {
                Text("Requires macOS 13 or later").foregroundStyle(.secondary)
            } else if VMShareStatus.all(for: record, boot: boot).isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                ForEach(VMShareStatus.all(for: record, boot: boot), id: \.folder.id) { share in
                    let folder = share.folder
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Label(folder.name, systemImage: "folder")
                            Spacer()
                            Text("\(share.access) · \(share.lifetime)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        VMSharedFolderSource(folder: folder)
                        Text(share.status).font(.caption).foregroundStyle(.secondary)
                        if let path = share.path {
                            HStack {
                                Text(path).textSelection(.enabled)
                                Spacer()
                                Button("Copy Guest Path", systemImage: "doc.on.doc") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(path, forType: .string)
                                }
                                .labelStyle(.iconOnly)
                                .help("Copy Guest Path")
                            }
                        } else if folder.project != nil && share.attached && boot?.unconfirmedShare != folder {
                            Text("~/workspace/\(folder.name)").font(.caption)
                        }
                        if folder.project != nil && share.attached && boot?.unconfirmedShare != folder {
                            Text(share.mountPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if !share.actions.isEmpty {
                            HStack {
                                if share.attached {
                                    Button("Disconnect Project…") { review(share, .disconnect) }
                                } else {
                                    Button("Reconnect Project…") { review(share, .reconnect) }
                                }
                                if share.saved {
                                    Button("Remove…") { review(share, .remove) }
                                }
                            }
                            .disabled(!canAddLive || selection != nil)
                        }
                    }
                }
                VMSharedLibraryWarning(library: library, folders: saved)
                if boot != nil {
                    Text("Save and close files before disconnecting. Shut down to rename or change access.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func review(_ share: VMShareStatus, _ action: VMShareRequest.Action) {
        confirmation = .init(runtime: VMRuntime(library: library, record: record), share: share, action: action)
    }

    private func submit(_ choice: LiveAction) {
        guard let selected = choice.share.boot else { return }
        busy = true
        problem = nil
        Task {
            defer {
                busy = false
                reload()
            }
            do {
                try await choice.runtime.changeShare(choice.share.folder, action: choice.action, selected: selected)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func choose(_ result: Result<URL, any Error>) {
        guard canAddLive, let boot else { return }
        do {
            let runtime = VMRuntime(library: library, record: record)
            selection = try .init(directory: result.get(), boot: boot, runtime: runtime)
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
    }

    struct LiveShareReview: View {
        let selected: LiveSelection
        let reload: () -> Void
        let dismiss: () -> Void
        var revealInFinder = false
        @State private var name = ""
        @State private var readOnly = true
        @State private var save = true
        @State private var busy = false
        @State private var failure: String?

        private var folder: VMSharedFolder {
            var folder = selected.folder
            folder.name = name
            folder.readOnly = readOnly
            return folder
        }

        private var issue: String? {
            let known = VMShareStatus.all(for: selected.runtime.record, boot: selected.boot)
            let folders = known.filter { $0.saved || $0.attached }.map(\.folder)
            return failure ?? VMSharedFolder.nameError(in: folders + [folder])
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                Text("Share with \(selected.runtime.record.name)").font(.headline)
                Text(selected.folder.path).textSelection(.enabled)
                TextField("Guest Name", text: $name)
                Text("~/workspace/\(name)").foregroundStyle(.secondary)
                Picker("Access", selection: $readOnly) {
                    Text("Read Only").tag(true)
                    Text("Read & Write").tag(false)
                }
                if !readOnly && !selected.folder.readOnly {
                    Text("Last used on this VM").font(.caption).foregroundStyle(.secondary)
                }
                Picker("Duration", selection: $save) {
                    Text("This Boot Only").tag(false)
                    Text("This Boot and Future Starts").tag(true)
                }
                Text("Guest can access this Mac folder immediately. The workspace entry is a link.")
                if revealInFinder {
                    Text("Guest will open the folder in Finder after verifying the link.")
                }
                if !readOnly {
                    Text("Guest can change and delete Mac files in this folder.").foregroundStyle(.orange)
                }
                if let issue {
                    Text(issue).foregroundStyle(.red)
                }
                if busy {
                    ProgressView(revealInFinder ? "Sharing and checking the Guest link…" : "Sharing…")
                        .controlSize(.small)
                }
                HStack {
                    Spacer()
                    Button(failure == nil ? "Cancel" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(save ? "Save & Share Now" : "Share Now") { submit() }
                        .buttonStyle(.borderedProminent)
                        .disabled(issue != nil)
                }
            }
            .padding(12).background(.quaternary, in: .rect(cornerRadius: 8))
            .disabled(busy)
            .onAppear {
                name = selected.folder.name
                readOnly = selected.folder.readOnly
                save = !revealInFinder
            }
        }

        private func submit() {
            busy = true
            Task {
                defer {
                    busy = false
                    reload()
                }
                do {
                    try await selected.runtime.addShare(
                        folder, save: save, selected: selected.boot, rememberAccess: true,
                        revealInFinder: revealInFinder)
                    if revealInFinder { try await waitForFinder() }
                    dismiss()
                } catch {
                    failure = error.localizedDescription
                }
            }
        }

        private func waitForFinder() async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            let runtime = selected.runtime
            let project = folder
            while .now < deadline, let boot = runtime.status(), boot.id == selected.boot.id,
                boot.shutdownSession == selected.boot.shutdownSession, boot.activeShares?.contains(project) == true,
                let backing = boot.project(for: project)?.connection, boot.workspace?.reveal == backing
            {
                let share = VMShareStatus(folder: project, saved: save, boot: boot)
                if let path = share.path, let opened = boot.liveProjects()?.opened {
                    if opened { return }
                    throw AgentVMError("Folder shared. Guest could not open Finder. Open \(path) in Guest.")
                }
                if let state = boot.liveProjects()?.states[project.id], state == .blocked || state == .collision {
                    throw AgentVMError("Folder shared. Finder did not open. \(share.status)")
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("Folder shared. Could not confirm Finder opened. Check the path in Shared Folders.")
        }
    }

    private var editingFolders: Binding<[VMSharedFolder]> {
        Binding(
            get: { draft?.folders ?? saved },
            set: { folders in
                let original = draft?.original ?? saved
                let additions = draft?.additions ?? []
                draft = folders == original ? nil : Draft(original: original, folders: folders, additions: additions)
                problem = nil
            })
    }

    private func discardDraft() {
        draft = nil
        problem = nil
    }

    private func applyDraft(_ draft: Draft) {
        do {
            try apply(draft)
            discardDraft()
        } catch {
            problem = error.localizedDescription
        }
    }
}
