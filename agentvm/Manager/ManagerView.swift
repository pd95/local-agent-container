import SwiftUI

struct ManagerView: View {
    private struct CreationSheet: Identifiable {
        let id = UUID()
        var attempt: VMCreationAttempt?
    }

    @State private var model: ManagerModel
    @State private var sheet: CreationSheet?
    @State private var discardedAttempt: VMCreationAttempt?

    init(library: VMLibrary) {
        _model = State(initialValue: ManagerModel(library: library))
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                Section {
                    ForEach(model.records) { record in
                        Label(record.name, systemImage: "macwindow")
                            .tag(record.id)
                    }
                    ForEach(model.attempts) { attempt in
                        Label(attemptName(attempt), systemImage: "arrow.down.circle")
                            .tag(attempt.id)
                    }
                } header: {
                    HStack {
                        Text("Virtual Machines")
                        Spacer()
                        Button("Create VM…", systemImage: "plus") { sheet = CreationSheet() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(model.activeAttempt != nil)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 185, ideal: 244, max: 360)
            .safeAreaInset(edge: .bottom) {
                Label(model.library.root.path, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.library.root.path)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } detail: {
            if let record = model.records.first(where: { $0.id == model.selection }) {
                detail { vmDetail(record) }
            } else if let attempt = model.attempts.first(where: { $0.id == model.selection }) {
                detail { attemptDetail(attempt) }
            } else if model.records.isEmpty, model.attempts.isEmpty {
                ContentUnavailableView {
                    Label("No Virtual Machines", systemImage: "macwindow")
                } description: {
                    Text("Use a local macOS restore image to create your first VM.")
                } actions: {
                    Button("Create VM…") { sheet = CreationSheet() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView("Select a Virtual Machine", systemImage: "macwindow")
            }
        }
        .sheet(item: $sheet) { item in
            CreateVMSheet(options: item.attempt?.options ?? VMCreation()) { options in
                try model.library.checkNameAvailability(options.name)
                Task { await model.create(options, replacing: item.attempt) }
            }
        }
        .confirmationDialog(
            "Discard this restore attempt?",
            isPresented: Binding(
                get: { discardedAttempt != nil },
                set: { if !$0 { discardedAttempt = nil } }
            ),
            presenting: discardedAttempt
        ) { attempt in
            Button("Discard Attempt", role: .destructive) { model.discard(attempt) }
        }
        .safeAreaInset(edge: .bottom) {
            if let notice = model.notice {
                HStack {
                    Text(notice).font(.callout)
                    Spacer(minLength: 12)
                    Button("Dismiss", systemImage: "xmark") { model.notice = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .padding(12)
                .background(.regularMaterial)
            }
        }
        .task { await model.observeLibrary() }
    }

    private func detail(@ViewBuilder content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16, content: content)
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func vmDetail(_ record: VMRecord) -> some View {
        let boot = model.boots[record.id]
        let starting = model.starting.contains(record.id)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(record.name).font(.title2.bold())
                Text(starting ? "Starting…" : (boot == nil ? "Stopped" : "Running"))
                    .foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                metadata("macOS", "\(record.release) (\(record.build))")
                metadata("Resources", "\(record.cpuCount) vCPUs · \(record.memoryGiB) GiB RAM")
                metadata("Disk Capacity", "\(record.diskGiB) GiB")
                if let boot {
                    metadata("Network", boot.networkConnected ? "Connected" : "Disconnected")
                    metadata("AgentVM-Guest", guestStatusLabel(for: boot))
                }
            }
            if let boot {
                if boot.guestSetupCompleted != true {
                    Text(
                        "After macOS Setup Assistant, open AgentVM-Guest from My Shared Files → AgentVM Setup in Finder."
                    )
                    .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Open Console") { model.request(.console, for: record) }
                        .buttonStyle(.borderedProminent)
                    Button("Shut Down") { model.request(.stop, for: record) }
                }
            } else {
                if let failure = model.startupFailures[record.id] {
                    Text(failure).foregroundStyle(.secondary)
                }
                Button(model.startupFailures[record.id] == nil ? "Start" : "Retry Startup") {
                    Task { await model.start(record) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(starting)
            }
        }
    }

    private func guestStatusLabel(for boot: VMBoot) -> String {
        if boot.guestIsConnected() { return "Connected" }
        return boot.guestSetupCompleted == true ? "Disconnected" : "Setup in progress"
    }

    private func metadata(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    @ViewBuilder
    private func attemptDetail(_ attempt: VMCreationAttempt) -> some View {
        Text(attemptName(attempt)).font(.title2.bold())
        if model.activeAttempt == attempt.id || attempt.status == .restoring {
            let stage = model.cancelling ? "Cancelling Restore…" : restoreStage(for: attempt)
            if let progress = model.progress, model.activeAttempt == attempt.id {
                ProgressView(stage, value: progress)
            } else {
                ProgressView(stage)
            }
            if !model.cancelling {
                Text("AgentVM opens the guest console when macOS is ready.")
                    .foregroundStyle(.secondary)
            }
            if model.activeAttempt == attempt.id {
                Button("Cancel Restore", action: model.cancel)
                    .disabled(model.cancelling)
            } else {
                Text("Another AgentVM process is restoring this VM.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(attempt.message ?? "Restore failed.")
            HStack {
                Button("Retry Restore") { Task { await model.create(attempt.options, replacing: attempt) } }
                    .buttonStyle(.borderedProminent)
                Button("Edit Choices…") { sheet = CreationSheet(attempt: attempt) }
                Button("Discard Attempt…", role: .destructive) { discardedAttempt = attempt }
            }
            .disabled(model.activeAttempt != nil)
        }
    }

    private func restoreStage(for attempt: VMCreationAttempt) -> String {
        model.activeAttempt == attempt.id && model.progress == nil ? "Checking restore image…" : "Restoring macOS…"
    }

    private func attemptName(_ attempt: VMCreationAttempt) -> String {
        let name = attempt.options.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "New VM" : name
    }
}
