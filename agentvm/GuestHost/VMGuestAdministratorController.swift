import Darwin
import Dispatch
import Foundation
import Virtualization

@MainActor
final class VMGuestAdministratorController {
    typealias Wire = GuestAdministratorVerification
    typealias Store = VMAdministratorKeychain

    struct Request: Codable, Sendable {
        let vm: UUID
        let status: Wire.Status
        let candidate: Store.Credential?

        func requireMatchingAccountOrReplacement() throws {
            guard candidate != nil || status.saved else { throw Store.Failure.changed }
        }
    }

    struct Reply: Codable, Sendable {
        let result: Wire.Result
        var error: String?
    }

    nonisolated static let endpoint = "administrator"
    let path: String
    private let runtime: VMRuntime
    private let target: Store.Target
    private let device: VZVirtioSocketDevice
    private let listener: any DispatchSourceRead
    private let current: () -> VMBoot?
    private let update: (Wire.Status?) -> Void
    private(set) var active = false

    init(
        runtime: VMRuntime, target: Store.Target, device: VZVirtioSocketDevice,
        current: @escaping () -> VMBoot?, update: @escaping (Wire.Status?) -> Void
    ) throws {
        let (descriptor, path) = try VMGuestCommandLocal.listen(endpoint: Self.endpoint)
        self.path = path
        self.runtime = runtime
        self.target = target
        self.device = device
        self.current = current
        self.update = update
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        listener.setCancelHandler {
            close(descriptor)
            unlink(path)
            rmdir(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        }
        listener.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.accept(from: descriptor) }
        }
        listener.resume()
    }

    deinit { listener.cancel() }

    func observe(_ account: Wire.Account?) {
        guard let boot = current(), let account, account.isValid,
            let status = try? status(for: account, boot: boot.id)
        else {
            update(nil)
            return
        }
        update(status)
    }

    private func status(for account: Wire.Account, boot: UUID) throws -> Wire.Status {
        let summary = try Store(target: target).summary()
        let saved = summary?.matches(account) == true
        var status = Wire.Status(boot: boot, account: account, saved: saved, generation: summary?.generation)
        status.canVerify = runtime.canVerifyAdministrator()
        if let previous = current()?.administrator, previous.matchesEntry(status) {
            status.result = previous.result
        }
        return status
    }

    private func accept(from listener: Int32) {
        let local = Darwin.accept(listener, nil, nil)
        guard local >= 0 else { return }
        guard GuestSocketIO.prepare(local), fcntl(local, F_SETFD, FD_CLOEXEC) == 0 else {
            close(local)
            return
        }
        Task {
            defer { close(local) }
            let request = await GuestSocketIO.perform {
                guard VMGuestCommandLocal.verifyPeer(local) else { return nil as Request? }
                return GuestSocketIO.readMessage(Request.self, on: local, deadline: .now + .seconds(2), limit: 4096)
            }
            guard let request else { return }
            let reply: Reply
            do {
                reply = try await verify(request, client: local)
            } catch {
                reply = .init(result: .unavailable, error: error.localizedDescription)
            }
            await GuestSocketIO.perform {
                _ = GuestSocketIO.writeMessage(reply, on: local, deadline: .now + .seconds(2))
            }
        }
    }

    private func validate(_ request: Request) throws {
        let subject = Store.Subject(vm: runtime.record)
        guard request.vm == runtime.record.id, let boot = current(), boot.id == request.status.boot,
            boot.guestIsConnected(), let status = boot.administrator, status.matchesEntry(request.status),
            status.canVerify, runtime.canVerifyAdministrator(),
            try subject.target(in: runtime.library, matching: runtime.record) == target
        else { throw Store.Failure.changed }
    }

    static func matchesSavedEntry(_ status: Wire.Status, _ previous: Store.Entry?) -> Bool {
        status.generation == previous?.generation
            && status.saved == (previous?.summary.matches(status.account) == true)
    }

    func verify(_ request: Request, client: Int32) async throws -> Reply {
        guard !active, let monitor = GuestSocketIO.EndMonitor(socket: client) else { throw Store.Failure.unavailable }
        active = true
        defer { active = false }
        try validate(request)
        try request.requireMatchingAccountOrReplacement()
        let store = Store(target: target)
        let previous = try store.entry()
        guard Self.matchesSavedEntry(request.status, previous),
            let credential = request.candidate ?? previous?.credential,
            credential.username == request.status.account.username,
            GuestAdministratorValidation.supportsPassword(credential.password)
        else { throw Store.Failure.changed }
        let exchange = Wire.Request(id: UUID(), boot: request.status.boot, account: request.status.account)
        let connection = try await GuestVirtioConnection.connect(device, port: Wire.port, until: .now + .seconds(2))
        defer { connection.socket.close() }
        let guest = connection.socket.fileDescriptor
        let ready = await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(3)
            return GuestSocketIO.prepare(guest)
                && GuestSocketIO.readMessage(Wire.Account.self, on: guest, deadline: deadline) == exchange.account
                && GuestSocketIO.writeMessage(exchange, on: guest, deadline: deadline)
                && GuestSocketIO.readMessage(UUID.self, on: guest, deadline: deadline) == exchange.id
        }
        guard ready, !monitor.isClosed else { throw Store.Failure.unavailable }
        try validate(request)
        guard try store.isCurrent(previous) else { throw Store.Failure.changed }
        let result = await GuestSocketIO.perform {
            guard GuestSocketIO.writeMessage(credential.password, on: guest, deadline: .now + .seconds(2)),
                let reply = GuestSocketIO.readMessage(Wire.Reply.self, on: guest, deadline: .now + .seconds(12)),
                reply.request == exchange
            else { return Wire.Result.unavailable }
            return reply.result
        }
        let catalog = try VMFileLock(at: runtime.library.root.appending(path: "publish.lock"))
        defer { catalog.release() }
        try validate(request)
        guard !monitor.isClosed, try store.isCurrent(previous) else { throw Store.Failure.changed }
        if result == .verified {
            try store.replace(credential, ifCurrent: previous, accountID: exchange.account.accountID)
        } else if request.candidate != nil {
            return .init(result: result)
        } else if result == .rejected, let accountID = previous?.summary.accountID {
            try store.replace(credential, ifCurrent: previous, accountID: accountID, inherited: true)
        }
        var updated = try status(for: exchange.account, boot: exchange.boot)
        updated.result = result
        update(updated)
        return .init(result: result)
    }
}
