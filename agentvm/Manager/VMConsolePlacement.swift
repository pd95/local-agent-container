import AppKit

@MainActor
final class VMConsolePlacement: NSObject, NSWindowDelegate {
    private let runtime: VMRuntime
    private let onClose: () -> Void
    private weak var window: NSWindow?
    private var lastWindowedFrame: CGRect?
    private var pendingFrame: CGRect?
    private var pendingWrite: Task<Void, Never>?
    private var transitioning = false

    init(runtime: VMRuntime, onClose: @escaping () -> Void = {}) {
        self.runtime = runtime
        self.onClose = onClose
    }

    private var storage: URL { runtime.directory.appending(path: "console-window.json") }

    func restore(on window: NSWindow, visibleFrames: [CGRect] = NSScreen.screens.map(\.visibleFrame)) {
        if let saved = try? runtime.library.read(CGRect.self, from: storage),
            let frame = Self.visibleFrame(for: saved, on: visibleFrames)
        {
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
        self.window = window
        lastWindowedFrame = window.frame
        window.delegate = self
    }

    nonisolated static func visibleFrame(for saved: CGRect, on displays: [CGRect]) -> CGRect? {
        guard usable(saved) else { return nil }
        let usableDisplays = displays.filter(usable)
        guard var display = usableDisplays.first else { return nil }
        var overlap = CGFloat.zero
        for candidate in usableDisplays {
            let intersection = candidate.intersection(saved)
            let area = intersection.width * intersection.height
            if area > overlap {
                display = candidate
                overlap = area
            }
        }

        let width = min(saved.width, display.width)
        let height = min(saved.height, display.height)
        let x = overlap > 0 ? saved.minX : display.midX - width / 2
        let y = overlap > 0 ? saved.minY : display.midY - height / 2
        return CGRect(
            x: min(max(x, display.minX), display.maxX - width),
            y: min(max(y, display.minY), display.maxY - height),
            width: width, height: height)
    }

    private nonisolated static func usable(_ frame: CGRect) -> Bool {
        !frame.isInfinite && frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width > 0 && frame.size.height > 0
            && frame.maxX.isFinite && frame.maxY.isFinite
    }

    func windowDidMove(_ notification: Notification) {
        recordFrame(of: notification.object as? NSWindow)
    }

    func windowDidResize(_ notification: Notification) {
        recordFrame(of: notification.object as? NSWindow)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        flush()
        onClose()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        beginTransition(of: notification.object as? NSWindow)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        beginTransition(of: notification.object as? NSWindow)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        endTransition(of: notification.object as? NSWindow)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        endTransition(of: window)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        endTransition(of: window)
    }

    func windowWillMiniaturize(_ notification: Notification) {
        beginTransition(of: notification.object as? NSWindow)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        endTransition(of: notification.object as? NSWindow)
    }

    func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        guard let pendingFrame else { return }
        do {
            try runtime.library.write(pendingFrame, to: storage)
            self.pendingFrame = nil
        } catch {
            NSLog("Could not remember the console position: %@", error.localizedDescription)
        }
    }

    private func recordFrame(of window: NSWindow?) {
        guard let window, window === self.window, window.isVisible, !transitioning, !window.isMiniaturized,
            !window.styleMask.contains(.fullScreen), Self.usable(window.frame), window.frame != lastWindowedFrame
        else { return }

        lastWindowedFrame = window.frame
        pendingFrame = window.frame
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            self?.flush()
        }
    }

    private func beginTransition(of window: NSWindow?) {
        guard let window, window === self.window else { return }
        transitioning = true
        flush()
    }

    private func endTransition(of window: NSWindow?) {
        guard let window, window === self.window else { return }
        transitioning = false
        if !window.isMiniaturized, !window.styleMask.contains(.fullScreen) {
            lastWindowedFrame = window.frame
        }
    }
}
