import Foundation

/// Injectable HTTP transport so tests never touch the network.
protocol GPodderTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

enum GPodderOrigin {
    /// Scheme, host and effective port must all match.
    static func isSame(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsScheme = lhs.scheme?.lowercased(), let rhsScheme = rhs.scheme?.lowercased(),
              let lhsHost = lhs.host?.lowercased(), let rhsHost = rhs.host?.lowercased() else {
            return false
        }
        return lhsScheme == rhsScheme
            && lhsHost == rhsHost
            && effectivePort(lhs) == effectivePort(rhs)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Accepts `https://host[:port][/path]` only. Returns a normalized base URL
    /// ending in `/`, without credentials, query or fragment.
    static func validatedServerURL(from string: String) throws -> URL {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, host.isEmpty == false else {
            throw GPodderError.insecureServer
        }
        components.scheme = "https"
        components.host = host.lowercased()
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        if components.path.hasSuffix("/") == false {
            components.path += "/"
        }
        guard let url = components.url else { throw GPodderError.insecureServer }
        return url
    }
}

/// Redirect decisions for authenticated gpodder requests.
enum GPodderRedirectPolicy {
    /// A same-origin HTTPS redirect keeps the original credentials. Any other
    /// redirect is refused, so credentials and cookies never reach another
    /// host; the caller then sees the 3xx response as `.redirectRefused`.
    static func redirectedRequest(
        original: URLRequest,
        proposed: URLRequest,
        serverURL: URL
    ) -> URLRequest? {
        guard let target = proposed.url,
              target.scheme?.lowercased() == "https",
              GPodderOrigin.isSame(target, serverURL) else {
            return nil
        }
        var request = proposed
        request.setValue(original.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        return request
    }
}

final class URLSessionGPodderTransport: NSObject, GPodderTransport, URLSessionTaskDelegate, @unchecked Sendable {
    // @unchecked: all stored properties are immutable after init; URLSession
    // is thread-safe.
    private let serverURL: URL
    private var session: URLSession!

    init(serverURL: URL) {
        self.serverURL = serverURL
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GPodderError.invalidResponse }
        return (data, http)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest else {
            completionHandler(nil)
            return
        }
        completionHandler(GPodderRedirectPolicy.redirectedRequest(
            original: original,
            proposed: request,
            serverURL: serverURL
        ))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Credentials go only in the explicit Authorization header built for
        // the configured origin; never answer a challenge from elsewhere.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.rejectProtectionSpace, nil)
        }
    }
}

/// Minimal async client for the documented gpodder.net API v2 endpoints.
struct GPodderClient: Sendable {
    static let uploadBatchSize = 50
    static let userAgent = "UpNext/1.0 (gpodder sync)"

    let serverURL: URL
    let username: String
    private let password: String
    private let transport: any GPodderTransport
    var maxRetries = 2
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    init(serverURL: URL, username: String, password: String, transport: (any GPodderTransport)? = nil) throws {
        guard serverURL.scheme?.lowercased() == "https", serverURL.host != nil else {
            throw GPodderError.insecureServer
        }
        self.serverURL = serverURL
        self.username = username
        self.password = password
        self.transport = transport ?? URLSessionGPodderTransport(serverURL: serverURL)
    }

    // MARK: Endpoints

    func registerDevice(id: String, caption: String, type: String) async throws {
        let body = try JSONEncoder().encode(GPodderDeviceUpdate(caption: caption, type: type))
        _ = try await send(path: ["devices", username, "\(id).json"], method: "POST", body: body)
    }

    func subscriptionChanges(deviceID: String, since: Int) async throws -> GPodderSubscriptionChanges {
        let data = try await send(
            path: ["subscriptions", username, "\(deviceID).json"],
            query: [URLQueryItem(name: "since", value: String(since))]
        )
        return try decode(GPodderSubscriptionChanges.self, from: data)
    }

    /// Uploads in bounded batches. Returns the last server timestamp and all
    /// URL rewrites.
    func uploadSubscriptionChanges(deviceID: String, add: [String], remove: [String]) async throws -> GPodderUploadResponse {
        var lastResponse = GPodderUploadResponse(timestamp: 0, updateURLs: [])
        var rewrites: [[String]] = []
        var adds = add[...]
        var removes = remove[...]
        repeat {
            let addBatch = Array(adds.prefix(Self.uploadBatchSize))
            let removeBatch = Array(removes.prefix(Self.uploadBatchSize))
            adds = adds.dropFirst(addBatch.count)
            removes = removes.dropFirst(removeBatch.count)
            let body = try JSONEncoder().encode(GPodderSubscriptionUpload(add: addBatch, remove: removeBatch))
            let data = try await send(
                path: ["subscriptions", username, "\(deviceID).json"],
                method: "POST",
                body: body
            )
            lastResponse = try decode(GPodderUploadResponse.self, from: data)
            rewrites += lastResponse.updateURLs ?? []
        } while adds.isEmpty == false || removes.isEmpty == false
        lastResponse.updateURLs = rewrites
        return lastResponse
    }

    func episodeActions(since: Int) async throws -> GPodderEpisodeActionsResponse {
        let data = try await send(
            path: ["episodes", "\(username).json"],
            query: [URLQueryItem(name: "since", value: String(since))]
        )
        return try decode(GPodderEpisodeActionsResponse.self, from: data)
    }

    func uploadEpisodeActions(_ actions: [GPodderEpisodeAction]) async throws {
        var start = actions.startIndex
        while start < actions.endIndex {
            let end = min(start + Self.uploadBatchSize, actions.endIndex)
            let body = try JSONEncoder().encode(Array(actions[start..<end]))
            _ = try await send(path: ["episodes", "\(username).json"], method: "POST", body: body)
            start = end
        }
    }

    // MARK: Requests

    func makeURL(path: [String], query: [URLQueryItem] = []) -> URL {
        var url = serverURL.appending(path: "api/2")
        for component in path {
            url = url.appending(path: component)
        }
        if query.isEmpty == false {
            url = url.appending(queryItems: query)
        }
        return url
    }

    /// Adds Basic credentials only when the request targets the configured
    /// HTTPS origin.
    func authorized(_ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              GPodderOrigin.isSame(url, serverURL) else {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
            return request
        }
        let token = Data("\(username):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(
        path: [String],
        query: [URLQueryItem] = [],
        method: String = "GET",
        body: Data? = nil
    ) async throws -> Data {
        var request = URLRequest(url: makeURL(path: path, query: query))
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request = authorized(request)

        var attempt = 0
        while true {
            try Task.checkCancellation()
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.data(for: request)
            } catch let error as GPodderError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw GPodderError.offline
            }

            switch response.statusCode {
            case 200..<300:
                return data
            case 300..<400:
                throw GPodderError.redirectRefused
            case 401, 403:
                throw GPodderError.unauthorized
            case 429, 500..<600:
                guard attempt < maxRetries else {
                    throw response.statusCode == 429 ? GPodderError.rateLimited : GPodderError.server(response.statusCode)
                }
                attempt += 1
                try await sleep(Self.backoff(attempt: attempt, retryAfter: response.value(forHTTPHeaderField: "Retry-After")))
            default:
                throw GPodderError.server(response.statusCode)
            }
        }
    }

    static func backoff(attempt: Int, retryAfter: String?) -> Duration {
        if let retryAfter, let seconds = Int(retryAfter), seconds > 0 {
            return .seconds(min(seconds, 30))
        }
        return .seconds(min(2 << (attempt - 1), 30))
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw GPodderError.invalidResponse
        }
    }
}
