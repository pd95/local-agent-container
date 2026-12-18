import AppKit
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct ConsolePlacementTests {
    @Test func fitsAFrameToTheDisplayWithTheLargestOverlap() {
        let primary = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let left = CGRect(x: -1000, y: 0, width: 1000, height: 700)
        let saved = CGRect(x: -350, y: 400, width: 500, height: 400)
        #expect(
            VMConsolePlacement.visibleFrame(for: saved, on: [primary, left])
                == CGRect(x: -500, y: 300, width: 500, height: 400))
    }

    @Test func recentersAFrameWhenItsDisplayIsGone() {
        let primary = CGRect(x: 0, y: 20, width: 1200, height: 800)
        let saved = CGRect(x: 1600, y: 100, width: 1400, height: 600)
        #expect(
            VMConsolePlacement.visibleFrame(for: saved, on: [primary])
                == CGRect(x: 0, y: 120, width: 1200, height: 600))
        #expect(VMConsolePlacement.visibleFrame(for: .zero, on: [primary]) == nil)
        #expect(VMConsolePlacement.visibleFrame(for: .infinite, on: [primary]) == nil)
        #expect(VMConsolePlacement.visibleFrame(for: saved, on: []) == nil)
    }

    @Test func remembersSeparateFramesAcrossConsoleWindows() throws {
        let primary = try #require(NSScreen.screens.first?.visibleFrame)
        try withLibrary { library in
            let first = try makeRuntime(library)
            let second = try makeRuntime(library)
            let firstFrame = CGRect(x: primary.minX + 32, y: primary.minY + 46, width: 420, height: 300)
            let secondFrame = CGRect(x: primary.minX + 125, y: primary.minY + 88, width: 360, height: 280)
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
            let normal = CGRect(x: primary.minX + 38, y: primary.minY + 32, width: 410, height: 300)
            window.setFrame(normal, display: false)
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

    private func withLibrary(_ body: (VMLibrary) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(VMLibrary(root: root))
    }
}
