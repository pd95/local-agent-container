import AppKit
import SwiftUI
import Virtualization

struct VMConsole: NSViewRepresentable {
    let machine: VZVirtualMachine

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.virtualMachine = machine
        view.capturesSystemKeys = true
        view.automaticallyReconfiguresDisplay = true
        return view
    }

    func updateNSView(_ view: VZVirtualMachineView, context: Context) {}
}

@MainActor
final class VMConsoleToolbar: NSObject, NSToolbarDelegate {
    private static let network = NSToolbarItem.Identifier("VMNetwork")
    private static let shutdown = NSToolbarItem.Identifier("ShutDownGuest")
    private let stop: () -> Void
    private let changeNetwork: (Bool) -> Bool
    private var networkAvailable: Bool
    private var networkConnected: Bool
    private weak var networkItem: NSToolbarItem?

    init(
        networkConnected: Bool, networkAvailable: Bool, stop: @escaping () -> Void,
        changeNetwork: @escaping (Bool) -> Bool
    ) {
        self.networkConnected = networkConnected
        self.networkAvailable = networkAvailable
        self.stop = stop
        self.changeNetwork = changeNetwork
    }

    func attach(to window: NSWindow) {
        let toolbar = NSToolbar(identifier: "AgentVMConsole")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        window.toolbar = toolbar
        window.toolbarStyle = .unified
    }

    func allowNetworkChanges(on window: NSWindow) {
        guard !networkAvailable else { return }
        networkAvailable = true
        attach(to: window)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        networkAvailable ? [.flexibleSpace, Self.network, Self.shutdown] : [.flexibleSpace, Self.shutdown]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.autovalidates = false
        switch identifier {
        case Self.network:
            let button = NSButton()
            button.bezelStyle = .toolbar
            button.setButtonType(.pushOnPushOff)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(toggleNetwork)
            item.view = button
            item.paletteLabel = "VM Network"
            if flag { networkItem = item }
            updateNetwork(item)
        case Self.shutdown:
            item.label = "Shut Down Guest"
            item.paletteLabel = item.label
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "power", accessibilityDescription: item.label)
            item.action = #selector(shutDown)
        default:
            return nil
        }
        return item
    }

    @objc private func toggleNetwork() {
        networkConnected = changeNetwork(!networkConnected)
        if let networkItem { updateNetwork(networkItem) }
    }

    @objc private func shutDown() { stop() }

    private func updateNetwork(_ item: NSToolbarItem) {
        let state = networkConnected ? "Network connected" : "Network disconnected"
        item.label = networkConnected ? "Disconnect VM Network" : "Connect VM Network"
        item.toolTip = item.label
        item.image =
            NSImage(systemSymbolName: networkConnected ? "network" : "network.slash", accessibilityDescription: state)
            ?? NSImage(systemSymbolName: "network", accessibilityDescription: state)
        if let button = item.view as? NSButton {
            button.image = item.image
            button.state = networkConnected ? .on : .off
            button.toolTip = item.toolTip
            button.setAccessibilityLabel(item.label)
        }
    }
}
