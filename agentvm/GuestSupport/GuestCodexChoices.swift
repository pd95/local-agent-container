import SwiftUI

struct GuestCodexChoices: View {
    static func selection(
        for version: String?, offers: [GuestCodexOffer], allowsLatest: Bool
    ) -> String? {
        if let version { return offers.first(where: { $0.version == version })?.id }
        return allowsLatest ? "latest" : offers.first?.id
    }

    let offers: [GuestCodexOffer]
    let installed: [GuestInstallerItem]
    let queue: GuestInstallationQueue?
    let offlineGuest: Bool
    let browse: (String?) -> Void
    let select: (GuestCodexOffer, Bool, UUID?) -> Void
    @State private var selected: String?
    @State private var exact = ""
    @State private var latest = true

    var body: some View {
        DisclosureGroup("Download Codex CLI") {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    offlineGuest
                        ? "The Mac downloads the package. VM networking stays unchanged."
                        : "Download the full Apple silicon package from OpenAI’s GitHub releases."
                )
                .foregroundStyle(.secondary)
                HStack {
                    Button("Check Releases") {
                        latest = true
                        selected = Self.selection(for: nil, offers: offers, allowsLatest: offlineGuest)
                        browse(nil)
                    }
                    TextField("Exact version", text: $exact)
                        .frame(width: 110)
                    Button("Find Version") {
                        latest = false
                        selected = Self.selection(for: exact, offers: offers, allowsLatest: offlineGuest)
                        browse(exact)
                    }
                    .disabled(!GuestInstallerItem.isVersion(exact))
                }
                if !offers.isEmpty {
                    Picker("Version", selection: $selected) {
                        if latest, let first = offers.first {
                            Text("Latest Compatible · \(first.label)").tag(Optional("latest"))
                        }
                        ForEach(offers) { offer in
                            let local = installed.contains { $0.kind == .codex && $0.version == offer.version }
                            Text(offer.label + (local ? " · Same version in library" : "")).tag(Optional(offer.id))
                        }
                    }
                    let useLatest = latest && offlineGuest && selected == "latest"
                    if let offer = useLatest ? offers.first : offers.first(where: { $0.id == selected }) {
                        if useLatest {
                            Text("Resolves when the job starts. A larger package waits for your approval.")
                                .foregroundStyle(.secondary)
                        }
                        let approvals = queue?.jobs.filter { $0.needsDownloadApproval == true } ?? []
                        if approvals.isEmpty {
                            Button(offlineGuest ? "Download & Install" : "Download") {
                                select(offer, useLatest, nil)
                            }
                        } else {
                            ForEach(approvals) { job in
                                Button("Approve \(offer.label) for \(job.target.title)") {
                                    select(offer, false, job.id)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 6)
        }
        .onChange(of: offers, initial: true) {
            if !offers.contains(where: { $0.id == selected }) {
                selected = latest && offlineGuest ? "latest" : offers.first?.id
            }
        }
    }
}
