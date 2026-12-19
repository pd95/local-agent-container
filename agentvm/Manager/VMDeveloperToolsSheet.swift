import SwiftUI
import UniformTypeIdentifiers

struct VMDeveloperToolsSheet: View {
    private enum Picker: Equatable {
        case installer(GuestDeveloperTool)
        case additionalFiles

        var contentTypes: [UTType] {
            switch self {
            case .installer(let tool): tool.extensions.compactMap { UTType(filenameExtension: $0) }
            case .additionalFiles: [.item]
            }
        }
    }

    let name: String
    let guest: GuestMacOSVersion
    let configuresCreation: Bool
    let submit: (VMInstallerSelection) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<GuestDeveloperTool> = []
    @State private var installers: [GuestDeveloperTool: URL] = [:]
    @State private var additionalFiles: [URL] = []
    @State private var choosing: Picker?
    @State private var importer = false
    @State private var browsing: GuestDeveloperTool?
    @State private var preparing = false
    @State private var problem: String?

    init(
        name: String, guest: GuestMacOSVersion, selection: VMInstallerSelection? = nil,
        configuresCreation: Bool = false, submit: @escaping (VMInstallerSelection) async throws -> Void
    ) {
        self.name = name
        self.guest = guest
        self.configuresCreation = configuresCreation
        self.submit = submit
        let tools = guest.major >= 15 ? selection?.tools ?? [:] : [:]
        _selected = State(initialValue: Set(tools.keys))
        _installers = State(initialValue: tools)
        _additionalFiles = State(initialValue: selection?.additionalFiles ?? [])
    }

    var body: some View {
        Group {
            if let browsing {
                GuestDeveloperDownloadsView(tool: browsing, guest: guest) { self.browsing = nil }
            } else {
                form
            }
        }
        .padding(24)
        .frame(width: 510)
        .interactiveDismissDisabled(preparing)
        .fileImporter(
            isPresented: $importer, allowedContentTypes: choosing?.contentTypes ?? [.item],
            allowsMultipleSelection: choosing == .additionalFiles, onCompletion: chooseFiles)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(formTitle).font(.title2.bold())
            if !name.isEmpty { Text(name).foregroundStyle(.secondary) }
            if guest.major >= 15 {
                Text("Drop an installer on its tool, or drop files in Additional Files.")
                    .foregroundStyle(.secondary)
                ForEach(GuestDeveloperTool.allCases, content: toolRow)
            } else {
                Text("Automatic Developer Tools installation requires macOS 15 or later.")
                    .foregroundStyle(.secondary)
            }
            additionalFilesSection
            if !selected.isEmpty {
                Text("Approve the macOS administrator prompt inside the VM to install the selected tools.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if preparing { ProgressView("Preparing installers…") }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(submitTitle) { Task { await submitSelection() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .disabled(preparing)
    }

    private var formTitle: String {
        if guest.major < 15 { return "Installer Files" }
        return configuresCreation ? "Developer Tools & Files" : "Developer Tools"
    }

    private func toolRow(_ tool: GuestDeveloperTool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(tool.title, isOn: selection(for: tool))
            if selected.contains(tool) {
                VStack(alignment: .leading, spacing: 4) {
                    if let url = installers[tool] {
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                    }
                    HStack {
                        Button("Choose Installer…") {
                            choosing = .installer(tool)
                            importer = true
                        }
                        Button("Browse Apple Downloads…") { browsing = tool }
                    }
                }
                .padding(.leading, 21)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileDropTarget(enabled: !preparing && !importer) { acceptFiles($0.map { [$0] }, for: .installer(tool)) }
    }

    private var submitTitle: String {
        if configuresCreation { return "Done" }
        return selected.isEmpty ? "Start VM" : "Start VM and Install"
    }

    private var canSubmit: Bool {
        (configuresCreation || !selected.isEmpty || !additionalFiles.isEmpty)
            && selected.allSatisfy { installers[$0] != nil }
    }

    private var additionalFilesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Additional Files").font(.headline)
                Spacer()
                Button("Add Files…") {
                    choosing = .additionalFiles
                    importer = true
                }
            }
            if !additionalFiles.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(additionalFiles, id: \.self) { url in
                            HStack {
                                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                                Spacer()
                                Button("Remove \(url.lastPathComponent)", systemImage: "minus.circle") {
                                    additionalFiles.removeAll { $0 == url }
                                    problem = nil
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                            }
                            .frame(minHeight: 22)
                        }
                    }
                }
                .frame(height: min(CGFloat(additionalFiles.count) * 26, 112))
                Text("Available read-only in My Shared Files → AgentVM Installers → Additional Files for this boot.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .filesDropTarget(enabled: !preparing && !importer) { acceptFiles($0, for: .additionalFiles) }
    }

    private func selection(for tool: GuestDeveloperTool) -> Binding<Bool> {
        Binding(
            get: { selected.contains(tool) },
            set: { enabled in
                if enabled { selected.insert(tool) } else { selected.remove(tool) }
            })
    }

    private func chooseFiles(_ result: Result<[URL], any Error>) {
        guard let choosing else { return }
        defer { self.choosing = nil }
        acceptFiles(result, for: choosing)
    }

    private func acceptFiles(_ result: Result<[URL], any Error>, for picker: Picker) {
        guard !preparing else { return }
        do {
            let urls = try result.get()
            switch picker {
            case .installer(let tool):
                if let url = urls.first {
                    installers[tool] = try tool.installer(at: url).url
                    selected.insert(tool)
                }
            case .additionalFiles:
                let selection = additionalFiles + urls.filter { !additionalFiles.contains($0) }
                try VMInstallerSelection.validateAdditionalFiles(selection)
                additionalFiles = selection
            }
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
    }

    private func submitSelection() async {
        guard !preparing else { return }
        preparing = true
        problem = nil
        defer { preparing = false }
        do {
            let chosen = installers.filter { selected.contains($0.key) }
            try await submit(.init(tools: chosen, additionalFiles: additionalFiles))
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
