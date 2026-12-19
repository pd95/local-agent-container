import AppKit
import SwiftUI

struct ManagerToolbar: NSViewRepresentable {
    let canCreateVM: Bool
    let createVM: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WindowAnchor {
        let anchor = WindowAnchor()
        anchor.windowChanged = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return anchor
    }

    func updateNSView(_ anchor: WindowAnchor, context: Context) {
        context.coordinator.update(enabled: canCreateVM, action: createVM)
        context.coordinator.attach(to: anchor.window)
    }

    static func dismantleNSView(_ anchor: WindowAnchor, coordinator: Coordinator) {
        anchor.windowChanged = nil
        coordinator.attach(to: nil)
    }

    final class WindowAnchor: NSView {
        var windowChanged: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowChanged?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSToolbarDelegate {
        private let createID = NSToolbarItem.Identifier("AgentVM.CreateVM")
        private let toolbar = NSToolbar(identifier: "AgentVM.ManagerToolbar")
        private weak var window: NSWindow?
        private var previousToolbar: NSToolbar?
        private var createButton: NSButton?
        private var canCreateVM = false
        private var action: (() -> Void)?

        override init() {
            super.init()
            toolbar.delegate = self
            toolbar.allowsUserCustomization = false
            toolbar.autosavesConfiguration = false
            toolbar.displayMode = .iconOnly
        }

        func attach(to window: NSWindow?) {
            guard self.window !== window else { return }
            if let old = self.window, old.toolbar === toolbar { old.toolbar = previousToolbar }
            self.window = window
            let existing = window?.toolbar
            if let owner = existing?.delegate as? Coordinator, existing === owner.toolbar {
                previousToolbar = owner.previousToolbar
            } else {
                previousToolbar = existing
            }
            window?.toolbar = toolbar
        }

        func update(enabled: Bool, action: @escaping () -> Void) {
            canCreateVM = enabled
            createButton?.isEnabled = enabled
            self.action = action
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [createID, .sidebarTrackingSeparator]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            toolbarDefaultItemIdentifiers(toolbar)
        }

        func toolbar(
            _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar: Bool
        ) -> NSToolbarItem? {
            guard identifier == createID else { return nil }
            let title = String(localized: "Create VM…")
            let button = NSButton(title: title, target: self, action: #selector(startCreation))
            button.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.bezelStyle = .rounded
            button.isEnabled = canCreateVM
            button.setAccessibilityLabel(title)
            createButton = button

            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = title
            item.toolTip = title
            item.view = button
            return item
        }

        @objc private func startCreation() {
            if canCreateVM { action?() }
        }
    }
}
