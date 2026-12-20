import SwiftUI

struct SetupStatusRow: View {
    let marker: SetupStatusMarker
    let title: String
    let value: String
    var spokenValue: String?
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                marker
                Text(title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(value)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(spokenValue ?? value)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 24)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
