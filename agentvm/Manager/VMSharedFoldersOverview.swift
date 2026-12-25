import SwiftUI

struct VMSharedFoldersOverview: View {
    struct Draft {
        let original: [VMSharedFolder]
        var folders: [VMSharedFolder]
    }

    let record: VMRecord
    let library: VMLibrary
    let editable: Bool
    @Binding var draft: Draft?
    let apply: (Draft) throws -> Void

    @State private var problem: String?

    private var saved: [VMSharedFolder] { record.sharedFolders ?? [] }

    var body: some View {
        if editable {
            VStack(alignment: .leading, spacing: 10) {
                VMSharedFoldersEditor(
                    library: library, supported: record.supportsSharedFolders, folders: editingFolders)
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
            savedFolders
        }
    }

    private var savedFolders: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Shared Folders").font(.headline)
            if !record.supportsSharedFolders {
                Text("Requires macOS 13 or later").foregroundStyle(.secondary)
            } else if saved.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                ForEach(saved) { folder in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Label(folder.name, systemImage: "folder")
                            Spacer()
                            Text(folder.readOnly ? "Read Only" : "Read & Write")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        VMSharedFolderSource(folder: folder)
                    }
                }
                VMSharedLibraryWarning(library: library, folders: saved)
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
