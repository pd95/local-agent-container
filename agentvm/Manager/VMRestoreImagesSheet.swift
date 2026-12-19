import SwiftUI

struct VMRestoreImagesSheet: View {
    private enum Action {
        case lookup(deadline: ContinuousClock.Instant)
        case download(VMLatestRestoreImage)
    }

    private struct Operation: Identifiable {
        let id = UUID()
        let action: Action
    }

    let cache: VMRestoreImageCache
    let images: [VMRestoreImageCache.Entry]
    let catalogError: String?
    let refreshCatalog: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var operation: Operation?
    @State private var latest: VMLatestRestoreImage?
    @State private var activity: VMRestoreImageCache.Activity?
    @State private var failure: String?
    @State private var downloadedBuild: String?

    private static let installerPage = URL(string: "https://developer.apple.com/download/os/")

    var body: some View {
        let work = operation
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore Images").font(.title2.bold())
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloaded")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let catalogError {
                    Text(catalogError).foregroundStyle(.secondary)
                } else if images.isEmpty {
                    Text("No restore images downloaded.").foregroundStyle(.secondary)
                } else {
                    ViewThatFits(in: .vertical) {
                        downloadedRows
                        ScrollView { downloadedRows }
                    }
                    .frame(maxHeight: 144)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                appleActivity
                if let failure {
                    Text(failure).font(.callout).foregroundStyle(.secondary)
                }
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
        .onAppear(perform: refreshCatalog)
        .task(id: work?.id) {
            if let work, isCurrent(work) { await perform(work) }
        }
        .task(id: work?.id) {
            if let work, case .lookup(let deadline) = work.action {
                await waitForLookupDeadline(deadline, work: work)
            }
        }
    }

    private var downloadedRows: some View {
        VStack(spacing: 0) {
            ForEach(images) { image in
                HStack {
                    Text(image.info.title)
                        .help(image.url.path)
                    Spacer()
                    if image.info.build == latest?.info.build {
                        Text("Latest for This Mac")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 5)
                if image.id != images.last?.id {
                    Divider()
                }
            }
        }
    }

    @ViewBuilder private var appleActivity: some View {
        if case .download(let offer) = operation?.action {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    if case .inspecting = activity {
                        ProgressView("Checking the restore image…").controlSize(.small)
                    } else {
                        downloadProgress(offer)
                    }
                }
                Spacer()
                Button("Cancel Download") { operation = nil }
            }
        } else {
            HStack {
                Button("Check for Latest", action: checkForLatest)
                    .disabled(operation != nil)
                if operation != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Checking Apple for a restore image")
                }
            }
            if let latest, !isDownloaded(latest.info.build) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Latest for This Mac").font(.callout).foregroundStyle(.secondary)
                        Text(latest.info.title)
                    }
                    Spacer()
                    Button("Download") { begin(.download(latest)) }
                        .disabled(operation != nil)
                }
            }
        }
    }

    private func isDownloaded(_ build: String) -> Bool {
        downloadedBuild == build || images.contains { $0.info.build == build }
    }

    @ViewBuilder private func downloadProgress(_ offer: VMLatestRestoreImage) -> some View {
        let label = "Downloading \(offer.info.title)…"
        if case .downloading(let progress) = activity {
            if let expected = progress.expected {
                ProgressView(label, value: Double(progress.received), total: Double(expected))
                Text("\(size(progress.received)) of \(size(expected)) downloaded")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView(label).controlSize(.small)
                Text("\(size(progress.received)) downloaded")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else {
            ProgressView(label).controlSize(.small)
        }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func checkForLatest() {
        begin(.lookup(deadline: ContinuousClock().now.advanced(by: .seconds(15))))
    }

    private func begin(_ action: Action) {
        if case .download = action { failure = nil }
        activity = nil
        operation = Operation(action: action)
    }

    private func perform(_ work: Operation) async {
        defer { if operation?.id == work.id { operation = nil } }
        do {
            switch work.action {
            case .lookup:
                let result = try await VMLatestRestoreImage.lookup()
                guard acceptsResult(work) else { return }
                latest = result
                failure = nil
            case .download(let offer):
                _ = try await cache.acquire(offer) { update in
                    if isCurrent(work) { activity = update }
                }
                guard isCurrent(work) else { return }
                downloadedBuild = offer.info.build
                refreshCatalog()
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
