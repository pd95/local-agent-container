import SwiftUI

struct SetupStatusRow: View {
    let marker: SetupStatusMarker
    let title: String
    let value: String
    var spokenValue: String?
    var detail: String?
    var valueIsPrimary = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                marker
                StatusValueLayout {
                    Text(title)
                } value: {
                    Text(value).foregroundStyle(valueIsPrimary ? .primary : .secondary)
                }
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
