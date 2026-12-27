import SwiftUI

struct VMSetupDetailsSheet: View {
    let library: VMLibrary
    let record: VMRecord
    let plan: GuestSetupPlan

    @Environment(\.dismiss) private var dismiss
    @State private var history: Result<VMSetupHistory?, any Error>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Setup Details").font(.title2.bold())
                Text(record.name).foregroundStyle(.secondary)
            }
            switch history {
            case .none:
                VMInlineProgress("Reading setup details…")
            case .failure:
                Text("Saved setup details are unavailable.").foregroundStyle(.secondary)
            case .success(let history):
                if history?.isEmpty != false {
                    Text("No detailed history recorded.").foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(plan.checklist) { step in
                            stepDetails(step, entry: history?[step.id])
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 340)
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(24)
        .frame(width: 440)
        .task(id: plan) {
            let result = await Task.detached(priority: .utility) { [library, record] in
                Result { try VMRuntime(library: library, record: record).setupHistory() }
            }.value
            guard !Task.isCancelled else { return }
            history = result
        }
    }

    private func stepDetails(_ step: GuestSetupPlan.Entry, entry: VMSetupHistory.Entry?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(step.id.title).font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let entry {
                if entry.latest.status == step.status {
                    event(entry.latest, label: entry.latest.status.title)
                } else {
                    Text(step.status.title).foregroundStyle(.secondary)
                    event(entry.latest, label: "Last recorded · \(entry.latest.status.title)")
                }
                if let previousFailure = entry.previousFailure {
                    event(previousFailure, label: "Previous failure")
                        .padding(.top, 4)
                }
            } else {
                Text(step.status.title).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func event(_ event: VMSetupHistory.Event, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LabeledContent {
                Text(event.date, format: .dateTime.month().day().hour().minute().second())
                    .foregroundStyle(.secondary)
            } label: {
                Text(label)
            }
            if let reason = event.reason {
                Text(reason.title).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
