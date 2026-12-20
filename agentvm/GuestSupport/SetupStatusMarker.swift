import SwiftUI

enum SetupStatusMarker: View {
    case complete, attention, pending, working, next
    case information(String)

    var body: some View {
        Group {
            switch self {
            case .complete:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .attention:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            case .pending:
                Image(systemName: "circle").foregroundStyle(.secondary)
            case .working:
                ProgressView().progressViewStyle(.circular).controlSize(.small)
            case .next:
                Image(systemName: "arrow.right.circle.fill").foregroundStyle(Color.accentColor)
            case .information(let systemImage):
                Image(systemName: systemImage).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16)
        .accessibilityHidden(true)
    }
}
