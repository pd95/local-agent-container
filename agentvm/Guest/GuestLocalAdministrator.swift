import Darwin
import Dispatch
import Foundation
import OpenDirectory

enum GuestLocalAdministrator {
    enum Verification: Sendable { case accepted, incorrect, notAdministrator, unavailable }

    static func accountID(username: String, uid: uid_t) -> UUID? {
        guard uid != 0, let node = try? ODNode(session: .default(), type: UInt32(kODNodeTypeLocalNodes)),
            let record = try? node.record(withRecordType: kODRecordTypeUsers, name: username, attributes: nil),
            let value = try? record.values(forAttribute: kODAttributeTypeUniqueID).first as? String,
            UInt32(value) == uid
        else { return nil }
        return accountID(for: record)
    }

    private static func accountID(for record: ODRecord) -> UUID? {
        guard let value = try? record.values(forAttribute: kODAttributeTypeGUID).first as? String else { return nil }
        return UUID(uuidString: value)
    }

    static func verify(username: String, uid: uid_t, password: String, accountID: UUID? = nil) -> Verification {
        guard uid != 0, GuestAdministratorValidation.supportsPassword(password) else { return .unavailable }
        var stage = GuestAdministratorValidation.VerificationFailure.Stage.node
        do {
            let node = try ODNode(session: .default(), type: UInt32(kODNodeTypeLocalNodes))
            stage = .account
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: username, attributes: nil)
            guard let value = try record.values(forAttribute: kODAttributeTypeUniqueID).first as? String,
                UInt32(value) == uid, accountID == nil || self.accountID(for: record) == accountID
            else { return .unavailable }
            let administrators = try node.record(
                withRecordType: kODRecordTypeGroups,
                name: "admin",
                attributes: nil
            )
            try administrators.isMemberRecord(record)
            stage = .password
            try record.verifyPassword(password)
            return .accepted
        } catch let error as NSError {
            return GuestAdministratorValidation.VerificationFailure.classify(error, at: stage) == .credentialsInvalid
                ? .incorrect : .unavailable
        }
    }
}

@MainActor
final class GuestAdministratorVerificationService {
    private typealias Wire = GuestAdministratorVerification
    private let listener: any DispatchSourceRead
    private var active = false
    private let app = UUID()

    var account: GuestAdministratorVerification.Account? {
        guard let boot = GuestBoot.id, let user = GuestBoot.consoleUser, let record = getpwuid(user),
            let name = String(validatingCString: record.pointee.pw_name)
        else { return nil }
        let account = Wire.Account(
            session: .init(guestBoot: boot, user: user, app: app), username: name,
            accountID: GuestLocalAdministrator.accountID(username: name, uid: user))
        return account.isValid ? account : nil
    }

    init?() {
        guard GuestInstall.isInstalled, geteuid() != 0,
            let descriptor = GuestClipboardService.makeListener(port: Wire.port)
        else { return nil }
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        listener.setCancelHandler { close(descriptor) }
        listener.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.accept(from: descriptor) }
        }
        listener.resume()
    }

    deinit { listener.cancel() }

    private func accept(from listener: Int32) {
        var peer = sockaddr_vm()
        var length = socklen_t(MemoryLayout<sockaddr_vm>.size)
        let descriptor = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener, $0, &length) }
        }
        guard descriptor >= 0 else { return }
        guard !active, GuestClipboardWire.isHost(peer, length: length), GuestSocketIO.prepare(descriptor),
            fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, let account
        else {
            close(descriptor)
            return
        }
        active = true
        Task {
            defer {
                close(descriptor)
                active = false
            }
            let deadline = ContinuousClock.now + .seconds(5)
            let request = await GuestSocketIO.perform {
                guard GuestSocketIO.writeMessage(account, on: descriptor, deadline: deadline) else {
                    return nil as Wire.Request?
                }
                return GuestSocketIO.readMessage(Wire.Request.self, on: descriptor, deadline: deadline)
            }
            guard let request, request.account == account, self.account == account else { return }
            let result = await GuestSocketIO.perform {
                guard GuestSocketIO.writeMessage(request.id, on: descriptor, deadline: deadline),
                    let password = GuestSocketIO.readMessage(String.self, on: descriptor, deadline: deadline)
                else { return Wire.Result.unavailable }
                switch GuestLocalAdministrator.verify(
                    username: account.username, uid: account.session.user, password: password,
                    accountID: account.accountID)
                {
                case .accepted: return .verified
                case .incorrect: return .rejected
                case .notAdministrator, .unavailable: return .unavailable
                }
            }
            guard self.account == account else { return }
            await GuestSocketIO.perform {
                _ = GuestSocketIO.writeMessage(
                    Wire.Reply(request: request, result: result), on: descriptor, deadline: .now + .seconds(2))
            }
        }
    }
}
