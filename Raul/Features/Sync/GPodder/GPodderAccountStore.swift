import Foundation
#if canImport(Security)
import Security
#endif

/// Identifies one gpodder account on one server from this install.
struct GPodderAccount: Codable, Equatable, Hashable, Sendable {
    var serverURL: URL
    var username: String
    var deviceID: String

    /// Keychain account and state-file key. Never logged.
    var storageKey: String { "\(serverURL.absoluteString)|\(username)" }
}

protocol GPodderPasswordStore: Sendable {
    func save(password: String, for account: GPodderAccount) throws
    func password(for account: GPodderAccount) throws -> String?
    func removePassword(for account: GPodderAccount) throws
}

#if canImport(Security)
/// Device-only Keychain item, separate from podcast feed credentials.
final class KeychainGPodderPasswordStore: GPodderPasswordStore, @unchecked Sendable {
    // @unchecked: stateless; Security APIs are thread-safe.
    static let shared = KeychainGPodderPasswordStore()
    static let serviceIdentifier = "de.holgerkrupp.PodcastClient.gpodder-sync"

    func save(password: String, for account: GPodderAccount) throws {
        let query = baseQuery(for: account)
        let attributes: [CFString: Any] = [
            kSecValueData: Data(password.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            guard SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess else {
                throw GPodderError.keychain
            }
        } else if updateStatus != errSecSuccess {
            throw GPodderError.keychain
        }
    }

    func password(for account: GPodderAccount) throws -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData] = kCFBooleanTrue as Any
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw GPodderError.keychain }
        return String(data: data, encoding: .utf8)
    }

    func removePassword(for account: GPodderAccount) throws {
        let status = SecItemDelete(baseQuery(for: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GPodderError.keychain }
    }

    private func baseQuery(for account: GPodderAccount) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.serviceIdentifier,
            kSecAttrAccount: account.storageKey,
            kSecAttrSynchronizable: kCFBooleanFalse as Any
        ]
    }
}
#endif

final class InMemoryGPodderPasswordStore: GPodderPasswordStore, @unchecked Sendable {
    // @unchecked: all access to `values` is serialized by `lock`.
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func save(password: String, for account: GPodderAccount) throws {
        lock.withLock { values[account.storageKey] = password }
    }

    func password(for account: GPodderAccount) throws -> String? {
        lock.withLock { values[account.storageKey] }
    }

    func removePassword(for account: GPodderAccount) throws {
        _ = lock.withLock { values.removeValue(forKey: account.storageKey) }
    }
}

/// Persistent, account-scoped sync bookkeeping. Deliberately a small JSON file
/// rather than a SwiftData/CloudKit schema: it is device-local and disposable.
struct GPodderSyncState: Codable, Equatable, Sendable {
    static let outboxLimit = 500
    static let unmatchedLimit = 300
    static let importedMarkerLimit = 500

    var account: GPodderAccount?
    var syncSubscriptions = true
    var syncPlayback = true

    /// Server cursors; advanced only after the pulled changes were applied or
    /// durably retained.
    var subscriptionsSince: Int?
    var actionsSince: Int?

    /// Normalized feed keys of podcasts both sides agreed on at the last
    /// successful subscription sync, mapped to the URL sent to the server.
    var knownFeeds: [String: String] = [:]
    var initialMergeCompleted = false
    /// Podcasts the server removed that are still in the local library. They
    /// are only removed locally after the user reviews them.
    var pendingRemoteRemovals: [String] = []

    /// Local progress newer than this is a candidate for upload.
    var playbackWatermark: Date?
    var outbox: [GPodderEpisodeAction] = []
    var unmatchedActions: [GPodderEpisodeAction] = []
    /// Episode media URL → `lastPlayed` written by an import, so the change is
    /// not exported again as if it were local listening.
    var importedMarkers: [String: Date] = [:]

    var lastSuccessfulSync: Date?
    var lastErrorCategory: String?

    mutating func appendToOutbox(_ actions: [GPodderEpisodeAction]) {
        // Coalesce: keep only the newest pending action per episode.
        var byEpisode: [String: GPodderEpisodeAction] = [:]
        for action in outbox + actions {
            if let existing = byEpisode[action.episode],
               (existing.date ?? .distantPast) > (action.date ?? .distantPast) {
                continue
            }
            byEpisode[action.episode] = action
        }
        outbox = byEpisode.values.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        if outbox.count > Self.outboxLimit {
            outbox.removeFirst(outbox.count - Self.outboxLimit)
        }
    }

    mutating func retainUnmatched(_ actions: [GPodderEpisodeAction]) {
        var byEpisode = Dictionary(unmatchedActions.map { ($0.episode, $0) }) { _, new in new }
        for action in actions {
            if let existing = byEpisode[action.episode],
               (existing.date ?? .distantPast) > (action.date ?? .distantPast) {
                continue
            }
            byEpisode[action.episode] = action
        }
        unmatchedActions = byEpisode.values.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        if unmatchedActions.count > Self.unmatchedLimit {
            unmatchedActions.removeFirst(unmatchedActions.count - Self.unmatchedLimit)
        }
    }

    mutating func recordImported(episodeURL: String, lastPlayed: Date) {
        importedMarkers[episodeURL] = lastPlayed
        if importedMarkers.count > Self.importedMarkerLimit {
            let oldest = importedMarkers.sorted { $0.value < $1.value }
                .prefix(importedMarkers.count - Self.importedMarkerLimit)
            for (key, _) in oldest { importedMarkers.removeValue(forKey: key) }
        }
    }

    /// Clears everything tied to the account. Toggles are kept.
    mutating func resetAccountData() {
        let subscriptions = syncSubscriptions
        let playback = syncPlayback
        self = GPodderSyncState()
        syncSubscriptions = subscriptions
        syncPlayback = playback
    }
}

/// Loads and atomically saves `GPodderSyncState`.
struct GPodderStateFile: Sendable {
    let url: URL

    static var standard: GPodderStateFile {
        GPodderStateFile(url: URL.applicationSupportDirectory
            .appending(path: "GPodderSync", directoryHint: .isDirectory)
            .appending(path: "state.json"))
    }

    func load() -> GPodderSyncState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(GPodderSyncState.self, from: data) else {
            return GPodderSyncState()
        }
        return state
    }

    func save(_ state: GPodderSyncState) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func delete() {
        try? FileManager.default.removeItem(at: url)
    }
}

enum GPodderDeviceIdentity {
    private static let key = "gpodderSync.deviceID"

    /// Stable, pseudonymous per-install ID. Contains no device name.
    static func deviceID(defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: key), existing.isEmpty == false {
            return existing
        }
        let id = "upnext-" + UUID().uuidString.lowercased().prefix(12)
        defaults.set(id, forKey: key)
        return id
    }

    static var deviceType: String {
        #if os(macOS)
        "desktop"
        #else
        "mobile"
        #endif
    }
}
