import AppKit
import SwiftUI

struct VMSharedFolderSource: View {
    let folder: VMSharedFolder

    @State private var unavailable = false

    var body: some View {
        Button(action: openInFinder) {
            HStack(spacing: 4) {
                Text(folder.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "arrow.up.forward.app")
            }
        }
        .buttonStyle(.link)
        .font(.caption)
        .accessibilityLabel("Open \(folder.name) in Finder")
        .help(unavailable ? "Folder unavailable: \(folder.path)" : "Open in Finder: \(folder.path)")
        .disabled(unavailable)
        .task(id: folder.bookmark) {
            let available = await Task.detached { [folder] in (try? folder.resolve(readOnly: true)) != nil }.value
            if !Task.isCancelled { unavailable = !available }
        }
        if unavailable {
            Text("Unavailable").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func openInFinder() {
        guard let directory = try? folder.resolve(readOnly: true) else {
            unavailable = true
            return
        }
        if !NSWorkspace.shared.open(directory) { unavailable = true }
    }
}
