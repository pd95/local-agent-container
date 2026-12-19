import SwiftUI
import UniformTypeIdentifiers

struct VMDeveloperToolsSheet: View {
    let record: VMRecord
    let start: ([GuestDeveloperTool: URL]) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<GuestDeveloperTool> = []
    @State private var installers: [GuestDeveloperTool: URL] = [:]
    @State private var choosing: GuestDeveloperTool?
    @State private var importer = false
    @State private var browsing: GuestDeveloperTool?
    @State private var preparing = false
    @State private var problem: String?

    var body: some View {
        Group {
            if let browsing, let guest = GuestMacOSVersion(record.release) {
                GuestDeveloperDownloadsView(tool: browsing, guest: guest) { self.browsing = nil }
            } else {
                form
            }
        }
        .padding(24)
        .frame(width: 510)
        .interactiveDismissDisabled(preparing)
        .fileImporter(
            isPresented: $importer, allowedContentTypes: installerTypes,
            onCompletion: chooseInstaller)
    }

    private var installerTypes: [UTType] {
        (choosing?.extensions ?? []).compactMap { UTType(filenameExtension: $0) }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Developer Tools").font(.title2.bold())
            Text(record.name).foregroundStyle(.secondary)
            ForEach(GuestDeveloperTool.allCases) { tool in
                Toggle(tool.title, isOn: selection(for: tool))
                if selected.contains(tool) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let url = installers[tool] {
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                        }
                        HStack {
                            Button("Choose Installer…") {
                                choosing = tool
                                importer = true
                            }
                            Button("Browse Apple Downloads…") { browsing = tool }
                        }
                    }
                    .padding(.leading, 21)
                }
            }
            Text("Approve the macOS administrator prompt inside the VM to install the selected tools.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if preparing { ProgressView("Preparing installers…") }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start VM and Install") { Task { await startInstallation() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || !selected.allSatisfy { installers[$0] != nil })
            }
        }
        .disabled(preparing)
    }

    private func selection(for tool: GuestDeveloperTool) -> Binding<Bool> {
        Binding(
            get: { selected.contains(tool) },
            set: { enabled in
                if enabled { selected.insert(tool) } else { selected.remove(tool) }
            })
    }

    private func chooseInstaller(_ result: Result<URL, any Error>) {
        guard let choosing else { return }
        defer { self.choosing = nil }
        do {
            installers[choosing] = try choosing.installer(at: result.get()).url
            problem = nil
        } catch CocoaError.userCancelled {
            return
        } catch {
            problem = error.localizedDescription
        }
    }

    private func startInstallation() async {
        guard !preparing else { return }
        preparing = true
        problem = nil
        defer { preparing = false }
        do {
            try await start(installers.filter { selected.contains($0.key) })
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
