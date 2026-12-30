import AppKit
import SwiftUI

struct VMSharedFoldersOverview: View {
    struct Draft {
        let original: [VMSharedFolder]
        var folders: [VMSharedFolder]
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

    private struct LiveSelection: Identifiable {
        let folder: VMSharedFolder
        let boot: VMBoot
        let runtime: VMRuntime
        var id: UUID { folder.id }
    }

    private var canAddLive: Bool {
        guard let boot, boot.shutdown == nil, boot.unconfirmedShare == nil, boot.workspace != nil,
            boot.liveGuestBuild()?.supportsWorkspace == true, boot.guestUpdateControl != nil
        else { return false }
        return record.temporaryClone != true && record.isCloneSource && record.supportsAgentVMGuest
    }

    private var saved: [VMSharedFolder] { record.sharedFolders ?? [] }

    var body: some View {
        if editable {
            VStack(alignment: .leading, spacing: 10) {
                VMSharedFoldersEditor(
                    library: library, supported: record.supportsSharedFolders, folders: editingFolders,
                    workspaceSupported: record.supportsAgentVMGuest)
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
            } else if saved.isEmpty && boot?.activeShares?.isEmpty != false && boot?.unconfirmedShare == nil {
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
                        } else if folder.project != nil {
                            Text("~/workspace/\(folder.name)").font(.caption)
                        }
                        if folder.project != nil {
                            Text(share.mountPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                VMSharedLibraryWarning(library: library, folders: saved)
                if boot != nil {
                    Text("Shut down to remove, rename or change access. Open files can lose writes on removal.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func choose(_ result: Result<URL, any Error>) {
        guard canAddLive, let boot else { return }
        do {
            var folder = try VMSharedFolder(directory: result.get())
            folder.workspace = true
            selection = .init(folder: folder, boot: boot, runtime: VMRuntime(library: library, record: record))
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
    }

    private struct LiveShareReview: View {
        let selected: LiveSelection
        let reload: () -> Void
        let dismiss: () -> Void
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
            failure ?? VMSharedFolder.nameError(in: (selected.boot.activeShares ?? []) + [folder])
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
                Picker("Duration", selection: $save) {
                    Text("This Boot Only").tag(false)
                    Text("This Boot and Future Starts").tag(true)
                }
                Text("Guest can access this Mac folder immediately. The workspace entry is a link.")
                if !readOnly {
                    Text("Guest can change and delete Mac files in this folder.").foregroundStyle(.orange)
                }
                if let issue {
                    Text(issue).foregroundStyle(.red)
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
            .onAppear { name = selected.folder.name }
        }

        private func submit() {
            busy = true
            Task {
                defer {
                    busy = false
                    reload()
                }
                do {
                    try await selected.runtime.addShare(folder, save: save, selected: selected.boot)
                    dismiss()
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private var editingFolders: Binding<[VMSharedFolder]> {
        Binding(
            get: { draft?.folders ?? saved },
            set: { folders in
                let original = draft?.original ?? saved
                draft = folders == original ? nil : Draft(original: original, folders: folders)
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
