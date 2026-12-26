import SwiftUI

struct GuestPackageInventoryView: View {
    let snapshot: GuestPackageTools.Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if snapshot.homebrew {
                DisclosureGroup("Homebrew formulae") { rows(environment: nil) }
                DisclosureGroup("Homebrew casks") { rows(environment: nil, kind: .cask) }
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

    private func rows(environment: String?, kind: GuestPackageRequest.HomebrewKind = .formula) -> some View {
        let ids = Set(snapshot.installed.keys).union(snapshot.ambiguous)
            .filter { $0.environment == environment && $0.kind == kind }
            .sorted { $0.name < $1.name }
        return VStack(alignment: .leading) {
            if ids.isEmpty { Text("No packages detected.").foregroundStyle(.secondary) }
            ForEach(ids, id: \.id) { id in
                HStack {
                    Text(id.name)
                    Spacer()
                    Text(snapshot.installed[id] ?? "Version unconfirmed").foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, 12)
    }
}

struct GuestPackageSheet: View {
    let queue: GuestInstallationQueue
    let snapshot: GuestPackageTools.Snapshot
    var offline: Bool?
    let search: (String, Bool) async throws -> (GuestHomebrewSearch, Bool)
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
    @State private var results: GuestHomebrewSearch?
    @State private var selection: String?
    @State private var refreshID = UUID()
    @State private var refreshing = false
    @State private var guestConnected: Bool?

    private var query: String { GuestHomebrewSearch.normalized(name) }
    private var connected: Bool? {
        if let offline { return !offline }
        return ecosystem == .homebrew ? guestConnected : nil
    }
    private var currentResults: GuestHomebrewSearch? { results?.query == query ? results : nil }

    private var match: GuestHomebrewSearch.Entry? {
        guard let results = currentResults, results.fresh else { return nil }
        return results.entries.first { $0.id == selection } ?? results.automaticSelection
    }

    private var request: GuestPackageRequest? {
        if ecosystem == .homebrew { return match?.request }
        let creating = selected == ""
        return GuestPackageRequest(
            ecosystem: ecosystem, name: name, environment: creating ? newEnvironment : selected,
            version: version.isEmpty ? nil : version, createEnvironment: creating)
    }

    private var warning: String? {
        if ecosystem == .homebrew && !snapshot.homebrew { return GuestPackageTools.Problem.homebrewMissing.message }
        if let request, request.createEnvironment {
            if !snapshot.python { return GuestPackageTools.Problem.pythonMissing.message }
            if snapshot.environments.contains(where: { $0.name == request.identity.environment }) {
                return GuestPackageTools.Problem.environmentExists.message
            }
        }
        return nil
    }

    private var homebrewSearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search Homebrew", text: $name, prompt: Text("Name or description, e.g. chatgpt or jq"))
                Button("Refresh") {
                    refreshing = true
                    refreshID = UUID()
                }
                .disabled(query.isEmpty)
            }
            if query.utf8.count > 96 {
                Text("Shorten the search to 96 bytes.").foregroundStyle(.secondary)
            } else if let currentResults {
                if !currentResults.fresh {
                    Text(
                        currentResults.updated == nil
                            ? "Homebrew catalog unavailable. Check the Mac’s connection and refresh."
                            : "This catalog is out of date. Refresh before installing."
                    )
                    .foregroundStyle(.secondary)
                } else if currentResults.entries.isEmpty {
                    Text("No matching formulae or casks.").foregroundStyle(.secondary)
                } else if currentResults.exact.count > 1 {
                    Text("Choose a formula or a cask with this name.")
                } else if currentResults.suggestions {
                    Text("Did you mean…")
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(currentResults.entries) { entry in
                            Button {
                                selection = entry.id
                            } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    Image(systemName: match == entry ? "checkmark.circle.fill" : "circle")
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(entry.name) · \(entry.kind.title)").font(.headline)
                                        Text(entry.summary).lineLimit(2)
                                        Text("Catalog \(entry.version ?? "unknown") · \(installed(entry))")
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!currentResults.fresh)
                        }
                    }
                }
                .frame(maxHeight: 205)
            } else if !query.isEmpty && problem == nil {
                ProgressView("Searching Homebrew…")
            }
            Text("Homebrew chooses the release in Guest.").foregroundStyle(.secondary)
        }
        .task(id: SearchKey(query: query, refreshID: refreshID)) {
            let refresh = refreshing
            refreshing = false
            await lookup(refresh: refresh)
        }
    }

    private struct SearchKey: Equatable {
        let query: String
        let refreshID: UUID
    }

    private func installed(_ entry: GuestHomebrewSearch.Entry) -> String {
        let id = entry.request.identity
        if let version = snapshot.installed[id] { return "Installed \(version)" }
        if snapshot.ambiguous.contains(id) || snapshot.incomplete { return "Installation unconfirmed" }
        return "Not installed"
    }

    private func lookup(refresh: Bool) async {
        selection = nil
        problem = nil
        results = nil
        let requested = query
        guard !requested.isEmpty, requested.utf8.count <= 96 else { return }
        do {
            if !refresh { try await Task.sleep(for: .milliseconds(250)) }
            let (reply, connected) = try await search(requested, refresh)
            guard !Task.isCancelled, query == requested, reply.query == requested else { return }
            results = reply
            guestConnected = connected
        } catch {
            guard !Task.isCancelled, query == requested else { return }
            problem = error.localizedDescription
        }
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
                homebrewSearch
            } else {
                LabeledContent("Package") {
                    TextField("Package", text: $name, prompt: Text("e.g. requests"))
                }
                LabeledContent("Package version (optional)") {
                    TextField("Package version (optional)", text: $version, prompt: Text("e.g. 2.32.5"))
                }
                Text("Use an exact numeric version or leave blank. pip installs wheels.").foregroundStyle(.secondary)
                Picker("Environment", selection: $selected) {
                    Text("Choose an environment").tag(nil as String?)
                    ForEach(snapshot.environments, id: \.name) { environment in
                        Text("\(environment.name) · Python \(environment.python)").tag(Optional(environment.name))
                    }
                    Text("Create Environment…").tag(Optional(""))
                }
                if selected == "" {
                    LabeledContent("New environment") {
                        TextField("New environment", text: $newEnvironment)
                    }
                    Text("Use letters, digits, hyphens or underscores. Guest uses its available Python 3.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            GuestInstallationPrerequisitePicker(queue: queue, selected: $prerequisite)
            if let warning { Text(warning).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if let request, request.isValid {
                Text(request.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let observed = snapshot.installed[request.identity] {
                    Text("Last checked · Installed \(observed)").foregroundStyle(.secondary)
                }
            } else if ecosystem == .python && !name.isEmpty {
                Text("Check the package name, version and destination.").foregroundStyle(.secondary)
            }
            Text(networkHint)
                .foregroundStyle(.secondary)
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                let ready = queue.canStartNow && prerequisite == nil && connected != false
                Button(ready ? "Install" : "Add to Queue") {
                    guard let request, request.isValid, warning == nil else { return }
                    let edit = GuestInstallationQueue.Edit.addPackage(request, after: prerequisite)
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await submit(edit)
                            dismiss()
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(request?.isValid != true || warning != nil)
            }
        }
        .padding(24)
        .frame(width: 490)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onChange(of: ecosystem) { _, _ in
            name = ""
            guestConnected = nil
            problem = nil
        }
    }

    private var networkHint: String {
        if connected == false {
            return ecosystem == .homebrew
                ? "VM offline. Homebrew downloads wait for Guest networking."
                : "VM offline. Connect it and retry if a download is needed."
        }
        return "New downloads require Guest networking."
    }
}
