import SwiftUI

struct VMRestoreImagesSheet: View {
    private enum Action {
        case lookup(deadline: ContinuousClock.Instant)
        case download(VMRestoreImageOffer)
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
    @Environment(\.dismiss) private var dismiss

    @State private var operation: Operation?
    @State private var activity: VMRestoreImageCache.Activity?
    @State private var failure: String?

    private static let installerPage = URL(string: "https://developer.apple.com/download/os/")

    var body: some View {
        let work = operation
        let pendingDownload: VMRestoreImageOffer? = if case .download(let offer) = work?.action { offer } else { nil }
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore Images").font(.title2.bold())
            VMRestoreImageReleaseList(
                rows: VMRestoreImageCatalog.rows(cached: images, latest: latest),
                allowsDownload: operation == nil, download: { begin(.download($0)) })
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
                if let installerPage = Self.installerPage {
                    Link("Apple Downloads", destination: installerPage)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 430)
        .task { await refreshCatalog() }
        .task(id: work?.id) {
            if let work, isCurrent(work) { await perform(work) }
        }
        .task(id: work?.id) {
            if let work, case .lookup(let deadline) = work.action {
                await waitForLookupDeadline(deadline, work: work)
            }
        }
    }

    private var lookupControls: some View {
        HStack {
            Button("Check for Latest", action: checkForLatest)
                .disabled(operation != nil)
            if operation != nil {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Checking Apple for a restore image")
            }
        }
    }

    private func checkForLatest() {
        begin(.lookup(deadline: ContinuousClock().now.advanced(by: .seconds(15))))
    }

    private func begin(_ action: Action) {
        guard operation == nil else { return }
        if case .download = action { failure = nil }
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
            case .download(let offer):
                _ = try await cache.acquire(offer) { update in
                    if isCurrent(work) { activity = update }
                }
                guard isCurrent(work) else { return }
                await refreshCatalog()
            }
        } catch {
            guard acceptsResult(work) else { return }
            failure = error.localizedDescription
        }
    }

    private func waitForLookupDeadline(_ deadline: ContinuousClock.Instant, work: Operation) async {
        do {
            try await Task.sleep(until: deadline, clock: .continuous)
        } catch {
            return
        }
        if isCurrent(work) { failLookup() }
    }

    private func acceptsResult(_ work: Operation) -> Bool {
        guard isCurrent(work) else { return false }
        if case .lookup(let deadline) = work.action, ContinuousClock().now >= deadline {
            failLookup()
            return false
        }
        return true
    }

    private func failLookup() {
        failure = "The request to Apple timed out. Try again."
        operation = nil
    }

    private func isCurrent(_ work: Operation) -> Bool {
        !Task.isCancelled && operation?.id == work.id
    }
}
