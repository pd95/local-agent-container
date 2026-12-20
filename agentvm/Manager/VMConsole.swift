import AppKit
import SwiftUI
import Virtualization

@MainActor
@Observable
final class VMConsoleStatus {
    var shutdownHint: String?
    var canForceStop = false
    var networkHint: String?
    var capturesSystemShortcuts = false
    var passwordRequest: GuestPasswordRequestWire.Identity?
    var authenticatingPasswordRequest = false
    var administratorEnrollment: GuestAdministratorEnrollmentWire.Offer?
    var authenticatingAdministratorEnrollment = false
}

struct VMConsoleContent: View {
    let machine: VZVirtualMachine
    let status: VMConsoleStatus
    let name: String
    var approvePasswordRequest: (GuestPasswordRequestWire.Identity) -> Void = { _ in }
    var denyPasswordRequest: (GuestPasswordRequestWire.Identity) -> Void = { _ in }
    var approveAdministratorEnrollment: (GuestAdministratorEnrollmentWire.Offer) -> Void = { _ in }
    var denyAdministratorEnrollment: (GuestAdministratorEnrollmentWire.Offer) -> Void = { _ in }
    let forceStop: () -> Void
    @State private var confirmingForceStop = false

    var body: some View {
        VStack(spacing: 0) {
            if let hint = status.shutdownHint {
                HStack(spacing: 12) {
                    Label(hint, systemImage: "power")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if status.canForceStop {
                        Button("Force Stop…") { confirmingForceStop = true }
                    }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.regularMaterial)
            }
            if let hint = status.networkHint {
                notice(hint, image: "network.slash")
            }
            if let enrollment = status.administratorEnrollment {
                HStack(spacing: 12) {
                    Label(
                        "Save \(enrollment.guest.username)’s password in the Mac Keychain for \(name)?",
                        systemImage: "key"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Don’t Save") { denyAdministratorEnrollment(enrollment) }
                    Button("Authenticate and Save") { approveAdministratorEnrollment(enrollment) }
                        .disabled(status.authenticatingAdministratorEnrollment)
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.regularMaterial)
            }
            if let request = status.passwordRequest {
                HStack(spacing: 12) {
                    Label("Share the saved password for \(request.username) with \(name)?", systemImage: "key")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Don’t Allow") { denyPasswordRequest(request) }
                    Button("Authenticate and Allow") { approvePasswordRequest(request) }
                        .disabled(status.authenticatingPasswordRequest)
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.regularMaterial)
            }
            VMConsole(machine: machine, capturesSystemShortcuts: status.capturesSystemShortcuts)
        }
        .alert("Force Stop “\(name)”?", isPresented: $confirmingForceStop) {
            Button("Cancel", role: .cancel) {}
            Button("Force Stop", role: .destructive, action: forceStop)
        } message: {
            Text("This immediately powers off the VM. Unsaved changes in macOS may be lost.")
        }
    }

    private func notice(_ text: String, image: String) -> some View {
        Label(text, systemImage: image)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.regularMaterial)
    }
}

struct VMConsole: NSViewRepresentable {
    let machine: VZVirtualMachine
    let capturesSystemShortcuts: Bool

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.virtualMachine = machine
        view.automaticallyReconfiguresDisplay = true
        Self.applyShortcutCapture(capturesSystemShortcuts, to: view)
        return view
    }

    func updateNSView(_ view: VZVirtualMachineView, context: Context) {
        Self.applyShortcutCapture(capturesSystemShortcuts, to: view)
    }

    static func applyShortcutCapture(_ captures: Bool, to view: VZVirtualMachineView) {
        guard view.capturesSystemKeys != captures else { return }
        view.capturesSystemKeys = captures
        if let window = view.window, window.isKeyWindow { window.makeFirstResponder(view) }
    }
}

@MainActor
final class VMConsoleToolbar: NSObject, NSToolbarDelegate {
    private static let network = NSToolbarItem.Identifier("VMNetwork")
    private static let shutdown = NSToolbarItem.Identifier("ShutDownGuest")
    private static let clipboard = NSToolbarItem.Identifier("SendMacClipboard")
    private static let copyClipboard = NSToolbarItem.Identifier("CopyVMClipboard")
    private static let shortcutCapture = NSToolbarItem.Identifier("CaptureSystemShortcuts")
    private let status: VMConsoleStatus
    private let stop: () -> Void
    private let changeNetwork: (Bool) -> Void
    private let sendClipboard: () -> Void
    private let receiveClipboard: () -> Void
    private var networkAvailable: Bool
    private var networkConnected: Bool
    private let networkCanConnectLive: Bool
    private var networkBusy = false
    private weak var networkItem: NSToolbarItem?
    private weak var clipboardItem: NSToolbarItem?
    private weak var copyClipboardItem: NSToolbarItem?
    private weak var shortcutCaptureItem: NSToolbarItem?

    init(
        status: VMConsoleStatus, networkConnected: Bool, networkAvailable: Bool, networkCanConnectLive: Bool,
        stop: @escaping () -> Void, changeNetwork: @escaping (Bool) -> Void, sendClipboard: @escaping () -> Void,
        receiveClipboard: @escaping () -> Void
    ) {
        self.status = status
        self.networkConnected = networkConnected
        self.networkAvailable = networkAvailable
        self.networkCanConnectLive = networkCanConnectLive
        self.stop = stop
        self.changeNetwork = changeNetwork
        self.sendClipboard = sendClipboard
        self.receiveClipboard = receiveClipboard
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
        var items: [NSToolbarItem.Identifier] = [.flexibleSpace]
        if networkAvailable { items += [Self.copyClipboard, Self.clipboard, .space] }
        items.append(Self.shortcutCapture)
        if networkAvailable { items += [.space, Self.network] }
        return items + [.space, Self.shutdown]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func setClipboardBusy(_ busy: Bool) {
        clipboardItem?.isEnabled = !busy
        copyClipboardItem?.isEnabled = !busy
    }

    func setNetwork(connected: Bool, busy: Bool) {
        networkConnected = connected
        networkBusy = busy
        if let networkItem { updateNetwork(networkItem) }
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.autovalidates = false
        switch identifier {
        case Self.shortcutCapture:
            item.label = "Capture System Shortcuts"
            item.paletteLabel = item.label
            item.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: item.label)
            let button = NSButton()
            button.bezelStyle = .toolbar
            button.setButtonType(.pushOnPushOff)
            button.imagePosition = .imageOnly
            button.image = item.image
            button.target = self
            button.action = #selector(toggleShortcutCapture)
            button.setAccessibilityLabel(item.label)
            item.view = button
            let menuItem = NSMenuItem(title: item.label, action: #selector(toggleShortcutCapture), keyEquivalent: "")
            menuItem.target = self
            item.menuFormRepresentation = menuItem
            if flag { shortcutCaptureItem = item }
            updateShortcutCapture(item)
        case Self.network:
            let button = NSButton()
            button.bezelStyle = .toolbar
            button.setButtonType(networkCanConnectLive ? .pushOnPushOff : .momentaryPushIn)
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
        case Self.clipboard:
            item.label = "Send Mac Clipboard to VM"
            item.toolTip = "Send plain text to the VM clipboard, then paste in the guest."
            item.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: item.label)
            item.action = #selector(sendMacClipboard)
            if flag { clipboardItem = item }
        case Self.copyClipboard:
            item.label = "Copy VM Clipboard to Mac"
            item.toolTip = "Copy plain text from the VM clipboard to the Mac."
            item.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: item.label)
            item.action = #selector(copyGuestClipboard)
            if flag { copyClipboardItem = item }
        default:
            return nil
        }
        return item
    }

    @objc private func toggleNetwork() {
        changeNetwork(!networkConnected)
        if let networkItem { updateNetwork(networkItem) }
    }

    @objc private func toggleShortcutCapture() {
        status.capturesSystemShortcuts.toggle()
        if let shortcutCaptureItem { updateShortcutCapture(shortcutCaptureItem) }
    }

    @objc private func shutDown() { stop() }

    @objc private func sendMacClipboard() { sendClipboard() }

    @objc private func copyGuestClipboard() { receiveClipboard() }

    private func updateShortcutCapture(_ item: NSToolbarItem) {
        let captures = status.capturesSystemShortcuts
        let help =
            captures
            ? "Supported system shortcuts go to the VM. Click to return them to this Mac."
            : "Supported system shortcuts stay on this Mac. Click to send them to the VM."
        item.toolTip = help
        let state: NSControl.StateValue = captures ? .on : .off
        item.menuFormRepresentation?.state = state
        if let button = item.view as? NSButton {
            button.state = state
            button.contentTintColor = captures ? .controlAccentColor : nil
            button.toolTip = help
            button.setAccessibilityHelp(help)
        }
    }

    private func updateNetwork(_ item: NSToolbarItem) {
        let state = networkConnected ? "Network connected" : "Network disconnected"
        if !networkCanConnectLive {
            item.label = "Connect VM Network After Restart"
        } else {
            item.label = networkConnected ? "Disconnect VM Network" : "Connect VM Network"
        }
        item.isEnabled = !networkBusy
        item.toolTip = item.label
        item.image =
            NSImage(systemSymbolName: networkConnected ? "network" : "network.slash", accessibilityDescription: state)
            ?? NSImage(systemSymbolName: "network", accessibilityDescription: state)
        if let button = item.view as? NSButton {
            button.image = item.image
            button.state = networkConnected ? .on : .off
            button.isEnabled = !networkBusy
            button.toolTip = item.toolTip
            button.setAccessibilityLabel(item.label)
        }
    }
}
