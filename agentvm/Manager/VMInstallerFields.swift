import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VMInstallerFields: View {
    let guest: GuestMacOSVersion
    @Binding var draft: VMInstallerDraft
    var limitListHeight = true
    var replacement: VMInstallerSelection?
    var filesOnly = false

    @State private var choosing: GuestDeveloperTool?
    @State private var choosingItems = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if guest.major >= 15 && !filesOnly {
                ForEach(GuestDeveloperTool.allCases.filter { replacement?.selectedTools.contains($0) ?? true }) {
                    toolRow($0)
                }
            }
            if replacement?.additionalFiles.isEmpty != true { additionalFiles }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func toolRow(_ tool: GuestDeveloperTool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let selected = draft.selectedTools.contains(tool)
            if selected && tool.supportsOnlineInstallation {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        toolToggle(tool).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 12)
                        sourcePicker(for: tool)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        toolToggle(tool)
                        sourcePicker(for: tool).padding(.leading, 21)
                    }
                }
            } else {
                toolToggle(tool)
            }
            if selected && draft.usesLocalInstaller(tool) {
                localInstaller(for: tool).padding(.leading, 21)
                if tool == .xcode, draft.installers[tool] != nil {
                    XcodeAgreementNotice().padding(.leading, 21)
                    if draft.xcodeAgreement == nil {
                        Text("Select the Xcode archive again to install it.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileDropTarget(enabled: choosing == nil && !choosingItems) {
            acceptInstaller($0, for: tool)
        }
    }

    private func toolToggle(_ tool: GuestDeveloperTool) -> some View {
        Toggle(tool.title, isOn: selection(for: tool)).disabled(replacement != nil)
    }

    private func sourcePicker(for tool: GuestDeveloperTool) -> some View {
        Picker("\(tool.title) source", selection: source(for: tool)) {
            Text("Online").tag(false)
            Text("Local File").tag(true)
        }
        .labelsHidden()
        .frame(width: 150, alignment: .trailing)
    }

    private func localInstaller(for tool: GuestDeveloperTool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let url = draft.installers[tool] {
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
            } else if tool == .codex {
                Text(GuestCodexReleaseArchive.filename).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Choose File…") { chooseInstaller(for: tool) }
                    .accessibilityLabel("Choose file for \(tool.title)")
                    .disabled(choosing != nil || choosingItems)
                if tool == .xcode || tool == .commandLineTools {
                    Link("Browse Apple Downloads", destination: GuestXcodeReleases.appleSearch(for: tool))
                        .accessibilityLabel("Browse Apple Downloads for \(tool.title)")
                } else if tool == .codex {
                    Link("Browse Codex Releases", destination: GuestCodexReleaseArchive.releases)
                }
            }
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
                        .disabled(choosingItems || choosing != nil)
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
        .filesDropTarget(enabled: choosing == nil && !choosingItems, accept: acceptAdditionalFiles)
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
            if tool == .xcode { draft.xcodeAgreement = try VMSetupPlan.Source(installer.url) }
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

    private func chooseInstaller(for tool: GuestDeveloperTool) {
        guard choosing == nil, !choosingItems, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        let title =
            switch tool {
            case .homebrew: "Choose Homebrew Package"
            case .codex: "Choose Codex CLI Archive"
            default: "Choose \(tool.title) Installer"
            }
        panel.title = title
        panel.message = tool == .codex ? "Choose \(GuestCodexReleaseArchive.filename) from an OpenAI release." : title
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        let suffixes = tool == .codex ? ["gz"] : tool.extensions
        panel.allowedContentTypes = suffixes.compactMap { UTType(filenameExtension: $0) }
        choosing = tool
        panel.beginSheetModal(for: window) { response in
            defer { choosing = nil }
            guard response == .OK, choosing == tool, window.isVisible, draft.selectedTools.contains(tool),
                draft.usesLocalInstaller(tool), let url = panel.url
            else { return }
            acceptInstaller(.success(url), for: tool)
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
        guard choosing == nil, !choosingItems, let window = NSApp.keyWindow else { return }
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
