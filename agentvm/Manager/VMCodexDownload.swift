import Foundation

@MainActor
struct VMCodexDownload {
    typealias Transfer = @MainActor (URL, URL, Int64, @escaping VMRestoreImageDownload.Report) async throws -> Void

    let catalog: VMInstallerLibrary
    var transfer: Transfer = { source, destination, bytes, report in
        try await VMRestoreImageDownload.fetch(
            from: source, to: destination, requiredHost: "github.com",
            redirectHosts: ["release-assets.githubusercontent.com", "objects.githubusercontent.com"],
            maximumBytes: bytes, report: report)
    }

    func fetch(_ offer: GuestCodexOffer, report: @escaping VMRestoreImageDownload.Report)
        async throws -> GuestInstallerItem
    {
        guard offer.isValid else { throw AgentVMError("Choose a supported Codex release.") }
        try catalog.prepareManagedState()
        let state = catalog.managedState.appending(path: offer.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try catalog.library.requireOwnedDirectory(state)
        let lease = state.appending(path: "request-\(UUID())")
        let interest = try VMFileLock(at: lease)
        defer {
            interest.release()
            try? FileManager.default.removeItem(at: lease)
        }
        return try await withTaskCancellationHandler {
            try await acquire(offer, state: state, report: report)
        } onCancel: {
            try? FileManager.default.removeItem(at: lease)
        }
    }

    private func acquire(
        _ offer: GuestCodexOffer, state: URL, report: @escaping VMRestoreImageDownload.Report
    ) async throws -> GuestInstallerItem {
        let path = state.appending(path: "transfer.lock")
        while true {
            try Task.checkCancellation()
            if let lock = try VMFileLock.tryAcquire(at: path) {
                defer { lock.release() }
                let existing = try await Task.detached(priority: .utility) { [catalog] in
                    try catalog.existing(offer)
                }.value
                if let existing { return existing }
                let shared = Task { try await download(offer, state: state, report: report) }
                let watch = Task {
                    while !Task.isCancelled {
                        let files = FileManager.default
                        guard let leases = try? files.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
                        else {
                            shared.cancel()
                            return
                        }
                        let requests = leases.filter {
                            $0.lastPathComponent.hasPrefix("request-")
                                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                        }
                        if !requests.contains(where: { VMFileLock.isHeld(at: $0) }) {
                            shared.cancel()
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                }
                defer { watch.cancel() }
                let item = try await shared.value
                try Task.checkCancellation()
                return item
            }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    private func download(
        _ offer: GuestCodexOffer, state: URL, report: @escaping VMRestoreImageDownload.Report
    ) async throws -> GuestInstallerItem {
        let work = state.appending(path: "transfer-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appending(path: GuestCodexReleaseArchive.filename)
        try await transfer(VMCodexReleases.url(offer), file, offer.bytes, report)
        try Task.checkCancellation()
        let importing = Task.detached(priority: .utility) { [catalog] in
            try catalog.importDownload(file, offer: offer)
        }
        return try await withTaskCancellationHandler {
            try await importing.value
        } onCancel: {
            importing.cancel()
        }
    }
}
