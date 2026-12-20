import AppKit
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMConsoleToolbarTests {
    @Test func togglesShortcutCaptureWithoutNetworkingAndKeepsItWhenTheToolbarRebuilds() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let status = VMConsoleStatus()
        let toolbar = VMConsoleToolbar(
            status: status, networkConnected: false, networkAvailable: false, networkCanConnectLive: false,
            stop: {}, changeNetwork: { _ in }, sendClipboard: {}, receiveClipboard: {})
        toolbar.attach(to: window)
        let display = VZVirtualMachineView()
        let initial = try #require(captureItem(in: window)?.view as? NSButton)
        VMConsole.applyShortcutCapture(status.capturesSystemShortcuts, to: display)
        #expect(!display.capturesSystemKeys)
        #expect(initial.state == .off)
        #expect(initial.toolTip?.contains("stay on this Mac") == true)

        initial.performClick(nil)
        VMConsole.applyShortcutCapture(status.capturesSystemShortcuts, to: display)
        #expect(display.capturesSystemKeys)
        #expect(initial.state == .on)
        #expect(initial.toolTip?.contains("go to the VM") == true)

        toolbar.allowNetworkChanges(on: window)
        let rebuiltItem = try #require(captureItem(in: window))
        let rebuilt = try #require(rebuiltItem.view as? NSButton)
        let overflow = try #require(rebuiltItem.menuFormRepresentation)
        #expect(rebuilt !== initial)
        #expect(rebuilt.state == .on)
        #expect(overflow.state == .on)
        let overflowAction = try #require(overflow.action)
        #expect(NSApp.sendAction(overflowAction, to: overflow.target, from: overflow))
        VMConsole.applyShortcutCapture(status.capturesSystemShortcuts, to: display)
        #expect(!display.capturesSystemKeys)
        #expect(rebuilt.state == .off)
        #expect(overflow.state == .off)
    }

    private func captureItem(in window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.label == "Capture System Shortcuts" }
    }
}
