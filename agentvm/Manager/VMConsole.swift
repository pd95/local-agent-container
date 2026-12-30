import AppKit
import SwiftUI
import Virtualization

@MainActor
@Observable
final class VMConsoleStatus {
    var attention: [VMAttention] = [] {
        didSet {
            if attention.contains(where: { request in !oldValue.contains { $0.id == request.id } }) {
                noticesHidden = false
            }
        }
    }
    var noticesHidden = false
    var noticeCount: Int {
        attention.filter { $0.id.reason != .shutdown }.count
            + [shutdownHint != nil, networkHint != nil, administratorEnrollment != nil].filter { $0 }.count
    }
    var shutdownHint: String?
    var canForceStop = false
    var networkHint: String?
    var capturesSystemShortcuts = false
    var passwordRequest: GuestPasswordRequestWire.Identity?
    var authenticatingPasswordRequest = false
    var administratorEnrollment: GuestAdministratorEnrollmentWire.Offer?
    var authenticatingAdministratorEnrollment = false
    var shareReview: VMSharedFoldersOverview.LiveSelection?
    var shareProblem: String?

    func reviewFolder(_ folder: URL, in runtime: VMRuntime) {
        guard shareReview == nil, shareProblem == nil, !authenticatingPasswordRequest,
            administratorEnrollment == nil, passwordRequest == nil, shutdownHint == nil
        else { return }
        do {
            guard let boot = runtime.status(), boot.workspace != nil, boot.guestUpdateControl != nil,
                boot.liveGuestBuild()?.supportsWorkspace == true, boot.shutdown == nil, boot.unconfirmedShare == nil
            else { throw AgentVMError("Connect or update AgentVM-Guest before sharing a folder.") }
            let record = try runtime.library.read(VMRecord.self, from: runtime.directory.appending(path: "vm.json"))
            guard record.id == runtime.record.id, record.isCloneSource, record.temporaryClone != true else {
                throw AgentVMError("Choose an ordinary VM to share a folder.")
            }
            let current = VMRuntime(library: runtime.library, record: record)
            shareReview = try .init(directory: folder, boot: boot, runtime: current)
        } catch {
            shareProblem = error.localizedDescription
        }
    }
}

struct VMConsoleContent<Display: View>: View {
    let display: (Bool) -> Display
    let status: VMConsoleStatus
    let name: String
    var approveAdministratorEnrollment: (GuestAdministratorEnrollmentWire.Offer) -> Void = { _ in }
    var denyAdministratorEnrollment: (GuestAdministratorEnrollmentWire.Offer) -> Void = { _ in }
    var stopWaiting: (VMAttention.ID) -> Void = { _ in }
    let forceStop: () -> Void
    @State private var confirmingForceStop = false

    var body: some View {
        @Bindable var status = status
        display(status.capturesSystemShortcuts)
            .overlay(alignment: .top) {
                if status.noticeCount > 0 && !status.noticesHidden {
                    notices
                        .padding(.top, 32)
                        .padding(.horizontal, 16)
                }
            }
            .onChange(of: status.administratorEnrollment) { status.noticesHidden = false }
            .onChange(of: status.networkHint) { status.noticesHidden = false }
            .sheet(item: $status.shareReview) { selection in
                VMSharedFoldersOverview.LiveShareReview(
                    selected: selection, reload: {}, dismiss: { status.shareReview = nil }, revealInFinder: true
                )
                .frame(width: 440)
                .interactiveDismissDisabled()
            }
            .alert(
                "Share a Folder",
                isPresented: Binding(get: { status.shareProblem != nil }, set: { if !$0 { status.shareProblem = nil } })
            ) {
                Button("Close") { status.shareProblem = nil }
            } message: {
                Text(status.shareProblem ?? "")
            }
            .alert("Force Stop “\(name)”?", isPresented: $confirmingForceStop) {
                Button("Cancel", role: .cancel) {}
                Button("Force Stop", role: .destructive, action: forceStop)
            } message: {
                Text("This immediately powers off the VM. Unsaved changes in macOS may be lost.")
            }
    }

    private var notices: some View {
        VStack(alignment: .trailing, spacing: 0) {
            noticeRows
            Button("Hide Notices", systemImage: "chevron.up") { status.noticesHidden = true }
                .buttonStyle(.link)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
        }
        .font(.callout)
        .frame(maxWidth: 680)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 4, y: 2)
    }

    @ViewBuilder private var noticeRows: some View {
        ForEach(status.attention.filter { $0.id.reason != .shutdown }) { request in
            notice(request.message, image: request.id.reason == .installation ? "shippingbox" : "lock")
        }
        if let hint = status.shutdownHint {
            HStack(spacing: 12) {
                Label(hint, systemImage: "power")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let request = status.attention.first(where: { $0.id.reason == .shutdown }) {
                    Button("Stop Waiting") { stopWaiting(request.id) }
                        .help("macOS may still shut down.")
                }
                if status.canForceStop {
                    Button("Force Stop…") { confirmingForceStop = true }
                }
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        if let hint = status.networkHint {
            notice(hint, image: "network.slash")
        }
        if let enrollment = status.administratorEnrollment {
            HStack(spacing: 12) {
                Label(enrollment.summary(vm: name), systemImage: "key")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel") { denyAdministratorEnrollment(enrollment) }
                Button(enrollment.approvalTitle) { approveAdministratorEnrollment(enrollment) }
                    .disabled(status.authenticatingAdministratorEnrollment)
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func notice(_ text: String, image: String) -> some View {
        Label(text, systemImage: image)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
    }
}

struct VMConsole: NSViewRepresentable {
    let machine: VZVirtualMachine
    let capturesSystemShortcuts: Bool
    let dropFolder: (URL) -> Void

    func makeNSView(context: Context) -> VMConsoleDisplayView {
        let view = VMConsoleDisplayView()
        view.virtualMachine = machine
        view.dropFolder = dropFolder
        view.registerForDraggedTypes([.fileURL])
        Self.applyShortcutCapture(capturesSystemShortcuts, to: view)
        return view
    }

    func updateNSView(_ view: VMConsoleDisplayView, context: Context) {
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
    private static let relay = NSToolbarItem.Identifier("VMRelay")
    private static let shutdown = NSToolbarItem.Identifier("ShutDownGuest")
    private static let notices = NSToolbarItem.Identifier("VMNotices")
    private static let manager = NSToolbarItem.Identifier("OpenVMManager")
    private static let clipboard = NSToolbarItem.Identifier("SendMacClipboard")
    private static let copyClipboard = NSToolbarItem.Identifier("CopyVMClipboard")
    private static let shortcutCapture = NSToolbarItem.Identifier("CaptureSystemShortcuts")
    private static let passwordRequest = NSToolbarItem.Identifier("ApprovePasswordRequest")
    private let status: VMConsoleStatus
    private let stop: () -> Void
    private let openManager: () -> Void
    private let changeNetwork: (Bool) -> Void
    private let sendClipboard: () -> Void
    private let receiveClipboard: () -> Void
    private let approvePasswordRequest: (GuestPasswordRequestWire.Identity) -> Void
    private let relayAvailable: Bool
    private let allowRelay: () -> Void
    private let retryRelay: () -> Void
    private let turnOffRelay: () -> Void
    private var networkAvailable: Bool
    private var networkConnected: Bool
    private let networkCanConnectLive: Bool
    private var networkBusy = false
    private weak var networkItem: NSToolbarItem?
    private weak var noticesItem: NSToolbarItem?
    private weak var clipboardItem: NSToolbarItem?
    private weak var copyClipboardItem: NSToolbarItem?
    private weak var shortcutCaptureItem: NSToolbarItem?
    private weak var toolbar: NSToolbar?
    private weak var passwordRequestItem: NSToolbarItem?
    private weak var relayItem: NSMenuToolbarItem?
    private var relayStatus: VMRelayStatus?
    private var renderedPasswordRequest: GuestPasswordRequestWire.Identity?

    init(
        status: VMConsoleStatus, networkConnected: Bool, networkAvailable: Bool, networkCanConnectLive: Bool,
        relayAvailable: Bool = false,
        stop: @escaping () -> Void, changeNetwork: @escaping (Bool) -> Void, sendClipboard: @escaping () -> Void,
        receiveClipboard: @escaping () -> Void,
        approvePasswordRequest: @escaping (GuestPasswordRequestWire.Identity) -> Void,
        allowRelay: @escaping () -> Void = {}, retryRelay: @escaping () -> Void = {},
        turnOffRelay: @escaping () -> Void = {}, openManager: @escaping () -> Void = {}
    ) {
        self.status = status
        self.networkConnected = networkConnected
        self.networkAvailable = networkAvailable
        self.networkCanConnectLive = networkCanConnectLive
        self.stop = stop
        self.openManager = openManager
        self.changeNetwork = changeNetwork
        self.sendClipboard = sendClipboard
        self.receiveClipboard = receiveClipboard
        self.approvePasswordRequest = approvePasswordRequest
        self.relayAvailable = relayAvailable
        self.allowRelay = allowRelay
        self.retryRelay = retryRelay
        self.turnOffRelay = turnOffRelay
    }

    func attach(to window: NSWindow) {
        let toolbar = NSToolbar(identifier: .init("AgentVMConsole-\(UUID())"))
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        self.toolbar = toolbar
        passwordRequestItem = nil
        renderedPasswordRequest = nil
        window.toolbar = toolbar
        window.toolbarStyle = .unified
    }

    func allowNetworkChanges(on window: NSWindow) {
        guard !networkAvailable else { return }
        networkAvailable = true
        attach(to: window)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let items = toolbarDefaultItemIdentifiers(toolbar)
        return status.passwordRequest == nil ? items + [Self.passwordRequest] : items
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var items: [NSToolbarItem.Identifier] = [.flexibleSpace]
        if status.passwordRequest != nil { items += [Self.passwordRequest, .space] }
        if networkAvailable { items += [Self.copyClipboard, Self.clipboard, .space] }
        items.append(Self.shortcutCapture)
        if networkAvailable { items += [.space, Self.network] }
        if relayAvailable { items += [.space, Self.relay] }
        return items + [.space, Self.notices, .space, Self.manager, .space, Self.shutdown]
    }

    func updatePasswordRequest() {
        guard let toolbar else { return }
        if renderedPasswordRequest != status.passwordRequest {
            if let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == Self.passwordRequest }) {
                if toolbar.items.dropFirst(index + 1).first?.itemIdentifier == .space {
                    toolbar.removeItem(at: index + 1)
                }
                toolbar.removeItem(at: index)
            }
            passwordRequestItem = nil
            renderedPasswordRequest = nil
            if status.passwordRequest != nil {
                toolbar.insertItem(withItemIdentifier: Self.passwordRequest, at: 1)
                toolbar.insertItem(withItemIdentifier: .space, at: 2)
            }
        }
        if let passwordRequestItem { updatePasswordRequest(passwordRequestItem) }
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

    func updateRelay(_ status: VMRelayStatus?) {
        relayStatus = status
        if let relayItem { configureRelay(relayItem) }
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if identifier == Self.relay, relayAvailable {
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.label = "Relay"
            item.paletteLabel = item.label
            if flag { relayItem = item }
            configureRelay(item)
            return item
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.autovalidates = false
        switch identifier {
        case Self.passwordRequest:
            guard let request = status.passwordRequest else { return nil }
            configurePasswordRequest(item)
            if flag {
                passwordRequestItem = item
                renderedPasswordRequest = request
            }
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
        case Self.notices:
            item.label = "Notices"
            let button = NSButton()
            button.bezelStyle = .toolbar
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(toggleNotices)
            item.view = button
            let menu = NSMenuItem(title: item.label, action: #selector(toggleNotices), keyEquivalent: "")
            menu.target = self
            item.menuFormRepresentation = menu
            if flag { noticesItem = item }
            updateNotices()
        case Self.manager:
            item.label = "Open VM Manager"
            item.paletteLabel = item.label
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: item.label)
            item.action = #selector(openManagerWindow)
            let menuItem = NSMenuItem(title: item.label, action: #selector(openManagerWindow), keyEquivalent: "")
            menuItem.target = self
            item.menuFormRepresentation = menuItem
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

    @objc private func toggleNotices() {
        status.noticesHidden.toggle()
        updateNotices()
    }

    func updateNotices() {
        guard let item = noticesItem, let button = item.view as? NSButton else { return }
        let count = status.noticeCount
        let title = count == 0 ? "No Notices" : "\(status.noticesHidden ? "Show" : "Hide") Notices (\(count))"
        guard item.toolTip != title else { return }
        item.toolTip = title
        item.menuFormRepresentation?.title = title
        item.isEnabled = count > 0
        button.isEnabled = count > 0
        button.setAccessibilityLabel(title)
        button.toolTip = title
        let hidden = status.noticesHidden && count > 0
        button.image = NSImage(systemSymbolName: hidden ? "bell.badge.fill" : "bell", accessibilityDescription: title)
        button.contentTintColor = hidden ? .controlAccentColor : nil
    }

    @objc private func openManagerWindow() { openManager() }

    private func configureRelay(_ item: NSMenuToolbarItem) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let ready = relayStatus?.phase == .ready || relayStatus?.phase == .command
        let service = menu.addItem(withTitle: "ChatGPT on the Mac", action: nil, keyEquivalent: "")
        service.isEnabled = false
        let detail = relayStatus?.detail ?? "Relay is off."
        menu.addItem(withTitle: detail, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        if relayStatus?.saved == true {
            if relayStatus?.phase == .ended || relayStatus?.phase == .unavailable {
                relayAction("Retry Relay", action: #selector(retryRelayAction), in: menu)
            }
            relayAction("Turn Off", action: #selector(turnOffRelayAction), in: menu)
        } else if relayStatus?.phase != .command && relayStatus?.phase != .stopping {
            relayAction("Allow for This VM…", action: #selector(allowRelayAction), in: menu)
        }
        item.toolTip = "Relay. \(detail)"
        item.image = NSImage(
            systemSymbolName: ready ? "link.circle.fill" : "link.circle", accessibilityDescription: "Relay")
        item.menu = menu
        let overflow = NSMenuItem(title: item.label, action: nil, keyEquivalent: "")
        overflow.submenu = menu.copy() as? NSMenu
        item.menuFormRepresentation = overflow
    }

    private func relayAction(_ title: String, action: Selector, in menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
    }

    @objc private func allowRelayAction() { allowRelay() }
    @objc private func retryRelayAction() { retryRelay() }
    @objc private func turnOffRelayAction() { turnOffRelay() }

    @objc private func sendMacClipboard() { sendClipboard() }

    @objc private func copyGuestClipboard() { receiveClipboard() }

    @objc private func openPasswordApproval(_ sender: NSObject) {
        guard let item = passwordRequestItem, let request = renderedPasswordRequest,
            request == status.passwordRequest, !status.authenticatingPasswordRequest
        else { return }
        if sender !== item.view {
            guard let generation = (sender as? NSMenuItem)?.representedObject as? UUID,
                generation == item.menuFormRepresentation?.representedObject as? UUID
            else { return }
        }
        approvePasswordRequest(request)
    }

    private func configurePasswordRequest(_ item: NSToolbarItem) {
        item.label = "Approve Password Request…"
        item.paletteLabel = item.label
        item.toolTip = "Open Mac authentication for this VM’s password request."
        item.visibilityPriority = .high
        item.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: item.label)
        let button = NSButton()
        button.bezelStyle = .push
        button.title = item.label
        button.imagePosition = .imageLeading
        button.image = item.image
        button.target = self
        button.action = #selector(openPasswordApproval)
        button.toolTip = item.toolTip
        button.setAccessibilityLabel(item.label)
        button.setAccessibilityHelp(item.toolTip)
        button.sizeToFit()
        item.view = button
        let menuItem = NSMenuItem(title: item.label, action: #selector(openPasswordApproval), keyEquivalent: "")
        menuItem.target = self
        menuItem.representedObject = UUID()
        item.menuFormRepresentation = menuItem
        updatePasswordRequest(item)
    }

    private func updatePasswordRequest(_ item: NSToolbarItem) {
        let enabled = !status.authenticatingPasswordRequest
        item.isEnabled = enabled
        item.menuFormRepresentation?.isEnabled = enabled
        if let button = item.view as? NSButton {
            button.isEnabled = enabled
            button.bezelColor = enabled ? .controlAccentColor : nil
        }
    }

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
