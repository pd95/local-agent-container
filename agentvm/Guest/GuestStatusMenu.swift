import AppKit
import ServiceManagement

@MainActor
final class GuestStatusMenu: NSObject, NSMenuDelegate {
    private let state: GuestAppState
    private let showSetup: () -> Void
    private let openAI: GuestOpenAIService?
    private var desktopPrompt: GuestPrompt?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(state: GuestAppState, openAI: GuestOpenAIService?, showSetup: @escaping () -> Void) {
        self.state = state
        self.showSetup = showSetup
        self.openAI = openAI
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
        if let openAI, openAI.starting || openAI.ready || openAI.hasDesktopDefault {
            menu.addItem(.separator())
            if openAI.starting || openAI.ready {
                menu.addItem(
                    withTitle: openAI.ready ? "ChatGPT on the Mac: Ready" : "Starting ChatGPT on the Mac…",
                    action: nil, keyEquivalent: ""
                ).isEnabled = false
                add("Open Codex Shell", to: menu, action: #selector(openCodexShell), enabled: openAI.ready)
                add("Stop ChatGPT Connection", to: menu, action: #selector(stopChatGPTConnection))
            }
            if openAI.hasDesktopDefault {
                add(
                    "Restore Previous Codex Default", to: menu, action: #selector(restoreDesktopDefault),
                    enabled: !openAI.changingDesktopDefault && !openAI.starting)
            } else if openAI.ready {
                add(
                    "Use ChatGPT on the Mac as Codex Default…", to: menu, action: #selector(useAsDesktopDefault),
                    enabled: !openAI.changingDesktopDefault)
            }
            if openAI.desktopDefaultWarning != nil {
                add("Show Codex Default Issue…", to: menu, action: #selector(showDesktopDefaultWarning))
            }
        }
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
        addPasswordActions(to: menu)
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Quit AgentVM-Guest", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ).target = NSApp
    }

    private func addPasswordActions(to menu: NSMenu) {
        switch state.passwordRequest.phase {
        case .waiting:
            add("Show Password Request…", to: menu, action: #selector(showPasswordRequest))
            add(
                "Cancel Password Request", to: menu, action: #selector(cancelPasswordRequest(_:)),
                requestID: state.passwordRequest.requestID)
        case .approved:
            add(
                "Copy Password", to: menu, action: #selector(copyPassword(_:)),
                enabled: state.connected && state.administratorStatus?.saved == true,
                requestID: state.passwordRequest.requestID)
            add(
                "Cancel Password Request", to: menu, action: #selector(cancelPasswordRequest(_:)),
                requestID: state.passwordRequest.requestID)
        case .copying:
            add("Copying Password…", to: menu, action: #selector(showPasswordRequest), enabled: false)
        default:
            add(
                "Request Saved Administrator Password…", to: menu, action: #selector(requestPassword),
                enabled: state.connected && state.administratorStatus?.saved == true)
        }
    }

    private func add(
        _ title: String, to menu: NSMenu, action: Selector, enabled: Bool = true, requestID: UUID? = nil
    ) {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.isEnabled = enabled
        entry.representedObject = requestID
    }

    @objc private func openGuest() { showSetup() }
    @objc private func openCodexShell() { openAI?.openShell() }
    @objc private func stopChatGPTConnection() { openAI?.stop() }
    @objc private func restoreDesktopDefault() { changeDesktopDefault(restore: true) }

    @objc private func useAsDesktopDefault() {
        Task {
            let detail =
                "New chats in the ChatGPT app’s Codex view and new plain codex sessions "
                + "will use the Mac relay."
            let confirmed = await confirmDesktopDefaultChange(
                "Use ChatGPT on the Mac as Codex Default?", detail: detail, button: "Use as Codex Default")
            if confirmed { changeDesktopDefault(restore: false) }
        }
    }

    @objc private func showDesktopDefaultWarning() {
        guard let message = openAI?.desktopDefaultWarning else { return }
        Task {
            await presentDesktopDefaultMessage("Could Not Refresh the Codex Default", detail: message)
        }
    }

    private func changeDesktopDefault(restore: Bool, replaceLaterEdits: Bool = false) {
        guard let openAI else { return }
        Task {
            do {
                let outcome =
                    if restore {
                        try await openAI.restoreDesktopDefault(replaceLaterEdits: replaceLaterEdits)
                    } else {
                        try await openAI.useAsDesktopDefault()
                    }
                switch outcome {
                case .enabled:
                    let detail = "Start a new chat in Codex. Reopen the ChatGPT app if it uses the previous provider."
                    await presentDesktopDefaultMessage("ChatGPT on the Mac Is the Codex Default", detail: detail)
                case .restored:
                    await presentDesktopDefaultMessage(
                        "Previous Codex Default Restored",
                        detail: "Start a new Codex session to use the restored settings.")
                case .restoreNeedsApproval:
                    let detail = "This replaces later edits to the defaults and preserves other Codex settings."
                    if await confirmDesktopDefaultChange(
                        "Replace Later Codex Default Edits?", detail: detail, button: "Restore Previous Default")
                    {
                        changeDesktopDefault(restore: true, replaceLaterEdits: true)
                    }
                case .unchanged:
                    break
                }
            } catch {
                await presentDesktopDefaultMessage(
                    "Could Not Change the Codex Default", detail: error.localizedDescription)
            }
        }
    }

    private func confirmDesktopDefaultChange(_ title: String, detail: String, button: String) async -> Bool {
        guard desktopPrompt == nil else { return false }
        let prompt = GuestPrompt(title: title, detail: detail, action: button)
        desktopPrompt = prompt
        defer { desktopPrompt = nil }
        return await prompt.present()
    }

    private func presentDesktopDefaultMessage(_ title: String, detail: String) async {
        guard desktopPrompt == nil else { return }
        let prompt = GuestPrompt(title: title, detail: detail, action: "OK", cancellable: false)
        desktopPrompt = prompt
        defer { desktopPrompt = nil }
        _ = await prompt.present()
    }

    @objc private func openAtLogin() { state.enableOpenAtLogin() }
    @objc private func stopOpeningAtLogin() { state.disableOpenAtLogin() }
    @objc private func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func requestPassword() {
        guard state.connected else { return }
        state.passwordRequest.begin()
        showPasswordRequest()
    }

    @objc private func showPasswordRequest() {
        showSetup()
        state.passwordRequestPresentation += 1
    }

    @objc private func copyPassword(_ entry: NSMenuItem) {
        guard state.connected, let id = entry.representedObject as? UUID else { return }
        state.passwordRequest.copy(requestID: id)
    }

    @objc private func cancelPasswordRequest(_ entry: NSMenuItem) {
        guard let id = entry.representedObject as? UUID else { return }
        state.passwordRequest.cancel(requestID: id)
    }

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
