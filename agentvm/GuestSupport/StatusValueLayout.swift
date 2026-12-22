import SwiftUI

struct StatusValueLayout<Title: View, Value: View>: View {
    @ViewBuilder let title: () -> Title
    @ViewBuilder let value: () -> Value

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                title().fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                value().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                title()
                value()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
