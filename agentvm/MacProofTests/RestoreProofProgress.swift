import AppKit
import SwiftUI

@MainActor
@Observable
final class RestoreProofProgress {
    var title = "Checking restore image…"
    var detail = "The prepared VM stays stopped until you run the assisted check."
    var restoreFraction: Double?
    var shutdownDeadline: ContinuousClock.Instant?
    private var window: NSWindow?

    func show() {
        let controller = NSHostingController(rootView: RestoreProofProgressView(state: self))
        let window = NSWindow(contentViewController: controller)
        window.title = "AgentVM Restore Progress"
        window.isReleasedWhenClosed = false
        if let display = window.screen ?? NSScreen.main {
            let frame = display.visibleFrame
            window.setFrameTopLeftPoint(NSPoint(x: frame.minX + 24, y: frame.maxY - 24))
        }
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func close() {
        window?.close()
        window?.contentViewController = nil
        window = nil
    }
}

private struct RestoreProofProgressView: View {
    let state: RestoreProofProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.title).font(.headline)
            Text(state.detail)
                .fixedSize(horizontal: false, vertical: true)
            if let deadline = state.shutdownDeadline {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let seconds = max(0, ContinuousClock.now.duration(to: deadline).components.seconds + 1)
                    Text("Time remaining: \(seconds / 60):\(String(format: "%02lld", seconds % 60))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } else if let fraction = state.restoreFraction {
                ProgressView(value: fraction) {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                }
            } else {
                ProgressView()
            }
        }
        .frame(width: 340, alignment: .leading)
        .padding(18)
    }
}
