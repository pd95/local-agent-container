import AppKit

/// A standalone panel also works when Guest has no open window or already has a sheet.
/// Keep the main actor available for status updates while the user decides.
@MainActor
final class GuestPrompt: NSObject, NSWindowDelegate {
    private let panel = NSPanel(
        contentRect: .init(x: 0, y: 0, width: 390, height: 160), styleMask: [.titled, .closable],
        backing: .buffered, defer: false)
    private var response: CheckedContinuation<Bool, Never>?

    init(title: String, detail: String, action: String, accessory: NSView? = nil, cancellable: Bool = true) {
        super.init()
        panel.title = title
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        let message = NSTextField(wrappingLabelWithString: detail)
        let accept = NSButton(title: action, target: self, action: #selector(acceptChoice))
        accept.keyEquivalent = "\r"
        let buttons = NSStackView()
        if cancellable {
            let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
            cancel.keyEquivalent = "\u{1b}"
            buttons.addArrangedSubview(cancel)
        }
        buttons.addArrangedSubview(accept)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.addArrangedSubview(message)
        if let accessory { stack.addArrangedSubview(accessory) }
        stack.addArrangedSubview(buttons)
        let content = NSView()
        panel.contentView = content
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stack.widthAnchor.constraint(equalToConstant: 350),
        ])
        if let accessory { accessory.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        panel.defaultButtonCell = accept.cell as? NSButtonCell
    }

    func present() async -> Bool {
        guard response == nil, !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                response = continuation
                panel.delegate = self
                panel.center()
                NSApp.activate()
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    @objc func cancel() { finish(false) }

    func windowWillClose(_ notification: Notification) {
        finish(false, closing: true)
    }

    @objc private func acceptChoice() { finish(true) }

    private func finish(_ accepted: Bool, closing: Bool = false) {
        guard let response else { return }
        self.response = nil
        panel.delegate = nil
        if !closing { panel.close() }
        response.resume(returning: accepted)
    }
}
