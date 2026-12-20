import SwiftUI

struct GuestSetupChecklist: View {
    let plan: GuestSetupPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(plan.isComplete ? "Setup complete" : "Setup Plan").font(.headline)
            ForEach(plan.steps) { step in
                VStack(alignment: .leading, spacing: 3) {
                    LabeledContent(step.id.title, value: step.status.title)
                    if let detail = step.detail {
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
