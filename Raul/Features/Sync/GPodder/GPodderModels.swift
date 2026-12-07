import Foundation

// Wire models for the gpodder.net API v2 (subscriptions, devices and
// episode actions). See https://gpoddernet.readthedocs.io/en/latest/api/

/// `GET /api/2/subscriptions/{user}/{device}.json?since=`
struct GPodderSubscriptionChanges: Codable, Equatable, Sendable {
    var add: [String] = []
    var remove: [String] = []
    var timestamp: Int
}

/// `POST /api/2/subscriptions/{user}/{device}.json` body.
struct GPodderSubscriptionUpload: Codable, Equatable, Sendable {
    var add: [String]
    var remove: [String]
}

/// Response to a subscription or episode-action upload. `update_urls` lists
/// `[old, new]` pairs the server sanitized.
struct GPodderUploadResponse: Codable, Equatable, Sendable {
    var timestamp: Int
    var updateURLs: [[String]]?

    enum CodingKeys: String, CodingKey {
        case timestamp
        case updateURLs = "update_urls"
    }
}

/// `POST /api/2/devices/{user}/{device}.json` body.
struct GPodderDeviceUpdate: Codable, Equatable, Sendable {
    var caption: String
    var type: String
}

/// One episode action. Only `play` is produced or applied by Up Next;
/// `download`, `delete` and `new` are decoded and ignored.
struct GPodderEpisodeAction: Codable, Equatable, Hashable, Sendable {
    var podcast: String
    var episode: String
    var device: String?
    var action: String
    /// UTC, ISO 8601 without zone designator (e.g. `2009-12-12T09:00:00`).
    var timestamp: String?
    var started: Int?
    var position: Int?
    var total: Int?

    var isPlay: Bool { action.lowercased() == "play" }

    var date: Date? { timestamp.flatMap(GPodderTimestamp.date(from:)) }
}

/// `GET /api/2/episodes/{user}.json?since=`
struct GPodderEpisodeActionsResponse: Codable, Equatable, Sendable {
    var actions: [GPodderEpisodeAction]
    var timestamp: Int
}

enum GPodderTimestamp {
    /// The documented wire format is UTC without a zone suffix. Some servers
    /// add `Z` or fractional seconds; accept those when reading.
    static func date(from string: String) -> Date? {
        var trimmed = string.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix("Z") { trimmed.removeLast() }
        if let dot = trimmed.firstIndex(of: ".") { trimmed = String(trimmed[..<dot]) }
        return formatter().date(from: trimmed)
    }

    static func string(from date: Date) -> String {
        formatter().string(from: date)
    }

    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }
}

/// Quiet, categorized failures. Raw server bodies are never surfaced.
enum GPodderError: Error, Equatable, Sendable {
    case insecureServer
    case unauthorized
    case rateLimited
    case server(Int)
    case offline
    case redirectRefused
    case invalidResponse
    case notConfigured
    case keychain

    var userMessage: String {
        switch self {
        case .insecureServer:
            String(localized: "The server address must start with https://.")
        case .unauthorized:
            String(localized: "The server rejected the username or password. Check them and sign in again.")
        case .rateLimited:
            String(localized: "The server asked Up Next to slow down. Sync will try again later.")
        case .server:
            String(localized: "The server is temporarily unavailable. Sync will try again later.")
        case .offline:
            String(localized: "No connection to the server. Sync will try again when you're online.")
        case .redirectRefused:
            String(localized: "The server redirected to an unexpected address, so Up Next did not send your credentials.")
        case .invalidResponse:
            String(localized: "The server sent a response Up Next couldn't read.")
        case .notConfigured:
            String(localized: "Sign in to a gpodder.net account first.")
        case .keychain:
            String(localized: "Up Next couldn't access the password in secure storage. Unlock your device and try again.")
        }
    }

    /// A short, privacy-safe category for logs and diagnostics.
    var category: String {
        switch self {
        case .insecureServer: "insecure_server"
        case .unauthorized: "unauthorized"
        case .rateLimited: "rate_limited"
        case .server(let code): "server_\(code)"
        case .offline: "offline"
        case .redirectRefused: "redirect_refused"
        case .invalidResponse: "invalid_response"
        case .notConfigured: "not_configured"
        case .keychain: "keychain"
        }
    }
}
