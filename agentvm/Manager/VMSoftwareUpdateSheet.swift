import SwiftUI

struct VMSoftwareUpdateSheet: View {
    let runtime: VMRuntime
    let boot: VMBoot
    @Environment(\.dismiss) private var dismiss
    @State private var review: VMSoftwareReview?
    @State private var selected: [GuestSoftwareUpdate] = []
    @State private var versions: [String: String] = [:]
    @State private var systemBuild = ""
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Software Updates · \(runtime.record.name)").font(.title2)
            if let review {
                Text("Updates run in order. Finish any required Guest steps before the next update starts.")
                    .foregroundStyle(.secondary)
                if selected.contains(where: { if case .formula = $0.source { true } else { false } }) {
                    Text("Homebrew may also install or upgrade dependencies of the selected formulae.")
                        .foregroundStyle(.orange)
                }
                if review.queue.hasUnfinishedWork {
                    Text("Finish the current queue before adding updates.").foregroundStyle(.secondary)
                } else if review.queue.jobs.count + selected.count > 40 {
                    Text("Choose fewer updates or clear completed jobs in the queue.").foregroundStyle(.orange)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(review.issues, id: \.self) { Text($0).foregroundStyle(.orange) }
                        if review.offers.isEmpty {
                            Text(review.issues.isEmpty ? "No automatic offers available." : "Check incomplete.")
                        }
                        let pins = review.queue.pinnedUpdates ?? []
                        if pins.contains(where: { $0.hasPrefix("homebrew:default:") }) {
                            Text("Unpin Homebrew formulae to allow upgrades that may change their dependencies.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(pins.sorted(), id: \.self) { id in
                            HStack {
                                Text("Pinned · \(id)")
                                Spacer()
                                Button("Unpin") { Task { await pin(id, pinned: false) } }
                            }
                        }
                        ForEach(review.offers.indices, id: \.self) { index in
                            offer(review.offers[index], review: review)
                        }
                        Divider()
                        manualChoices(review)
                        guidance(review)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(busy || review.queue.hasUnfinishedWork)
            } else if busy {
                ProgressView("Checking Guest and available software…")
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.disabled(busy)
                Button("Check Again") { Task { await check() } }.disabled(busy)
                Spacer()
                if let review {
                    Button("Update All…") { selected = review.addingAll(to: selected) }
                        .disabled(busy || review.automatic.isEmpty || review.queue.hasUnfinishedWork)
                        .help("Select available unpinned offers for review. Excludes manually entered versions.")
                    Button(selected.count == 1 ? "Queue Update" : "Queue \(selected.count) Updates") {
                        Task { await submit(review) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        busy || selected.isEmpty || review.queue.hasUnfinishedWork
                            || review.queue.jobs.count + selected.count > 40)
                }
            }
        }
        .padding(20)
        .frame(width: 630, height: 540)
        .task { await check() }
    }

    private func offer(_ update: GuestSoftwareUpdate, review: VMSoftwareReview) -> some View {
        let pinned = review.queue.pinnedUpdates?.contains(update.id) == true
        let choice = Binding(
            get: { selected.contains(update) },
            set: { value in
                selected.removeAll { $0.id == update.id }
                if value {
                    if update.id == "macOS" {
                        versions["macOS"] = nil
                        systemBuild = ""
                    }
                    selected.append(update)
                }
            })
        return HStack {
            Toggle(isOn: choice) {
                VStack(alignment: .leading) {
                    Text("\(name(update)) · \(update.summary)")
                    Text(source(update)).foregroundStyle(.secondary)
                    if update.needsNetwork && !review.connected {
                        Text("Connect Guest to update.").foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!update.allowed(pins: review.queue.pinnedUpdates) || (update.needsNetwork && !review.connected))
            Spacer()
            if !pinned && !selected.contains(where: { $0.id == update.id }) { pinControl(update) }
        }
    }

    private func name(_ update: GuestSoftwareUpdate) -> String {
        switch update.source {
        case .library, .download: "Codex CLI"
        case .python(let request, _), .formula(let request, _): request.title
        case .macOS: "macOS"
        case .tool(let tool, _): tool.title
        }
    }

    private func source(_ update: GuestSoftwareUpdate) -> String {
        switch update.source {
        case .library(let item): "Installer Library · \(item.name)"
        case .download(let offer): "Download on Mac · \(offer.label)"
        case .python(_, let interpreter): "Guest network · Python \(interpreter) · No dependency upgrades"
        case .macOS: "Guest Software Update · Approval and restart required"
        case .formula: "Upgrade in Guest · Homebrew may also upgrade dependencies"
        case .tool: update.instructions ?? "Finish in Guest"
        }
    }

    @ViewBuilder private func manualChoices(_ review: VMSoftwareReview) -> some View {
        let system = review.check.system
        Text("macOS · \(system.summary)").font(.headline)
        if !boot.networkConnected {
            Text("Connect Guest to check for macOS offers.").foregroundStyle(.secondary)
        } else if review.check.systemOffers?.isEmpty == true {
            Text("Guest Software Update reported no new software.").foregroundStyle(.secondary)
        }
        Text("Check Software Update in Guest. Enter the offered release and build to track it through restart.")
            .foregroundStyle(.secondary)
        Text("Only newer macOS releases with a different build are supported. Approve and restart in Guest.")
            .foregroundStyle(.secondary)
        HStack {
            TextField("Release", text: version("macOS"))
            TextField("Build", text: build)
            let target = VMGuestSystem(release: versions["macOS"] ?? "", build: systemBuild)
            let update = GuestSoftwareUpdate(installed: system.release, source: .macOS(from: system, to: target))
            select(update, review: review)
        }
        ForEach(review.inventory.entries) { item in
            if let tool = GuestDeveloperTool(rawValue: item.id), let installed = item.version,
                tool == .commandLineTools || tool == .homebrew
            {
                let update = GuestSoftwareUpdate(
                    installed: installed, source: .tool(tool, version: versions[item.id] ?? ""))
                HStack {
                    Text("\(item.name) · \(installed)")
                    Spacer()
                    TextField("Target version", text: version(item.id)).frame(width: 120)
                    select(update, review: review)
                }
                Text(source(update)).foregroundStyle(.secondary)
            }
        }
        if let packages = review.inventory.packages {
            ForEach(packages.environments, id: \.name) { environment in
                DisclosureGroup("\(environment.name) · Python \(environment.python)") {
                    Text("Choose an exact package version. Requires Guest networking. Dependencies stay unchanged.")
                        .foregroundStyle(.secondary)
                    if !boot.networkConnected {
                        Text("Connect the VM before updating Python packages.").foregroundStyle(.secondary)
                    }
                    let ids = packages.installed.keys.filter { $0.environment == environment.name }
                    ForEach(ids.sorted { $0.name < $1.name }, id: \.id) { id in
                        let request = GuestPackageRequest(
                            ecosystem: .python, name: id.name, environment: environment.name, version: versions[id.id])
                        let update = GuestSoftwareUpdate(
                            installed: packages.installed[id] ?? "",
                            source: .python(request, interpreter: environment.python))
                        HStack {
                            Text("\(id.name) · \(update.installed)")
                            Spacer()
                            TextField("Target version", text: version(id.id)).frame(width: 120)
                            select(update, review: review)
                        }
                    }
                }
            }
        }
    }

    private func version(_ id: String) -> Binding<String> {
        Binding(
            get: { versions[id] ?? "" },
            set: { value in
                versions[id] = value
                selected.removeAll { $0.id == id }
            })
    }

    private var build: Binding<String> {
        Binding(
            get: { systemBuild },
            set: { value in
                systemBuild = value
                selected.removeAll { $0.id == "macOS" }
            })
    }

    private func select(_ update: GuestSoftwareUpdate, review: VMSoftwareReview) -> some View {
        let included = selected.contains(update)
        return HStack {
            Button(included ? "Remove" : "Update") {
                selected.removeAll { $0.id == update.id }
                if !included { selected.append(update) }
            }
            .disabled(
                !update.matches(review.inventory) || review.queue.pinnedUpdates?.contains(update.id) == true
                    || (update.needsNetwork && !boot.networkConnected))
            if review.queue.pinnedUpdates?.contains(update.id) != true { pinControl(update) }
        }
    }

    private func pinControl(_ update: GuestSoftwareUpdate) -> some View {
        Button("Pin") { Task { await pin(update.id, pinned: true) } }
            .help("Save this exclusion immediately for this VM. Unpin to select this product again.")
    }

    @ViewBuilder private func guidance(_ review: VMSoftwareReview) -> some View {
        ForEach(review.inventory.entries.filter { $0.version == nil }) { item in
            Text("\(item.name) · Installed version unknown. Check in Guest.")
        }
        if let codex = review.inventory.entries.first(where: { $0.id == "codex" }), codex.managed != true {
            Text("Codex ownership is unverified. Use Install Software to choose an installer explicitly.")
        } else if let version = review.inventory.entries.first(where: { $0.id == "codex" })?.version,
            !GuestInstallerItem.isVersion(version)
        {
            Text("Codex CLI · \(version) · Check this version manually in Guest.")
        }
        if let xcode = review.inventory.entries.first(where: { $0.id == "xcode" }) {
            let build = xcode.build.map { " (\($0))" } ?? ""
            Text("Xcode · \(xcode.version ?? "Unknown")\(build)").font(.headline)
            Text("Move the existing app in Guest. Choose a newer archive in Install Software and review the terms.")
        }
        ForEach(review.inventory.entries.filter { GuestDeveloperTool(rawValue: $0.id) == nil }) { app in
            let item = review.media.first { $0.bundleID == app.id }
            let available = item?.version.map { " · Library \($0)" } ?? ""
            Text("\(app.name) · \(app.version ?? "Unknown")\(available) · Use the app’s updater in Guest.")
        }
        if review.inventory.packages?.installed.keys.contains(where: { $0.kind == .cask }) == true {
            Text("Use Homebrew in Guest for casks. Review dependencies before proceeding.")
        }
    }

    private func check() async {
        busy = true
        defer { busy = false }
        problem = nil
        review = nil
        selected = []
        versions = [:]
        systemBuild = ""
        do {
            review = try await runtime.reviewSoftware(boot: boot)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func pin(_ id: String, pinned: Bool) async {
        guard let review else { return }
        busy = true
        defer { busy = false }
        do {
            try await runtime.editQueue(.pinUpdate(id, pinned), revision: review.queue.revision, boot: boot)
            self.review?.queue = try runtime.installationQueue.read()
            selected.removeAll { !$0.allowed(pins: self.review?.queue.pinnedUpdates) }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func submit(_ review: VMSoftwareReview) async {
        busy = true
        defer { busy = false }
        do {
            let updates = selected.filter { $0.id != "macOS" } + selected.filter { $0.id == "macOS" }
            try await runtime.enqueueUpdates(updates, check: review.check, revision: review.queue.revision, boot: boot)
            dismiss()
        } catch {
            problem = "Check for updates again. \(error.localizedDescription)"
        }
    }
}
