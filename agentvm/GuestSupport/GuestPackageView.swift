import SwiftUI

struct GuestPackageInventoryView: View {
    let snapshot: GuestPackageTools.Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if snapshot.homebrew {
                DisclosureGroup("Homebrew formulae") { rows(environment: nil) }
            }
            ForEach(snapshot.environments, id: \.name) { environment in
                DisclosureGroup("\(environment.name) · Python \(environment.python)") {
                    rows(environment: environment.name)
                }
            }
            if snapshot.incomplete {
                Text("Some packages could not be checked. Check in Guest.").foregroundStyle(.secondary)
            }
        }
    }

    private func rows(environment: String?) -> some View {
        let ids = Set(snapshot.installed.keys).union(snapshot.ambiguous)
            .filter { $0.environment == environment }
            .sorted { $0.name < $1.name }
        return VStack(alignment: .leading) {
            if ids.isEmpty { Text("No packages detected.").foregroundStyle(.secondary) }
            ForEach(ids, id: \.id) { id in
                LabeledContent(id.name, value: snapshot.installed[id] ?? "Version unconfirmed")
            }
        }
        .padding(.leading, 12)
    }
}

struct GuestPackageSheet: View {
    let queue: GuestInstallationQueue
    let snapshot: GuestPackageTools.Snapshot
    var offline = false
    let submit: (GuestInstallationQueue.Edit) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var ecosystem = GuestPackageRequest.Ecosystem.homebrew
    @State private var name = ""
    @State private var version = ""
    @State private var selected: String?
    @State private var newEnvironment = ""
    @State private var prerequisite: UUID?
    @State private var busy = false
    @State private var problem: String?

    private var request: GuestPackageRequest {
        let python = ecosystem == .python
        let creating = python && selected == ""
        return GuestPackageRequest(
            ecosystem: ecosystem, name: name, environment: python ? (creating ? newEnvironment : selected) : nil,
            version: python && !version.isEmpty ? version : nil, createEnvironment: creating)
    }

    private var warning: String? {
        if ecosystem == .homebrew && !snapshot.homebrew { return GuestPackageTools.Problem.homebrewMissing.message }
        if request.createEnvironment {
            if !snapshot.python { return GuestPackageTools.Problem.pythonMissing.message }
            if snapshot.environments.contains(where: { $0.name == request.identity.environment }) {
                return GuestPackageTools.Problem.environmentExists.message
            }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Install Package").font(.title2.bold())
            Picker("Package manager", selection: $ecosystem) {
                Text("Homebrew").tag(GuestPackageRequest.Ecosystem.homebrew)
                Text("Python").tag(GuestPackageRequest.Ecosystem.python)
            }
            .pickerStyle(.segmented)
            if ecosystem == .homebrew {
                TextField("Formula", text: $name, prompt: Text("e.g. jq or python@3.13"))
                Text("Homebrew chooses the release for this formula.").foregroundStyle(.secondary)
            } else {
                TextField("Package", text: $name, prompt: Text("e.g. requests"))
                TextField("Package version (optional)", text: $version, prompt: Text("e.g. 2.32.5"))
                Text("Use an exact numeric version or leave blank. pip installs wheels in the selected environment.")
                    .foregroundStyle(.secondary)
                Picker("Environment", selection: $selected) {
                    Text("Choose an environment").tag(nil as String?)
                    ForEach(snapshot.environments, id: \.name) { environment in
                        Text("\(environment.name) · Python \(environment.python)").tag(Optional(environment.name))
                    }
                    Text("Create Environment…").tag(Optional(""))
                }
                if selected == "" {
                    TextField("New environment", text: $newEnvironment)
                    Text("Use letters, digits, hyphens or underscores. Guest uses its available Python 3.")
                        .foregroundStyle(.secondary)
                }
            }
            GuestInstallationPrerequisitePicker(queue: queue, selected: $prerequisite)
            if let warning { Text(warning).foregroundStyle(.orange) }
            if request.isValid {
                Text(request.title).font(.headline)
                if let observed = snapshot.installed[request.identity] {
                    Text("Last checked · Installed \(observed)").foregroundStyle(.secondary)
                }
            } else if !name.isEmpty {
                Text("Check the package name, version and destination.").foregroundStyle(.secondary)
            }
            Text(
                offline
                    ? "VM offline. Connect it and retry if a download is needed."
                    : "New installations require a network connection in Guest."
            )
            .foregroundStyle(.secondary)
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button(queue.canStartNow && prerequisite == nil ? "Install" : "Add to Queue") {
                    Task {
                        busy = true
                        defer { busy = false }
                        do {
                            try await submit(.addPackage(request, after: prerequisite))
                            dismiss()
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!request.isValid || warning != nil)
            }
        }
        .padding(24)
        .frame(width: 490)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onChange(of: ecosystem) { _, _ in
            name = ""
            problem = nil
        }
    }
}
