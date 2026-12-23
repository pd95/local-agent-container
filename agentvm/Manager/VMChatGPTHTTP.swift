import Foundation

@MainActor
final class VMChatGPTHTTP {
    struct Failure: LocalizedError {
        let message: String
        let status: Int?
        let code: String?
        var errorDescription: String? { message }
    }

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 3600
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func form(_ url: URL, fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let fields = fields.sorted { $0.key < $1.key }.map { key, value in
            key.addingPercentEncoding(withAllowedCharacters: safe)! + "=" + value.addingPercentEncoding(
                withAllowedCharacters: safe)!
        }
        request.httpBody = Data(fields.joined(separator: "&").utf8)
        return request
    }

    func stream(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw AgentVMError("Unexpected response from OpenAI.") }
        return (body, http)
    }

    func data(_ request: URLRequest, label: String) async throws -> Data {
        var request = request
        request.timeoutInterval = 15
        let bytes: URLSession.AsyncBytes
        let response: HTTPURLResponse
        do { (bytes, response) = try await stream(request) } catch {
            try Task.checkCancellation()
            throw Failure(message: label + " could not reach OpenAI.", status: nil, code: nil)
        }
        var body = Data()
        let success = (200..<300).contains(response.statusCode)
        let limit = success ? 4 * 1024 * 1024 : 16 * 1024
        for try await byte in bytes {
            if body.count == limit {
                if !success { break }
                throw AgentVMError(label + " returned an oversized response.")
            }
            body.append(byte)
        }
        guard success else {
            let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let problem = fields?["error"]
            let values = problem as? [String: Any]
            let value = values?["code"] as? String ?? problem as? String
            let code = value.filterMatching(#"\A[a-z][a-z0-9_]{0,79}\z"#)
            throw Failure(
                message: "\(label) returned HTTP \(response.statusCode)" + (code.map { " (\($0))." } ?? "."),
                status: response.statusCode, code: code)
        }
        return body
    }

    func json(_ request: URLRequest, label: String) async throws -> [String: Any] {
        let body = try await data(request, label: label)
        guard let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw AgentVMError(label + " returned invalid JSON.")
        }
        return fields
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

extension Optional where Wrapped == String {
    fileprivate func filterMatching(_ pattern: String) -> String? {
        guard let value = self, value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }
        return value
    }
}
