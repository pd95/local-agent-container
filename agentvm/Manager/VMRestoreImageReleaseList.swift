import SwiftUI

struct VMRestoreImageReleaseList: View {
    let allowsDownload: Bool
    let isDownloaded: (VMRestoreImageOffer) -> Bool
    let download: (VMRestoreImageOffer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selected Apple Restore Images")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("AgentVM checks whether this Mac supports the image after downloading it.")
                .font(.callout)
                .foregroundStyle(.secondary)

            ViewThatFits(in: .vertical) {
                releases
                ScrollView { releases }
            }
            .frame(maxHeight: 265)
        }
    }

    private var releases: some View {
        VStack(spacing: 0) {
            ForEach(VMRestoreImageOffer.selectedReleases) { offer in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(offer.title)
                        if let bytes = offer.downloadSize {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if isDownloaded(offer) {
                        Text("Downloaded").foregroundStyle(.secondary)
                    } else {
                        Button("Download") { download(offer) }
                            .accessibilityLabel("Download \(offer.title)")
                            .disabled(!allowsDownload)
                    }
                }
                .padding(.vertical, 5)
                .accessibilityElement(children: .contain)
                if offer.id != VMRestoreImageOffer.selectedReleases.last?.id {
                    Divider()
                }
            }
        }
    }
}
