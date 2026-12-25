import Foundation
import UserNotifications

extension VMAttention.ID {
    var notificationID: String {
        "attention.\(vm).\(boot).\(workflow).\(reason.rawValue)"
    }
}

extension VMRuntime {
    func openAttention(_ identifier: String) throws {
        guard let boot = status() else { return }
        let requests = boot.attention(for: record.id).filter(\.actionable)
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
    private var announced: Set<VMAttention.ID> = []

    func register(in library: VMLibrary) {
        self.library = library
        center.delegate = self
        let action = UNNotificationAction(identifier: "open-console", title: "Open Console", options: .foreground)
        let category = UNNotificationCategory(
            identifier: "vm-attention", actions: [action], intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
    }

    func reconcile(_ current: [VMAttention], name: String, foreground: Bool) {
        let pending = current.filter(\.actionable)
        announced.formIntersection(pending.map(\.id))
        let visible = foreground ? [] : pending
        let next = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        guard requests != next else { return }
        let removed = requests.keys.filter { next[$0] == nil }.map(\.notificationID)
        if !removed.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: removed)
            center.removeDeliveredNotifications(withIdentifiers: removed)
        }
        requests = next
        for request in visible where announced.insert(request.id).inserted {
            Task { await deliver(request, name: name) }
        }
    }

    private func deliver(_ request: VMAttention, name: String) async {
        let settings = await center.notificationSettings()
        guard requests[request.id] != nil else { return }
        if settings.authorizationStatus == .notDetermined {
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
        } else if settings.authorizationStatus != .authorized {
            return
        }
        guard let current = requests[request.id] else { return }
        let content = UNMutableNotificationContent()
        content.title = name
        content.body = current.message
        content.categoryIdentifier = "vm-attention"
        content.userInfo = ["vm": request.id.vm.uuidString]
        let identifier = request.id.notificationID
        try? await center.add(.init(identifier: identifier, content: content, trigger: nil))
        if requests[request.id] == nil {
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let identifier = notification.request.identifier
        return await requests.keys.contains(where: { $0.notificationID == identifier }) ? [.banner, .list] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let notification = response.notification.request
        guard
            response.actionIdentifier == "open-console"
                || response.actionIdentifier == UNNotificationDefaultActionIdentifier,
            let value = notification.content.userInfo["vm"] as? String, let vm = UUID(uuidString: value)
        else { return }
        await open(vm: vm, identifier: notification.identifier)
    }

    private func open(vm: UUID, identifier: String) {
        guard let library,
            let record = try? library.read(VMRecord.self, from: library.instance(vm).appending(path: "vm.json")),
            record.id == vm
        else { return }
        try? VMRuntime(library: library, record: record).openAttention(identifier)
    }
}
