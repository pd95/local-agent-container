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
    private var announced: Set<VMAttention.ID> = []
    private var delivering: Set<VMAttention.ID> = []
    private var nextPermissionCheck = ContinuousClock.now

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
        if requests != next {
            let removed = requests.keys.filter { next[$0] == nil }.map(\.notificationID)
            for id in next.keys where requests[id] != nil && requests[id] != next[id] {
                announced.remove(id)
            }
            if !removed.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: removed)
                center.removeDeliveredNotifications(withIdentifiers: removed)
            }
            requests = next
            nextPermissionCheck = .now
        }
        guard .now >= nextPermissionCheck else { return }
        nextPermissionCheck = .now + .seconds(10)
        for request in visible where !announced.contains(request.id) && delivering.insert(request.id).inserted {
            Task { await deliver(request, name: name) }
        }
    }

    private func deliver(_ request: VMAttention, name: String) async {
        defer { delivering.remove(request.id) }
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized, let current = requests[request.id] else { return }
        let content = UNMutableNotificationContent()
        content.title = name
        content.body = current.message
        content.categoryIdentifier = "vm-attention"
        content.userInfo = ["vm": request.id.vm.uuidString]
        let identifier = request.id.notificationID
        do {
            try await center.add(.init(identifier: identifier, content: content, trigger: nil))
        } catch {
            return
        }
        if requests[request.id] == nil {
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        } else if requests[request.id] == current {
            announced.insert(request.id)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        guard let value = request.content.userInfo["vm"] as? String, let vm = UUID(uuidString: value) else {
            return []
        }
        let identifier = request.identifier
        return await isPending(vm: vm, identifier: identifier) ? [.banner, .list] : []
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

    private func runtime(vm: UUID) -> VMRuntime? {
        guard let library,
            let record = try? library.read(VMRecord.self, from: library.instance(vm).appending(path: "vm.json")),
            record.id == vm
        else { return nil }
        return VMRuntime(library: library, record: record)
    }

    private func isPending(vm: UUID, identifier: String) -> Bool {
        guard let boot = runtime(vm: vm)?.status() else { return false }
        return boot.attention(for: vm).contains { $0.actionable && $0.id.notificationID == identifier }
    }

    private func open(vm: UUID, identifier: String) {
        try? runtime(vm: vm)?.openAttention(identifier)
    }
}
