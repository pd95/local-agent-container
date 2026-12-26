import Foundation
import Synchronization

enum VMRestoreImageDownload {
    struct Progress: Equatable, Sendable {
        let received: Int64
        let expected: Int64?
    }

    typealias Report = @MainActor (Progress) -> Void

    static func permitsDownload(from url: URL?, requiredHost: String? = nil) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty,
            url.user == nil, url.password == nil
        else { return false }
        return requiredHost == nil || (host == requiredHost && (url.port == nil || url.port == 443))
    }

    @MainActor
    static func fetch(
        from source: URL, to destination: URL, requiredHost: String? = nil, redirectHosts: Set<String> = [],
        maximumBytes: Int64? = nil, report: @escaping Report
    ) async throws {
        guard permitsDownload(from: source, requiredHost: requiredHost) else {
            throw AgentVMError("The restore image requires a secure download URL.")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let redirects = SecureRedirects(requiredHost: requiredHost, redirectHosts: redirectHosts)
        let session = URLSession(configuration: configuration, delegate: redirects, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let transfer = Transfer()
        let progress = Task {
            var previous: Progress?
            while !Task.isCancelled {
                if let current = transfer.progress, current != previous, current.received >= (previous?.received ?? 0) {
                    if let maximumBytes, current.received > maximumBytes || (current.expected ?? 0) > maximumBytes {
                        transfer.cancel()
                        return
                    }
                    previous = current
                    report(current)
                }
                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
            }
        }
        defer { progress.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
                let started = transfer.start {
                    session.downloadTask(with: source) { file, response, error in
                        let result = Result {
                            if let error { throw error }
                            guard let file, let http = response as? HTTPURLResponse, http.statusCode == 200,
                                redirects.permits(http.url)
                            else { throw AgentVMError("Apple did not return a complete restore image.") }
                            try FileManager.default.moveItem(at: file, to: destination)
                        }
                        completion.resume(with: result)
                    }
                }
                if !started { completion.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            transfer.cancel()
        }
        try Task.checkCancellation()
    }

    private final class SecureRedirects: NSObject, URLSessionTaskDelegate {
        let requiredHost: String?
        let redirectHosts: Set<String>

        init(requiredHost: String?, redirectHosts: Set<String>) {
            self.requiredHost = requiredHost
            self.redirectHosts = redirectHosts
        }

        func permits(_ url: URL?) -> Bool {
            if permitsDownload(from: url, requiredHost: requiredHost) { return true }
            guard let host = url?.host?.lowercased(), redirectHosts.contains(host) else { return false }
            return permitsDownload(from: url, requiredHost: host)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(permits(request.url) ? request : nil)
        }
    }

    private final class Transfer: Sendable {
        private struct State {
            var task: URLSessionDownloadTask?
            var cancelled = false
        }

        private let state = Mutex(State())

        var progress: Progress? {
            let task = state.withLock { $0.task }
            guard let task else { return nil }
            let received = task.countOfBytesReceived
            let expected = task.countOfBytesExpectedToReceive
            return Progress(received: received, expected: expected > 0 && expected >= received ? expected : nil)
        }

        func start(_ makeTask: () -> URLSessionDownloadTask) -> Bool {
            state.withLock {
                guard !$0.cancelled else { return false }
                let task = makeTask()
                $0.task = task
                task.resume()
                return true
            }
        }

        func cancel() {
            let task = state.withLock {
                $0.cancelled = true
                return $0.task
            }
            task?.cancel()
        }
    }
}
