import SwiftUI

struct VMRestoreImagesSheet: View {
    private enum Action {
        case lookup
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
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore Images").font(.title2.bold())
            if let catalogError {
                Text(catalogError).foregroundStyle(.secondary)
            } else if images.isEmpty {
                Text("No cached restore images.").foregroundStyle(.secondary)
            } else {
                List(images) { image in
                    HStack {
                        Text(image.info.title)
                            .help(image.url.path)
                        if image.info.build == latest?.info.build {
                            Spacer()
                            Text("Latest for This Mac")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                    }
                }
                .frame(height: min(130, CGFloat(images.count) * 28 + 12))
            }
            HStack {
                Button("Check for Latest") { begin(.lookup) }
                    .disabled(operation != nil)
                if let installerPage = Self.installerPage {
                    Link("Download from Apple", destination: installerPage)
                }
            }
            if let latest, !isDownloaded(latest.info.build) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Latest for This Mac").font(.caption).foregroundStyle(.secondary)
                        Text(latest.info.title)
                    }
                    Spacer()
                    if operation == nil {
                        Button("Download") { begin(.download(latest)) }
                    }
                }
            }
            if let operation {
                operationProgress(operation.action)
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 430)
        .onAppear(perform: refreshCatalog)
        .task(id: operation?.id) {
            if let operation { await perform(operation) }
        }
    }

    private func isDownloaded(_ build: String) -> Bool {
        downloadedBuild == build || images.contains { $0.info.build == build }
    }

    @ViewBuilder private func operationProgress(_ action: Action) -> some View {
        switch action {
        case .lookup:
            ProgressView("Checking Apple for a restore image…")
                .controlSize(.small)
            Button("Cancel Search") { operation = nil }
        case .download(let offer):
            if case .inspecting = activity {
                ProgressView("Checking the restore image…").controlSize(.small)
            } else {
                downloadProgress(offer)
            }
            Button("Cancel Download") { operation = nil }
        }
    }

    @ViewBuilder private func downloadProgress(_ offer: VMLatestRestoreImage) -> some View {
        let version = offer.info.version
        let label = "Downloading macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)…"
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

    private func begin(_ action: Action) {
        failure = nil
        activity = nil
        operation = Operation(action: action)
    }

    private func perform(_ work: Operation) async {
        defer { if operation?.id == work.id { operation = nil } }
        do {
            switch work.action {
            case .lookup:
                let result = try await VMLatestRestoreImage.lookup()
                guard isCurrent(work) else { return }
                latest = result
            case .download(let offer):
                _ = try await cache.acquire(offer) { update in
                    if isCurrent(work) { activity = update }
                }
                guard isCurrent(work) else { return }
                downloadedBuild = offer.info.build
                refreshCatalog()
            }
        } catch {
            guard isCurrent(work) else { return }
            failure = error.localizedDescription
        }
    }

    private func isCurrent(_ work: Operation) -> Bool {
        !Task.isCancelled && operation?.id == work.id
    }
}
