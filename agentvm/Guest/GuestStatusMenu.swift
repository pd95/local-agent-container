import AppKit
import ServiceManagement

@MainActor
final class GuestStatusMenu: NSObject, NSMenuDelegate {
    private let state: GuestAppState
    private let showSetup: () -> Void
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(state: GuestAppState, showSetup: @escaping () -> Void) {
        self.state = state
        self.showSetup = showSetup
        super.init()
        let image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "AgentVM-Guest")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.setAccessibilityLabel("AgentVM-Guest")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(
            withTitle: state.connected ? "Connected to AgentVM" : "Waiting for AgentVM", action: nil,
            keyEquivalent: ""
        ).isEnabled = false
        menu.addItem(.separator())
        switch state.loginStatus {
        case .enabled:
            add("Stop Opening at Login", to: menu, action: #selector(stopOpeningAtLogin))
        case .requiresApproval:
            menu.addItem(withTitle: "Open at Login needs approval", action: nil, keyEquivalent: "").isEnabled = false
            add("Open Login Items Settings", to: menu, action: #selector(openLoginItemsSettings))
        default:
            add("Open at Login", to: menu, action: #selector(openAtLogin))
        }
        add("Open AgentVM-Guest…", to: menu, action: #selector(openGuest))
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Quit AgentVM-Guest", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ).target = NSApp
    }

    private func add(_ title: String, to menu: NSMenu, action: Selector) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }

    @objc private func openGuest() { showSetup() }
    @objc private func openAtLogin() { state.enableOpenAtLogin() }
    @objc private func stopOpeningAtLogin() { state.disableOpenAtLogin() }
    @objc private func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func installApplicationMenus() {
        let main = NSMenu()
        let appMenu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)
        appMenu.addItem(
            withTitle: "Hide AgentVM-Guest", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit AgentVM-Guest", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let windowMenu = NSMenu(title: "Window")
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        windowMenu.addItem(
            withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }
}
