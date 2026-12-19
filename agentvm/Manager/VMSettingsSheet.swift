import SwiftUI
import UniformTypeIdentifiers

struct VMSettingsSheet: View {
    let record: VMRecord
    let save: (Int, Int, [VMSharedFolder]) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var cpu: String
    @State private var memory: String
    @State private var folders: [VMSharedFolder]
    @State private var choosing = false
    @State private var replacing: UUID?
    @State private var problem: String?

    private let bounds: VMResourceBounds?

    init(record: VMRecord, save: @escaping (Int, Int, [VMSharedFolder]) throws -> Void) {
        self.record = record
        self.save = save
        _cpu = State(initialValue: String(record.cpuCount))
        _memory = State(initialValue: String(record.memoryGiB))
        _folders = State(initialValue: record.sharedFolders ?? [])
        bounds = try? VMResourceBounds.host(minimum: record.resourceMinimum())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("VM Settings").font(.title2.bold())
                Text(record.name).foregroundStyle(.secondary)
            }
            Form {
                VMResourceField(title: "CPU Cores", bounds: bounds?.cpuCount, text: $cpu)
                VMResourceField(title: "Memory (GiB)", bounds: bounds?.memoryGiB, text: $memory)
            }
            .formStyle(.columns)
            if bounds == nil {
                Text("This Mac cannot provide the required resources for this VM.").foregroundStyle(.red)
            }
            Divider()
            folderEditor
            if let issue = problem ?? invalidFolderNames {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Changes apply the next time this VM starts.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: saveSettings)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(width: 560)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder], onCompletion: chooseFolder)
        .onChange(of: folders) { _, _ in problem = nil }
    }

    private var folderEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Shared Folders").font(.headline)
                Spacer()
                Button("Add Folder…", systemImage: "plus") { pickFolder() }
                    .disabled(!record.supportsSharedFolders)
            }
            if !record.supportsSharedFolders {
                Text("Shared folders require macOS 13 or later in the VM.")
                    .foregroundStyle(.secondary)
            } else if folders.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach($folders) { $folder in
                            folderRow($folder)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private func folderRow(_ folder: Binding<VMSharedFolder>) -> some View {
        let value = folder.wrappedValue
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("Guest Name", text: folder.name)
                    .textFieldStyle(.roundedBorder)
                Text(value.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(value.path)
            }
            Picker("Access", selection: folder.readOnly) {
                Text("Read Only").tag(true)
                Text("Read & Write").tag(false)
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Access for \(value.name)")
            Menu("Folder Actions", systemImage: "ellipsis.circle") {
                Button("Choose Another Folder…") { pickFolder(replacing: value.id) }
                Button("Remove Share", role: .destructive) { folders.removeAll { $0.id == value.id } }
            }
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for \(value.name)")
        }
    }

    private var invalidFolderNames: String? {
        do {
            try VMSharedFolder.validateNames(folders)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var canSave: Bool {
        guard let bounds, let cpuCount = Int(cpu), let memoryGiB = Int(memory) else { return false }
        return bounds.cpuCount.contains(cpuCount) && bounds.memoryGiB.contains(memoryGiB) && invalidFolderNames == nil
    }

    private func pickFolder(replacing id: UUID? = nil) {
        replacing = id
        choosing = true
    }

    private func chooseFolder(_ result: Result<URL, any Error>) {
        defer { replacing = nil }
        do {
            let url = try result.get()
            if let index = folders.firstIndex(where: { $0.id == replacing }) {
                let previous = folders[index]
                folders[index] = try VMSharedFolder(
                    directory: url, name: previous.name, readOnly: previous.readOnly, id: previous.id)
            } else {
                folders.append(try VMSharedFolder(directory: url))
            }
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
    }

    private func saveSettings() {
        guard let cpuCount = Int(cpu), let memoryGiB = Int(memory) else { return }
        do {
            try save(cpuCount, memoryGiB, folders)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
