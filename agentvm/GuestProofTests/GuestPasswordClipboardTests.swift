import AppKit
import Testing

@testable import AgentVM

@MainActor
struct GuestPasswordClipboardTests {
    @Test func onlyExplicitCopyCanReturnASecret() {
        typealias Reply = GuestPasswordRequestWire.Reply
        #expect(Reply(status: .waiting).isValid)
        #expect(Reply(status: .approved).isValid)
        #expect(!Reply(status: .approved, password: "disposable-proof").isValid)
        #expect(!Reply(status: .copied).isValid)
        #expect(Reply(status: .copied, password: "disposable-proof").isValid)
    }

    @Test func approvalOnlyMatchesTheRenderedRequestAndACurrentVisibleConsole() {
        let boot = UUID()
        let earlier = GuestPasswordRequestWire.Identity(id: UUID(), boot: boot, userID: 501, username: "proof")
        let current = GuestPasswordRequestWire.Identity(id: UUID(), boot: boot, userID: 501, username: "proof")
        typealias Pending = GuestPasswordRequestListener.Pending
        let waiting = Pending(identity: current, deadline: .now + .seconds(30), status: .waiting)
        #expect(!waiting.matches(earlier, status: .waiting))
        #expect(!waiting.permitsCopy(for: current, consoleVisible: true))
        let approved = Pending(identity: current, deadline: .now + .seconds(30), status: .approved)
        #expect(!approved.permitsCopy(for: earlier, consoleVisible: true))
        #expect(!approved.permitsCopy(for: current, consoleVisible: false))
        #expect(approved.permitsCopy(for: current, consoleVisible: true))
        let expired = Pending(identity: current, deadline: .now - .seconds(1), status: .approved)
        #expect(!expired.permitsCopy(for: current, consoleVisible: true))
    }

    @Test func allowsGuestPasteButBlocksVMClipboardTransferAndClearsTheMarkedCopy() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let current = board.changeCount
        let count = try #require(GuestPasswordClipboard.copy("disposable-proof", to: board, replacing: current))
        let matches = board.string(forType: .string) == "disposable-proof"
        #expect(matches)
        #expect(GuestPasswordClipboard.transferableText(from: board) == nil)
        GuestPasswordClipboard.clear(board, matching: count)
        #expect(!GuestPasswordClipboard.isProtected(board))
        #expect(board.string(forType: .string) == nil)
    }

    @Test func refusesToOverwriteOrClearANewerGuestClipboardItem() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let current = board.changeCount
        let count = try #require(GuestPasswordClipboard.copy("disposable-proof", to: board, replacing: current))
        board.clearContents()
        try #require(board.setString("new clipboard contents", forType: .string))
        #expect(GuestPasswordClipboard.copy("disposable-proof", to: board, replacing: count.changeCount) == nil)
        GuestPasswordClipboard.clear(board, matching: count)
        #expect(GuestPasswordClipboard.transferableText(from: board) == "new clipboard contents")
    }
}
