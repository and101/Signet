import Foundation

/// Remote sources and app downloads use HTTPS, including every redirect, unless the user turns on Allow HTTP.
enum DownloadPolicy {
    static let allowHTTPKey = "allowHTTP"
    static var httpAllowed: Bool { UserDefaults.standard.bool(forKey: allowHTTPKey) }

    static func allows(_ url: URL, http: Bool = httpAllowed) -> Bool {
        let scheme = url.scheme?.lowercased()
        return (scheme == "https" || (http && scheme == "http")) && url.host?.isEmpty == false
            && url.user == nil && url.password == nil
    }

    static func allowsResume(original: URL?, current: URL?, http: Bool = httpAllowed) -> Bool {
        guard let original, let current else { return false }
        return allows(original, http: http) && allows(current, http: http)
    }

    /// The URL to fetch. Saved http links are kept as they are, so turning on Allow HTTP restores them;
    /// with it off they're tried over https instead.
    static func resolved(_ url: URL, http: Bool = httpAllowed) -> URL {
        http ? url : upgraded(url)
    }

    /// The URL to load for display (source artwork, news images, screenshots): resolved like any other link, or nil
    /// if it can't be loaded under the current setting.
    static func displayURL(_ url: URL?) -> URL? {
        guard let url else { return nil }
        let resolved = resolved(url)
        return allows(resolved) ? resolved : nil
    }

    /// Errors suggesting a server has no working HTTPS, after an http link was tried over https. Offline and the like
    /// aren't included, so they show their own message.
    static let httpsUnavailable: Set<URLError.Code> = [
        .secureConnectionFailed, .cannotConnectToHost, .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected, .timedOut,
    ]

    /// Rewrites http links to https, so links published over http keep working wherever the server offers HTTPS.
    static func upgraded(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url ?? url
    }

    static let session = URLSession(configuration: .default, delegate: Redirects(), delegateQueue: nil)

    /// Thrown by `data(for:limit:)` when a response is bigger than the limit.
    struct TooLarge: Error {}

    /// Loads a response into memory in the chunks it arrives in, giving up as soon as it passes `limit` bytes, so a
    /// misconfigured server can't fill memory. Redirects follow the same rules as any other request.
    static func data(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let loader = LimitedLoader(limit: limit)
        let task = session.dataTask(with: request)
        task.delegate = loader
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loader.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Collects one task's body. URLSession calls a task's delegate one event at a time.
    private final class LimitedLoader: NSObject, URLSessionDataDelegate {
        private let limit: Int
        private var data = Data()
        private var response: URLResponse?
        private var tooLarge = false
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        /// The outcome when the task finished before `start`, e.g. cancelled before it began.
        private var early: Result<(Data, URLResponse), Error>?
        private let lock = NSLock()

        init(limit: Int) { self.limit = limit }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            let finished = lock.withLock { () -> Result<(Data, URLResponse), Error>? in
                if early == nil { self.continuation = continuation }
                return early
            }
            if let finished { return continuation.resume(with: finished) }
            task.resume()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard response.expectedContentLength <= limit else {
                tooLarge = true
                return completionHandler(.cancel)
            }
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
            self.response = response
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard !tooLarge else { return }
            guard data.count + chunk.count <= limit else {
                tooLarge = true
                data = Data()
                return dataTask.cancel()
            }
            data.append(chunk)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let result: Result<(Data, URLResponse), Error>
            if tooLarge {
                result = .failure(TooLarge())
            } else if let error {
                result = .failure(error)
            } else if let response {
                result = .success((data, response))
            } else {
                result = .failure(URLError(.badServerResponse))
            }
            let waiting = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), Error>? in
                defer { self.continuation = nil }
                if self.continuation == nil { early = result }
                return self.continuation
            }
            waiting?.resume(with: result)
        }
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            // An http redirect is followed over https unless Allow HTTP is on, like any other http link.
            guard let target = request.url.map({ DownloadPolicy.resolved($0) }), DownloadPolicy.allows(target) else {
                return completionHandler(nil)
            }
            var redirected = request
            redirected.url = target
            completionHandler(redirected)
        }
    }
}
