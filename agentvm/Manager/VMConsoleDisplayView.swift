import AppKit
import Virtualization

@MainActor
final class VMConsoleDisplayView: VZVirtualMachineView {
    var dropFolder: ((URL) -> Void)?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard dropFolder != nil, window?.attachedSheet == nil, sender.draggingSourceOperationMask.contains(.copy),
            Self.folder(from: sender.draggingPasteboard.pasteboardItems) != nil
        else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard window?.attachedSheet == nil, sender.draggingSourceOperationMask.contains(.copy), let dropFolder,
            let folder = Self.folder(from: sender.draggingPasteboard.pasteboardItems)
        else { return false }
        dropFolder(folder)
        return true
    }

    static func folder(from items: [NSPasteboardItem]?) -> URL? {
        guard let items, items.count == 1, let data = items.first?.data(forType: .fileURL),
            let url = FileDropTarget.localURL(data), let directory = VMSharedFolder.physicalDirectory(url),
            let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
            values.isDirectory == true, values.isPackage != true
        else { return nil }
        return directory
    }

    private static let minimumDesktopSize = CGSize(width: 1440, height: 900)
    private var updateScheduled = false
    private var appliedSize: CGSize?
    private var appliedDensity: Int?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        if let window {
            center.addObserver(
                self, selector: #selector(screenChanged(_:)), name: NSWindow.didChangeScreenNotification,
                object: window)
        }
        scheduleUpdate()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scheduleUpdate()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scheduleUpdate()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        scheduleUpdate()
    }

    @objc private func screenChanged(_ notification: Notification) {
        scheduleUpdate()
    }

    private func scheduleUpdate() {
        guard !inLiveResize, !updateScheduled else { return }
        updateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            updateScheduled = false
            updateDisplay()
        }
    }

    private func updateDisplay() {
        guard !inLiveResize, let screen = window?.screen, let desktop = Self.desktopSize(for: bounds.size),
            let vm = virtualMachine, vm.state == .running, let display = vm.graphicsDevices.first?.displays.first
        else { return }
        // Size the logical desktop before letting Virtualization apply the screen's backing scale.
        let config = VZMacGraphicsDisplayConfiguration(for: screen, sizeInPoints: desktop)
        let size = CGSize(width: config.widthInPixels, height: config.heightInPixels)
        guard appliedSize != size || appliedDensity != config.pixelsPerInch else { return }
        do {
            try display.reconfigure(configuration: config)
            appliedSize = size
            appliedDensity = config.pixelsPerInch
        } catch {
            NSLog("Could not resize the guest display: %@", error.localizedDescription)
        }
    }

    static func desktopSize(for viewport: CGSize) -> CGSize? {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0 else {
            return nil
        }
        let limit = minimumDesktopSize
        let scale = max(1, limit.width / viewport.width, limit.height / viewport.height)
        let width = (viewport.width * scale).rounded(.up)
        let height = (viewport.height * scale).rounded(.up)
        guard width <= 16_384, height <= 16_384 else { return limit }
        return CGSize(width: width, height: height)
    }
}
