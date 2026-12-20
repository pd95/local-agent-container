import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VMInstallerFields: View {
    let guest: GuestMacOSVersion
    @Binding var draft: VMInstallerDraft
    var limitListHeight = true
    var replacement: VMInstallerSelection?

    @State private var choosing: GuestDeveloperTool?
    @State private var importer = false
    @State private var choosingItems = false
    @State private var browsing: GuestDeveloperTool?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if guest.major >= 15 {
                ForEach(GuestDeveloperTool.allCases.filter { replacement?.selectedTools.contains($0) ?? true }) {
                    toolRow($0)
                }
            }
            if replacement?.additionalFiles.isEmpty != true { additionalFiles }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .fileImporter(
            isPresented: $importer,
            allowedContentTypes: (choosing?.extensions ?? []).compactMap { UTType(filenameExtension: $0) }
        ) { result in
            guard let tool = choosing else { return }
            defer { choosing = nil }
            acceptInstaller(result, for: tool)
        }
        .sheet(item: $browsing) { tool in
            GuestDeveloperDownloadsView(tool: tool, guest: guest) { browsing = nil }
                .padding(24)
                .frame(width: 510)
        }
    }

    private func toolRow(_ tool: GuestDeveloperTool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(tool.title, isOn: selection(for: tool)).disabled(replacement != nil)
            if draft.selectedTools.contains(tool) {
                VStack(alignment: .leading, spacing: 4) {
                    if tool.supportsOnlineInstallation && tool.supportsLocalInstaller {
                        Picker("Source", selection: source(for: tool)) {
                            Text(tool.onlineInstallerTitle).tag(false)
                            Text(tool == .homebrew ? "Local Package" : "Local Installer").tag(true)
                        }
                    } else if tool.supportsOnlineInstallation {
                        Text("Official online installer. Internet required.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if draft.usesLocalInstaller(tool) {
                        if let url = draft.installers[tool] {
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                        }
                        HStack {
                            Button(tool == .homebrew ? "Choose Homebrew Package…" : "Choose Installer…") {
                                choosing = tool
                                importer = true
                            }
                            if tool != .homebrew {
                                Button("Browse Apple Downloads…") { browsing = tool }
                            }
                        }
                        if tool == .homebrew {
                            Text("This package installs on a disconnected boot.")
                                .foregroundStyle(.secondary)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.leading, 21)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileDropTarget(enabled: tool.supportsLocalInstaller && !importer && !choosingItems) {
            acceptInstaller($0, for: tool)
        }
    }

    private func source(for tool: GuestDeveloperTool) -> Binding<Bool> {
        Binding(
            get: { draft.usesLocalInstaller(tool) },
            set: { useLocal in
                if useLocal { draft.localTools.insert(tool) } else { draft.localTools.remove(tool) }
                problem = nil
            })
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
        .filesDropTarget(enabled: !importer && !choosingItems, accept: acceptAdditionalFiles)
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

    private func selection(for tool: GuestDeveloperTool) -> Binding<Bool> {
        Binding(
            get: { draft.selectedTools.contains(tool) },
            set: { enabled in
                if enabled { draft.selectedTools.insert(tool) } else { draft.selectedTools.remove(tool) }
                problem = nil
            })
    }

    private func acceptInstaller(_ result: Result<URL, any Error>, for tool: GuestDeveloperTool) {
        do {
            let installer = try tool.installer(at: result.get())
            draft.installers[tool] = installer.url
            draft.localTools.insert(tool)
            draft.selectedTools.insert(tool)
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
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
