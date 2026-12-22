import SwiftUI

struct VMStatusSection<Content: View>: View {
    let title: String
    var status: String?
    var marker: SetupStatusMarker?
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

    @ViewBuilder
    private var header: some View {
        if let status {
            StatusValueLayout {
                Text(title).font(.headline)
            } value: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let marker { marker }
                    Text(status).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            Text(title).font(.headline)
        }
    }
}
