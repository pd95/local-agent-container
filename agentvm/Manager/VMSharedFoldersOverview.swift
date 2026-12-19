import SwiftUI

struct VMSharedFoldersOverview: View {
    let record: VMRecord
    let editable: Bool
    let needsGuestSetup: Bool
    let edit: () -> Void

    @State private var unavailable: Set<UUID> = []

    private var folders: [VMSharedFolder] { record.sharedFolders ?? [] }

    private var editHint: String {
        if editable { return "Edit CPU, memory, and shared folders." }
        if needsGuestSetup { return "Finish AgentVM-Guest setup before editing these settings." }
        return "Shut down this VM to edit its settings."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Shared Folders").font(.headline)
                Button("Edit…", action: edit)
                    .accessibilityLabel("Edit VM Settings")
                    .disabled(!editable)
                    .help(editHint)
            }
            if !record.supportsSharedFolders {
                Text("Requires macOS 13 or later").foregroundStyle(.secondary)
            } else if folders.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                ForEach(folders) { folder in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Label(folder.name, systemImage: "folder")
                            Text(folder.readOnly ? "Read Only" : "Read & Write")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            if unavailable.contains(folder.id) {
                                Text("Unavailable").font(.callout).foregroundStyle(.orange)
                            }
                        }
                        Text(folder.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path)
                    }
                }
            }
        }
        .task(id: folders) {
            let checked = await Task.detached { [folders] in
                Set(folders.filter { (try? $0.resolve()) == nil }.map(\.id))
            }.value
            if !Task.isCancelled { unavailable = checked }
        }
    }
}
