import Foundation
import CryptoKit

#if canImport(Security)
import Security
#endif

enum PodcastAccessKind: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case publicFeed
    case privateURL
    case httpBasic
    case bearerToken

    var id: String { rawValue }
}

/// A provider is only a hint for onboarding and presentation. It is never the
/// security boundary: authorization is still decided by the access profile's
/// origin and credential kind.
enum PremiumPodcastProviderID: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case patreon
    case substack
    case supercast
    case supportingCast
    case memberful
    case zeit
    case genericPrivateFeed

    var id: String { rawValue }
}

struct PremiumPodcastProviderDescriptor: Codable, Hashable, Sendable, Identifiable {
    let id: PremiumPodcastProviderID
    let displayName: String
    let hosts: [String]
    let helpURL: URL?
    let onboardingText: String
    let supportsAccountAuthentication: Bool
    let supportsThirdPartyPlayback: Bool

    var identifier: PremiumPodcastProviderID { id }

    func matches(host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return hosts.contains { host == $0 || host.hasSuffix(".\($0)") }
    }
}

enum PremiumPodcastProviderRegistry {
    static let descriptors: [PremiumPodcastProviderDescriptor] = [
        PremiumPodcastProviderDescriptor(
            id: .patreon,
            displayName: "Patreon",
            hosts: ["patreon.com"],
            helpURL: URL(string: "https://support.patreon.com/hc/en-us/articles/360041347732-How-to-use-your-audio-RSS"),
            onboardingText: String(localized: "Paste the private RSS link from your Patreon membership. Treat it like a password and do not share it."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        ),
        PremiumPodcastProviderDescriptor(
            id: .substack,
            displayName: "Substack",
            hosts: ["substack.com"],
            helpURL: URL(string: "https://support.substack.com/hc/en-us/articles/360041722272-Will-my-Podcast-RSS-feed-show-paid-only-content"),
            onboardingText: String(localized: "Paste the subscriber RSS link supplied by the publication."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        ),
        PremiumPodcastProviderDescriptor(
            id: .supercast,
            displayName: "Supercast",
            hosts: ["supercast.com"],
            helpURL: URL(string: "https://www.supercast.com/blog/what-is-a-private-rss-feed"),
            onboardingText: String(localized: "Use the private RSS link from your Supercast member page."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        ),
        PremiumPodcastProviderDescriptor(
            id: .supportingCast,
            displayName: "Supporting Cast",
            hosts: ["supportingcast.fm"],
            helpURL: URL(string: "https://www.supportingcast.fm/"),
            onboardingText: String(localized: "Paste the personal RSS link provided by the publisher or Supporting Cast."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        ),
        PremiumPodcastProviderDescriptor(
            id: .memberful,
            displayName: "Memberful",
            hosts: ["memberful.com"],
            helpURL: URL(string: "https://memberful.com/podcasts"),
            onboardingText: String(localized: "Paste the private podcast feed from your Memberful account."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        ),
        PremiumPodcastProviderDescriptor(
            id: .zeit,
            displayName: "ZEIT Podcast Abo",
            hosts: ["zeit.de"],
            helpURL: URL(string: "https://www.zeit.de/angebote"),
            onboardingText: String(localized: "Paste the personal RSS link from your ZEIT Podcast Abo. The link itself grants access."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        ),
        PremiumPodcastProviderDescriptor(
            id: .genericPrivateFeed,
            displayName: String(localized: "Private RSS feed"),
            hosts: [],
            helpURL: nil,
            onboardingText: String(localized: "Paste the private RSS link supplied by your podcast provider."),
            supportsAccountAuthentication: false,
            supportsThirdPartyPlayback: true
        )
    ]

    static func descriptor(for providerID: PremiumPodcastProviderID?) -> PremiumPodcastProviderDescriptor? {
        guard let providerID else { return nil }
        return descriptors.first { $0.id == providerID }
    }

    static func descriptor(for url: URL) -> PremiumPodcastProviderDescriptor {
        descriptors.first { $0.matches(host: url.host) && $0.id != .genericPrivateFeed }
            ?? descriptors.first { $0.id == .genericPrivateFeed }!
    }

    static func detectProviderID(for url: URL) -> PremiumPodcastProviderID? {
        guard url.isLikelyPrivatePodcastURL else { return nil }
        return descriptor(for: url).id
    }
}

struct PremiumPodcastProviderAccount: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let providerID: PremiumPodcastProviderID
    let displayIdentifier: String?
    let entitlement: String
    let lastValidatedAt: Date?
}

enum PremiumPodcastProviderAuthError: LocalizedError, Equatable, Sendable {
    case cancelled
    case unsupported
    case expired
    case revoked
    case notEntitled

    var errorDescription: String? {
        switch self {
        case .cancelled: String(localized: "Sign-in was cancelled.")
        case .unsupported: String(localized: "This provider does not support account linking in Up Next.")
        case .expired: String(localized: "The provider session has expired.")
        case .revoked: String(localized: "The provider session was revoked.")
        case .notEntitled: String(localized: "This account no longer has access to the podcast.")
        }
    }
}

/// Provider integrations stay behind this boundary. Private-RSS providers
/// intentionally use `unsupported` rather than pretending that a website
/// password can be used as an app login.
protocol PremiumPodcastProviderAdapter: Sendable {
    var providerID: PremiumPodcastProviderID { get }
    func authorize() async throws -> PremiumPodcastProviderAccount
    func reauthorize() async throws -> PremiumPodcastProviderAccount
    func signOut() async throws
    func resolveFeeds(for account: PremiumPodcastProviderAccount) async throws -> [URL]
}

extension PremiumPodcastProviderAdapter {
    func resolveFeed(for account: PremiumPodcastProviderAccount) async throws -> URL? {
        try await resolveFeeds(for: account).first
    }
}

/// A deterministic adapter used by tests and previews. It also documents the
/// lifecycle expected from a real OAuth/ASWebAuthenticationSession adapter.
actor MockPremiumPodcastProviderAdapter: PremiumPodcastProviderAdapter {
    nonisolated let providerID: PremiumPodcastProviderID = .genericPrivateFeed
    private var account: PremiumPodcastProviderAccount?
    private let feedURLs: [URL]
    private var entitlement = "active"
    private var nextReauthorizationError: PremiumPodcastProviderAuthError?

    init(feedURL: URL? = nil) {
        self.feedURLs = feedURL.map { [$0] } ?? []
    }

    init(feedURLs: [URL]) {
        self.feedURLs = feedURLs
    }

    func authorize() async throws -> PremiumPodcastProviderAccount {
        let account = PremiumPodcastProviderAccount(
            id: "mock-account",
            providerID: providerID,
            displayIdentifier: "mock@example.com",
            entitlement: entitlement,
            lastValidatedAt: Date()
        )
        self.account = account
        return account
    }

    func reauthorize() async throws -> PremiumPodcastProviderAccount {
        if let error = nextReauthorizationError {
            nextReauthorizationError = nil
            throw error
        }
        return try await authorize()
    }

    func setEntitlement(_ entitlement: String) {
        self.entitlement = entitlement
        guard let account else { return }
        self.account = PremiumPodcastProviderAccount(
            id: account.id,
            providerID: account.providerID,
            displayIdentifier: account.displayIdentifier,
            entitlement: entitlement,
            lastValidatedAt: account.lastValidatedAt
        )
    }

    func failNextReauthorization(with error: PremiumPodcastProviderAuthError) {
        nextReauthorizationError = error
    }

    func signOut() async throws {
        account = nil
    }

    func resolveFeeds(for account: PremiumPodcastProviderAccount) async throws -> [URL] {
        guard self.account?.id == account.id else {
            throw PremiumPodcastProviderAuthError.revoked
        }
        guard self.account?.entitlement == "active" else {
            throw PremiumPodcastProviderAuthError.notEntitled
        }
        return feedURLs
    }
}

enum PodcastCredentialState: String, Codable, Hashable, Sendable {
    case available
    case missing
    case storageUnavailable
    case expired
    case revoked
    case needsLogin
    case unsupported
}

/// Value-only presentation policy for a subscribed podcast whose local
/// credentials need attention. UI callers pass stored, non-secret metadata;
/// this policy never consults Keychain, SwiftData relationships, or the network.
struct PodcastAuthenticationAttention: Equatable, Sendable {
    let state: PodcastCredentialState
    /// May be absent on older synced records; the repair action remains
    /// available so the editor can create the missing local profile.
    let accessProfileID: String?
    let accessKind: PodcastAccessKind

    var badge: String {
        switch state {
        case .missing: String(localized: "AUTHENTICATION MISSING")
        case .needsLogin: String(localized: "AUTHENTICATION REQUIRED")
        case .expired: String(localized: "AUTHENTICATION EXPIRED")
        case .revoked: String(localized: "AUTHENTICATION REVOKED")
        case .storageUnavailable: String(localized: "AUTHENTICATION UNAVAILABLE")
        case .available, .unsupported: ""
        }
    }

    var message: String {
        switch state {
        case .missing:
            String(localized: "Sign in to this podcast on this device to receive new episodes.")
        case .needsLogin:
            String(localized: "This podcast's saved authentication needs attention.")
        case .expired:
            String(localized: "This podcast's saved authentication has expired. Sign in again to receive new episodes.")
        case .revoked:
            String(localized: "This podcast's saved authentication was revoked. Sign in again to receive new episodes.")
        case .storageUnavailable:
            String(localized: "Up Next can't access this device's saved credentials. Retry credential access to receive new episodes.")
        case .available, .unsupported:
            ""
        }
    }

    var cardTitle: String {
        state == .storageUnavailable ? String(localized: "Authentication unavailable") : String(localized: "Authentication required")
    }

    var actionTitle: String {
        switch state {
        case .missing: String(localized: "Enter credentials")
        case .storageUnavailable: String(localized: "Retry credential access")
        case .needsLogin, .expired, .revoked: String(localized: "Sign in again")
        case .available, .unsupported: ""
        }
    }

    var emptyTitle: String { String(localized: "Waiting for authentication") }

    /// A public feed must never turn an ambiguous server failure into a login
    /// request. Protected kinds are authoritative; URL appearance is not.
    static func resolve(
        credentialState: PodcastCredentialState,
        accessProfileID: String?,
        accessKindRawValue: String?
    ) -> PodcastAuthenticationAttention? {
        guard let accessKind = accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)),
              accessKind != .publicFeed else {
            return nil
        }

        switch credentialState {
        case .missing, .needsLogin, .expired, .revoked, .storageUnavailable:
            return PodcastAuthenticationAttention(
                state: credentialState,
                accessProfileID: accessProfileID,
                accessKind: accessKind
            )
        case .available, .unsupported:
            return nil
        }
    }
}

enum PodcastCredential: Codable, Equatable, Sendable {
    case privateURL(URL)
    case httpBasic(username: String, password: String)
    case bearerToken(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case url
        case username
        case password
        case token
    }

    private enum Kind: String, Codable {
        case privateURL
        case httpBasic
        case bearerToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .privateURL:
            self = .privateURL(try container.decode(URL.self, forKey: .url))
        case .httpBasic:
            self = .httpBasic(
                username: try container.decode(String.self, forKey: .username),
                password: try container.decode(String.self, forKey: .password)
            )
        case .bearerToken:
            self = .bearerToken(try container.decode(String.self, forKey: .token))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .privateURL(let url):
            try container.encode(Kind.privateURL, forKey: .kind)
            try container.encode(url, forKey: .url)
        case .httpBasic(let username, let password):
            try container.encode(Kind.httpBasic, forKey: .kind)
            try container.encode(username, forKey: .username)
            try container.encode(password, forKey: .password)
        case .bearerToken(let token):
            try container.encode(Kind.bearerToken, forKey: .kind)
            try container.encode(token, forKey: .token)
        }
    }
}

struct PodcastAccessProfile: Codable, Equatable, Hashable, Sendable {
    let id: String
    let kind: PodcastAccessKind
    /// A credential-free URL used to identify the resource origin. It is safe
    /// to place in synchronized user state and diagnostics.
    let resourceURL: URL?
    /// Provider hint used for onboarding/help and approved resource origins.
    let providerID: PremiumPodcastProviderID?
    /// Whether the credential is eligible for iCloud Keychain synchronization.
    /// The policy below currently keeps every credential device-only; a future
    /// provider must explicitly opt in before a token or password can leave the
    /// device.
    let synchronizableCredential: Bool

    init(
        id: String,
        kind: PodcastAccessKind,
        resourceURL: URL?,
        synchronizableCredential: Bool = false,
        providerID: PremiumPodcastProviderID? = nil
    ) {
        self.id = id
        self.kind = kind
        self.resourceURL = kind == .publicFeed
            ? resourceURL
            : resourceURL?.podcastNonSecretURL
        self.providerID = providerID
        self.synchronizableCredential = synchronizableCredential
            && PodcastCredentialSyncPolicy.allowsSynchronizableStorage(
                for: kind,
                providerID: providerID
            )
    }

    static func make(
        for url: URL,
        kind: PodcastAccessKind? = nil,
        synchronizableCredential: Bool = false,
        providerID: PremiumPodcastProviderID? = nil
    ) -> PodcastAccessProfile {
        let resolvedKind = kind ?? (url.isLikelyPrivatePodcastURL ? .privateURL : .publicFeed)
        let safeURL = resolvedKind == .publicFeed
            ? url
            : url.podcastNonSecretURL
        return PodcastAccessProfile(
            id: PodcastAccessProfileID.make(for: safeURL),
            kind: resolvedKind,
            resourceURL: safeURL,
            synchronizableCredential: synchronizableCredential,
            providerID: providerID ?? PremiumPodcastProviderRegistry.detectProviderID(for: url)
        )
    }
}

/// Explicit credential-sync policy for cross-device recovery. Private RSS
/// URLs and Basic credentials are technically eligible for a future provider
/// opt-in, while bearer tokens are never synchronized by default. No current
/// provider has declared its credential safe to sync, so all current profiles
/// remain device-only.
enum PodcastCredentialSyncPolicy {
    static func allowsSynchronizableStorage(
        for kind: PodcastAccessKind,
        providerID: PremiumPodcastProviderID?
    ) -> Bool {
        switch kind {
        case .privateURL, .httpBasic:
            return providerID == nil
                ? false
                : explicitlyApprovedProviderIDs.contains(providerID!)
        case .bearerToken, .publicFeed:
            return false
        }
    }

    private static let explicitlyApprovedProviderIDs: Set<PremiumPodcastProviderID> = []
}

enum PodcastAccessProfileID {
    static func make(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.podcastNonSecretURL.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "podcast-access-" + String(hex.prefix(32))
    }
}

enum PodcastCredentialStoreError: LocalizedError, Equatable {
    case unavailable
    case invalidData
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return String(localized: "Secure credential storage is unavailable.")
        case .invalidData:
            return String(localized: "The saved podcast credential could not be read.")
        case .keychain(let status):
            return String(localized: "Secure credential storage failed (\(status)).")
        }
    }
}

protocol PodcastCredentialStore: Sendable {
    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws
    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential?
    func removeCredential(for profile: PodcastAccessProfile) throws
}

#if canImport(Security)
final class KeychainPodcastCredentialStore: PodcastCredentialStore, @unchecked Sendable {
    static let shared = KeychainPodcastCredentialStore()
    static let serviceIdentifier = "de.holgerkrupp.PodcastClient.podcast-credentials"

    private let service = KeychainPodcastCredentialStore.serviceIdentifier

    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        let data = try JSONEncoder().encode(credential)
        let query = baseQuery(for: profile)
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: profile.synchronizableCredential
                ? kSecAttrAccessibleAfterFirstUnlock
                : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            if profile.synchronizableCredential {
                addQuery[kSecAttrSynchronizable] = kCFBooleanTrue as Any
            }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw PodcastCredentialStoreError.keychain(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw PodcastCredentialStoreError.keychain(updateStatus)
        }
    }

    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential? {
        var query = baseQuery(for: profile)
        query[kSecReturnData] = kCFBooleanTrue as Any
        query[kSecMatchLimit] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw PodcastCredentialStoreError.keychain(status)
        }
        guard let data = result as? Data else {
            throw PodcastCredentialStoreError.invalidData
        }
        do {
            return try JSONDecoder().decode(PodcastCredential.self, from: data)
        } catch {
            throw PodcastCredentialStoreError.invalidData
        }
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        let status = SecItemDelete(baseQuery(for: profile) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PodcastCredentialStoreError.keychain(status)
        }
    }

    func removeAllCredentials() throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.serviceIdentifier,
            kSecAttrSynchronizable: kSecAttrSynchronizableAny
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PodcastCredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(for profile: PodcastAccessProfile) -> [CFString: Any] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: profile.id,
            kSecAttrSynchronizable: profile.synchronizableCredential
                ? kCFBooleanTrue as Any
                : kCFBooleanFalse as Any
        ]
        return query
    }
}
#else
final class KeychainPodcastCredentialStore: PodcastCredentialStore, @unchecked Sendable {
    static let shared = KeychainPodcastCredentialStore()

    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        throw PodcastCredentialStoreError.unavailable
    }

    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential? {
        throw PodcastCredentialStoreError.unavailable
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        throw PodcastCredentialStoreError.unavailable
    }

    func removeAllCredentials() throws {
        throw PodcastCredentialStoreError.unavailable
    }
}
#endif

final class InMemoryPodcastCredentialStore: PodcastCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: PodcastCredential] = [:]

    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        lock.lock()
        values[profile.id] = credential
        lock.unlock()
    }

    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential? {
        lock.lock()
        defer { lock.unlock() }
        return values[profile.id]
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        lock.lock()
        values.removeValue(forKey: profile.id)
        lock.unlock()
    }
}

/// Namespaces credentials for a system-managed user/profile on a shared
/// device. The scope is hashed before it becomes part of the backing-store
/// account key, so a current-user identifier never appears in Keychain
/// metadata. Synchronized subscription records continue to use the ordinary
/// credential-free profile ID; only the local secret lookup is scoped.
final class ScopedPodcastCredentialStore: PodcastCredentialStore, @unchecked Sendable {
    private let backing: any PodcastCredentialStore
    private let namespace: String

    init(
        scopeID: String,
        backing: any PodcastCredentialStore = KeychainPodcastCredentialStore.shared
    ) {
        self.backing = backing
        let digest = SHA256.hash(data: Data(scopeID.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        namespace = "podcast-user-scope-" + String(hex.prefix(32))
    }

    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        try backing.save(credential, for: scopedProfile(profile))
    }

    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential? {
        try backing.credential(for: scopedProfile(profile))
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        try backing.removeCredential(for: scopedProfile(profile))
    }

    private func scopedProfile(_ profile: PodcastAccessProfile) -> PodcastAccessProfile {
        PodcastAccessProfile(
            id: namespace + ":" + profile.id,
            kind: profile.kind,
            resourceURL: profile.resourceURL,
            synchronizableCredential: profile.synchronizableCredential,
            providerID: profile.providerID
        )
    }
}

/// The app-wide credential-store hook. Phone, Mac, and Watch use the ordinary
/// device Keychain by default. A current-user client such as tvOS can install
/// a scoped store during launch before constructing its bootstrap services;
/// synchronized subscription metadata remains unchanged.
final class PodcastCredentialStoreRuntime: @unchecked Sendable {
    static let shared = PodcastCredentialStoreRuntime()

    private let lock = NSLock()
    private var store: any PodcastCredentialStore = KeychainPodcastCredentialStore.shared

    private init() {}

    func current() -> any PodcastCredentialStore {
        lock.lock()
        defer { lock.unlock() }
        return store
    }

    func configure(
        currentUserScopeID: String?,
        backing: any PodcastCredentialStore = KeychainPodcastCredentialStore.shared
    ) {
        lock.lock()
        if let currentUserScopeID, currentUserScopeID.isEmpty == false {
            store = ScopedPodcastCredentialStore(
                scopeID: currentUserScopeID,
                backing: backing
            )
        } else {
            store = backing
        }
        lock.unlock()
    }
}

enum PodcastCredentialStoreProvider {
    static var current: any PodcastCredentialStore {
        PodcastCredentialStoreRuntime.shared.current()
    }

    static func configure(
        currentUserScopeID: String?,
        backing: any PodcastCredentialStore = KeychainPodcastCredentialStore.shared
    ) {
        PodcastCredentialStoreRuntime.shared.configure(
            currentUserScopeID: currentUserScopeID,
            backing: backing
        )
    }

    static func removeAllAppCredentials() throws {
        try KeychainPodcastCredentialStore.shared.removeAllCredentials()
    }
}

enum PodcastAccessError: LocalizedError, Equatable {
    case credentialMissing(String)
    case credentialKindMismatch
    case unauthorizedResource(URL)
    case invalidCredentialURL
    case authenticationFailed

    var errorDescription: String? {
        switch self {
        case .credentialMissing:
            return String(localized: "Podcast credentials are required on this device.")
        case .credentialKindMismatch:
            return String(localized: "The saved podcast credential has the wrong type.")
        case .unauthorizedResource:
            return String(localized: "The podcast credential cannot be sent to this resource.")
        case .invalidCredentialURL:
            return String(localized: "The saved private podcast URL is invalid.")
        case .authenticationFailed:
            return String(localized: "The podcast credentials were rejected.")
        }
    }
}

/// The result of deciding whether a synchronized subscription may be
/// bootstrapped on this device. The credential-required case always carries a
/// credential-free feed identity. A ready decision may carry the authorized
/// URL transiently for the in-memory bootstrap request; it is never persisted
/// in UserState or emitted in diagnostics.
enum PodcastBootstrapDecision: Equatable, Sendable {
    case publicFeed(URL)
    case ready(URL)
    case credentialsRequired(profileID: String, feedURL: URL)
}

/// Pure manifest-to-bootstrap planning shared by the tvOS bootstrap target
/// and fixture tests. The synchronized record supplies only credential-free
/// metadata; the injected/default resolver decides whether this device can
/// use the local credential namespace.
struct PodcastPremiumBootstrapPlan: Equatable, Sendable {
    let profile: PodcastAccessProfile
    let title: String
    let host: String
    let decision: PodcastBootstrapDecision
}

enum PodcastPremiumBootstrapPlanner {
    static func plan(
        feedURL: URL,
        title: String?,
        accessProfileID: String?,
        accessKindRawValue: String?,
        accessProviderIDRawValue: String?,
        resolver: PodcastAccessResolver = PodcastAccessResolver()
    ) -> PodcastPremiumBootstrapPlan {
        let kind = PodcastAccessKind(rawValue: accessKindRawValue ?? "")
            ?? (feedURL.isLikelyPrivatePodcastURL ? .privateURL : .publicFeed)
        let providerID = accessProviderIDRawValue.flatMap(PremiumPodcastProviderID.init(rawValue:))
        let profile = PodcastAccessProfile(
            id: accessProfileID ?? PodcastAccessProfileID.make(for: feedURL),
            kind: kind,
            resourceURL: feedURL,
            providerID: providerID
        )
        return PodcastPremiumBootstrapPlan(
            profile: profile,
            title: title?.isEmpty == false ? title! : (feedURL.host ?? "Podcast"),
            host: feedURL.host ?? feedURL.absoluteString,
            decision: resolver.bootstrapDecision(for: profile, fallbackURL: feedURL)
        )
    }
}

enum PodcastHTTPError: LocalizedError, Equatable {
    case invalidResponse(URL)
    case httpStatus(code: Int, url: URL, wwwAuthenticate: String?, retryAfter: Date? = nil)

    var statusCode: Int? {
        guard case .httpStatus(let code, _, _, _) = self else { return nil }
        return code
    }

    var wwwAuthenticate: String? {
        guard case .httpStatus(_, _, let value, _) = self else { return nil }
        return value
    }

    var retryAfter: Date? {
        guard case .httpStatus(_, _, _, let date) = self else { return nil }
        return date
    }

    var advertisesHTTPBasicAuthentication: Bool {
        guard let wwwAuthenticate else { return false }
        let scheme = wwwAuthenticate
            .split(separator: ",", maxSplits: 1, omittingEmptySubsequences: true)
            .first.map(String.init) ?? ""
        return scheme
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix("basic") == true
    }

    var advertisedAuthenticationSchemes: Set<String> {
        guard let wwwAuthenticate else { return [] }
        return Set(wwwAuthenticate
            .split(separator: ",")
            .compactMap { part in
                part.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: " ", maxSplits: 1)
                    .first
                    .map { $0.lowercased() }
            })
    }

    var url: URL {
        switch self {
        case .invalidResponse(let url), .httpStatus(_, let url, _, _):
            return url
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return String(localized: "The podcast server returned an invalid response.")
        case .httpStatus(let code, _, _, _):
            return String(localized: "Podcast server returned HTTP \(code).")
        }
    }
}

struct PodcastAccessResolver: Sendable {
    private let injectedCredentialStore: (any PodcastCredentialStore)?

    init(credentialStore: (any PodcastCredentialStore)? = nil) {
        self.injectedCredentialStore = credentialStore
    }

    /// An explicitly injected store is stable for deterministic restore and
    /// fixture work. The production default is resolved for each operation so
    /// a current-user/keychain-scope change cannot leave a long-lived client
    /// reading the previous user's credentials.
    private var credentialStore: any PodcastCredentialStore {
        injectedCredentialStore ?? PodcastCredentialStoreProvider.current
    }

    func credentialState(for profile: PodcastAccessProfile) -> PodcastCredentialState {
        do {
            return try credentialStore.credential(for: profile) == nil ? .missing : .available
        } catch PodcastCredentialStoreError.unavailable {
            return .storageUnavailable
        } catch PodcastCredentialStoreError.keychain {
            return .storageUnavailable
        } catch {
            return .missing
        }
    }

    func credential(for profile: PodcastAccessProfile) -> PodcastCredential? {
        try? credentialStore.credential(for: profile)
    }

    /// Recovers the profile used by early private-feed releases for an HTTP
    /// Basic subscription whose server later canonicalized the feed path.
    ///
    /// The credential is never copied or exposed: the recovered profile keeps
    /// the legacy Keychain account identifier and uses the current
    /// credential-free URL as its resource boundary. This is deliberately
    /// limited to the same URL with a trailing-slash or HTTP/HTTPS spelling
    /// variation, rather than trying arbitrary hosts or paths.
    func recoverLegacyHTTPBasicProfile(
        for resourceURL: URL,
        providerID: PremiumPodcastProviderID? = nil
    ) -> PodcastAccessProfile? {
        for candidateURL in legacyHTTPBasicIdentityCandidates(for: resourceURL) {
            let candidate = PodcastAccessProfile.make(
                for: candidateURL,
                kind: .httpBasic,
                providerID: providerID
            )
            guard case .httpBasic? = credential(for: candidate) else { continue }
            return PodcastAccessProfile(
                id: candidate.id,
                kind: .httpBasic,
                resourceURL: resourceURL,
                providerID: providerID ?? candidate.providerID
            )
        }
        return nil
    }

    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        try credentialStore.save(credential, for: profile)
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        try credentialStore.removeCredential(for: profile)
    }

    private func legacyHTTPBasicIdentityCandidates(for resourceURL: URL) -> [URL] {
        let safeURL = resourceURL.podcastNonSecretURL
        guard var components = URLComponents(url: safeURL, resolvingAgainstBaseURL: false) else {
            return [safeURL]
        }

        var pathCandidates = [safeURL]
        let path = components.percentEncodedPath
        if path.count > 1 {
            components.percentEncodedPath = path.hasSuffix("/")
                ? String(path.dropLast())
                : path + "/"
            if let pathVariant = components.url {
                pathCandidates.append(pathVariant)
            }
        }

        // A same-host HTTP-to-HTTPS redirect is a normal canonicalization for
        // feeds. The original identifier is still safe to probe because it
        // contains no credential material.
        var candidates = pathCandidates
        for pathCandidate in pathCandidates {
            guard var schemeComponents = URLComponents(
                url: pathCandidate,
                resolvingAgainstBaseURL: false
            ), let scheme = schemeComponents.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                continue
            }
            schemeComponents.scheme = scheme == "http" ? "https" : "http"
            if let schemeVariant = schemeComponents.url {
                candidates.append(schemeVariant)
            }
        }

        var seen = Set<String>()
        return candidates.filter { seen.insert($0.absoluteString).inserted }
    }

    /// Produces a deterministic, side-effect-free bootstrap decision. Callers
    /// can use `.credentialsRequired` to retain the subscription and present a
    /// re-authentication affordance without attempting the protected feed.
    func bootstrapDecision(
        for profile: PodcastAccessProfile?,
        fallbackURL: URL
    ) -> PodcastBootstrapDecision {
        guard let profile, profile.kind != .publicFeed else {
            return .publicFeed(fallbackURL)
        }

        do {
            guard try credentialStore.credential(for: profile) != nil else {
                return .credentialsRequired(
                    profileID: profile.id,
                    feedURL: fallbackURL.podcastNonSecretURL
                )
            }
            guard let resolvedURL = try resolvedURL(for: profile, fallbackURL: fallbackURL) else {
                return .credentialsRequired(
                    profileID: profile.id,
                    feedURL: fallbackURL.podcastNonSecretURL
                )
            }
            return .ready(resolvedURL)
        } catch {
            return .credentialsRequired(profileID: profile.id, feedURL: fallbackURL.podcastNonSecretURL)
        }
    }

    func request(
        for url: URL,
        profile: PodcastAccessProfile? = nil
    ) throws -> URLRequest {
        guard let profile, profile.kind != .publicFeed else {
            return URLRequest(podcastFeedURL: url)
        }

        guard let resourceURL = profile.resourceURL,
              allowsResource(url, for: profile, resourceURL: resourceURL) else {
            throw PodcastAccessError.unauthorizedResource(url)
        }

        guard let credential = try credentialStore.credential(for: profile) else {
            throw PodcastAccessError.credentialMissing(profile.id)
        }

        var authorizedURL = url
        var request = URLRequest(podcastFeedURL: url)
        switch (profile.kind, credential) {
        case (.privateURL, .privateURL(let privateURL)):
            authorizedURL = url.preservingFeedAccessComponents(from: privateURL)
            request = URLRequest(podcastFeedURL: authorizedURL)
        case (.httpBasic, .httpBasic(let username, let password)):
            let value = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(value)", forHTTPHeaderField: "Authorization")
        case (.bearerToken, .bearerToken(let token)):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        default:
            throw PodcastAccessError.credentialKindMismatch
        }

        request.url = authorizedURL
        return request
    }

    private func allowsResource(
        _ url: URL,
        for profile: PodcastAccessProfile,
        resourceURL: URL
    ) -> Bool {
        if url.hasPodcastSameOrigin(as: resourceURL) { return true }
        guard let provider = PremiumPodcastProviderRegistry.descriptor(for: profile.providerID),
              provider.supportsThirdPartyPlayback else { return false }
        return provider.matches(host: url.host)
    }

    func resolvedURL(
        for profile: PodcastAccessProfile,
        fallbackURL: URL
    ) throws -> URL? {
        guard let credential = try credentialStore.credential(for: profile) else {
            return nil
        }

        switch (profile.kind, credential) {
        case (.privateURL, .privateURL(let url)):
            return url
        case (.httpBasic, .httpBasic):
            // Basic credentials belong in the request header. Returning a
            // user-info URL here would make restored feed lookup appear to be
            // a different podcast from the credential-free synced record.
            return fallbackURL
        case (.bearerToken, .bearerToken):
            // Bearer credentials must stay in the request header and cannot be
            // represented by a URL stored in a legacy local model.
            return fallbackURL
        default:
            throw PodcastAccessError.credentialKindMismatch
        }
    }

    func request(
        for url: URL,
        profile: PodcastAccessProfile?,
        redirectingFrom previousURL: URL
    ) throws -> URLRequest {
        guard let profile,
              let resourceURL = profile.resourceURL,
              canForwardCredentials(
                to: url,
                from: previousURL,
                resourceURL: resourceURL
              ) else {
            return URLRequest(podcastFeedURL: url)
        }
        return try request(for: url, profile: profile)
    }

    /// Redirects are a narrower boundary than direct media/resource access.
    /// A provider may explicitly authorize a CDN for a direct request, but a
    /// redirect must never widen the set of hosts that receive credentials.
    /// The only cross-scheme exception is the conventional HTTP-to-HTTPS
    /// upgrade on the same host and effective port.
    private func canForwardCredentials(
        to url: URL,
        from previousURL: URL,
        resourceURL: URL
    ) -> Bool {
        guard sameStrictCredentialOrigin(previousURL, as: resourceURL),
              sameHostAndPort(url, as: resourceURL) else {
            return false
        }

        let targetScheme = url.scheme?.lowercased()
        let resourceScheme = resourceURL.scheme?.lowercased()
        guard let targetScheme, let resourceScheme else { return false }
        return targetScheme == resourceScheme
            || (resourceScheme == "http" && targetScheme == "https")
    }

    private func sameStrictCredentialOrigin(_ lhs: URL, as rhs: URL) -> Bool {
        guard let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              ["http", "https"].contains(lhsScheme),
              ["http", "https"].contains(rhsScheme),
              lhsScheme == rhsScheme else {
            return false
        }
        return sameHostAndPort(lhs, as: rhs)
    }

    private func sameHostAndPort(_ lhs: URL, as rhs: URL) -> Bool {
        guard lhs.host?.lowercased() == rhs.host?.lowercased() else {
            return false
        }
        let effectivePort: (URL) -> Int? = { url in
            if let port = url.port { return port }
            return url.scheme?.lowercased() == "http" ? 80 : 443
        }
        return effectivePort(lhs) == effectivePort(rhs)
    }
}

protocol PodcastHTTPTransport: Sendable {
    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) async throws -> (Data, URLResponse)

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose
    ) async throws -> (Data, URLResponse)

    /// Like `data`, but stops reading the body after `maximumByteCount` bytes,
    /// so a server that ignores a Range header cannot stream a whole episode.
    func boundedData(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose,
        maximumByteCount: Int
    ) async throws -> (Data, URLResponse)
}

extension PodcastHTTPTransport {
    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose
    ) async throws -> (Data, URLResponse) {
        try await data(for: request, profile: profile, resolver: resolver)
    }

    func boundedData(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose,
        maximumByteCount: Int
    ) async throws -> (Data, URLResponse) {
        let (data, response) = try await data(for: request, profile: profile, resolver: resolver, purpose: purpose)
        return (Data(data.prefix(maximumByteCount)), response)
    }
}

enum PodcastURLSessionTransportError: Error, Sendable {
    case missingResponse
}

struct PodcastHTTPNotModified: Error, Sendable {}

enum PodcastRangeRequestError: Error, Sendable, Equatable {
    /// A byte-range response did not contain the requested bytes.
    case rangeNotSatisfied
}

/// Device-local response validators become reusable only after the caller has
/// successfully parsed and committed the feed. The key contains no endpoint
/// or credential text, and a periodic unconditional GET limits damage from
/// publishers that leave stale ETags in place.
actor PodcastHTTPValidatorStore {
    static let shared = PodcastHTTPValidatorStore()

    private struct RefreshActivity: Codable {
        let outcome: String
        let skipReason: String?
    }

    /// Separate from validators: a successful HTTP check is not proof that
    /// episode import committed, and invalidating an ETag must not erase why.
    func recordRefreshOutcome(
        for url: URL,
        profile: PodcastAccessProfile?,
        outcome: String,
        skipReason: String? = nil
    ) {
        guard ["committed", "partial", "unchanged", "skipped", "deferred", "failed"].contains(outcome) else { return }
        // Only value-only reason codes belong here, never server messages or
        // URLs. Keys are already hashed and scoped to the access profile.
        let safeReason = skipReason.flatMap { reason in
            reason.utf8.count <= 80 && reason.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 95
            } ? reason : nil
        }
        let value = RefreshActivity(outcome: outcome, skipReason: safeReason)
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key(for: url, profile: profile) + ".activity")
    }

    func refreshOutcome(for url: URL, profile: PodcastAccessProfile?) -> String? {
        guard let data = UserDefaults.standard.data(forKey: key(for: url, profile: profile) + ".activity"),
              let value = try? JSONDecoder().decode(RefreshActivity.self, from: data) else { return nil }
        let label: String
        switch value.outcome {
        case "committed": label = String(localized: "Feed imported")
        case "partial": label = String(localized: "Import incomplete")
        case "unchanged": label = String(localized: "HTTP check unchanged")
        case "skipped": label = String(localized: "Refresh skipped")
        case "deferred": label = String(localized: "Refresh deferred")
        default: label = String(localized: "Refresh failed")
        }
        guard let reason = value.skipReason else { return label }
        return label + " — " + reason.replacingOccurrences(of: "_", with: " ")
    }

    struct Validator: Codable, Sendable {
        let etag: String?
        let lastModified: String?
        let validatedAt: Date

        var isUsable: Bool { etag != nil || lastModified != nil }
    }

    private enum StagedValidator {
        case valid(Validator)
        case absent
    }
    private var pending: [String: StagedValidator] = [:]
    private let maximumAge: TimeInterval = 6 * 60 * 60

    private func key(for url: URL, profile: PodcastAccessProfile?) -> String {
        let resource = url.podcastNonSecretURL
        var scope = PodcastFeedIdentity.normalizedResourceURLString(resource)
            + "|" + (profile?.id ?? "public")
        if let profile, profile.kind != .publicFeed {
            // A token or account rotation must not reuse an earlier account's
            // 304 even when the profile's non-secret ID remains stable.
            let authorized = try? PodcastAccessResolver().request(for: url, profile: profile)
            let credentialMaterial = [
                authorized?.value(forHTTPHeaderField: "Authorization") ?? "",
                authorized?.url?.query ?? "",
                authorized?.url?.user ?? "",
                authorized?.url?.password ?? ""
            ].joined(separator: "|")
            let credentialDigest = SHA256.hash(data: Data(credentialMaterial.utf8))
            scope += "|" + credentialDigest.map { String(format: "%02x", $0) }.joined()
        }
        let digest = SHA256.hash(data: Data(scope.utf8))
        return "PodcastFeedValidator." + digest.map { String(format: "%02x", $0) }.joined()
    }

    func validated(for url: URL, profile: PodcastAccessProfile?) -> Validator? {
        let storageKey = key(for: url, profile: profile)
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let validator = try? JSONDecoder().decode(Validator.self, from: data),
              validator.isUsable,
              Date().timeIntervalSince(validator.validatedAt) < maximumAge else {
            return nil
        }
        return validator
    }

    func stage(_ response: HTTPURLResponse, for url: URL, profile: PodcastAccessProfile?) {
        let candidate = Validator(
            etag: response.value(forHTTPHeaderField: "ETag"),
            lastModified: response.value(forHTTPHeaderField: "Last-Modified"),
            validatedAt: Date()
        )
        pending[key(for: url, profile: profile)] = candidate.isUsable ? .valid(candidate) : .absent
    }

    func commit(for url: URL, profile: PodcastAccessProfile?) {
        let storageKey = key(for: url, profile: profile)
        guard let staged = pending.removeValue(forKey: storageKey) else { return }
        guard case .valid(let candidate) = staged,
              let data = try? JSONEncoder().encode(candidate) else {
            UserDefaults.standard.removeObject(forKey: storageKey)
            return
        }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    func invalidate(for url: URL, profile: PodcastAccessProfile?) {
        let storageKey = key(for: url, profile: profile)
        pending[storageKey] = nil
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

/// Limits feed requests to two concurrent requests per origin. A 429's
/// Retry-After pauses later requests to that origin without stalling other
/// hosts. Cancellation removes queued work promptly.
actor PodcastHostRequestLimiter {
    static let shared = PodcastHostRequestLimiter()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let maximumPerHost = 2
    private var active: [String: Int] = [:]
    private var waiters: [String: [Waiter]] = [:]
    private var retryAfter: [String: Date] = [:]

    private func key(for url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let port = url.port.map(String.init) ?? ""
        return scheme + "://" + host + ":" + port
    }

    func withPermit<T: Sendable>(
        for url: URL,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let key = key(for: url)
        try await acquire(key)
        do {
            try Task.checkCancellation()
            let value = try await operation()
            release(key)
            return value
        } catch {
            release(key)
            throw error
        }
    }

    func pause(for url: URL, until date: Date?) {
        let key = key(for: url)
        let requested = date ?? Date().addingTimeInterval(2)
        retryAfter[key] = max(retryAfter[key] ?? .distantPast, requested)
    }

    private func waitForCooldown(_ key: String) async throws {
        while let remaining = retryAfter[key]?.timeIntervalSinceNow, remaining > 0 {
            try await Task.sleep(for: .seconds(remaining))
        }
    }

    private func acquire(_ key: String) async throws {
        try Task.checkCancellation()
        try await waitForCooldown(key)
        if active[key, default: 0] < maximumPerHost,
           waiters[key]?.isEmpty != false {
            active[key, default: 0] += 1
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Recheck after installing the cancellation handler; the
                // previous holder may have released during that suspension.
                if active[key, default: 0] < maximumPerHost,
                   waiters[key]?.isEmpty != false {
                    active[key, default: 0] += 1
                    continuation.resume(returning: ())
                } else {
                    waiters[key, default: []].append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(key, id: waiterID) }
        }
        do {
            try Task.checkCancellation()
            try await waitForCooldown(key)
        } catch {
            release(key)
            throw error
        }
    }

    private func cancelWaiter(_ key: String, id: UUID) {
        guard var queued = waiters[key],
              let index = queued.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queued.remove(at: index)
        waiters[key] = queued.isEmpty ? nil : queued
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(_ key: String) {
        if var queued = waiters[key], queued.isEmpty == false {
            let next = queued.removeFirst()
            waiters[key] = queued.isEmpty ? nil : queued
            next.continuation.resume(returning: ())
        } else {
            active[key, default: 1] -= 1
            if active[key] == 0 { active[key] = nil }
        }
    }
}

private final class PodcastURLSessionTaskCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var isCancelled = false

    func install(_ task: URLSessionDataTask) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

/// Uses URLSession's callback API so cancellation and nil callback values are
/// handled explicitly instead of relying on Foundation's async bridge.
func podcastURLSessionData(
    for request: URLRequest,
    using session: URLSession
) async throws -> (Data, URLResponse) {
    let cancellationBox = PodcastURLSessionTaskCancellationBox()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data, let response else {
                    continuation.resume(throwing: PodcastURLSessionTransportError.missingResponse)
                    return
                }
                continuation.resume(returning: (data, response))
            }
            cancellationBox.install(task)
            task.resume()
        }
    } onCancel: {
        cancellationBox.cancel()
    }
}

struct URLSessionPodcastHTTPTransport: PodcastHTTPTransport {
    private let networkTrackingProtectionEnabled: Bool?

    init(networkTrackingProtectionEnabled: Bool? = nil) {
        self.networkTrackingProtectionEnabled = networkTrackingProtectionEnabled
    }

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) async throws -> (Data, URLResponse) {
        try await data(for: request, profile: profile, resolver: resolver, purpose: .feed)
    }

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose
    ) async throws -> (Data, URLResponse) {
        // Use the same redirect policy for public and private feeds. For a
        // same-origin redirect, this preserves access query items such as a
        // personal-feed token when the Location value omits them. The policy
        // never forwards them to another origin.
        let delegate = PodcastRedirectDelegate(
            resolver: resolver,
            profile: profile,
            purpose: purpose,
            networkTrackingProtectionEnabled: networkTrackingProtectionEnabled
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await podcastURLSessionData(for: request, using: session)
    }

    func boundedData(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose,
        maximumByteCount: Int
    ) async throws -> (Data, URLResponse) {
        let delegate = PodcastRedirectDelegate(
            resolver: resolver,
            profile: profile,
            purpose: purpose,
            networkTrackingProtectionEnabled: networkTrackingProtectionEnabled
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        // An error status is classified by the caller; its body isn't needed.
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return (Data(), response)
        }
        var data = Data()
        data.reserveCapacity(min(maximumByteCount, 1024 * 1024))
        for try await byte in bytes {
            data.append(byte)
            if data.count >= maximumByteCount { break }
        }
        return (data, response)
    }
}

final class PodcastHTTPClient: @unchecked Sendable {
    static let shared = PodcastHTTPClient()

    private let injectedResolver: PodcastAccessResolver?
    private let transport: any PodcastHTTPTransport
    private let conditionalFeedURL: URL?
    private let conditionalValidator: PodcastHTTPValidatorStore.Validator?
    private let networkTrackingProtectionEnabled: Bool?

    init(
        resolver: PodcastAccessResolver? = nil,
        transport: any PodcastHTTPTransport = URLSessionPodcastHTTPTransport(),
        conditionalFeedURL: URL? = nil,
        conditionalValidator: PodcastHTTPValidatorStore.Validator? = nil,
        networkTrackingProtectionEnabled: Bool? = nil
    ) {
        self.injectedResolver = resolver
        self.transport = transport
        self.conditionalFeedURL = conditionalFeedURL
        self.conditionalValidator = conditionalValidator
        self.networkTrackingProtectionEnabled = networkTrackingProtectionEnabled
    }

    private var resolver: PodcastAccessResolver {
        injectedResolver ?? PodcastAccessResolver()
    }

    func data(
        for url: URL,
        profile: PodcastAccessProfile? = nil,
        purpose: PodcastNetworkPrivacyPolicy.Purpose = .feed
    ) async throws -> (Data, HTTPURLResponse) {
        let activeResolver = resolver
        let request = conditionalRequest(try activeResolver.request(for: url, profile: profile))
        return try await perform(
            request: request,
            profile: profile,
            resolver: activeResolver,
            purpose: purpose
        )
    }

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile? = nil,
        purpose: PodcastNetworkPrivacyPolicy.Purpose = .feed
    ) async throws -> (Data, HTTPURLResponse) {
        let activeResolver = resolver
        let authorizedRequest = conditionalRequest(try requestUsingCurrentCredential(
            for: request,
            profile: profile,
            resolver: activeResolver
        ))
        return try await perform(
            request: authorizedRequest,
            profile: profile,
            resolver: activeResolver,
            purpose: purpose
        )
    }

    /// Returns exactly the bytes of `range` from a media resource, reading at
    /// most `range.upperBound` bytes even when the server answers 200 with the
    /// whole file. Throws `PodcastRangeRequestError.rangeNotSatisfied` when neither a
    /// matching 206 nor a 200 from byte 0 arrives.
    func rangeData(
        for url: URL,
        range: Range<Int>,
        profile: PodcastAccessProfile?,
        purpose: PodcastNetworkPrivacyPolicy.Purpose = .chapter
    ) async throws -> (Data, HTTPURLResponse) {
        let activeResolver = resolver
        var request = try activeResolver.request(for: url, profile: profile)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await perform(
            request: request,
            profile: profile,
            resolver: activeResolver,
            purpose: purpose,
            maximumByteCount: range.upperBound
        )
        return (try Self.slice(data, of: range, from: response), response)
    }

    static func slice(_ data: Data, of range: Range<Int>, from response: HTTPURLResponse) throws -> Data {
        switch response.statusCode {
        case 206:
            if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
               let start = contentRange.split(separator: " ").last?.split(separator: "-").first.flatMap({ Int($0) }),
               start != range.lowerBound {
                throw PodcastRangeRequestError.rangeNotSatisfied
            }
            return Data(data.prefix(range.count))
        case 200:
            // The server ignored Range and started at byte 0.
            guard data.count > range.lowerBound else { return Data() }
            return Data(data.dropFirst(range.lowerBound).prefix(range.count))
        default:
            throw PodcastRangeRequestError.rangeNotSatisfied
        }
    }

    private func requestUsingCurrentCredential(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) throws -> URLRequest {
        guard let profile, let url = request.url else { return request }
        let freshRequest = try resolver.request(for: url, profile: profile)
        var result = request
        result.url = freshRequest.url

        // Preserve caller-owned method/cache/timeout and non-auth headers, but
        // never preserve a stale Authorization header across token rotation
        // or a current-user scope change.
        if let fields = result.allHTTPHeaderFields {
            for field in fields.keys {
                if field.caseInsensitiveCompare("Authorization") == .orderedSame {
                    result.setValue(nil, forHTTPHeaderField: field)
                }
            }
        }
        if let authorization = freshRequest.value(forHTTPHeaderField: "Authorization") {
            result.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return result
    }

    private func conditionalRequest(_ request: URLRequest) -> URLRequest {
        guard request.httpMethod?.uppercased() == "GET",
              let requestedURL = request.url,
              let conditionalFeedURL,
              requestedURL.podcastNonSecretURL == conditionalFeedURL.podcastNonSecretURL,
              let conditionalValidator else { return request }
        var result = request
        if let etag = conditionalValidator.etag {
            result.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = conditionalValidator.lastModified {
            result.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return result
    }

    private func perform(
        request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver,
        purpose: PodcastNetworkPrivacyPolicy.Purpose,
        maximumByteCount: Int? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let preparedRequest = try PodcastNetworkPrivacyPolicy.prepare(
            request,
            purpose: purpose,
            enabled: networkTrackingProtectionEnabled ?? PodcastNetworkPrivacyPolicy.isEnabled
        )
        let requestedURL = preparedRequest.url ?? URL(string: "about:blank")!
        let (data, response) = try await PodcastHostRequestLimiter.shared.withPermit(for: requestedURL) {
            let result: (Data, URLResponse)
            if let maximumByteCount {
                result = try await self.transport.boundedData(
                    for: preparedRequest,
                    profile: profile,
                    resolver: resolver,
                    purpose: purpose,
                    maximumByteCount: maximumByteCount
                )
            } else {
                result = try await self.transport.data(
                    for: preparedRequest,
                    profile: profile,
                    resolver: resolver,
                    purpose: purpose
                )
            }
            if let http = result.1 as? HTTPURLResponse, http.statusCode == 429 {
                await PodcastHostRequestLimiter.shared.pause(
                    for: requestedURL,
                    until: Self.retryDate(from: http.value(forHTTPHeaderField: "Retry-After"))
                )
            }
            return result
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PodcastHTTPError.invalidResponse(response.url ?? requestedURL)
        }
        if httpResponse.statusCode == 304 {
            if request.value(forHTTPHeaderField: "If-None-Match") != nil
                || request.value(forHTTPHeaderField: "If-Modified-Since") != nil {
                throw PodcastHTTPNotModified()
            }
            throw PodcastHTTPError.httpStatus(code: 304, url: requestedURL, wwwAuthenticate: nil)
        }
        guard (200..<400).contains(httpResponse.statusCode) else {
            let retryAfter = Self.retryDate(from: httpResponse.value(forHTTPHeaderField: "Retry-After"))
            throw PodcastHTTPError.httpStatus(
                code: httpResponse.statusCode,
                url: httpResponse.url ?? requestedURL,
                wwwAuthenticate: httpResponse.value(forHTTPHeaderField: "WWW-Authenticate"),
                retryAfter: retryAfter
            )
        }
        if preparedRequest.httpMethod?.uppercased() == "GET" && httpResponse.statusCode == 200,
           maximumByteCount == nil {
            await PodcastHTTPValidatorStore.shared.stage(httpResponse, for: requestedURL, profile: profile)
        }
        return (data, httpResponse)
    }

    private static func retryDate(from header: String?) -> Date? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              header.isEmpty == false else { return nil }
        if let seconds = TimeInterval(header), seconds >= 0 {
            return Date().addingTimeInterval(seconds)
        }
        return Date.dateFromRFC1123(dateString: header)
    }
}

private final class PodcastRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let resolver: PodcastAccessResolver
    private let profile: PodcastAccessProfile?
    private let purpose: PodcastNetworkPrivacyPolicy.Purpose
    private let networkTrackingProtectionEnabled: Bool?

    init(
        resolver: PodcastAccessResolver,
        profile: PodcastAccessProfile?,
        purpose: PodcastNetworkPrivacyPolicy.Purpose,
        networkTrackingProtectionEnabled: Bool? = nil
    ) {
        self.resolver = resolver
        self.profile = profile
        self.purpose = purpose
        self.networkTrackingProtectionEnabled = networkTrackingProtectionEnabled
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url else {
            completionHandler(nil)
            return
        }

        let previousURL = task.currentRequest?.url ?? response.url ?? url
        do {
            if let profile {
                var redirected = try resolver.request(
                        for: url,
                        profile: profile,
                        redirectingFrom: previousURL
                    )
                if let redirectedURL = redirected.url {
                    guard let protectedURL = try? PodcastNetworkPrivacyPolicy.wireURL(
                        for: redirectedURL,
                        purpose: purpose,
                        enabled: networkTrackingProtectionEnabled ?? PodcastNetworkPrivacyPolicy.isEnabled
                    ) else {
                        completionHandler(nil)
                        return
                    }
                    redirected.url = protectedURL
                }
                redirected.setValue(nil, forHTTPHeaderField: "Referer")
                // The rebuilt request carries only credentials; keep the
                // caller's byte range so a redirect doesn't fetch the whole file.
                if let range = request.value(forHTTPHeaderField: "Range") {
                    redirected.setValue(range, forHTTPHeaderField: "Range")
                }
                if redirected.value(forHTTPHeaderField: "User-Agent") == nil {
                    redirected.setValue("UpNext/1.0", forHTTPHeaderField: "User-Agent")
                }
                completionHandler(redirected)
            } else {
                let redirectedURL = url.preservingFeedAccessComponents(from: previousURL)
                guard let wireURL = try? PodcastNetworkPrivacyPolicy.wireURL(
                    for: redirectedURL,
                    purpose: purpose,
                    enabled: networkTrackingProtectionEnabled ?? PodcastNetworkPrivacyPolicy.isEnabled
                ) else {
                    completionHandler(nil)
                    return
                }
                var redirectedRequest = request
                redirectedRequest.url = wireURL
                redirectedRequest.setValue(nil, forHTTPHeaderField: "Referer")
                if redirectedRequest.value(forHTTPHeaderField: "User-Agent") == nil {
                    redirectedRequest.setValue("UpNext/1.0", forHTTPHeaderField: "User-Agent")
                }
                if previousURL.host?.lowercased() != url.host?.lowercased() {
                    redirectedRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                    redirectedRequest.setValue(nil, forHTTPHeaderField: "Cookie")
                }
                completionHandler(redirectedRequest)
            }
        } catch {
            // A redirect outside the authorized origin is followed without
            // credentials by the resolver's redirecting overload. If the
            // request cannot be reconstructed, stop rather than leaking the
            // original request's headers.
            completionHandler(nil)
        }
    }
}

extension URL {
    var isLikelyPrivatePodcastURL: Bool {
        if user != nil || password != nil { return true }
        let secretParameterNames: Set<String> = [
            "access_token", "access-token", "api_key", "api-key", "apikey",
            "auth", "auth_token", "auth-token", "credential", "feed_token",
            "freebie", "key", "password", "private", "rss_token", "secret",
            "token"
        ]
        return URLComponents(url: self, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            secretParameterNames.contains($0.name.lowercased())
        } == true
    }

    var podcastNonSecretURL: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return self
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.url ?? self
    }

    /// Durable RFC 5005 retries need their page cursor, while the retry file
    /// must not persist private-feed credentials from the source URL.
    var podcastNonSecretContinuationURL: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return podcastNonSecretURL
        }
        let paginationNames: Set<String> = [
            "page", "paged", "page_number", "pagenumber", "pageindex",
            "offset", "start", "cursor", "after", "before", "batch", "p"
        ]
        components.user = nil
        components.password = nil
        components.fragment = nil
        components.queryItems = components.queryItems?.filter {
            paginationNames.contains($0.name.lowercased())
        }
        return components.url ?? podcastNonSecretURL
    }

    var redactedPodcastURLString: String {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return "<invalid-url>"
        }

        let hasSensitiveComponents = user != nil
            || password != nil
            || URLComponents(url: self, resolvingAgainstBaseURL: false)?.queryItems?.isEmpty == false
        components.user = components.user.map { _ in "<redacted>" }
        components.password = components.password.map { _ in "<redacted>" }
        if let queryItems = components.queryItems, queryItems.isEmpty == false {
            components.queryItems = queryItems.map { URLQueryItem(name: $0.name, value: "<redacted>") }
        }
        if hasSensitiveComponents, components.path.isEmpty == false {
            components.path = "/<redacted-path>"
        }
        return components.string ?? "<invalid-url>"
    }

    func hasPodcastSameOrigin(as other: URL) -> Bool {
        guard scheme?.lowercased() == other.scheme?.lowercased(),
              host?.lowercased() == other.host?.lowercased() else {
            return false
        }
        func effectivePort(_ url: URL) -> Int? {
            if let port = url.port { return port }
            return url.scheme?.lowercased() == "http" ? 80 : 443
        }
        return effectivePort(self) == effectivePort(other)
    }
}

/// The in-memory access context for a feed whose credential has not been
/// committed yet (discovery, preview, reload, pagination and subscription
/// validation). The credential lives only in a private in-memory store, and
/// the profile has the same identity as the profile that is later committed
/// to the production credential store, so validation and the durable
/// subscription authenticate identically.
struct PodcastTransientAccess: Sendable {
    let credential: PodcastCredential
    let profile: PodcastAccessProfile
    /// Credential-free request URL. Ordinary query parameters are kept for
    /// header credentials; a private-URL credential supplies its own query.
    let requestURL: URL
    let client: PodcastHTTPClient

    init(
        url: URL,
        credential: PodcastCredential,
        transport: any PodcastHTTPTransport = URLSessionPodcastHTTPTransport()
    ) {
        let kind = credential.accessKind
        let requestURL = Self.requestURL(for: url, kind: kind)
        let profile = PodcastAccessProfile.make(for: requestURL, kind: kind)
        let store = InMemoryPodcastCredentialStore()
        // The in-memory store cannot fail.
        try? store.save(credential, for: profile)
        self.credential = credential
        self.profile = profile
        self.requestURL = requestURL
        self.client = PodcastHTTPClient(
            resolver: PodcastAccessResolver(credentialStore: store),
            transport: transport
        )
    }

    /// Extracts URL user-info as a typed, percent-decoded HTTP Basic
    /// credential and returns the URL without it. Returns nil when the URL
    /// carries no user-info.
    static func embeddedBasicCredential(in url: URL) -> (url: URL, credential: PodcastCredential)? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user != nil || components.password != nil else {
            return nil
        }
        // URLComponents.user/password are already percent-decoded once.
        let credential = PodcastCredential.httpBasic(
            username: components.user ?? "",
            password: components.password ?? ""
        )
        components.user = nil
        components.password = nil
        return (components.url ?? url.podcastNonSecretURL, credential)
    }

    /// Header credentials must not change ordinary feed query parameters (for
    /// example `?format=rss`). A tokenized private URL is different: its query
    /// is the credential and is supplied by the private-URL credential itself.
    static func requestURL(for url: URL, kind: PodcastAccessKind) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return kind == .privateURL ? url.podcastNonSecretURL : url
        }

        components.user = nil
        components.password = nil
        components.fragment = nil
        if kind == .privateURL {
            components.query = nil
        }
        return components.url ?? url
    }
}

extension PodcastCredential {
    var accessKind: PodcastAccessKind {
        switch self {
        case .privateURL: .privateURL
        case .httpBasic: .httpBasic
        case .bearerToken: .bearerToken
        }
    }
}
