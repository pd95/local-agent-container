import AppKit
import SwiftUI

@MainActor
final class VMConsolePlacement: NSObject, NSWindowDelegate {
    static let preferredContentSize = CGSize(width: 1152, height: 720)
    private let runtime: VMRuntime
    private let onClose: () -> Void
    private weak var window: NSWindow?
    private var lastWindowedFrame: CGRect?
    private var pendingFrame: CGRect?
    private var pendingWrite: Task<Void, Never>?
    private var minimumAdjustmentScheduled = false
    private var transitioning = false

    init(runtime: VMRuntime, onClose: @escaping () -> Void = {}) {
        self.runtime = runtime
        self.onClose = onClose
    }

    static func makeWindow<Content: View>(rootView: Content) -> NSWindow {
        let bounds = CGRect(origin: .zero, size: preferredContentSize)
        let window = NSWindow(
            contentRect: bounds, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        let container = NSView(frame: bounds)
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window.contentView = container
        window.isReleasedWhenClosed = false
        return window
    }

    private var storage: URL { runtime.directory.appending(path: "console-window.json") }

    func restore(on window: NSWindow, visibleFrames: [CGRect] = NSScreen.screens.map(\.visibleFrame)) {
        let saved = try? runtime.library.read(CGRect.self, from: storage)
        if saved.map(Self.usable) != true { window.center() }
        let proposed = saved.flatMap { Self.usable($0) ? $0 : nil } ?? window.frame
        if let display = Self.destination(for: proposed, on: visibleFrames) {
            window.contentMinSize = minimumContentSize(of: window, on: display)
            let frame = Self.fit(proposed, to: display, minimumFrameSize: minimumFrameSize(of: window, on: display))
            window.setFrame(frame, display: false)
        } else {
            window.contentMinSize = Self.preferredContentSize
        }
        self.window = window
        lastWindowedFrame = window.frame
        window.delegate = self
    }

    nonisolated static func destination(for frame: CGRect, on displays: [CGRect]) -> CGRect? {
        guard usable(frame) else { return nil }
        let usableDisplays = displays.filter(usable)
        guard var display = usableDisplays.first else { return nil }
        var overlap = CGFloat.zero
        for candidate in usableDisplays {
            let intersection = candidate.intersection(frame)
            let area = intersection.width * intersection.height
            if area > overlap {
                display = candidate
                overlap = area
            }
        }

        return display
    }

    nonisolated static func fit(_ saved: CGRect, to display: CGRect, minimumFrameSize: CGSize) -> CGRect {
        let intersection = display.intersection(saved)
        let overlap = intersection.width * intersection.height
        let width = min(max(saved.width, minimumFrameSize.width), display.width)
        let height = min(max(saved.height, minimumFrameSize.height), display.height)
        let x = overlap > 0 ? saved.minX : display.midX - width / 2
        let y = overlap > 0 ? saved.minY : display.midY - height / 2
        return CGRect(
            x: min(max(x, display.minX), display.maxX - width),
            y: min(max(y, display.minY), display.maxY - height),
            width: width, height: height)
    }

    private func minimumContentSize(of window: NSWindow, on display: CGRect?) -> CGSize {
        guard let display else { return Self.preferredContentSize }
        let available = window.contentRect(forFrameRect: display).size
        return CGSize(
            width: min(Self.preferredContentSize.width, available.width),
            height: min(Self.preferredContentSize.height, available.height))
    }

    private func minimumFrameSize(of window: NSWindow, on display: CGRect?) -> CGSize {
        let content = minimumContentSize(of: window, on: display)
        return window.frameRect(forContentRect: CGRect(origin: .zero, size: content)).size
    }

    private nonisolated static func usable(_ frame: CGRect) -> Bool {
        !frame.isInfinite && frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width > 0 && frame.size.height > 0
            && frame.maxX.isFinite && frame.maxY.isFinite
    }

    func windowDidMove(_ notification: Notification) {
        recordFrame(of: notification.object as? NSWindow)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender === window, isWindowed(sender) else { return frameSize }
        let minimum = minimumFrameSize(of: sender, on: (sender.screen ?? NSScreen.main)?.visibleFrame)
        return CGSize(width: max(frameSize.width, minimum.width), height: max(frameSize.height, minimum.height))
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.window else { return }
        if !scheduleMinimumAdjustment(for: window) { recordFrame(of: window) }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        windowDidResize(notification)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.window,
            let frame = window.screen?.visibleFrame
        else { return }
        window.contentMinSize = minimumContentSize(of: window, on: frame)
        _ = scheduleMinimumAdjustment(for: window)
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

    private func isWindowed(_ window: NSWindow) -> Bool {
        !transitioning && !window.isMiniaturized && !window.styleMask.contains(.fullScreen)
    }

    private func belowMinimum(_ window: NSWindow, on display: CGRect?) -> Bool {
        let minimum = minimumFrameSize(of: window, on: display)
        return isWindowed(window) && (window.frame.width < minimum.width || window.frame.height < minimum.height)
    }

    private func scheduleMinimumAdjustment(for window: NSWindow) -> Bool {
        guard belowMinimum(window, on: window.screen?.visibleFrame) else { return false }
        if window.inLiveResize || minimumAdjustmentScheduled { return true }
        minimumAdjustmentScheduled = true
        Task { @MainActor [weak self, weak window] in
            guard let self else { return }
            minimumAdjustmentScheduled = false
            guard let window, window === self.window, !window.inLiveResize,
                let display = window.screen?.visibleFrame, belowMinimum(window, on: display)
            else { return }
            let frame = Self.fit(window.frame, to: display, minimumFrameSize: minimumFrameSize(of: window, on: display))
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
        return true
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
            _ = scheduleMinimumAdjustment(for: window)
            lastWindowedFrame = window.frame
        }
    }
}
