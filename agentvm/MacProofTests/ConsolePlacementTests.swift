import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct ConsolePlacementTests {
    private struct ProofDisplay: NSViewRepresentable {
        let view: VMConsoleDisplayView
        let captures: Bool
        func makeNSView(context: Context) -> VMConsoleDisplayView { view }
        func updateNSView(_ view: VMConsoleDisplayView, context: Context) {
            VMConsole.applyShortcutCapture(captures, to: view)
        }
    }

    @Test func noticesPreserveTheDisplayUntilTheWindowResizes() async throws {
        let status = VMConsoleStatus()
        let display = VMConsoleDisplayView()
        let content = VMConsoleContent(
            display: { ProofDisplay(view: display, captures: $0) }, status: status, name: "Proof", forceStop: {})
        let window = VMConsolePlacement.makeWindow(rootView: content)
        defer { window.close() }
        window.orderBack(nil)
        func layout() async throws -> CGSize {
            try await Task.sleep(for: .milliseconds(50))
            window.contentView?.layoutSubtreeIfNeeded()
            try #require(display.window === window)
            return display.bounds.size
        }
        let initial = try await layout()
        #expect(initial == VMConsolePlacement.preferredContentSize)
        let point = display.convert(NSPoint(x: initial.width / 2, y: initial.height - 55), to: nil)
        let hit = window.contentView?.hitTest(point)
        let second = VMConsoleStatus()
        second.networkHint = "Other VM"
        status.networkHint = "Network disconnected"
        status.capturesSystemShortcuts = true
        #expect(try await layout() == initial)
        #expect(display.capturesSystemKeys)
        status.shutdownHint = "Waiting for macOS"
        status.canForceStop = true
        status.administratorEnrollment = .init(
            guest: .init(id: UUID(), boot: UUID(), userID: 501, username: "proof"), plan: UUID(), hostBoot: UUID())
        #expect(try await layout() == initial)
        status.noticesHidden = true
        #expect(try await layout() == initial)
        #expect(window.contentView?.hitTest(point) === hit)
        #expect(status.noticeCount == 3 && !second.noticesHidden && second.noticeCount == 1)
        status.noticesHidden = false
        status.networkHint = nil
        status.shutdownHint = nil
        status.administratorEnrollment = nil
        status.capturesSystemShortcuts = false
        #expect(try await layout() == initial)
        #expect(!display.capturesSystemKeys)
        let resized = CGSize(width: 1200, height: 800)
        window.setContentSize(resized)
        #expect(try await layout() == resized)
    }

    @Test func fitsAnUndersizedFrameToTheDisplayWithTheLargestOverlap() {
        let primary = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let left = CGRect(x: -1000, y: 0, width: 1000, height: 700)
        let saved = CGRect(x: -350, y: 400, width: 500, height: 400)
        #expect(VMConsolePlacement.destination(for: saved, on: [primary, left]) == left)
        let fitted = VMConsolePlacement.fit(saved, to: left, minimumFrameSize: CGSize(width: 1152, height: 772))
        #expect(fitted == left)
    }

    @Test func recentersAFrameWhenItsDisplayIsGone() {
        let primary = CGRect(x: 0, y: 20, width: 1200, height: 800)
        let saved = CGRect(x: 1600, y: 100, width: 1400, height: 600)
        #expect(VMConsolePlacement.destination(for: saved, on: [primary]) == primary)
        let fitted = VMConsolePlacement.fit(saved, to: primary, minimumFrameSize: CGSize(width: 1152, height: 772))
        #expect(fitted == CGRect(x: 0, y: 34, width: 1200, height: 772))
        #expect(VMConsolePlacement.destination(for: .zero, on: [primary]) == nil)
        #expect(VMConsolePlacement.destination(for: .infinite, on: [primary]) == nil)
        #expect(VMConsolePlacement.destination(for: saved, on: []) == nil)
    }

    @Test func restoresAnOldSmallFrameAtTheConsoleMinimum() async throws {
        let display = try #require(NSScreen.main?.visibleFrame)
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let runtime = try makeRuntime(library)
        let saved = CGRect(x: display.minX + 32, y: display.minY + 40, width: 375, height: 350)
        let file = runtime.directory.appending(path: "console-window.json")
        try library.write(saved, to: file)
        let window = makeWindow()
        defer { window.close() }
        let placement = VMConsolePlacement(runtime: runtime)
        placement.restore(on: window, visibleFrames: [display])
        let available = window.contentRect(forFrameRect: display).size
        #expect(window.contentMinSize.width == min(1152, available.width))
        #expect(window.contentMinSize.height == min(720, available.height))
        #expect(window.contentRect(forFrameRect: window.frame).size == window.contentMinSize)
        #expect(display.contains(window.frame))
        window.orderBack(nil)
        window.setContentSize(CGSize(width: 375, height: 350))
        let deadline = ContinuousClock.now + .seconds(1)
        while window.contentRect(forFrameRect: window.frame).size != window.contentMinSize, .now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(window.contentRect(forFrameRect: window.frame).size == window.contentMinSize)
    }

    @Test func keepsAtLeastTheReferenceDesktopAtSmallViewports() {
        let normal = CGSize(width: 1152, height: 720)
        let wide = CGSize(width: 1100, height: 550)
        let large = CGSize(width: 1800, height: 1100)
        let invalidAspect = CGSize(width: 1024, height: 1)
        let minimum = CGSize(width: 1440, height: 900)
        #expect(VMConsoleDisplayView.desktopSize(for: normal) == minimum)
        #expect(VMConsoleDisplayView.desktopSize(for: wide) == CGSize(width: 1800, height: 900))
        #expect(VMConsoleDisplayView.desktopSize(for: large) == large)
        #expect(VMConsoleDisplayView.desktopSize(for: invalidAspect) == minimum)
        #expect(VMConsoleDisplayView.desktopSize(for: .zero) == nil)
    }

    @Test func hostedConsoleClampsTheNativeResizeProposal() throws {
        try withLibrary { library in
            let runtime = try makeRuntime(library)
            let placement = VMConsolePlacement(runtime: runtime)
            let window = VMConsolePlacement.makeWindow(rootView: Color.clear)
            window.toolbar = NSToolbar(identifier: .init(UUID().uuidString))
            window.toolbarStyle = .unified
            placement.restore(on: window)
            window.orderBack(nil)
            defer { window.close() }
            window.contentView?.layoutSubtreeIfNeeded()
            let display = try #require(window.screen?.visibleFrame)
            let available = window.contentRect(forFrameRect: display).size
            let minimum = CGSize(width: min(1152, available.width), height: min(720, available.height))
            let minimumFrame = window.frameRect(forContentRect: CGRect(origin: .zero, size: minimum)).size
            #expect(window.styleMask.contains(.resizable))
            #expect(window.delegate === placement)
            #expect(window.contentMinSize == minimum)

            window.contentMinSize = .zero
            let tiny = CGSize(width: 97, height: 89)
            let wide = CGSize(width: minimumFrame.width + 50, height: 89)
            let tall = CGSize(width: 97, height: minimumFrame.height + 50)
            let larger = CGSize(width: wide.width, height: tall.height)
            let delegate = try #require(window.delegate)
            #expect(delegate.windowWillResize?(window, to: tiny) == minimumFrame)
            let clampedWide = CGSize(width: wide.width, height: minimumFrame.height)
            let clampedTall = CGSize(width: minimumFrame.width, height: tall.height)
            #expect(delegate.windowWillResize?(window, to: wide) == clampedWide)
            #expect(delegate.windowWillResize?(window, to: tall) == clampedTall)
            #expect(delegate.windowWillResize?(window, to: larger) == larger)

            placement.windowWillEnterFullScreen(
                Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
            #expect(delegate.windowWillResize?(window, to: tiny) == tiny)
        }
    }

    @Test func remembersSeparateFramesAcrossConsoleWindows() throws {
        let primary = try #require(NSScreen.screens.first?.visibleFrame)
        try withLibrary { library in
            let first = try makeRuntime(library)
            let second = try makeRuntime(library)
            let width = min(1210, primary.width - 40)
            let height = min(800, primary.height - 20)
            let firstFrame = CGRect(x: primary.minX, y: primary.minY, width: width, height: height)
            let secondFrame = firstFrame.offsetBy(dx: 20, dy: 10)
            try changeAndClose(runtime: first, frame: firstFrame)
            try changeAndClose(runtime: second, frame: secondFrame)

            for (runtime, frame) in [(first, firstFrame), (second, secondFrame)] {
                let placement = VMConsolePlacement(runtime: runtime)
                let reopened = makeWindow()
                placement.restore(on: reopened)
                #expect(reopened.frame == frame)
                reopened.close()
            }
        }
    }

    @Test func closingAnUntouchedFallbackKeepsTheOriginalPlacement() throws {
        try withLibrary { library in
            let runtime = try makeRuntime(library)
            let file = runtime.directory.appending(path: "console-window.json")
            let original = CGRect(x: 2000, y: 150, width: 420, height: 320)
            try library.write(original, to: file)
            let window = makeWindow()
            let placement = VMConsolePlacement(runtime: runtime)
            placement.restore(on: window, visibleFrames: [CGRect(x: 0, y: 0, width: 800, height: 600)])
            #expect(window.frame != original)
            window.orderBack(nil)
            window.close()
            #expect(try library.read(CGRect.self, from: file) == original)
        }
    }

    @Test func ignoresFullscreenTransitionFramesAndUnreadableSavedData() throws {
        let primary = try #require(NSScreen.screens.first?.visibleFrame)
        try withLibrary { library in
            let runtime = try makeRuntime(library)
            let file = runtime.directory.appending(path: "console-window.json")
            let window = makeWindow()
            let placement = VMConsolePlacement(runtime: runtime)
            try Data("not a rectangle".utf8).write(to: file)
            placement.restore(on: window)
            window.orderBack(nil)
            window.setFrame(primary, display: false)
            window.setFrameOrigin(CGPoint(x: primary.minX, y: primary.minY + 1))
            let normal = window.frame
            placement.windowWillEnterFullScreen(
                Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
            window.setFrame(primary, display: false)
            window.close()
            #expect(try library.read(CGRect.self, from: file) == normal)
        }
    }

    private func makeRuntime(_ library: VMLibrary) throws -> VMRuntime {
        let vm = VMRecord(
            id: UUID(), name: "Console Placement Proof", release: "27.3", build: "proof",
            diskGiB: 160, cpuCount: 4, memoryGiB: 8)
        try FileManager.default.createDirectory(at: library.instance(vm.id), withIntermediateDirectories: true)
        return VMRuntime(library: library, record: vm)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func changeAndClose(runtime: VMRuntime, frame: CGRect) throws {
        let placement = VMConsolePlacement(runtime: runtime)
        let window = makeWindow()
        placement.restore(on: window)
        window.orderBack(nil)
        window.setFrame(frame, display: false)
        window.close()
        let file = runtime.directory.appending(path: "console-window.json")
        #expect(try runtime.library.read(CGRect.self, from: file) == frame)
    }

    private func makeLibrary() throws -> VMLibrary {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return VMLibrary(root: root)
    }

    private func withLibrary(_ body: (VMLibrary) throws -> Void) throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        try body(library)
    }
}
