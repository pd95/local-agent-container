import AppKit
import SwiftUI

struct VMInstallerFields: View {
    @Binding var draft: VMInstallerDraft
    var limitListHeight = true
    var replacement: VMInstallerSelection?
    @State private var choosingItems = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            additionalFiles
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private var additionalFiles: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Additional Files", isOn: $draft.includesAdditionalFiles)
                    .disabled(replacement != nil)
                    .onChange(of: draft.includesAdditionalFiles) { _, _ in problem = nil }
                Spacer()
                if draft.includesAdditionalFiles {
                    Button("Add Files or Folders…", action: chooseAdditionalFiles)
                        .disabled(choosingItems)
                }
            }
            if draft.includesAdditionalFiles, !draft.additionalFiles.isEmpty {
                if limitListHeight {
                    ScrollView { additionalRows }
                        .frame(height: min(CGFloat(draft.additionalFiles.count) * 26, 112))
                } else {
                    additionalRows
                }
                Text("Available read-only in My Shared Files → AgentVM Installers → Additional Files for this boot.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .filesDropTarget(enabled: !choosingItems, accept: acceptAdditionalFiles)
    }

    private var additionalRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(draft.additionalFiles, id: \.self) { url in
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                HStack {
                    Label(url.lastPathComponent, systemImage: isDirectory ? "folder" : "doc")
                        .lineLimit(1).truncationMode(.middle).help(url.path)
                    Spacer()
                    Button("Remove \(url.lastPathComponent)", systemImage: "minus.circle") {
                        draft.additionalFiles.removeAll { $0 == url }
                        problem = nil
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
                .frame(minHeight: 22)
            }
        }
        .padding(.leading, 21)
    }

    private func acceptAdditionalFiles(_ result: Result<[URL], any Error>) {
        do {
            let urls = try result.get()
            let selection = draft.additionalFiles + urls.filter { !draft.additionalFiles.contains($0) }
            try VMInstallerSelection.validateAdditionalFiles(selection)
            draft.additionalFiles = selection
            draft.includesAdditionalFiles = true
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func chooseAdditionalFiles() {
        guard !choosingItems, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        choosingItems = true
        panel.beginSheetModal(for: window) { response in
            choosingItems = false
            guard response == .OK, window.isVisible, draft.includesAdditionalFiles else { return }
            acceptAdditionalFiles(.success(panel.urls))
        }
    }
}
