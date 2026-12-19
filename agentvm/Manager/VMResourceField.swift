import SwiftUI

struct VMResourceField: View {
    let title: String
    let bounds: ClosedRange<Int>?
    @Binding var text: String
    var initiallyFocused = false
    @FocusState private var focused: Bool
    @State private var showError = false

    private var value: Int? { Int(text) }

    var body: some View {
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 8) {
                    TextField(title, text: $text)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 84)
                        .focused($focused)
                        .onAppear { if initiallyFocused { focused = true } }
                    let currentValue = value ?? 0
                    let stepperBounds = bounds ?? currentValue...currentValue
                    Stepper(title, value: stepperValue(in: stepperBounds), in: stepperBounds)
                        .labelsHidden()
                        .disabled(bounds == nil)
                        .accessibilityHint(
                            bounds.map(rangeDescription) ?? "Available after checking the resource limits.")
                }
                if let bounds, showError, value.map(bounds.contains) != true {
                    Text(rangeDescription(bounds))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .onChange(of: focused) { wasFocused, isFocused in
            if wasFocused, !isFocused { showError = true }
        }
        .onChange(of: bounds) { _, newBounds in
            if newBounds != nil { showError = true }
        }
    }

    private func stepperValue(in bounds: ClosedRange<Int>) -> Binding<Int> {
        Binding(
            get: { min(max(value ?? bounds.lowerBound, bounds.lowerBound), bounds.upperBound) },
            set: { text = String($0) })
    }

    private func rangeDescription(_ bounds: ClosedRange<Int>) -> String {
        "Enter a whole number from \(bounds.lowerBound) to \(bounds.upperBound)."
    }
}
