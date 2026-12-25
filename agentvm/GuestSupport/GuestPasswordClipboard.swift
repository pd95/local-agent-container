import AppKit

@MainActor
enum GuestPasswordClipboard {
    struct Ownership: Equatable {
        let id: UUID
        let changeCount: Int
    }

    private static let marker = NSPasteboard.PasteboardType("local.agentctl.agentvm.guest-password")

    static func isProtected(_ pasteboard: NSPasteboard) -> Bool { pasteboard.types?.contains(marker) == true }

    static func transferableText(from pasteboard: NSPasteboard) -> String? {
        guard case .copied(let text) = read(from: pasteboard) else { return nil }
        return text
    }

    static func read(from pasteboard: NSPasteboard) -> GuestClipboardWire.CopyResult {
        let count = pasteboard.changeCount
        guard let types = pasteboard.types, !types.contains(marker) else { return .rejected }
        guard !types.isEmpty else { return .unavailable(.empty) }
        guard types.contains(.string) else { return .unavailable(.unsupported) }
        let text = pasteboard.string(forType: .string)
        guard pasteboard.changeCount == count, let current = pasteboard.types, !current.contains(marker)
        else { return .rejected }
        guard let text else { return .unavailable(.unreadable) }
        guard !text.isEmpty else { return .unavailable(.empty) }
        guard text.utf8.count <= GuestClipboardWire.maximumBytes else { return .unavailable(.tooLarge) }
        return .copied(text)
    }

    static func copy(_ password: String, to pasteboard: NSPasteboard, replacing changeCount: Int) -> Ownership? {
        let id = UUID()
        let entry = NSPasteboardItem()
        guard entry.setString(password, forType: .string), entry.setString(id.uuidString, forType: marker),
            pasteboard.changeCount == changeCount
        else { return nil }
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([entry]) else { return nil }
        return .init(id: id, changeCount: pasteboard.changeCount)
    }

    static func clear(_ pasteboard: NSPasteboard, matching expected: Ownership) {
        guard ownership(of: pasteboard) == expected else { return }
        pasteboard.clearContents()
    }

    static func ownership(of pasteboard: NSPasteboard) -> Ownership? {
        let count = pasteboard.changeCount
        guard isProtected(pasteboard), let marker = pasteboard.string(forType: Self.marker),
            let id = UUID(uuidString: marker),
            pasteboard.changeCount == count
        else { return nil }
        return .init(id: id, changeCount: count)
    }
}
