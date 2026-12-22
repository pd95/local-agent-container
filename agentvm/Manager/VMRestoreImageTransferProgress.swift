import SwiftUI

struct VMRestoreImageTransferProgress: View {
    let offer: VMRestoreImageOffer
    let activity: VMRestoreImageCache.Activity?
    let cancel: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                if case .inspecting = activity {
                    ProgressView("Checking the restore image…").controlSize(.small)
                } else {
                    downloadProgress
                }
            }
            Spacer()
            Button("Cancel Download", action: cancel)
        }
    }

    @ViewBuilder private var downloadProgress: some View {
        let label = "Downloading \(offer.title)…"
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
}
