import AppKit
import Darwin
import Dispatch

@MainActor
final class GuestClipboardService {
    private let source: any DispatchSourceRead
    private var serving = false
    #if DEBUG
        private var connectivityProofInterface: String?
        private var connectivityProofAddress: String?
    #endif

    init?() {
        guard GuestInstall.isInstalled, geteuid() != 0, let listener = Self.makeListener(port: GuestClipboardWire.port)
        else { return nil }
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setCancelHandler { close(listener) }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.acceptConnection(from: listener) }
        }
        source.resume()
    }

    deinit { source.cancel() }

    static func makeListener(port: UInt32) -> Int32? {
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = UInt32.max
        address.svm_port = port
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0, GuestSocketIO.prepare(descriptor),
            fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
        else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    private func acceptConnection(from listener: Int32) {
        guard !serving else { return }
        var peer = sockaddr_vm()
        let size = socklen_t(MemoryLayout<sockaddr_vm>.size)
        var length = size
        let descriptor = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &length) }
        }
        guard descriptor >= 0 else { return }
        guard GuestClipboardWire.isHost(peer, length: length) else {
            close(descriptor)
            return
        }
        serving = true
        source.suspend()
        Task {
            defer {
                close(descriptor)
                serving = false
                source.resume()
            }
            let deadline = ContinuousClock.now + .seconds(3)
            let received = await GuestSocketIO.perform {
                GuestClipboardWire.receive(on: descriptor, until: deadline)
            }
            guard let request = received, ContinuousClock.now < deadline else { return }
            switch request.action {
            case .write(let text):
                let delivered = writeClipboard(text)
                _ = await GuestSocketIO.perform {
                    GuestClipboardWire.acknowledge(request, accepted: delivered, on: descriptor, until: deadline)
                }
            case .read:
                let result = readClipboard(until: deadline)
                _ = await GuestSocketIO.perform {
                    GuestClipboardWire.returnRead(result, for: request, on: descriptor, until: deadline)
                }
            #if DEBUG
                case .connectivityProof(let mac):
                    guard isConsoleUser else { return }
                    let pin = connectivityProofAddress
                    let priorInterface = connectivityProofInterface
                    let sample = await GuestSocketIO.perform {
                        GuestConnectivityProof.guestSample(mac: mac, priorInterface: priorInterface, pin: pin)
                    }
                    guard isConsoleUser else { return }
                    if pin == nil, let sample, sample.matchedCurrentMAC, sample.transfer.reachedApple {
                        connectivityProofInterface = sample.interface
                        connectivityProofAddress = sample.transfer.remoteAddress
                    }
                    _ = await GuestSocketIO.perform {
                        GuestClipboardWire.returnText(
                            sample?.encoded, for: request, on: descriptor, until: .now + .seconds(1))
                    }
            #endif
            }
        }
    }

    private func writeClipboard(_ text: String) -> Bool {
        guard isConsoleUser else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private func readClipboard(until deadline: ContinuousClock.Instant) -> GuestClipboardWire.CopyResult {
        guard isConsoleUser else { return .rejected }
        let result = GuestPasswordClipboard.read(from: .general)
        guard ContinuousClock.now < deadline, isConsoleUser else { return .rejected }
        return result
    }

    private var isConsoleUser: Bool {
        var console = stat()
        let user = geteuid()
        return user != 0 && stat("/dev/console", &console) == 0 && console.st_uid == user
    }
}
