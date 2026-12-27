import AppKit
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMConsoleToolbarTests {
    @Test func keepsRequestsIndependentAndRestoresHiddenNoticesFromToolbar() throws {
        let vm = UUID()
        var boot = VMBoot(id: UUID(), networkConnected: false)
        boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
        boot.installer = .init(request: UUID(), item: "installer", phase: .attention)
        boot.shutdown = .waiting
        boot.shutdownID = UUID()
        boot.shutdownHint = "Waiting for macOS"
        let requests = boot.attention(for: vm)
        #expect(requests.count == 2)
        #expect(requests == boot.attention(for: vm))
        #expect(requests.map(\.id) != boot.attention(for: UUID()).map(\.id))
        #expect(requests.filter(\.actionable).count == 1)
        let status = VMConsoleStatus()
        status.attention = requests
        status.shutdownHint = boot.shutdownHint
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let toolbar = VMConsoleToolbar(
            status: status, networkConnected: false, networkAvailable: false, networkCanConnectLive: false,
            stop: {}, changeNetwork: { _ in }, sendClipboard: {}, receiveClipboard: {},
            approvePasswordRequest: { _ in })
        toolbar.attach(to: window)
        let item = try #require(window.toolbar?.items.first { $0.label == "Notices" })
        let button = try #require(item.view as? NSButton)
        status.noticesHidden = true
        toolbar.updateNotices()
        #expect(button.toolTip == "Show Notices (2)")
        #expect(button.contentTintColor == .controlAccentColor)
        boot.shutdown = .forceAvailable
        status.attention = boot.attention(for: vm)
        #expect(status.noticesHidden)
        #expect(status.attention.filter(\.actionable).count == 2)
        boot.installer?.phase = .complete
        status.attention = boot.attention(for: vm)
        #expect(status.attention.map(\.id) == [requests[1].id])
        #expect(status.noticesHidden)
        button.performClick(nil)
        #expect(!status.noticesHidden)
        #expect(status.noticeCount == 1)
        boot.shutdown = nil
        status.attention = boot.attention(for: vm)
        #expect(status.attention.isEmpty)
    }

    @Test func opensManagerFromToolbarAndOverflow() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var opened = 0
        let toolbar = VMConsoleToolbar(
            status: VMConsoleStatus(), networkConnected: false, networkAvailable: false, networkCanConnectLive: false,
            stop: {}, changeNetwork: { _ in }, sendClipboard: {}, receiveClipboard: {},
            approvePasswordRequest: { _ in }, openManager: { opened += 1 })
        toolbar.attach(to: window)
        let item = try #require(window.toolbar?.items.first { $0.label == "Open VM Manager" })
        let overflow = try #require(item.menuFormRepresentation)
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        #expect(NSApp.sendAction(try #require(overflow.action), to: overflow.target, from: overflow))
        #expect(opened == 2)
    }

    @Test func relayMenuUsesItsOwnActionsAndReportsSavedAccess() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var relayActions: [String] = []
        var networkActions: [Bool] = []
        let toolbar = VMConsoleToolbar(
            status: VMConsoleStatus(), networkConnected: true, networkAvailable: true, networkCanConnectLive: true,
            relayAvailable: true, stop: {}, changeNetwork: { networkActions.append($0) }, sendClipboard: {},
            receiveClipboard: {}, approvePasswordRequest: { _ in }, allowRelay: { relayActions.append("allow") },
            retryRelay: { relayActions.append("retry") }, turnOffRelay: { relayActions.append("off") })
        toolbar.attach(to: window)
        let item = try #require(window.toolbar?.items.first { $0.label == "Relay" } as? NSMenuToolbarItem)
        func select(_ title: String) throws {
            let entry = try #require(item.menu.item(withTitle: title))
            let action = try #require(entry.action)
            #expect(NSApp.sendAction(action, to: entry.target, from: entry))
        }
        #expect(item.menu.item(withTitle: "ChatGPT on the Mac") != nil)
        try select("Allow for This VM…")
        toolbar.updateRelay(.init(phase: .ready, saved: true, detail: "ChatGPT on the Mac is ready."))
        toolbar.setNetwork(connected: false, busy: false)
        #expect(item.toolTip?.contains("is ready") == true)
        try select("Turn Off")
        #expect(relayActions == ["allow", "off"])
        #expect(networkActions.isEmpty)
    }

    @Test func togglesShortcutCaptureWithoutNetworkingAndKeepsItWhenTheToolbarRebuilds() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let status = VMConsoleStatus()
        let toolbar = VMConsoleToolbar(
            status: status, networkConnected: false, networkAvailable: false, networkCanConnectLive: false,
            stop: {}, changeNetwork: { _ in }, sendClipboard: {}, receiveClipboard: {},
            approvePasswordRequest: { _ in })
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

    @Test func approvesOnlyTheCurrentPasswordRequestFromItsOwnToolbarOrOverflow() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let status = VMConsoleStatus()
        var approvals: [GuestPasswordRequestWire.Identity] = []
        let toolbar = VMConsoleToolbar(
            status: status, networkConnected: false, networkAvailable: false, networkCanConnectLive: false,
            stop: {}, changeNetwork: { _ in }, sendClipboard: {}, receiveClipboard: {},
            approvePasswordRequest: { approvals.append($0) })
        toolbar.attach(to: window)
        let windowToolbar = try #require(window.toolbar)
        #expect(passwordItem(in: window) == nil)
        #expect(!windowToolbar.autosavesConfiguration)

        let boot = UUID()
        let earlier = GuestPasswordRequestWire.Identity(id: UUID(), boot: boot, userID: 501, username: "proof")
        let current = GuestPasswordRequestWire.Identity(id: UUID(), boot: boot, userID: 501, username: "proof")
        status.passwordRequest = earlier
        toolbar.updatePasswordRequest()
        let first = try #require(passwordItem(in: window))
        let oldButton = try #require(first.view as? NSButton)
        let oldOverflow = try #require(first.menuFormRepresentation)
        let action = try #require(oldButton.action)
        #expect(first.label == "Approve Password Request…")
        #expect(oldButton.title == first.label)
        #expect(oldButton.imagePosition == .imageLeading)
        #expect(oldButton.bezelColor == .controlAccentColor)
        #expect(windowToolbar.items.dropFirst().first === first)

        status.passwordRequest = current
        toolbar.updatePasswordRequest()
        let currentButton = try #require(passwordItem(in: window)?.view as? NSButton)
        #expect(currentButton !== oldButton)
        NSApp.sendAction(action, to: oldButton.target, from: oldButton)
        NSApp.sendAction(action, to: oldOverflow.target, from: oldOverflow)
        #expect(approvals.isEmpty)

        currentButton.performClick(nil)
        #expect(approvals == [current])
        status.authenticatingPasswordRequest = true
        toolbar.updatePasswordRequest()
        #expect(!currentButton.isEnabled)
        #expect(currentButton.title == first.label)
        #expect(currentButton.bezelColor == nil)
        NSApp.sendAction(action, to: currentButton.target, from: currentButton)
        #expect(approvals == [current])

        toolbar.allowNetworkChanges(on: window)
        let rebuilt = try #require(passwordItem(in: window))
        let rebuiltButton = try #require(rebuilt.view as? NSButton)
        #expect(rebuiltButton !== currentButton)
        #expect(!rebuiltButton.isEnabled)
        status.authenticatingPasswordRequest = false
        toolbar.updatePasswordRequest()
        let overflow = try #require(rebuilt.menuFormRepresentation?.copy() as? NSMenuItem)
        NSApp.sendAction(action, to: currentButton.target, from: currentButton)
        #expect(approvals == [current])
        NSApp.sendAction(action, to: overflow.target, from: overflow)
        #expect(approvals == [current, current])

        let pendingItemCount = try #require(window.toolbar?.items.count)
        status.passwordRequest = nil
        toolbar.updatePasswordRequest()
        #expect(passwordItem(in: window) == nil)
        NSApp.sendAction(action, to: overflow.target, from: overflow)
        #expect(approvals == [current, current])
        #expect(window.toolbar?.items.count == pendingItemCount - 2)
    }

    private func passwordItem(in window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == "ApprovePasswordRequest" }
    }

    private func captureItem(in window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.label == "Capture System Shortcuts" }
    }
}
