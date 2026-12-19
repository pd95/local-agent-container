import SwiftUI

struct VMRestoreImageReleaseList: View {
    let rows: [VMRestoreImageCatalog.Row]
    let allowsDownload: Bool
    let download: (VMRestoreImageOffer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AgentVM checks compatibility with this Mac after downloading an image.")
                .font(.callout)
                .foregroundStyle(.secondary)

            ViewThatFits(in: .vertical) {
                releases
                ScrollView { releases }
            }
            .frame(maxHeight: 330)
        }
    }

    private var releases: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).help(row.local?.url.path ?? row.title)
                        if let detail = sizeDetail(row) {
                            Text(detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if row.isLatest {
                        Text("Latest for This Mac").font(.callout).foregroundStyle(.secondary)
                    }
                    if row.local == nil, let offer = row.offer {
                        Button("Download", systemImage: "icloud.and.arrow.down") { download(offer) }
                            .buttonStyle(.borderless)
                            .labelStyle(.iconOnly)
                            .accessibilityLabel("Download \(row.title)")
                            .help("Download from Apple")
                            .disabled(!allowsDownload)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .contain)
                .accessibilityValue(row.local == nil ? "Available to download" : "Downloaded")
                if row.id != rows.last?.id {
                    Divider()
                }
            }
        }
    }

    private func sizeDetail(_ row: VMRestoreImageCatalog.Row) -> String? {
        if let local = row.local {
            return local.allocatedBytes.map { "\(size(Int64($0))) on disk" }
        }
        return row.offer?.downloadSize.map { "\(size($0)) download" }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
