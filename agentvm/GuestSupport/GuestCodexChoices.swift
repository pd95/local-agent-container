import SwiftUI

struct GuestCodexChoices: View {
    let offers: [GuestCodexOffer]
    let installed: [GuestInstallerItem]
    let offlineGuest: Bool
    let browse: (String?) -> Void
    let select: (GuestCodexOffer, Bool) -> Void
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
                        browse(nil)
                    }
                    TextField("Exact version", text: $exact)
                        .frame(width: 110)
                    Button("Find Version") {
                        latest = false
                        browse(exact)
                    }
                    .disabled(!GuestInstallerItem.isVersion(exact))
                }
                if !offers.isEmpty {
                    Picker("Version", selection: $selected) {
                        ForEach(offers) { offer in
                            let local = installed.contains { $0.kind == .codex && $0.version == offer.version }
                            Text(offer.label + (local ? " · In Library" : "")).tag(Optional(offer.id))
                        }
                    }
                    if let offer = offers.first(where: { $0.id == selected }) {
                        let useLatest = latest && offer == offers.first
                        if useLatest {
                            Text("Latest Compatible resolves at startup. A larger download requires confirmation.")
                                .foregroundStyle(.secondary)
                        }
                        Button(offlineGuest ? "Download & Install" : "Download") { select(offer, useLatest) }
                    }
                }
            }
            .padding(.top, 6)
        }
        .onChange(of: offers, initial: true) { selected = offers.first?.id }
    }
}
