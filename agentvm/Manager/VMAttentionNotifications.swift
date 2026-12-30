import Foundation
import UserNotifications

extension VMAttention.ID {
    var notificationID: String {
        "attention.\(vm).\(boot).\(workflow).\(reason.rawValue)"
    }
}

extension VMRuntime {
    func openAttention(_ identifier: String, includeWaiting: Bool = false) throws {
        guard let boot = status() else { return }
        let requests = boot.attention(for: record.id).filter { $0.actionable || includeWaiting }
        guard let request = requests.first(where: { $0.id.notificationID == identifier }) else { return }
        try Data().write(to: attentionFile(request.id), options: .atomic)
    }

    func attentionFile(_ id: VMAttention.ID) -> URL {
        session(id.boot).appending(path: id.notificationID)
    }
}

@MainActor
final class VMAttentionNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = VMAttentionNotifications()
    private let center = UNUserNotificationCenter.current()
    private var library: VMLibrary?
    private var requests: [VMAttention.ID: VMAttention] = [:]
    private var announced: [VMAttention.ID: String] = [:]
    private var delivering: Set<VMAttention.ID> = []
    private var nextPermissionCheck = ContinuousClock.now
    private var sweeping = false

    nonisolated static func allowsAlerts(_ environment: [String: String]) -> Bool {
        #if DEBUG
            if environment["AGENTVM_PROOF_RUNNER"] == "1" || environment["AGENTVM_ASSISTED_PROOF"] != nil {
                return environment["AGENTVM_PROOF_NOTIFICATIONS"] == "1"
            }
        #endif
        return true
    }

    func enable() async throws -> String {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .authorized { return "VM notifications are enabled." }
        if settings.authorizationStatus == .notDetermined,
            try await center.requestAuthorization(options: [.alert])
        {
            return "VM notifications are enabled."
        }
        return "Allow AgentVM in System Settings → Notifications to receive background alerts."
    }

    func register(in library: VMLibrary, sweepOnRegistration: Bool = true) {
        guard Self.allowsAlerts(ProcessInfo.processInfo.environment) else { return }
        self.library = library
        center.delegate = self
        let action = UNNotificationAction(identifier: "open-console", title: "Open Console", options: .foreground)
        let category = UNNotificationCategory(
            identifier: VMAttentionAlert.category, actions: [action], intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
        if sweepOnRegistration { Task { await removeStaleAlerts() } }
    }

    func removeStaleAlerts() async {
        guard let library, !sweeping else { return }
        sweeping = true
        defer { sweeping = false }
        let delivered = await center.deliveredNotifications().map(\.request)
        let pending = await center.pendingNotificationRequests()
        let alerts = (delivered + pending).compactMap { VMAttentionAlert(.init($0), fallback: library) }
            .filter { $0.library.root.standardizedFileURL == library.root.standardizedFileURL }
        let stale = await Task.detached(priority: .utility) {
            alerts.compactMap { alert -> String? in
                if case .stale = alert.state() { return alert.identifier }
                return nil
            }
        }.value
        if self.library?.root == library.root { withdraw(stale) }
    }

    private func withdraw(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func reconcile(_ current: [VMAttention], name: String, foreground: Bool) {
        guard let library else { return }
        let pending = current.filter { $0.actionable && $0.id.reason != .names }
        let visible = foreground ? [] : pending
        let next = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        if requests != next {
            let removed = requests.keys.filter { next[$0] == nil }.map {
                VMAttentionAlert(id: $0, library: library).identifier
            }
            withdraw(removed)
            requests = next
            nextPermissionCheck = .now
        }
        guard .now >= nextPermissionCheck else { return }
        nextPermissionCheck = .now + .seconds(10)
        for request in visible
        where announced[request.id] != request.message && delivering.insert(request.id).inserted {
            Task { await deliver(request, name: name) }
        }
    }

    private func deliver(_ request: VMAttention, name: String) async {
        defer { delivering.remove(request.id) }
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized, let current = requests[request.id], let library
        else { return }
        let content = UNMutableNotificationContent()
        content.title = name
        content.body = current.message
        let alert = VMAttentionAlert(id: request.id, library: library)
        content.categoryIdentifier = VMAttentionAlert.category
        content.userInfo = alert.userInfo
        let identifier = alert.identifier
        do {
            try await center.add(.init(identifier: identifier, content: content, trigger: nil))
        } catch {
            return
        }
        if requests[request.id] == nil {
            withdraw([identifier])
        } else if requests[request.id] == current {
            announced[request.id] = current.message
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await handle(.init(notification.request), opening: false) ? [.banner, .list] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard
            response.actionIdentifier == "open-console"
                || response.actionIdentifier == UNNotificationDefaultActionIdentifier
        else { return }
        _ = await handle(.init(response.notification.request), opening: true)
    }

    func handle(_ request: VMAttentionAlert.Payload, opening: Bool) async -> Bool {
        guard let library, let alert = VMAttentionAlert(request, fallback: library) else { return false }
        let state = await Task.detached { alert.state(opening: opening) }.value
        switch state {
        case .active:
            return true
        case .stale:
            withdraw([alert.identifier])
            return false
        case .unknown:
            return false
        }
    }
}
