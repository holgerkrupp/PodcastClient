#if SCREENSHOT_MODE
import Foundation
import ObjectiveC
import Synchronization

/// Safety net: screenshot scenarios must not need the network, so every HTTP request fails
/// and is counted. Covers `URLSession.shared` and sessions built from `.default`/`.ephemeral`.
/// It cannot see AVFoundation or WebKit traffic, so fixtures contain no remote media or HTML.
final class ScreenshotNetworkBlocker: URLProtocol {
    private static let blocked = Mutex(0)
    private static let installed = Mutex(false)

    static var blockedRequestCount: Int { blocked.withLock { $0 } }

    static func install() {
        let alreadyInstalled = installed.withLock { value in
            defer { value = true }
            return value
        }
        guard alreadyInstalled == false else { return }
        URLProtocol.registerClass(ScreenshotNetworkBlocker.self)
        exchange("defaultSessionConfiguration", with: #selector(URLSessionConfiguration.screenshot_defaultConfiguration))
        exchange("ephemeralSessionConfiguration", with: #selector(URLSessionConfiguration.screenshot_ephemeralConfiguration))
    }

    private static func exchange(_ original: String, with replacement: Selector) {
        guard let first = class_getClassMethod(URLSessionConfiguration.self, NSSelectorFromString(original)),
              let second = class_getClassMethod(URLSessionConfiguration.self, replacement) else {
            preconditionFailure("URLSessionConfiguration.\(original) is unavailable")
        }
        method_exchangeImplementations(first, second)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        ["http", "https", "ws", "wss"].contains(request.url?.scheme?.lowercased() ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.blocked.withLock { $0 += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}

private extension URLSessionConfiguration {
    // After the exchange, calling itself reaches the system implementation.
    @objc dynamic class func screenshot_defaultConfiguration() -> URLSessionConfiguration {
        screenshot_defaultConfiguration().blockingNetwork()
    }

    @objc dynamic class func screenshot_ephemeralConfiguration() -> URLSessionConfiguration {
        screenshot_ephemeralConfiguration().blockingNetwork()
    }

    func blockingNetwork() -> URLSessionConfiguration {
        protocolClasses = [ScreenshotNetworkBlocker.self] + (protocolClasses ?? [])
        return self
    }
}
#endif
