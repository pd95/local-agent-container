import AppKit
import Testing

@testable import AgentVM

@MainActor
struct ManagerToolbarTests {
    @Test func handsOffToolbarWhenManagerViewsOverlap() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let original = NSToolbar(identifier: "ManagerToolbarTests.original")
        window.toolbar = original

        let outgoing = ManagerToolbar.Coordinator()
        var outgoingCalls = 0
        outgoing.update(enabled: true) { outgoingCalls += 1 }
        outgoing.attach(to: window)
        let outgoingToolbar = try #require(window.toolbar)
        #expect(outgoingToolbar !== original)

        let incoming = ManagerToolbar.Coordinator()
        var incomingCalls = 0
        incoming.update(enabled: true) { incomingCalls += 1 }
        incoming.attach(to: window)
        let incomingToolbar = try #require(window.toolbar)
        #expect(incomingToolbar !== outgoingToolbar)

        outgoing.attach(to: nil)
        #expect(window.toolbar === incomingToolbar)
        let create = try #require(incomingToolbar.items.compactMap { $0.view as? NSButton }.first)
        create.performClick(nil)
        #expect(incomingCalls == 1)
        #expect(outgoingCalls == 0)

        incoming.update(enabled: false) { incomingCalls += 1 }
        #expect(create.isEnabled == false)

        incoming.attach(to: nil)
        #expect(window.toolbar === original)
    }
}
