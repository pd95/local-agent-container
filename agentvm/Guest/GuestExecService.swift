import AppKit
import Darwin
import Dispatch

@MainActor
final class GuestExecService: NSObject {
    private let listener: any DispatchSourceRead
    private let executable: String
    private var appSession = UUID()
    private var clients = Set<Int32>()
    private var workers: [Int32: Process] = [:]
    private var pending: [UUID: PendingCommand] = [:]
    private var sessionActive = true
    let openAI = GuestOpenAIService()
    var xcodeMCPChanged: ((GuestXcodeMCP?) -> Void)?
    private var changingXcodeMCP = false

    private struct PendingCommand {
        let descriptor: Int32
        let session: GuestExecWire.Session
    }

    var session: GuestExecWire.Session? {
        guard sessionActive, let boot = GuestBoot.id, let consoleUser = GuestBoot.consoleUser else {
            cancelClients()
            return nil
        }
        return .init(
            version: GuestExecWire.version, guestBoot: boot, effectiveUser: consoleUser,
            appSession: appSession, openAIRouteVersion: GuestOpenAIRoute.foregroundVersion)
    }

    init?(executable: URL?) {
        guard GuestInstall.isInstalled, geteuid() != 0, let executable else { return nil }
        self.executable = executable.path
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = UInt32.max
        address.svm_port = GuestExecWire.port
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        guard bound == 0, listen(descriptor, 4) == 0, GuestSocketIO.prepare(descriptor),
            fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
        else {
            close(descriptor)
            return nil
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        super.init()
        listener.setCancelHandler { close(descriptor) }
        listener.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.accept(from: descriptor) }
        }
        listener.resume()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self, selector: #selector(sessionChanged(_:)), name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil)
        center.addObserver(
            self, selector: #selector(sessionChanged(_:)), name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil)
    }

    deinit { listener.cancel() }

    @objc private func sessionChanged(_ notification: Notification) {
        sessionActive = notification.name == NSWorkspace.sessionDidBecomeActiveNotification
        if !sessionActive {
            cancelClients()
            appSession = UUID()
        }
    }

    func cancelClients() {
        openAI.stop()
        for descriptor in clients { GuestExecWire.stop(descriptor) }
    }

    private func accept(from listener: Int32) {
        var peer = sockaddr_vm()
        let size = socklen_t(MemoryLayout<sockaddr_vm>.size)
        var length = size
        let descriptor = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener, $0, &length) }
        }
        guard descriptor >= 0 else { return }
        guard clients.count < 10, GuestClipboardWire.isHost(peer, length: length), let session,
            GuestSocketIO.prepare(descriptor), fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
        else {
            close(descriptor)
            return
        }
        clients.insert(descriptor)
        Task {
            let request = await GuestSocketIO.perform {
                let deadline = ContinuousClock.now + .seconds(10)
                guard GuestSocketIO.writeMessage(session, on: descriptor, deadline: deadline) else {
                    return nil as GuestExecWire.GuestRequest?
                }
                return GuestSocketIO.readMessage(GuestExecWire.GuestRequest.self, on: descriptor, deadline: deadline)
            }
            guard let request, self.session == session else {
                finished(descriptor)
                return
            }

            switch request {
            case .data(let id) where pending[id] == nil:
                pending[id] = .init(descriptor: descriptor, session: session)
                let acknowledged = await GuestSocketIO.perform {
                    GuestSocketIO.writeMessage(true, on: descriptor, deadline: .now + .seconds(2))
                }
                if acknowledged { try? await Task.sleep(for: .seconds(8)) }
                if pending[id]?.descriptor == descriptor {
                    pending.removeValue(forKey: id)
                    finished(descriptor)
                }
            case .lifetime(let id):
                await attachLifetime(descriptor, to: id, session: session)
            case .openAIRoute(let grant):
                await openAI.serve(grant, on: descriptor)
                finished(descriptor)
            case .changeXcodeMCP(let change):
                await changeXcodeMCP(change, on: descriptor)
                finished(descriptor)
            default:
                finished(descriptor)
            }
        }
    }

    private func changeXcodeMCP(_ change: GuestXcodeMCP.Change, on descriptor: Int32) async {
        guard !changingXcodeMCP, let session, session == change.expected.session,
            change.expected.canChange,
            change.policy.permission == change.expected.permission || change.administrator == NSUserName()
        else { return }
        changingXcodeMCP = true
        defer { changingXcodeMCP = false }
        let requiresChange = change.policy.permission != change.expected.permission
        let current = await Task.detached(priority: .userInitiated) {
            GuestXcodeMCPProbe.read(session: session, verifySignature: requiresChange)
        }.value
        guard let current, change.accepts(current), self.session == session
        else {
            xcodeMCPChanged?(current)
            return
        }
        let verified = GuestXcodeMCP.Result(
            id: change.id, status: current, error: nil,
            accountID: GuestLocalAdministrator.accountID(username: change.administrator, uid: session.effectiveUser))
        let password = await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(5)
            guard GuestSocketIO.writeMessage(verified, on: descriptor, deadline: deadline), requiresChange
            else { return nil as String? }
            return GuestSocketIO.readMessage(String.self, on: descriptor, deadline: deadline)
        }
        guard let password, GuestAdministratorValidation.supportsPassword(password), self.session == session
        else { return }
        xcodeMCPChanged?(nil)
        let executable = self.executable
        let error = await GuestSocketIO.perform {
            GuestXcodeMCPAuthorization.apply(change, password: password, executable: executable)
        }
        let observed = await Task.detached(priority: .userInitiated) {
            GuestXcodeMCPProbe.read(session: session)
        }.value
        guard self.session == session else { return }
        xcodeMCPChanged?(observed)
        let reply = GuestXcodeMCP.Result(id: change.id, status: observed, error: error)
        await GuestSocketIO.perform {
            _ = GuestSocketIO.writeMessage(reply, on: descriptor, deadline: .now + .seconds(2))
        }
    }

    private func attachLifetime(_ lifetime: Int32, to id: UUID, session: GuestExecWire.Session) async {
        guard let awaiting = pending[id], awaiting.session == session else {
            finished(lifetime)
            return
        }
        pending.removeValue(forKey: id)
        let command = await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(5)
            guard GuestSocketIO.writeMessage(true, on: lifetime, deadline: deadline) else {
                return nil as GuestExecWire.Command?
            }
            return GuestSocketIO.readMessage(
                GuestExecWire.Command.self, on: awaiting.descriptor, deadline: deadline, limit: GuestExecWire.chunkSize)
        }
        guard let command, command.isValid, self.session == session else {
            finished(awaiting.descriptor)
            finished(lifetime)
            return
        }
        do {
            try startWorker(command, on: awaiting.descriptor, lifetime: lifetime)
        } catch {
            await GuestSocketIO.perform {
                let diagnostic = "Could not launch the guest command worker."
                try? GuestExecWire.send(.failure, Array(diagnostic.utf8), to: awaiting.descriptor)
            }
            finished(awaiting.descriptor)
            finished(lifetime)
        }
    }

    private func startWorker(_ command: GuestExecWire.Command, on descriptor: Int32, lifetime: Int32) throws {
        let worker = Process()
        worker.executableURL = URL(filePath: executable)
        let encoded = try JSONEncoder().encode(command).base64EncodedString()
        worker.arguments = [GuestExecProcess.workerArgument, encoded]
        worker.standardInput = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        worker.standardOutput = FileHandle(fileDescriptor: lifetime, closeOnDealloc: false)
        worker.standardError = FileHandle.nullDevice
        worker.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.finished(descriptor)
                self?.finished(lifetime)
            }
        }
        try worker.run()
        workers[descriptor] = worker
    }

    private func finished(_ descriptor: Int32) {
        workers.removeValue(forKey: descriptor)
        clients.remove(descriptor)
        close(descriptor)
    }
}
