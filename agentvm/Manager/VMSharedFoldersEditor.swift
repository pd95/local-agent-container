import SwiftUI
import UniformTypeIdentifiers

struct VMSharedFoldersEditor: View {
    let library: VMLibrary
    let supported: Bool?
    @Binding var folders: [VMSharedFolder]
    var limitListHeight = true
    var workspaceSupported = false
    var newFolderReadOnly = true
    var onFolderSelected: (UUID, UUID?) -> Void = { _, _ in }

    @State private var choosing = false
    @State private var replacing: UUID?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Shared Folders").font(.headline)
                Spacer()
                Button("Add Folder…", systemImage: "plus") { pickFolder() }
                    .disabled(supported != true)
            }
            .fileDropTarget(enabled: supported == true && !choosing) { chooseFolder($0, replacing: nil) }
            if supported != true {
                let hint = supported == nil ? "Choose a restore image first." : "Requires macOS 13 or later in the VM."
                Text(hint).foregroundStyle(.secondary)
            }
            if folders.isEmpty, supported == true {
                Text("None").foregroundStyle(.secondary)
            } else if !folders.isEmpty, limitListHeight {
                ScrollView { folderRows }.frame(maxHeight: 160)
            } else if !folders.isEmpty {
                folderRows
            }
            if let issue = problem ?? VMSharedFolder.nameError(in: folders) {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if folders.contains(where: { !$0.readOnly }) {
                Text("Read & Write lets Guest change and delete Mac files in these folders.")
                    .font(.caption).foregroundStyle(.orange)
            }
            VMSharedLibraryWarning(library: library, folders: folders)
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            defer { replacing = nil }
            chooseFolder(result, replacing: replacing)
        }
        .onChange(of: folders) { _, _ in problem = nil }
    }

    private var folderRows: some View {
        VStack(spacing: 10) {
            ForEach($folders) { $folder in
                folderRow($folder)
            }
        }
        .padding(.vertical, 2)
    }

    private func folderRow(_ folder: Binding<VMSharedFolder>) -> some View {
        let value = folder.wrappedValue
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("Guest Name", text: folder.name)
                    .textFieldStyle(.roundedBorder)
                if value.project != nil {
                    Text("~/workspace/\(value.name)").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    VMSharedFolderSource(folder: value)
                    Button("Change…") { pickFolder(replacing: value.id) }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(supported != true)
                        .accessibilityLabel("Change Mac folder for \(value.name)")
                }
                .fileDropTarget(enabled: supported == true && !choosing) { chooseFolder($0, replacing: value.id) }
            }
            Picker("Access", selection: folder.readOnly) {
                Text("Read Only").tag(true)
                Text("Read & Write").tag(false)
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Access for \(value.name)")
            Button("Remove Share", systemImage: "minus.circle") { folders.removeAll { $0.id == value.id } }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Remove Share")
                .accessibilityLabel("Remove \(value.name) share")
        }
    }

    private func pickFolder(replacing id: UUID? = nil) {
        replacing = id
        choosing = true
    }

    private func chooseFolder(_ result: Result<URL, any Error>, replacing id: UUID?) {
        guard supported == true else { return }
        do {
            let url = try result.get()
            if let id {
                guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
                let previous = folders[index]
                var replacement = try VMSharedFolder(
                    directory: url, name: previous.name, readOnly: previous.readOnly,
                    id: previous.project == nil ? previous.id : UUID())
                replacement.workspace = previous.workspace
                folders[index] = replacement
                onFolderSelected(replacement.id, previous.id)
            } else {
                var folder = try VMSharedFolder(directory: url)
                folder.readOnly = newFolderReadOnly
                folder.workspace = workspaceSupported
                folders.append(folder)
                onFolderSelected(folder.id, nil)
            }
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
    }
}

struct VMSharedLibraryWarning: View {
    let library: VMLibrary
    let folders: [VMSharedFolder]

    var body: some View {
        ForEach(folders.filter { $0.containsLibrary(library) }) { folder in
            let detail = folder.readOnly ? "read" : "read and change"
            Label(
                "“\(folder.name)” includes the AgentVM library. This VM can \(detail) other VM files and transfers.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
