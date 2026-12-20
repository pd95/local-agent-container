import SwiftUI

struct VMStatusSection<Content: View>: View {
    let title: String
    let status: String
    let marker: SetupStatusMarker
    var isExpanded: Binding<Bool>?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let isExpanded {
            DisclosureGroup(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: 6, content: content)
                    .padding(.top, 6)
            } label: {
                header
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                header.accessibilityAddTraits(.isHeader)
                content()
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
            marker
            Text(status)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}
