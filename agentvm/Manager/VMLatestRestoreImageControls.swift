import SwiftUI

struct VMLatestRestoreImageControls: View {
    private enum Action {
        case lookup
        case use(VMLatestRestoreImage, cached: Bool)
    }

    private struct Operation: Identifiable {
        let id = UUID()
        let action: Action
        let startingSelection: URL?
    }

    let cache: VMRestoreImageCache
    @Binding var selectedImage: URL?
    let clearsGuestSetup: Bool

    @State private var operation: Operation?
    @State private var latest: VMLatestRestoreImage?
    @State private var hasCachedImage = false
    @State private var activity: VMRestoreImageCache.Activity?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let latest {
                LabeledContent("Latest for This Mac", value: latest.info.title)
                if operation == nil {
                    Button(hasCachedImage ? "Use Cached Image" : "Download and Use") {
                        begin(.use(latest, cached: hasCachedImage))
                    }
                    if clearsGuestSetup {
                        Text("Selecting a different restore image clears the guest setup choices.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if operation == nil {
                Button("Get Latest Restore Image…") { begin(.lookup) }
            }
            if let operation {
                operationProgress(operation.action)
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.secondary)
            }
        }
        .task(id: operation?.id) {
            if let operation { await perform(operation) }
        }
        .onChange(of: selectedImage) { _, _ in operation = nil }
    }

    @ViewBuilder private func operationProgress(_ action: Action) -> some View {
        switch action {
        case .lookup:
            ProgressView("Checking Apple for a restore image…")
                .controlSize(.small)
            Button("Cancel Search") { operation = nil }
        case .use(let offer, let cached):
            if case .inspecting = activity {
                ProgressView("Checking the restore image…").controlSize(.small)
            } else if cached {
                ProgressView("Checking the cached image…").controlSize(.small)
            } else {
                downloadProgress(offer)
            }
            if !cached {
                Button("Cancel Download") { operation = nil }
            }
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
        operation = Operation(action: action, startingSelection: selectedImage)
    }

    private func perform(_ work: Operation) async {
        defer { if operation?.id == work.id { operation = nil } }
        do {
            switch work.action {
            case .lookup:
                let result = try await VMLatestRestoreImage.lookup()
                let cachedImage = try await cache.cachedImage(for: result)
                guard isCurrent(work) else { return }
                latest = result
                hasCachedImage = cachedImage != nil
            case .use(let offer, let cached):
                let file: URL
                if cached {
                    guard let cachedImage = try await cache.cachedImage(for: offer) else {
                        guard isCurrent(work) else { return }
                        hasCachedImage = false
                        throw AgentVMError("The cached image is unavailable. Download it or choose a local image.")
                    }
                    file = cachedImage
                } else {
                    file = try await cache.acquire(offer) { update in
                        if isCurrent(work) { activity = update }
                    }
                }
                guard isCurrent(work) else { return }
                hasCachedImage = true
                selectedImage = file
            }
        } catch {
            guard isCurrent(work) else { return }
            failure = error.localizedDescription
        }
    }

    private func isCurrent(_ work: Operation) -> Bool {
        !Task.isCancelled && operation?.id == work.id && selectedImage == work.startingSelection
    }
}
