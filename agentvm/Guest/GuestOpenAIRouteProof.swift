#if DEBUG
    import Darwin
    import Foundation

    @MainActor
    enum GuestOpenAIRouteProof {
        static let argument = "--openai-route-proof"

        static func run(_ arguments: [String]) -> Int32 {
            guard GuestInstall.isInstalled, GuestBoot.consoleUser == geteuid(),
                arguments.count == 3 || arguments.count == 4, let grant = UUID(uuidString: arguments[0])
            else { return 2 }
            let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return 2 }
            defer { close(descriptor) }
            let deadline = ContinuousClock.now + .seconds(3)
            guard GuestSocketIO.prepare(descriptor),
                GuestSocketIO.connectToHost(descriptor, port: GuestOpenAIRouteProofWire.port, deadline: deadline)
            else { return 2 }
            let request = GuestOpenAIRouteProofWire.Request(
                grant: grant, method: arguments[1], path: arguments[2], holdStream: arguments.count == 4)
            guard GuestSocketIO.writeMessage(request, on: descriptor, deadline: deadline),
                let reply = GuestSocketIO.readMessage(
                    GuestOpenAIRouteProofWire.Reply.self, on: descriptor, deadline: deadline)
            else { return 2 }
            guard reply.status == 200 else {
                try? GuestExecWire.writeAll(Array("HTTP \(reply.status)\n".utf8), to: STDERR_FILENO)
                return 3
            }
            let begin = GuestOpenAIRouteProofWire.begin
            let completed = GuestOpenAIRouteProofWire.completed
            guard GuestSocketIO.read(count: begin.count, on: descriptor, deadline: deadline) == Array(begin),
                (try? GuestExecWire.writeAll(Array(begin), to: STDOUT_FILENO)) != nil
            else { return 2 }
            guard
                GuestSocketIO.read(count: completed.count, on: descriptor, deadline: .now + .seconds(22))
                    == Array(completed),
                (try? GuestExecWire.writeAll(Array(completed), to: STDOUT_FILENO)) != nil
            else { return 4 }
            return 0
        }
    }
#endif
