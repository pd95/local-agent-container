import SwiftUI

struct VMRestoreImagesSheet: View {
    private enum Action {
        case lookup(deadline: ContinuousClock.Instant)
        case versions(deadline: ContinuousClock.Instant)
        case download(VMRestoreImageOffer)
        case remove(VMRestoreImageCache.Entry)

        var lookupDeadline: ContinuousClock.Instant? {
            switch self {
            case .lookup(let deadline), .versions(let deadline): deadline
            case .download, .remove: nil
            }
        }
    }

    private struct Operation: Identifiable {
        let id = UUID()
        let action: Action
    }

    let cache: VMRestoreImageCache
    let images: [VMRestoreImageCache.Entry]
    let catalogError: String?
    let refreshCatalog: () async -> Void
    @Binding var latest: VMRestoreImageOffer?
    @Binding var versionCatalog: VMRestoreImageReleaseService.Catalog?
    @Environment(\.dismiss) private var dismiss

    @State private var operation: Operation?
    @State private var activity: VMRestoreImageCache.Activity?
    @State private var failure: String?
    @State private var removal: VMRestoreImageCache.Entry?
    @State private var confirmsRemoval = false
    @State private var bootHistory: [VMRestoreImageCatalog.Key: VMRestoreImageBootHistory.Receipt] = [:]

    private static let catalogPage = URL(string: "https://ipsw.me/VirtualMac2,1/")

    var body: some View {
        let work = operation
        let pendingDownload: VMRestoreImageOffer? = if case .download(let offer) = work?.action { offer } else { nil }
        let testedOffers =
            versionCatalog?.offers.filter {
                bootHistory[VMRestoreImageCatalog.Key($0.version, build: $0.build)] != nil
            } ?? []
        let rows = VMRestoreImageCatalog.rows(
            cached: images, offers: (versionCatalog?.latestPerMajor ?? []) + testedOffers,
            latest: latest, bootHistory: bootHistory)
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore Images").font(.title2.bold())
            VMRestoreImageReleaseList(
                rows: rows,
                allowsDownload: operation == nil, download: { begin(.download($0)) }, remove: confirmRemoval)
            if let catalogError {
                Text(catalogError).font(.callout).foregroundStyle(.secondary)
            }
            if let pendingDownload {
                VMRestoreImageTransferProgress(offer: pendingDownload, activity: activity) { operation = nil }
            } else {
                lookupControls
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if let catalogPage = Self.catalogPage {
                    Link("Catalog from IPSW.me", destination: catalogPage)
                        .help("One latest listed release per macOS major.")
                        .font(.callout)
                }
                if let checked = versionCatalog?.checkedAt {
                    Text("Checked \(checked, format: .relative(presentation: .named))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 430)
        .task {
            bootHistory = VMRestoreImageBootHistory().receipts()
            await refreshCatalog()
        }
        .task(id: work?.id) {
            if let work, isCurrent(work) { await perform(work) }
        }
        .alert("Move Download to Trash?", isPresented: $confirmsRemoval, presenting: removal) { entry in
            Button("Move to Trash", role: .destructive) { begin(.remove(entry)) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("Move \(entry.info.title) to the Finder Trash. Existing VMs and bases keep working.")
        }
        .task(id: work?.id) {
            if let work, let deadline = work.action.lookupDeadline {
                await waitForLookupDeadline(deadline, work: work)
            }
        }
    }

    private var lookupControls: some View {
        HStack {
            Button("Check for Latest", action: checkForLatest)
                .disabled(operation != nil)
            Button(versionCatalog == nil ? "Load Version List" : "Refresh Version List", action: refreshVersions)
                .disabled(operation != nil)
            if let action = operation?.action, action.lookupDeadline != nil {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(lookupLabel(for: action))
            }
        }
    }

    private func checkForLatest() {
        begin(.lookup(deadline: ContinuousClock().now.advanced(by: .seconds(15))))
    }

    private func refreshVersions() {
        begin(.versions(deadline: ContinuousClock().now.advanced(by: .seconds(15))))
    }

    private func lookupLabel(for action: Action) -> String {
        if case .versions = action { return "Loading the version list" }
        return "Checking Apple for a restore image"
    }

    private func confirmRemoval(_ entry: VMRestoreImageCache.Entry) {
        removal = entry
        confirmsRemoval = true
    }

    private func begin(_ action: Action) {
        guard operation == nil else { return }
        switch action {
        case .lookup, .versions: break
        case .download, .remove: failure = nil
        }
        activity = nil
        operation = Operation(action: action)
    }

    private func perform(_ work: Operation) async {
        defer { if operation?.id == work.id { operation = nil } }
        do {
            switch work.action {
            case .lookup:
                let result = try await VMRestoreImageOffer.lookup()
                guard acceptsResult(work) else { return }
                latest = result
                failure = nil
            case .versions:
                let result = try await VMRestoreImageReleaseService.fetch()
                guard acceptsResult(work) else { return }
                VMRestoreImageReleaseService.save(result)
                versionCatalog = result
                failure = nil
            case .download(let offer):
                _ = try await cache.acquire(offer) { update in
                    if isCurrent(work) { activity = update }
                }
                guard isCurrent(work) else { return }
                await refreshCatalog()
            case .remove(let entry):
                try cache.moveToTrash(entry)
                await refreshCatalog()
            }
        } catch {
            guard acceptsResult(work) else { return }
            if case .versions = work.action, !(error is AgentVMError) {
                failure = "Couldn’t refresh the version list. Try again."
            } else {
                failure = error.localizedDescription
            }
        }
    }

    private func waitForLookupDeadline(_ deadline: ContinuousClock.Instant, work: Operation) async {
        do {
            try await Task.sleep(until: deadline, clock: .continuous)
        } catch {
            return
        }
        if isCurrent(work) { failLookup(work.action) }
    }

    private func acceptsResult(_ work: Operation) -> Bool {
        guard isCurrent(work) else { return false }
        if let deadline = work.action.lookupDeadline, ContinuousClock().now >= deadline {
            failLookup(work.action)
            return false
        }
        return true
    }

    private func failLookup(_ action: Action) {
        if case .versions = action {
            failure = "The request to IPSW.me timed out. Try again."
        } else {
            failure = "The request to Apple timed out. Try again."
        }
        operation = nil
    }

    private func isCurrent(_ work: Operation) -> Bool {
        !Task.isCancelled && operation?.id == work.id
    }
}
