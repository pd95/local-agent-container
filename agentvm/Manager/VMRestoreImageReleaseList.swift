import SwiftUI

struct VMRestoreImageReleaseList: View {
    let rows: [VMRestoreImageCatalog.Row]
    let allowsDownload: Bool
    let download: (VMRestoreImageOffer) -> Void
    let remove: (VMRestoreImageCache.Entry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Images download from Apple. AgentVM checks compatibility after download.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if rows.isEmpty {
                Text("Load the version list to browse available images.").foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .vertical) {
                    releases
                    ScrollView { releases }
                }
                .frame(maxHeight: 330)
            }
        }
    }

    private var releases: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).help(row.local?.url.path ?? row.title)
                        HStack(spacing: 4) {
                            if let detail = sizeDetail(row) {
                                Text(detail)
                                if row.boot != nil { Text("·").accessibilityHidden(true) }
                            }
                            if let boot = row.boot {
                                Text("Booted on This Mac")
                                    .help(boot.detail)
                                    .accessibilityHint(boot.detail)
                            }
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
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
                .contentShape(Rectangle())
                .accessibilityElement(children: .contain)
                .accessibilityValue(row.local == nil ? "Available to download" : "Downloaded")
                .accessibilityActions {
                    if let local = row.local, allowsDownload {
                        Button("Move Download to Trash…") { remove(local) }
                    }
                }
                .contextMenu {
                    if let local = row.local {
                        Button("Move Download to Trash…", systemImage: "trash", role: .destructive) {
                            remove(local)
                        }
                        .disabled(!allowsDownload)
                    }
                }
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
