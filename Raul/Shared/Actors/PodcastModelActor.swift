//
//  PodcastModelActor.swift
//  Raul
//
//  Created by Holger Krupp on 04.04.25.
//

import SwiftData
import Foundation
import CryptoKit
import os
import OSLog
import mp3ChapterReader

extension Notification.Name {
    static let podcastFeedImportDidCommit = Notification.Name("podcastFeedImportDidCommit")
}

/// Describes the freshness check independently from whether the caller needs
/// an authoritative feed body. A due release still probes the server but does
/// not trust an unchanged HEAD response to suppress its GET.
struct PodcastRefreshRequestPolicy: Sendable, Equatable {
    let performHEAD: Bool
    let forceGETRegardlessOfHEAD: Bool

    func shouldGET(
        afterHEADResult feedWasUpdated: Bool?,
        hasTimeSensitiveLiveItem: Bool = false
    ) -> Bool {
        forceGETRegardlessOfHEAD || hasTimeSensitiveLiveItem || feedWasUpdated != false
    }

    /// A cached "unchanged" answer would leave the episodes the fill is after out.
    static let forceFullFetch = PodcastRefreshRequestPolicy(
        performHEAD: false,
        forceGETRegardlessOfHEAD: true
    )

    static let regular = PodcastRefreshRequestPolicy(
        performHEAD: true,
        forceGETRegardlessOfHEAD: false
    )
    static let manualBulk = PodcastRefreshRequestPolicy(
        performHEAD: true,
        forceGETRegardlessOfHEAD: false
    )
    static let manualSingle = PodcastRefreshRequestPolicy(
        performHEAD: false,
        forceGETRegardlessOfHEAD: true
    )
    static let dueRelease = PodcastRefreshRequestPolicy(
        performHEAD: true,
        forceGETRegardlessOfHEAD: true
    )
    static let validatedImport = PodcastRefreshRequestPolicy(
        performHEAD: false,
        forceGETRegardlessOfHEAD: true
    )
}

/// A protected subscription can report authorization failure without sending
/// an HTTP authentication challenge. Keep that state recoverable without
/// turning an ordinary public-feed 403 into a credential prompt.
enum PodcastRefreshFailureClassifier {
    static func isAuthenticationFailure(
        statusCode: Int?,
        explicitAuthenticationFailure: Bool,
        accessKindRawValue: String?
    ) -> Bool {
        if explicitAuthenticationFailure {
            return true
        }
        guard statusCode == 401 || statusCode == 403,
              let accessKind = accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)) else {
            return false
        }
        return accessKind != .publicFeed
    }
}

enum PodcastFeedSwitchError: LocalizedError {
    case feedAlreadyExists

    var errorDescription: String? {
        switch self {
        case .feedAlreadyExists:
            return "Another podcast already uses this feed URL."
        }
    }
}

enum PodcastFeedEndpointRecoveryError: LocalizedError {
    case identityCouldNotBeVerified
    case feedCouldNotBeValidated

    var errorDescription: String? {
        switch self {
        case .identityCouldNotBeVerified:
            return "The recovered feed could not be verified as this podcast."
        case .feedCouldNotBeValidated:
            return "The replacement feed could not be validated."
        }
    }
}

enum PodcastFeedEndpointIdentity {
    static func matchesExistingPodcast(
        _ parsedFeed: [String: Any],
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers
    ) -> Bool {
        guard knownEpisodeIdentifiers.isEmpty == false,
              let episodes = parsedFeed["episodes"] as? [[String: Any]] else {
            return false
        }

        var matchingURLs = Set<String>()
        for episode in episodes {
            // Website RSS can reuse the same post GUIDs as the podcast feed.
            // Only episodes that the importer can actually play and retain
            // provide evidence for an endpoint replacement.
            guard let draft = PodcastEpisodeDraft(episodeData: episode) else { continue }
            if let guid = draft.guid,
               knownEpisodeIdentifiers.guids.contains(guid) {
                return true
            }
            let enclosureURL = draft.episodeURL.absoluteString
            if knownEpisodeIdentifiers.urls.contains(enclosureURL) {
                matchingURLs.insert(enclosureURL)
            }
            for key in ["url", "link"] {
                if let value = episode[key] as? String,
                   knownEpisodeIdentifiers.urls.contains(value) {
                    matchingURLs.insert(value)
                }
            }
        }
        return matchingURLs.count >= 2
    }
}

/// A deliberately small, value-only result suitable for presenting a feed
/// repair preview. The parsed XML remains inside `PodcastModelActor`; it is
/// never used as a reason to mutate a subscription before validation finishes.
struct PodcastFeedReplacementPreview: Sendable {
    let resolvedURL: URL
    let title: String
    let episodeCount: Int
    let matchesExistingEpisodes: Bool
}

struct PodcastBulkRefreshError: LocalizedError {
    let failedCount: Int
    let totalCount: Int

    var errorDescription: String? {
        "\(failedCount) of \(totalCount) podcast feeds could not be refreshed."
    }
}

enum PodcastRefreshOutcome: String, Sendable {
    case committed, partial, unchanged, skipped, deferred, failed
}

struct PodcastUpdateSummary: Sendable {
    let didUpdateFeed: Bool
    let newEpisodeCount: Int
    let isPartial: Bool
    let outcome: PodcastRefreshOutcome
    let skipReason: String?
    /// Set when a protected feed was not requested because its credential is
    /// missing, unreadable or awaiting sign-in. Callers present a repair
    /// action instead of reporting an ordinary "not updated" result.
    let credentialState: PodcastCredentialState?

    init(didUpdateFeed: Bool, newEpisodeCount: Int, isPartial: Bool = false,
         outcome: PodcastRefreshOutcome? = nil, skipReason: String? = nil,
         credentialState: PodcastCredentialState? = nil) {
        self.didUpdateFeed = didUpdateFeed
        self.newEpisodeCount = newEpisodeCount
        self.isPartial = isPartial
        self.outcome = outcome ?? (isPartial ? .partial : didUpdateFeed ? .committed : .skipped)
        self.skipReason = skipReason
        self.credentialState = credentialState
    }

    var requiresCredentialRepair: Bool {
        credentialState.map { $0 != .available && $0 != .unsupported } ?? false
    }

    static let credentialsUnavailableSkipReason = "credentials_unavailable"
    static let authenticationBackoffSkipReason = "authentication_backoff"

    static func credentialRepairRequired(_ state: PodcastCredentialState, skipReason: String) -> PodcastUpdateSummary {
        PodcastUpdateSummary(
            didUpdateFeed: false,
            newEpisodeCount: 0,
            outcome: .skipped,
            skipReason: skipReason,
            credentialState: state
        )
    }
}

/// Value-only work collected while a feed graph is being committed. URLs are
/// resolved again by `EpisodeActor` after the feed writer has been released.
struct PodcastEpisodeImportResult: Sendable {
    var newEpisodeCount = 0
    var postCreationEpisodeURLs: [URL] = []
    /// New episodes without a feed duration. Reading the remote MP3 is a
    /// network request per episode, so it runs after the feed writer is
    /// released instead of inside the serialized import loop.
    var missingDurationEpisodes: [PersistentIdentifier] = []
    var feedDataChanged = false
    var newestImportedPublishDate: Date?
    /// New episodes this import left in the Inbox.
    var inboxEpisodeCount = 0

    /// A catch-up refresh or a rebuilt library can find weeks of episodes at
    /// once. Only the newest ones per show and refresh are treated as new.
    static let inboxLimitPerRefresh = 3
}

enum PodcastEpisodeImportClassification: Sendable, Equatable {
    case newlyPublished
    case backCatalog

    static func classify(
        publishDate: Date?,
        subscriptionDate: Date?
    ) -> PodcastEpisodeImportClassification {
        // Discovery time is not a release date. Without both dates we cannot
        // establish that an episode was released after the subscription.
        guard let publishDate, let subscriptionDate else { return .backCatalog }
        return publishDate > subscriptionDate ? .newlyPublished : .backCatalog
    }
}

enum PodcastSubscriptionMutationError: LocalizedError {
    case missingPodcast
    case authoritativeStoreUnavailable
    case legacyProjectionFailed(Error)
    case supersededByNewerState

    var errorDescription: String? {
        switch self {
        case .missingPodcast:
            return "This podcast no longer has a usable feed and cannot change subscription state."
        case .authoritativeStoreUnavailable:
            return "Subscription storage is temporarily unavailable. Please try again."
        case .legacyProjectionFailed:
            return "The subscription was not fully applied to the library. Please try again."
        case .supersededByNewerState:
            return "A newer subscription change was received. Refresh the podcast state and try again."
        }
    }
}

/// Values captured before any refresh network await. The model objects used
/// to build this snapshot remain in the lexical snapshot scope; the prepare
/// and commit stages use fresh identities instead of carrying live models.
private struct PodcastRefreshSnapshot: Sendable {
    let feedURL: URL
    let podcastID: PersistentIdentifier
    let metadataID: PersistentIdentifier?
    let accessProfile: PodcastAccessProfile?
    let hadSuccessfulImport: Bool
    let title: String
    let hasTimeSensitiveLiveItem: Bool
}

private struct PodcastHEADSnapshot: Sendable {
    let feedURL: URL
    let podcastID: PersistentIdentifier
    let metadataID: PersistentIdentifier
    let lastRefresh: Date?
    let accessProfile: PodcastAccessProfile?
}

typealias PodcastRefreshFeedResultHandler = @Sendable (
    _ title: String,
    _ feed: URL,
    _ didUpdate: Bool,
    _ newEpisodeCount: Int,
    _ errorMessage: String?
) async -> Void

/// Value-only per-feed timing from Manual Refresh All, used by fixture
/// measurements to compare the same feeds at early and late schedule positions.
struct PodcastRefreshFeedTiming: Sendable {
    let feed: URL
    let scheduledOrdinal: Int
    let completedOrdinal: Int
    let durationMilliseconds: Int64
    let succeeded: Bool
    let didUpdate: Bool
}

typealias PodcastRefreshFeedTimingHandler = @Sendable (PodcastRefreshFeedTiming) async -> Void

@ModelActor
actor PodcastModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PodcastModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    private let maximumTrustedHeaderSkipInterval: TimeInterval = 60 * 60 * 6
    private let authenticationRetryInterval: TimeInterval = 6 * 60 * 60
    private static let refreshLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: "PodcastRefresh"
    )
    private static let refreshSignpostLog = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: .pointsOfInterest
    )
    /// Foreground Refresh All overlaps feed network and parse work while the
    /// commit coordinator serializes SwiftData writes. The device-local key
    /// remains a rollback control for slower or memory-constrained devices.
    static var maximumConcurrentRefreshes: Int {
        let configured = UserDefaults.standard.integer(forKey: "PodcastRefreshNetworkConcurrency")
        return configured == 0 ? 4 : min(max(configured, 1), 4)
    }

    private static func logRefresh(_ message: String) {
        refreshLogger.info("\(message, privacy: .public)")
        Task { @MainActor in
            AppDiagnostics.log("[PodcastRefresh] \(message)")
        }
    }

    private static func feedCorrelationID(_ feedURL: URL) -> String {
        var components = URLComponents(url: feedURL, resolvingAgainstBaseURL: false)
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        let identity = components?.string ?? feedURL.host ?? "unknown-feed"
        return SHA256.hash(data: Data(identity.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func feedFailureStatusCode(from error: Error) -> Int? {
        if case PodcastParserError.couldNotLoad(_, let statusCode, _) = error { return statusCode }
        if case PodcastFeedResolverError.httpStatus(_, let statusCode, _) = error { return statusCode }
        if case PodcastFeedResolverError.authenticationRequired = error { return 401 }
        if case PodcastFeedResolverError.bearerAuthenticationRequired = error { return 401 }
        return nil
    }

    private static func retryAfter(from error: Error) -> Date? {
        if case PodcastParserError.couldNotLoad(_, _, let date) = error { return date }
        if case PodcastFeedResolverError.httpStatus(_, _, let date) = error { return date }
        return nil
    }

    private static func safeFeedFailureDescription(_ error: Error) -> String {
        if case PodcastParserError.notAPodcastFeed = error {
            return "The response is not a podcast feed."
        }
        if case PodcastParserError.xmlParserError(_, let line, let column) = error {
            return "The feed XML could not be parsed at line \(line), column \(column)."
        }
        if let statusCode = feedFailureStatusCode(from: error), statusCode != 0 {
            if statusCode == 401 || statusCode == 403 {
                return "Authentication is required (HTTP \(statusCode))."
            }
            return "The feed server returned HTTP \(statusCode)."
        }
        if let resolverError = error as? PodcastFeedResolverError {
            return resolverError.localizedDescription
        }
        if let recoveryError = error as? PodcastFeedEndpointRecoveryError {
            return recoveryError.localizedDescription
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "The feed request timed out."
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost:
                return "The feed server could not be reached."
            default: break
            }
        }
        return "The feed could not be refreshed."
    }

    private func accessProfile(
        for metadata: PodcastMetaData?,
        feedURL: URL?
    ) -> PodcastAccessProfile? {
        guard let feedURL else { return nil }
        let providerID = metadata?.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        let resolver = PodcastAccessResolver()

        if let metadata,
           let rawKind = metadata.accessKindRawValue,
           let kind = PodcastAccessKind(rawValue: rawKind) {
            guard kind != .publicFeed else {
                return metadata.accessProfileID.map {
                    PodcastAccessProfile(id: $0, kind: kind, resourceURL: feedURL, providerID: providerID)
                }
            }

            let stored = metadata.accessProfileID.map {
                PodcastAccessProfile(id: $0, kind: kind, resourceURL: feedURL, providerID: providerID)
            }
            // A readable (or temporarily unreadable) entry under the stored
            // identifier stays authoritative; never replace a valid profile.
            if let stored, resolver.credentialState(for: stored) != .missing {
                return stored
            }

            // The metadata says the feed is protected but the identifier is
            // absent or no longer locates a Keychain entry. Try the
            // deterministic identifier for the current credential-free
            // endpoint, then the bounded legacy Basic identifiers.
            let deterministic = PodcastAccessProfile.make(for: feedURL, kind: kind, providerID: providerID)
            if deterministic.id != stored?.id,
               resolver.credentialState(for: deterministic) == .available {
                applyAccessProfile(deterministic, to: metadata)
                return deterministic
            }
            if kind == .httpBasic,
               let recovered = resolver.recoverLegacyHTTPBasicProfile(
                   for: feedURL,
                   providerID: providerID
               ) {
                applyAccessProfile(recovered, to: metadata)
                return recovered
            }
            // Still return a protected profile: the refresh gate must report
            // the missing credential instead of sending an unauthenticated
            // request whose response could be a restricted catalogue.
            return stored ?? deterministic
        }

        // A metadata row can be absent on pre-private-feed installations.
        // Probe only deterministic, local legacy identifiers; this lets the
        // Keychain credential restore the profile without treating ordinary
        // 401/403 responses as an authentication challenge.
        guard let recovered = resolver.recoverLegacyHTTPBasicProfile(
            for: feedURL,
            providerID: providerID
        ) else {
            return nil
        }
        if let metadata {
            applyAccessProfile(recovered, to: metadata)
        }
        return recovered
    }

    /// Single credential gate for every feed request path (manual, bulk,
    /// predicted, background, retry and bootstrap). Returns `nil` when the
    /// request may proceed, otherwise records the actionable state and returns
    /// it. A protected profile is never downgraded to an unauthenticated fetch.
    private func blockedCredentialState(
        for profile: PodcastAccessProfile?,
        metadataID: PersistentIdentifier?
    ) -> PodcastCredentialState? {
        guard let profile, profile.kind != .publicFeed else { return nil }
        let state = PodcastAccessResolver().credentialState(for: profile)
        guard state != .available else { return nil }
        CrashBreadcrumbs.shared.record(
            "podcast_refresh_credential_blocked",
            details: "kind=\(profile.kind.rawValue),store=\(state == .storageUnavailable ? "unavailable" : "miss")"
        )
        if let metadataID,
           let metadata: PodcastMetaData = modelContext.existingModel(for: metadataID) {
            metadata.credentialState = state
            metadata.authenticationRetryAfter = nil
            metadata.lastFeedFailureStatusCode = nil
            metadata.lastFeedFailureMessage = Self.credentialFailureMessage(for: state)
        }
        modelContext.saveIfNeeded()
        return state
    }

    static func credentialFailureMessage(for state: PodcastCredentialState) -> String {
        switch state {
        case .storageUnavailable:
            return String(localized: "Your podcast credentials could not be accessed on this device. Unlock the device and try again.")
        case .needsLogin, .expired, .revoked:
            return String(localized: "The podcast server rejected the saved credentials. Sign in again to receive new episodes.")
        case .missing, .available, .unsupported:
            return String(localized: "The credentials for this podcast are missing on this device. Enter them again to receive new episodes.")
        }
    }

    private func applyAccessProfile(
        _ profile: PodcastAccessProfile,
        to metadata: PodcastMetaData
    ) {
        metadata.accessProfileID = profile.id
        metadata.accessKindRawValue = profile.kind.rawValue
        metadata.accessProviderID = profile.providerID?.rawValue
        metadata.credentialState = .available
        metadata.authenticationRetryAfter = nil
        if let feedURL = profile.resourceURL {
            Task {
                do {
                    _ = try await PodcastSubscriptionPersistence.upsertAccessProfile(
                        for: feedURL,
                        profile: profile
                    )
                } catch {
                    CrashBreadcrumbs.shared.record(
                        "podcast_access_profile_sync_deferred",
                        details: "result=deferred"
                    )
                }
            }
        }
    }

    private func configureAccessMetadata(for feedURL: URL, metadata: PodcastMetaData?) {
        guard let metadata, feedURL.isLikelyPrivatePodcastURL else { return }
        let kind: PodcastAccessKind = feedURL.user != nil || feedURL.password != nil
            ? .httpBasic
            : .privateURL
        // Endpoint reconciliation and legacy migration must not replace a
        // profile that already locates a usable credential.
        if let existingKind = metadata.accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)),
           existingKind != .publicFeed,
           let existingID = metadata.accessProfileID,
           PodcastAccessResolver().credentialState(
               for: PodcastAccessProfile(id: existingID, kind: existingKind, resourceURL: feedURL.podcastNonSecretURL)
           ) == .available {
            return
        }
        let profile = PodcastAccessProfile.make(for: feedURL, kind: kind)
        let credential: PodcastCredential
        if kind == .httpBasic {
            let basic = feedURL.podcastBasicCredential
            credential = .httpBasic(username: basic.username, password: basic.password)
        } else {
            credential = .privateURL(feedURL)
        }
        metadata.accessProfileID = profile.id
        metadata.accessKindRawValue = profile.kind.rawValue
        metadata.accessProviderID = profile.providerID?.rawValue
        do {
            try PodcastCredentialStoreProvider.current.save(credential, for: profile)
            metadata.credentialState = .available
        } catch {
            // Keep the protected profile so refresh reports a repair state
            // instead of fetching without credentials.
            metadata.credentialState = .storageUnavailable
            CrashBreadcrumbs.shared.record(
                "podcast_access_credential_save_failed",
                details: "kind=\(kind.rawValue)"
            )
        }
    }

    private func recordFeedRefreshSuccess(metadataID: PersistentIdentifier) {
        guard let metadata: PodcastMetaData = modelContext.existingModel(for: metadataID) else { return }
        guard metadata.consecutiveFeedFailureCount != 0
            || metadata.firstConsecutiveFeedFailureDate != nil
            || metadata.lastFeedFailureDate != nil
            || metadata.lastFeedFailureStatusCode != nil
            || metadata.lastFeedFailureMessage != nil
            || metadata.credentialState != .available
            || metadata.authenticationRetryAfter != nil else { return }
        metadata.consecutiveFeedFailureCount = 0
        metadata.firstConsecutiveFeedFailureDate = nil
        metadata.lastFeedFailureDate = nil
        metadata.lastFeedFailureStatusCode = nil
        metadata.lastFeedFailureMessage = nil
        metadata.credentialState = .available
        metadata.authenticationRetryAfter = nil
    }

    private func recordFeedRefreshFailure(
        metadataID: PersistentIdentifier,
        error: Error
    ) {
        guard let metadata: PodcastMetaData = modelContext.existingModel(for: metadataID) else { return }
        let now = Date()
        let statusCode = Self.feedFailureStatusCode(from: error)
        let explicitAuthenticationFailure = (error as? PodcastFeedResolverError).map { resolverError in
            if case .authenticationRequired = resolverError { return true }
            if case .bearerAuthenticationRequired = resolverError { return true }
            return false
        } ?? false
        if PodcastRefreshFailureClassifier.isAuthenticationFailure(
            statusCode: statusCode,
            explicitAuthenticationFailure: explicitAuthenticationFailure,
            accessKindRawValue: metadata.accessKindRawValue
        ) {
            metadata.credentialState = .needsLogin
            if let resolverError = error as? PodcastFeedResolverError {
                switch resolverError {
                case .authenticationRequired:
                    metadata.accessKindRawValue = PodcastAccessKind.httpBasic.rawValue
                case .bearerAuthenticationRequired:
                    metadata.accessKindRawValue = PodcastAccessKind.bearerToken.rawValue
                default:
                    break
                }
            }
            metadata.authenticationRetryAfter = now.addingTimeInterval(authenticationRetryInterval)
            metadata.lastFeedFailureDate = now
            metadata.lastFeedFailureStatusCode = statusCode
            metadata.lastFeedFailureMessage = error.localizedDescription
            // Authentication failures are recoverable and must not feed the
            // abandoned/cancelled heuristics or trigger a retry storm.
            metadata.consecutiveFeedFailureCount = 0
            metadata.firstConsecutiveFeedFailureDate = nil
            return
        }
        if metadata.consecutiveFeedFailureCount == 0 {
            metadata.firstConsecutiveFeedFailureDate = now
        }
        metadata.consecutiveFeedFailureCount += 1
        metadata.lastFeedFailureDate = now
        metadata.lastFeedFailureStatusCode = statusCode
        metadata.lastFeedFailureMessage = error.localizedDescription
    }

    private func checkRefreshDeadline(_ deadline: Date?) throws {
        try Task.checkCancellation()
        if let deadline, Date() >= deadline {
            throw CancellationError()
        }
    }

    private func knownEpisodeIdentifiers(for podcast: Podcast) -> KnownPodcastEpisodeIdentifiers {
        var identifiers = KnownPodcastEpisodeIdentifiers()

        for episode in podcast.episodes ?? [] {
            if let guid = episode.guid, guid.isEmpty == false {
                identifiers.guids.insert(guid)
            }
            if let url = episode.url?.absoluteString, url.isEmpty == false {
                identifiers.urls.insert(url)
            }
            if let link = episode.link?.absoluteString, link.isEmpty == false {
                identifiers.urls.insert(link)
            }
        }

        return identifiers
    }

    private struct EpisodeLookupMaps {
        var byGUID: [String: Episode] = [:]
        var byURL: [URL: Episode] = [:]
        var queryCount = 0
        var rowCount = 0
    }

    private struct GlobalEpisodeLookupCache {
        var byGUID: [String: [Episode]] = [:]
        var byURL: [URL: [Episode]] = [:]
        var queryCount = 0
        var rowCount = 0
        var ambiguityCount = 0

        func episode(
            identifier: String?,
            episodeURL: URL?
        ) -> Episode? {
            if let identifier {
                let candidates = (byGUID[identifier] ?? []).filter { $0.podcast == nil }
                // Only restore orphaned rows. A GUID shared by two shows is
                // not permission to move another subscription's episode.
                if let first = candidates.first {
                    return first
                }
            }

            if let episodeURL {
                let candidates = (byURL[episodeURL] ?? []).filter { $0.podcast == nil }
                if let first = candidates.first {
                    return first
                }
            }

            return nil
        }
    }

    /// Fetch only existing episodes that can match this parsed feed. On feeds
    /// with many historical items, a new or recently changed response usually
    /// needs only a small subset of the podcast's stored episode models.
    private func existingEpisodeLookupMaps(
        for podcast: Podcast,
        matching episodeData: [[String: Any]]
    ) throws -> EpisodeLookupMaps {
        var lookup = EpisodeLookupMaps()
        var foundDuplicateIdentity = false
        let batchSize = 200
        let podcastID = podcast.persistentModelID

        for start in stride(from: 0, to: episodeData.count, by: batchSize) {
            let batch = episodeData[start..<min(start + batchSize, episodeData.count)]
            let identifiers = Array(Set(batch.compactMap { episodeIdentifier(from: $0) }))
            let urls = Array(Set(batch.compactMap { episodeURL(from: $0) }))
            guard identifiers.isEmpty == false || urls.isEmpty == false else { continue }

            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { episode in
                    episode.podcast?.persistentModelID == podcastID
                        && (
                            episode.guid != nil && identifiers.contains(episode.guid!)
                                || episode.url != nil && urls.contains(episode.url!)
                        )
                }
            )

            lookup.queryCount += 1
            let episodes = try modelContext.fetch(descriptor)
            lookup.rowCount += episodes.count
            for episode in episodes {
                if let guid = episode.guid, guid.isEmpty == false {
                    if let previous = lookup.byGUID[guid],
                       previous.persistentModelID != episode.persistentModelID {
                        foundDuplicateIdentity = true
                    }
                    lookup.byGUID[guid] = episode
                }
                if let url = episode.url {
                    if let previous = lookup.byURL[url],
                       previous.persistentModelID != episode.persistentModelID {
                        foundDuplicateIdentity = true
                    }
                    lookup.byURL[url] = episode
                }
            }
        }

        // The old relationship traversal picked the last row it happened to
        // visit when duplicate GUIDs or enclosure URLs existed. Keep that
        // behavior for this uncommon ambiguous identity case.
        if foundDuplicateIdentity {
            lookup.byGUID.removeAll(keepingCapacity: true)
            lookup.byURL.removeAll(keepingCapacity: true)
            for episode in podcast.episodes ?? [] {
                if let guid = episode.guid, guid.isEmpty == false {
                    lookup.byGUID[guid] = episode
                }
                if let url = episode.url {
                    lookup.byURL[url] = episode
                }
            }
        }

        return lookup
    }

    /// Resolve only identities not already present in the feed-scoped maps.
    /// Missing identities are intentionally represented by the absence of a
    /// dictionary entry: updateDetails never retries the same global lookup for
    /// each occurrence of an unresolved feed item.
    private func globalEpisodeLookupCache(
        identifiers: Set<String>,
        urls: Set<URL>
    ) throws -> GlobalEpisodeLookupCache {
        var cache = GlobalEpisodeLookupCache()
        let identifierValues = Array(identifiers)
        let urlValues = Array(urls)
        let batchSize = 200
        let batchCount = max(
            (identifierValues.count + batchSize - 1) / batchSize,
            (urlValues.count + batchSize - 1) / batchSize
        )

        guard batchCount > 0 else { return cache }

        for batchIndex in 0..<batchCount {
            let identifierStart = batchIndex * batchSize
            let identifiers = identifierStart < identifierValues.count
                ? Array(identifierValues[identifierStart..<min(identifierStart + batchSize, identifierValues.count)])
                : []
            let urlStart = batchIndex * batchSize
            let urls = urlStart < urlValues.count
                ? Array(urlValues[urlStart..<min(urlStart + batchSize, urlValues.count)])
                : []
            guard identifiers.isEmpty == false || urls.isEmpty == false else { continue }

            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { episode in
                    (episode.guid != nil && identifiers.contains(episode.guid!))
                        || (episode.url != nil && urls.contains(episode.url!))
                }
            )
            cache.queryCount += 1
            let episodes = try modelContext.fetch(descriptor)
            cache.rowCount += episodes.count
            for episode in episodes {
                if let guid = episode.guid, guid.isEmpty == false {
                    cache.byGUID[guid, default: []].append(episode)
                }
                if let url = episode.url {
                    cache.byURL[url, default: []].append(episode)
                }
            }
        }

        cache.ambiguityCount = cache.byGUID.values.filter { $0.count > 1 }.count
            + cache.byURL.values.filter { $0.count > 1 }.count
        return cache
    }

    private func recoveredEndpointMatchesExistingPodcast(
        _ parsedFeed: [String: Any],
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers
    ) -> Bool {
        PodcastFeedEndpointIdentity.matchesExistingPodcast(
            parsedFeed,
            knownEpisodeIdentifiers: knownEpisodeIdentifiers
        )
    }

    /// Commits a feed endpoint only after its caller has resolved HTML,
    /// redirects and RSS/Atom parsing and verified it belongs to this podcast.
    /// Updating the existing row deliberately preserves its episodes, playback
    /// state, bookmarks, playlists and preferences.
    private func commitValidatedFeedEndpoint(
        for podcast: Podcast,
        from oldURL: URL,
        to validatedEndpoint: URL,
        accessProfile: PodcastAccessProfile?,
        commitImmediately: Bool = true
    ) async throws {
        let shouldRedactEndpoint = accessProfile.map { $0.kind != .publicFeed } ?? false
        let persistedEndpoint = (shouldRedactEndpoint || validatedEndpoint.isLikelyPrivatePodcastURL)
            ? validatedEndpoint.podcastNonSecretURL
            : validatedEndpoint
        guard oldURL != persistedEndpoint else { return }

        let existingDescriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.feed == persistedEndpoint }
        )
        if let existingPodcast = try modelContext.fetch(existingDescriptor).first,
           existingPodcast.persistentModelID != podcast.persistentModelID {
            throw PodcastFeedSwitchError.feedAlreadyExists
        }

        podcast.feed = persistedEndpoint
        podcast.metaData?.feedUpdated = nil
        podcast.metaData?.feedUpdateCheckDate = nil
        podcast.metaData?.lastSuccessfulFeedCheckAt = nil
        if let accessProfile, let metadata = podcast.metaData {
            let migratedProfile = PodcastAccessProfile(
                id: accessProfile.id,
                kind: accessProfile.kind,
                resourceURL: persistedEndpoint,
                providerID: accessProfile.providerID
            )
            applyAccessProfile(migratedProfile, to: metadata)
        } else if validatedEndpoint.isLikelyPrivatePodcastURL {
            configureAccessMetadata(for: validatedEndpoint, metadata: podcast.metaData)
        } else if let metadata = podcast.metaData {
            // A manually repaired public endpoint must not retain stale
            // credentials from the old subscription.
            metadata.accessProfileID = nil
            metadata.accessKindRawValue = nil
            metadata.accessProviderID = nil
            metadata.credentialState = .available
            metadata.authenticationRetryAfter = nil
        }
        if commitImmediately {
            try modelContext.commitChangesIfNeeded()
            await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: modelContainer)
        }
        if commitImmediately {
            CrashBreadcrumbs.shared.record(
                "feed_endpoint_recovered",
            details: "method=validated_endpoint identity=episode_identifiers migration=validated"
            )
        }
    }

    private func candidateAccessProfile(
        _ profile: PodcastAccessProfile?,
        oldURL: URL,
        candidateURL: URL
    ) -> PodcastAccessProfile? {
        guard let profile else { return nil }
        // Credentials are never sent to another origin while validating a
        // suggested replacement. Same-origin path changes remain supported.
        guard oldURL.host?.caseInsensitiveCompare(candidateURL.host ?? "") == .orderedSame,
              oldURL.scheme?.caseInsensitiveCompare(candidateURL.scheme ?? "") == .orderedSame,
              (oldURL.port ?? (oldURL.scheme?.lowercased() == "https" ? 443 : 80))
                == (candidateURL.port ?? (candidateURL.scheme?.lowercased() == "https" ? 443 : 80)) else {
            return nil
        }
        return profile
    }

    private func validateReplacement(
        for podcast: Podcast,
        candidateURL: URL,
        requiresExistingIdentity: Bool
    ) async throws -> (preview: PodcastFeedReplacementPreview, parsedFeed: [String: Any], endpoint: URL, profile: PodcastAccessProfile?) {
        guard let oldURL = podcast.feed else {
            throw PodcastFeedEndpointRecoveryError.feedCouldNotBeValidated
        }
        let oldProfile = accessProfile(for: podcast.metaData, feedURL: oldURL)
        let profile = candidateAccessProfile(oldProfile, oldURL: oldURL, candidateURL: candidateURL)
        let resolvedFeed = try await PodcastFeedResolver.resolvePreparedExistingEndpoint(
            from: candidateURL, profile: profile
        )
        let endpoint = resolvedFeed.url
        let prepared = try await PodcastRefreshNetworkPreparer.preparePages(
            from: endpoint, knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers(),
            profile: profile, firstPage: resolvedFeed.firstPage, startingAt: nil,
            client: PodcastHTTPClient()
        )
        guard !prepared.isPartial else {
            throw PodcastFeedEndpointRecoveryError.feedCouldNotBeValidated
        }
        let parsedFeed = try prepared.feed.importDictionary
        let matchesExistingEpisodes = recoveredEndpointMatchesExistingPodcast(
            parsedFeed,
            knownEpisodeIdentifiers: knownEpisodeIdentifiers(for: podcast)
        )
        if requiresExistingIdentity, endpoint != oldURL, matchesExistingEpisodes == false {
            throw PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified
        }
        let title = (parsedFeed["title"] as? String) ?? "Podcast feed"
        let episodeCount = (parsedFeed["episodes"] as? [[String: Any]])?.count ?? 0
        return (
            PodcastFeedReplacementPreview(
                resolvedURL: endpoint.podcastNonSecretURL,
                title: title,
                episodeCount: episodeCount,
                matchesExistingEpisodes: matchesExistingEpisodes
            ),
            parsedFeed,
            endpoint,
            profile
        )
    }

    func previewFeedReplacement(
        _ podcastID: PersistentIdentifier,
        candidateURL: URL
    ) async throws -> PodcastFeedReplacementPreview {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID) else {
            throw PodcastFeedEndpointRecoveryError.feedCouldNotBeValidated
        }
        return try await validateReplacement(
            for: podcast,
            candidateURL: candidateURL,
            requiresExistingIdentity: false
        ).preview
    }

    func replacePodcastFeed(
        _ podcastID: PersistentIdentifier,
        candidateURL: URL,
        allowUnverifiedIdentity: Bool = false,
        progress: SubscriptionProgressHandler? = nil,
        userStateContainer: ModelContainer? = nil
    ) async throws {
        guard let oldURL = modelContext.existingModel(for: podcastID)?.feed else { return }
        try await PodcastMutationCoordinator.shared.withExclusive(feedURL: oldURL) {
            try await self.performReplacePodcastFeed(
                podcastID,
                candidateURL: candidateURL,
                allowUnverifiedIdentity: allowUnverifiedIdentity,
                progress: progress, userStateContainer: userStateContainer
            )
        }
    }

    private func performReplacePodcastFeed(
        _ podcastID: PersistentIdentifier,
        candidateURL: URL,
        allowUnverifiedIdentity: Bool,
        progress: SubscriptionProgressHandler?,
        userStateContainer: ModelContainer?
    ) async throws {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              let oldURL = podcast.feed else { return }
        let validation = try await validateReplacement(
            for: podcast,
            candidateURL: candidateURL,
            requiresExistingIdentity: allowUnverifiedIdentity == false
        )
        let migrationProfile = validation.profile ?? PodcastAccessProfile.make(for: oldURL, kind: .publicFeed)
        let subscriptionDate = podcast.metaData?.subscriptionDate
        applyAccessProfile(migrationProfile, to: ensureMetadata(for: podcast))
        try modelContext.commitChangesIfNeeded()
        _ = try await PodcastSubscriptionPersistence.linkValidatedFeedReplacement(
            from: oldURL, to: validation.endpoint, profile: migrationProfile,
            subscriptionDate: subscriptionDate, userStateContainer: userStateContainer
        )
        let recoveryState = await preparedRecoveryUserStateContainer(userStateContainer)
        let gate = PodcastFeedCommitCoordinator.shared
        try await gate.acquire()
        let importResult: PodcastEpisodeImportResult
        do {
            try Task.checkCancellation()
            guard let freshPodcast: Podcast = modelContext.existingModel(for: podcastID),
                  freshPodcast.feed == oldURL else {
                await gate.release()
                return
            }
            try await commitValidatedFeedEndpoint(
                for: freshPodcast, from: oldURL, to: validation.endpoint,
                accessProfile: migrationProfile, commitImmediately: false
            )
            importResult = try await updateDetails(
                freshPodcast, fullPodcast: validation.parsedFeed, silent: true,
                resolveExistingMissingDurations: false,
                processNewEpisodesDuringSilentRefresh: true, progress: progress,
                writerAlreadyHeld: true, deferAutomaticDownloadPolicy: true, deferCommit: true,
                recoveryUserStateContainer: recoveryState, previousFeedURL: oldURL
            )
            if let metadata = freshPodcast.metaData {
                await updateLastRefresh(for: metadata.persistentModelID)
                recordFeedRefreshSuccess(metadataID: metadata.persistentModelID)
            }
            try modelContext.commitChangesIfNeeded()
            await gate.release()
        } catch {
            modelContext.rollback()
            await gate.release()
            await PodcastEpisodeImportRetryQueue.shared.enqueue(feedURL: oldURL, error: error)
            throw error
        }
        await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: modelContainer)
        await PodcastHTTPValidatorStore.shared.invalidate(for: oldURL, profile: migrationProfile)
        await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: oldURL)
        await publishFeedImportInvalidations(newEpisodeCount: importResult.newEpisodeCount, feed: validation.endpoint)
        await processCommittedNewEpisodes(importResult.postCreationEpisodeURLs, sendNotifications: true)
        if importResult.feedDataChanged {
            await EpisodeActor(modelContainer: modelContainer).applyAutomaticDownloadPolicy(for: validation.endpoint)
        }
    }

    func retryValidatedFeedReplacement(
        feedURL: URL,
        candidateURL: URL,
        userStateContainer: ModelContainer? = nil
    ) async throws -> PodcastUpdateSummary {
        guard let podcast = await fetchPodcast(byFeed: feedURL), podcast.isSubscribed else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                        skipReason: "subscription_unavailable")
        }
        let oldProfile = accessProfile(for: podcast.metaData, feedURL: podcast.feed)
        if let oldProfile, oldProfile.kind != .publicFeed,
           candidateAccessProfile(oldProfile, oldURL: podcast.feed ?? feedURL, candidateURL: candidateURL) == nil {
            throw PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified
        }
        let podcastID = podcast.persistentModelID
        try await replacePodcastFeed(
            podcastID, candidateURL: candidateURL, allowUnverifiedIdentity: false,
            userStateContainer: userStateContainer
        )
        return PodcastUpdateSummary(didUpdateFeed: true, newEpisodeCount: 0)
    }

    /// Reconcile catalogue evidence fetched by an opened discovery detail. No
    /// search-result row starts network work. The subscribed row stays canonical.
    func reconcileDiscoveredFeed(
        podcastID: PersistentIdentifier,
        candidateURL: URL,
        initialPage: PreparedPodcastFeedSeed,
        userStateContainer: ModelContainer? = nil,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) async throws -> PodcastUpdateSummary {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              podcast.isSubscribed, let feedURL = podcast.feed else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                        skipReason: "subscription_unavailable")
        }
        let scope = accessProfile(for: podcast.metaData, feedURL: feedURL)?.id
        let evidenceKey = String(describing: podcastID) + "|"
            + PodcastFeedIdentity.normalizedFeedURLString(candidateURL)
        let summary: PodcastUpdateSummary
        do {
            summary = try await FeedRefreshCoordinator.shared.run(
                feedURL: feedURL,
                profileScope: scope,
                intent: .init(requiresGET: true, visible: false,
                              resolvesMissingDurations: false, processesNewEpisodes: true,
                              deadline: nil, reconciliationKey: evidenceKey)
            ) {
                try await PodcastMutationCoordinator.shared.withExclusive(feedURL: feedURL) {
                    try await self.performReconcileDiscoveredFeed(
                        podcastID: podcastID, expectedFeedURL: feedURL,
                        candidateURL: candidateURL, initialPage: initialPage,
                        evidenceKey: evidenceKey, userStateContainer: userStateContainer, beforeCommit: beforeCommit
                    )
                }
            }
        } catch {
            let currentFeed = modelContext.existingModel(for: podcastID)?.feed ?? feedURL
            await PodcastHTTPValidatorStore.shared.recordRefreshOutcome(
                for: currentFeed, profile: nil,
                outcome: error is CancellationError ? "deferred" : "failed",
                skipReason: error is CancellationError ? "cancelled" : "reconciliation_failed"
            )
            throw error
        }
        let currentFeed = modelContext.existingModel(for: podcastID)?.feed ?? feedURL
        await PodcastHTTPValidatorStore.shared.recordRefreshOutcome(
            for: currentFeed, profile: nil, outcome: summary.outcome.rawValue, skipReason: summary.skipReason
        )
        return summary
    }

    private func performReconcileDiscoveredFeed(
        podcastID: PersistentIdentifier,
        expectedFeedURL: URL,
        candidateURL: URL,
        initialPage: PreparedPodcastFeedSeed,
        evidenceKey: String,
        userStateContainer: ModelContainer?,
        beforeCommit: @Sendable () throws -> Void
    ) async throws -> PodcastUpdateSummary {
        try Task.checkCancellation()
        guard PodcastFeedIdentity.normalizedFeedURLString(initialPage.sourceURL)
                == PodcastFeedIdentity.normalizedFeedURLString(candidateURL),
              !initialPage.didStopAtKnownEpisode else {
            throw PodcastFeedEndpointRecoveryError.feedCouldNotBeValidated
        }
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              podcast.isSubscribed, podcast.feed == expectedFeedURL else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                        skipReason: "subscription_changed")
        }
        let parsedPage = try initialPage.feed.importDictionary
        let known = knownEpisodeIdentifiers(for: podcast)
        let drafts = (parsedPage["episodes"] as? [[String: Any]] ?? [])
            .compactMap(PodcastEpisodeDraft.init(episodeData:))
        let hasMissingEpisode = drafts.contains { draft in
            !(draft.guid.map { known.guids.contains($0) } ?? false)
                && !known.urls.contains(draft.episodeURL.absoluteString)
        }
        guard hasMissingEpisode else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                        skipReason: "catalogue_matches")
        }
        let endpointChanged = PodcastFeedIdentity.normalizedFeedURLString(expectedFeedURL)
            != PodcastFeedIdentity.normalizedFeedURLString(candidateURL)
        let oldProfile = accessProfile(for: podcast.metaData, feedURL: expectedFeedURL)
        let profile = candidateAccessProfile(oldProfile, oldURL: expectedFeedURL, candidateURL: candidateURL)
        let protectedFeed = oldProfile.map { $0.kind != .publicFeed } ?? expectedFeedURL.isLikelyPrivatePodcastURL
        if endpointChanged {
            guard recoveredEndpointMatchesExistingPodcast(parsedPage, knownEpisodeIdentifiers: known),
                  !(oldProfile.map { $0.kind != .publicFeed } ?? false) || profile != nil else {
                throw PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified
            }
        }
        guard await FeedRefreshCoordinator.shared.beginReconciliation(key: evidenceKey) else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                        outcome: .deferred, skipReason: "reconciliation_throttled")
        }
        let migrationProfile = profile ?? PodcastAccessProfile.make(for: expectedFeedURL, kind: .publicFeed)
        let subscriptionDate = podcast.metaData?.subscriptionDate
        let deadline = Date().addingTimeInterval(30)
        do {
            // Empty known IDs deliberately disable first-known termination: the
            // evidence may be a gap below an existing trailer or a reordered item.
            let prepared = try await PodcastRefreshNetworkPreparer.preparePages(
                from: candidateURL, knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers(),
                // A sanitized endpoint does not establish which account
                // produced a discovery seed. Re-fetch protected feeds using
                // the canonical subscription profile before trusting content.
                profile: profile, firstPage: protectedFeed ? nil : initialPage, startingAt: nil,
                client: PodcastHTTPClient(), deadline: deadline
            )
            try checkRefreshDeadline(deadline)
            let importedFeed = try prepared.feed.importDictionary
            if protectedFeed {
                if endpointChanged,
                   !recoveredEndpointMatchesExistingPodcast(importedFeed, knownEpisodeIdentifiers: known) {
                    throw PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified
                }
                let authoritativeDrafts = (importedFeed["episodes"] as? [[String: Any]] ?? [])
                    .compactMap(PodcastEpisodeDraft.init(episodeData:))
                guard authoritativeDrafts.contains(where: { draft in
                    !(draft.guid.map { known.guids.contains($0) } ?? false)
                        && !known.urls.contains(draft.episodeURL.absoluteString)
                }) else {
                    return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                                skipReason: "catalogue_matches")
                }
            }
            if endpointChanged {
                // Persist a harmless stable alias on the old local record
                // first. If either following store commit fails, both old and
                // new portable identities still resolve to that same record.
                guard let current: Podcast = modelContext.existingModel(for: podcastID),
                      current.feed == expectedFeedURL, current.isSubscribed else {
                    return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                                skipReason: "subscription_changed")
                }
                applyAccessProfile(migrationProfile, to: ensureMetadata(for: current))
                try modelContext.commitChangesIfNeeded()
                _ = try await PodcastSubscriptionPersistence.linkValidatedFeedReplacement(
                    from: expectedFeedURL, to: candidateURL, profile: migrationProfile,
                    subscriptionDate: subscriptionDate, userStateContainer: userStateContainer
                )
            }
            let recoveryState = await preparedRecoveryUserStateContainer(userStateContainer)
            let coordinator = PodcastFeedCommitCoordinator.shared
            try await coordinator.acquire()
            let result: PodcastEpisodeImportResult
            do {
                try checkRefreshDeadline(deadline)
                guard let current: Podcast = modelContext.existingModel(for: podcastID),
                      current.isSubscribed, current.feed == expectedFeedURL else {
                    await coordinator.release()
                    return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                                skipReason: "subscription_changed")
                }
                if endpointChanged {
                    try await commitValidatedFeedEndpoint(
                        for: current, from: expectedFeedURL, to: candidateURL,
                        accessProfile: migrationProfile, commitImmediately: false
                    )
                }
                result = try await updateDetails(
                    current, fullPodcast: importedFeed, silent: true,
                    resolveExistingMissingDurations: false,
                    processNewEpisodesDuringSilentRefresh: true, deadline: deadline,
                    writerAlreadyHeld: true, deferAutomaticDownloadPolicy: true, deferCommit: true,
                    recoveryUserStateContainer: recoveryState, previousFeedURL: expectedFeedURL
                )
                if let metadata = current.metaData {
                    metadata.feedUpdateCheckDate = Date()
                    metadata.lastSuccessfulFeedCheckAt = metadata.feedUpdateCheckDate
                    metadata.feedUpdated = !prepared.isPartial
                    if prepared.isPartial {
                        metadata.lastFeedFailureDate = Date()
                        metadata.lastFeedFailureMessage = "Episode import is incomplete and needs to resume."
                    } else {
                        await updateLastRefresh(for: metadata.persistentModelID)
                        recordFeedRefreshSuccess(metadataID: metadata.persistentModelID)
                    }
                }
                try beforeCommit()
                try modelContext.commitChangesIfNeeded()
                await coordinator.release()
            } catch {
                modelContext.rollback()
                await coordinator.release()
                throw error
            }
            let committedFeed = modelContext.existingModel(for: podcastID)?.feed ?? expectedFeedURL
            if endpointChanged {
                await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: modelContainer)
                await PodcastHTTPValidatorStore.shared.invalidate(for: expectedFeedURL, profile: oldProfile)
            }
            if prepared.isPartial {
                await PodcastHTTPValidatorStore.shared.invalidate(for: committedFeed, profile: profile)
                await PodcastEpisodeImportRetryQueue.shared.enqueue(
                    feedURL: committedFeed,
                    resumeURL: (importedFeed["resumeURL"] as? String).flatMap(URL.init(string:))
                )
                if endpointChanged {
                    await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: expectedFeedURL)
                }
            } else {
                await PodcastHTTPValidatorStore.shared.commit(for: committedFeed, profile: profile)
                await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: expectedFeedURL)
                if endpointChanged { await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: committedFeed) }
            }
            await publishFeedImportInvalidations(newEpisodeCount: result.newEpisodeCount, feed: committedFeed)
            await processCommittedNewEpisodes(result.postCreationEpisodeURLs, sendNotifications: true)
            if result.feedDataChanged {
                await EpisodeActor(modelContainer: modelContainer).applyAutomaticDownloadPolicy(for: committedFeed)
            }
            return PodcastUpdateSummary(didUpdateFeed: true, newEpisodeCount: result.newEpisodeCount,
                                        isPartial: prepared.isPartial)
        } catch {
            if !(error is CancellationError) {
                await PodcastEpisodeImportRetryQueue.shared.enqueue(
                    feedURL: modelContext.existingModel(for: podcastID)?.feed ?? expectedFeedURL, error: error,
                    replacementURL: endpointChanged ? candidateURL : nil
                )
            }
            throw error
        }
    }

    private func preparedRecoveryUserStateContainer(_ supplied: ModelContainer? = nil) async -> ModelContainer? {
        if let supplied { return supplied }
        return await MainActor.run { ModelContainerManager.shared.preparedUserStateContainer }
    }

    private func reportProgress(
        _ update: SubscriptionProgressUpdate,
        using progressHandler: SubscriptionProgressHandler?
    ) async {
        guard let progressHandler else { return }
        await progressHandler(update)
    }

    private func ensureMetadata(for podcast: Podcast) -> PodcastMetaData {
        if let metaData = podcast.metaData {
            return metaData
        }

        let metaData = PodcastMetaData()
        modelContext.insert(metaData)
        podcast.metaData = metaData
        modelContext.saveIfNeeded()
        return metaData
    }

    func setSubscriptionStatus(
        _ podcastID: PersistentIdentifier,
        isSubscribed: Bool
    ) async throws -> StoreSplitSubscriptionSyncWriter.Result {
        guard let feedURL = modelContext.existingModel(for: podcastID)?.feed else {
            throw PodcastSubscriptionMutationError.missingPodcast
        }
        return try await PodcastMutationCoordinator.shared.withExclusive(feedURL: feedURL) {
            try await self.performSetSubscriptionStatus(
                podcastID,
                isSubscribed: isSubscribed
            )
        }
    }

    private func performSetSubscriptionStatus(
        _ podcastID: PersistentIdentifier,
        isSubscribed: Bool
    ) async throws -> StoreSplitSubscriptionSyncWriter.Result {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              let feedURL = podcast.feed else {
            throw PodcastSubscriptionMutationError.missingPodcast
        }
        let metaData = ensureMetadata(for: podcast)
        let writerResult = try await updateSplitSubscription(
            feedURL: feedURL,
            isSubscribed: isSubscribed,
            accessProfile: storedPodcastAccessProfile(for: podcast)
        )

        let effectiveState = writerResult.isSubscribed
        metaData.isSubscribed = effectiveState
        if effectiveState {
            if writerResult.didChange || metaData.subscriptionDate == nil {
                metaData.subscriptionDate = writerResult.committedAt
            }
        } else {
            metaData.subscriptionDate = nil
        }

        if effectiveState == false {
            await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: feedURL)
        }
        do {
            try modelContext.save()
        } catch {
            throw PodcastSubscriptionMutationError.legacyProjectionFailed(error)
        }
        if writerResult.didChange {
            await SubscriptionManifestSync.publishCurrentSubscriptions(
                modelContainer: modelContainer,
                allowEmpty: effectiveState == false
            )
        }
        return writerResult
    }

    func switchPodcastFeed(
        _ podcastID: PersistentIdentifier,
        to alternativeFeed: PodcastAlternativeFeed,
        progress: SubscriptionProgressHandler? = nil
    ) async throws {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID) else { return }
        let alternativeFeedURL: URL? = alternativeFeed.url
        let existingDescriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.feed == alternativeFeedURL }
        )

        if let existingPodcast = try? modelContext.fetch(existingDescriptor).first,
           existingPodcast.persistentModelID != podcastID {
            throw PodcastFeedSwitchError.feedAlreadyExists
        }

        try await replacePodcastFeed(
            podcastID,
            candidateURL: alternativeFeed.url,
            // An alternative advertised by the podcast is still not proof of
            // identity. Empty/new subscriptions have no episode evidence, so
            // retain the existing behaviour only for that narrow case.
            allowUnverifiedIdentity: (podcast.episodes ?? []).isEmpty,
            progress: progress
        )
    }

    
    /// A queue or playback reference to a feed this device doesn't subscribe
    /// to (#562): read its episodes without subscribing. Unsubscribed episodes
    /// never enter the Inbox and nothing is downloaded. Returns false for a
    /// subscribed podcast, which the ordinary refresh handles.
    func importReferencedFeed(
        _ feedURL: URL,
        client: PodcastHTTPClient = .shared,
        userStateContainer: ModelContainer? = nil
    ) async throws -> Bool {
        if let podcast = await fetchPodcast(byFeed: feedURL), podcast.isSubscribed { return false }
        try await PodcastMutationCoordinator.shared.withExclusive(feedURL: feedURL) {
            try await self.performImportReferencedFeed(
                feedURL, client: client, userStateContainer: userStateContainer
            )
        }
        return true
    }

    private func performImportReferencedFeed(
        _ feedURL: URL,
        client: PodcastHTTPClient,
        userStateContainer: ModelContainer?
    ) async throws {
        let existing = await fetchPodcast(byFeed: feedURL)
        guard existing?.isSubscribed != true else { return }
        let profile = existing.flatMap { accessProfile(for: $0.metaData, feedURL: $0.feed) }
        // Parse before inserting, so a failed fetch leaves no empty podcast.
        let prepared = try await PodcastRefreshNetworkPreparer.preparePages(
            from: feedURL,
            knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers(),
            profile: profile,
            firstPage: nil,
            startingAt: nil,
            client: client
        )
        let parsed = try prepared.feed.importDictionary
        // Episodes must arrive with their synced state, not as "unplayed".
        let recoveryState = await preparedRecoveryUserStateContainer(userStateContainer)

        let gate = PodcastFeedCommitCoordinator.shared
        try await gate.acquire()
        do {
            try Task.checkCancellation()
            let podcast: Podcast
            if let current = await fetchPodcast(byFeed: feedURL) {
                guard current.isSubscribed == false else {
                    await gate.release()
                    return
                }
                podcast = current
            } else {
                podcast = Podcast(feed: feedURL)
                modelContext.insert(podcast)
                let metadata = ensureMetadata(for: podcast)
                metadata.isSubscribed = false
                metadata.subscriptionDate = nil
            }
            let result = try await updateDetails(
                podcast,
                fullPodcast: parsed,
                silent: true,
                resolveExistingMissingDurations: false,
                writerAlreadyHeld: true,
                deferAutomaticDownloadPolicy: true,
                deferCommit: true,
                recoveryUserStateContainer: recoveryState
            )
            try modelContext.commitChangesIfNeeded()
            await gate.release()
            await publishFeedImportInvalidations(newEpisodeCount: result.newEpisodeCount, feed: feedURL)
        } catch {
            modelContext.rollback()
            await gate.release()
            throw error
        }
    }

    func fetchPodcast(byFeed podcastFeed: URL) async -> Podcast? {
        let storedFeedURL = podcastFeed.isLikelyPrivatePodcastURL
            ? podcastFeed.podcastNonSecretURL
            : podcastFeed
        let predicate = #Predicate<Podcast> { podcast in
            // Older installs could persist the complete private URL, including
            // HTTP Basic user info. Search for both representations so those
            // records can be found and migrated before the safe identity is
            // used for subsequent lookups.
            podcast.feed == storedFeedURL || podcast.feed == podcastFeed
        }

        do {
            let exactMatch = try modelContext.fetch(FetchDescriptor<Podcast>(predicate: predicate)).first
            let podcast: Podcast?
            if let exactMatch {
                podcast = exactMatch
            } else {
                podcast = try modelContext.fetch(FetchDescriptor<Podcast>()).first(where: {
                    $0.matchesFeedURL(podcastFeed)
                })
            }
            guard let podcast else {
                return nil
            }

            // Migrate legacy records that stored the private endpoint directly
            // in SwiftData. The original URL is used once to recover the
            // credential; the model keeps only the safe identity thereafter.
            if let existingFeed = podcast.feed, existingFeed.isLikelyPrivatePodcastURL {
                let metadata = ensureMetadata(for: podcast)
                configureAccessMetadata(for: existingFeed, metadata: metadata)
                podcast.feed = existingFeed.podcastNonSecretURL
                modelContext.saveIfNeeded()
            }
            return podcast
        } catch {
            print("❌ Error fetching podcast feed \(podcastFeed.redactedPodcastURLString), Error: \(error)")
            return nil
        }
    }

    func fetchPodcastTitle(byFeed podcastFeed: URL) async -> String? {
        await fetchPodcast(byFeed: podcastFeed)?.title
    }

    /// Reads only scalar local metadata for Feed Information. The view never
    /// carries a SwiftData model or traverses the episode relationship into a
    /// sheet task.
    func feedInformationLocalMetadata(
        for podcastID: PersistentIdentifier
    ) async -> PodcastFeedInformationLocalMetadata? {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID) else {
            return nil
        }

        let metadata = podcast.metaData
        let lastCheck = metadata?.feedUpdateCheckDate
        let lastFailure = metadata?.lastFeedFailureDate
        // `feedUpdateCheckDate` advances for failed attempts and advisory
        // HEAD checks. Keep the authoritative successful-check timestamp
        // separate, with the parsed refresh as the legacy fallback.
        let lastSuccessfulCheck = metadata?.lastSuccessfulFeedCheckAt
            ?? metadata?.lastRefresh

        let feedURL = podcast.feed
        let latestEpisodeDate = (podcast.episodes ?? []).compactMap(\.publishDate).max()
        let protectedFeed = metadata?.accessProfileID != nil
            && metadata?.accessKindRawValue != PodcastAccessKind.publicFeed.rawValue
            || feedURL?.isLikelyPrivatePodcastURL == true
        var storedEndpoint = feedURL?.redactedPodcastURLString
        if protectedFeed, let feedURL {
            var components = URLComponents()
            components.scheme = feedURL.scheme
            components.host = feedURL.host
            components.port = feedURL.port
            storedEndpoint = (components.string ?? "") + "/<redacted-path>"
        }
        var result = PodcastFeedInformationLocalMetadata(
            title: podcast.title,
            artworkURL: podcast.imageURL,
            publisherLastBuildDate: podcast.lastBuildDate,
            lastParsedFeedDate: metadata?.lastRefresh,
            lastCheckAttemptDate: lastCheck,
            lastSuccessfulCheckDate: lastSuccessfulCheck,
            lastFailureDate: lastFailure,
            lastFailureStatusCode: metadata?.lastFeedFailureStatusCode,
            lastFailureMessage: metadata?.lastFeedFailureMessage,
            consecutiveFailureCount: metadata?.consecutiveFeedFailureCount ?? 0,
            nextPredictedReleaseDate: metadata?.nextPredictedReleaseDate,
            nextPredictedRefreshStartDate: metadata?.nextPredictedRefreshStartDate,
            nextPredictedRefreshEndDate: metadata?.nextPredictedRefreshEndDate,
            predictionUpdatedAt: metadata?.releasePredictionUpdatedAt
        )
        result.storedEndpoint = storedEndpoint
        result.latestLocalEpisodeDate = latestEpisodeDate
        if let feedURL {
            result.refreshOutcome = await PodcastHTTPValidatorStore.shared.refreshOutcome(for: feedURL, profile: nil)
            result.pendingImportSummary = await PodcastEpisodeImportRetryQueue.shared.diagnosticSummary(for: feedURL)
        }
        return result
    }
    
    private func linkEpisodeToPodcast(
        _ episode: Episode,
        to podcast: Podcast,
        savesImmediately: Bool = true
    ) {
        if episode.podcast?.persistentModelID != podcast.persistentModelID {
            episode.podcast = podcast
        }

        if savesImmediately {
            modelContext.saveIfNeeded()
        }
    }

    private func episodeIdentifier(from episodeData: [String: Any]) -> String? {
        if let guid = episodeData["guid"] as? String, guid.isEmpty == false {
            return guid
        }

        if let podcastGUID = episodeData["podcast:guid"] as? String, podcastGUID.isEmpty == false {
            return podcastGUID
        }

        if let enclosure = EpisodeMedia.playableEnclosure(from: episodeData["enclosure"] as? [[String: Any]])?["url"] as? String,
           enclosure.isEmpty == false {
            return enclosure
        }

        if let link = episodeData["link"] as? String, link.isEmpty == false {
            return link
        }

        return nil
    }

    private func episodeURL(from episodeData: [String: Any]) -> URL? {
        guard let enclosure = EpisodeMedia.playableEnclosure(from: episodeData["enclosure"] as? [[String: Any]])?["url"] as? String,
              enclosure.isEmpty == false else {
            return nil
        }

        return URL(string: enclosure)
    }

    private func refreshFeedExternalFiles(
        for episode: Episode,
        from episodeData: [String: Any],
        savesImmediately: Bool = true
    ) {
        episode.refreshFeedExternalFiles(from: episodeData)
        if savesImmediately {
            modelContext.saveIfNeeded()
        }
    }

    private func fillMissingRemoteMP3DurationIfNeeded(
        episodeID: PersistentIdentifier,
        episodeURL: URL?,
        currentDuration: TimeInterval?
    ) async {
        guard currentDuration == nil || currentDuration == 0,
              let episodeURL,
              episodeURL.pathExtension.lowercased() == "mp3" else {
            return
        }

        guard let duration = try? await RemoteMP3DurationReader.duration(from: episodeURL),
              duration > 0 else {
            return
        }

        guard let episode: Episode = modelContext.existingModel(for: episodeID),
              episode.duration == nil || episode.duration == 0 else {
            return
        }

        episode.duration = duration
        modelContext.saveIfNeeded()
    }

    /// Fills durations for newly imported episodes once the feed writer is
    /// free. Each episode is re-read, so a duration set meanwhile is kept.
    private func fillMissingDurations(
        _ episodeIDs: [PersistentIdentifier],
        deadline: Date? = nil
    ) async {
        for episodeID in episodeIDs {
            if Task.isCancelled { return }
            if let deadline, Date() >= deadline { return }
            guard let episode: Episode = modelContext.existingModel(for: episodeID) else { continue }
            await fillMissingRemoteMP3DurationIfNeeded(
                episodeID: episodeID,
                episodeURL: episode.url,
                currentDuration: episode.duration
            )
        }
    }

    private func suppressFromInbox(
        _ episode: Episode,
        reason: EpisodeSystemSuppressionReason
    ) {
        if episode.metaData == nil {
            let metadata = EpisodeMetaData()
            metadata.episode = episode
            episode.metaData = metadata
        }

        episode.metaData?.setInboxMembership(false)
        episode.metaData?.systemSuppressionReason = reason
    }
    

    
    func safeFetchMeta(_ id: PersistentIdentifier) -> PodcastMetaData? {
        let descriptor = FetchDescriptor<PodcastMetaData>(
            predicate: #Predicate { $0.persistentModelID == id }
        )
        return try? modelContext.fetch(descriptor).first
    }
    
    func checkIfFeedHasBeenUpdated(_ podcastFeed: URL) async -> Bool? {
        let snapshot: PodcastHEADSnapshot
        do {
            guard let podcast = await fetchPodcast(byFeed: podcastFeed),
                  let feedURL = podcast.feed else { return nil }
            let podcastID = podcast.persistentModelID
            var metadataID = podcast.metaData?.persistentModelID
            if metadataID == nil {
                let metadata = PodcastMetaData()
                modelContext.insert(metadata)
                podcast.metaData = metadata
                modelContext.saveIfNeeded()
                metadataID = metadata.persistentModelID
            }
            guard let metadataID else { return nil }
            snapshot = PodcastHEADSnapshot(
                feedURL: feedURL,
                podcastID: podcastID,
                metadataID: metadataID,
                lastRefresh: safeFetchMeta(metadataID)?.lastRefresh,
                accessProfile: accessProfile(for: podcast.metaData, feedURL: feedURL)
            )
        }

        let status = try? await snapshot.feedURL.status(profile: snapshot.accessProfile)
        if Task.isCancelled { return nil }
        let serverLastModified = status?.lastModified
        let now = Date()
        



        // --- Re-fetch fresh models after await ---
        guard
            let freshPodcast: Podcast = modelContext.existingModel(for: snapshot.podcastID),
            freshPodcast.feed == snapshot.feedURL,
            let freshMeta: PodcastMetaData = modelContext.existingModel(for: snapshot.metadataID)
        else {
            return nil
        }

       
        // A redirect is evidence to refresh, never permission to overwrite a
        // subscription. `updatePodcast` resolves, parses and verifies it
        // before committing a replacement endpoint.
        
        // Treat the preflight request as advisory only. Some feeds either reject HEAD
        // requests or return stale/missing Last-Modified values.
        var feedWasUpdated: Bool?
        defer {
            // Keep the status in memory until the caller has handled the
            // result. Persisting "checking", then "unchanged", then clearing
            // old errors made one empty feed check create several CloudKit
            // history transactions for the legacy graph.
            freshMeta.feedUpdateCheckDate = now
            freshMeta.feedUpdated = feedWasUpdated
        }
        guard let statusCode = status?.statusCode else {
            return nil
        }

        if statusCode == 401 || statusCode == 403 {
            freshMeta.credentialState = .needsLogin
            freshMeta.authenticationRetryAfter = now.addingTimeInterval(authenticationRetryInterval)
            freshMeta.lastFeedFailureDate = now
            freshMeta.lastFeedFailureStatusCode = statusCode
            freshMeta.lastFeedFailureMessage = status?.displayMessage
            freshMeta.consecutiveFeedFailureCount = 0
            freshMeta.firstConsecutiveFeedFailureDate = nil
            return nil
        }

        guard (200...299).contains(statusCode) || (300...399).contains(statusCode) else {
            return nil
        }

        guard let serverLastModified else {
            return nil
        }

        if serverLastModified > (snapshot.lastRefresh ?? .distantPast) {
            feedWasUpdated = true
            return true
        }

        if let lastRefreshSnapshot = snapshot.lastRefresh,
           now.timeIntervalSince(lastRefreshSnapshot) > maximumTrustedHeaderSkipInterval {
            return nil
        }

        feedWasUpdated = false
        return false
    }
    
    
    func updateLastRefresh(for metadataID: PersistentIdentifier) async {
        let descriptor = FetchDescriptor<PodcastMetaData>(
            predicate: #Predicate { $0.persistentModelID == metadataID }
        )
        let metaData = try? modelContext.fetch(descriptor).first
        let now = Date()
        metaData?.lastRefresh = now
        metaData?.lastSuccessfulFeedCheckAt = now
        metaData?.feedUpdateCheckDate = now
        // The refresh caller saves this with the imported feed graph.
    }
    
    func updateFeedURL(_ podcastFeed: URL) async{
        // Kept for callers on older refresh paths. Do not persist the result
        // of a reachability probe: it might be HTML, a login page or a
        // temporary redirect. A forced refresh performs the validated path.
        _ = try? await updatePodcast(podcastFeed, policy: .validatedImport, silent: true)
    }

    func bootstrapPodcast(
        _ podcastFeed: URL,
        maximumEpisodes: Int
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard let podcast = await fetchPodcast(byFeed: podcastFeed) else { return false }
        guard let feedURL = podcast.feed else { return false }

        let podcastIDRef = podcast.persistentModelID
        var metaIDRef = podcast.metaData?.persistentModelID

        if podcast.metaData == nil {
            let meta = PodcastMetaData()
            modelContext.insert(meta)
            podcast.metaData = meta
            modelContext.saveIfNeeded()
            metaIDRef = meta.persistentModelID
        }

        let accessProfile = accessProfile(for: podcast.metaData, feedURL: feedURL)

        if blockedCredentialState(for: accessProfile, metadataID: metaIDRef) != nil {
            return false
        }

        // Manifest/store-split restore can call bootstrap again after a
        // relaunch when a protected feed has no episodes yet. Respect the
        // authentication backoff here as well as in updatePodcast, otherwise
        // a rejected credential would be retried on every launch until the
        // user repairs it.
        if let metaIDRef,
           let metadata: PodcastMetaData = modelContext.existingModel(for: metaIDRef),
           metadata.credentialState == .needsLogin,
           let retryAfter = metadata.authenticationRetryAfter,
           retryAfter > Date() {
            return false
        }

        if let metaIDRef,
           let freshMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
            freshMeta.message = "Restoring subscription ..."
            freshMeta.isUpdating = true
        }
        if let freshPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
            freshPodcast.message = "Restoring subscription ..."
        }
        modelContext.saveIfNeeded()

        do {
            let page = try await PodcastParser.fetchPage(
                from: feedURL,
                maximumEpisodes: maximumEpisodes,
                profile: accessProfile
            )
            try Task.checkCancellation()

            guard
                let metaIDRef,
                let finalMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef),
                let finalPodcast: Podcast = modelContext.existingModel(for: podcastIDRef)
            else {
                return false
            }

            var partialPodcast = page.parsedFeed
            partialPodcast["episodes"] = page.episodes.map(\.rawEpisodeData)

            let importResult = try await updateDetails(
                finalPodcast,
                fullPodcast: partialPodcast,
                silent: true
            )

            finalPodcast.message = nil
            finalMeta.message = nil
            finalMeta.isUpdating = false
            finalMeta.feedUpdated = true
            await updateLastRefresh(for: finalMeta.persistentModelID)
            let predictionDate = Date()
            PodcastReleasePredictor.updateCachedPrediction(
                for: finalPodcast,
                after: predictionDate,
                newestCommittedPublishDate: importResult.newestImportedPublishDate,
                forceRecompute: true
            )
            modelContext.saveIfNeeded()
            await reconcileLiveNotifications(for: finalPodcast)
            await fillMissingDurations(importResult.missingDurationEpisodes)
            return true
        } catch {
            if let metaIDRef {
                recordFeedRefreshFailure(metadataID: metaIDRef, error: error)
            }
            if let metaIDRef,
               let failedMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                failedMeta.isUpdating = false
                failedMeta.message = nil
                failedMeta.feedUpdateCheckDate = Date()
            }
            if let failedPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                failedPodcast.message = nil
            }
            modelContext.saveIfNeeded()
            throw error
        }
    }

    func updatePodcast(
        _ podcastFeed: URL,
        policy: PodcastRefreshRequestPolicy = .regular,
        refreshRunID: UUID = UUID(),
        silent: Bool? = false,
        resolveExistingMissingDurations: Bool = true,
        processNewEpisodesDuringSilentRefresh: Bool = false,
        deadline: Date? = nil,
        initialPage: PreparedPodcastFeedSeed? = nil,
        startingAt: URL? = nil,
        progress: SubscriptionProgressHandler? = nil
    ) async throws -> Bool {
        let summary = try await updatePodcastWithSummary(
            podcastFeed,
            policy: policy,
            refreshRunID: refreshRunID,
            silent: silent,
            resolveExistingMissingDurations: resolveExistingMissingDurations,
            processNewEpisodesDuringSilentRefresh: processNewEpisodesDuringSilentRefresh,
            deadline: deadline,
            initialPage: initialPage,
            startingAt: startingAt,
            progress: progress
        )
        return summary.didUpdateFeed
    }

    func updatePodcastWithSummary(
        _ podcastFeed: URL,
        policy: PodcastRefreshRequestPolicy = .regular,
        refreshRunID: UUID = UUID(),
        silent: Bool? = false,
        resolveExistingMissingDurations: Bool = true,
        processNewEpisodesDuringSilentRefresh: Bool = false,
        deadline: Date? = nil,
        initialPage: PreparedPodcastFeedSeed? = nil,
        startingAt: URL? = nil,
        progress: SubscriptionProgressHandler? = nil
    ) async throws -> PodcastUpdateSummary {
        let operation: @Sendable (SubscriptionProgressHandler?) async throws -> PodcastUpdateSummary = { activeProgress in
            try await PodcastMutationCoordinator.shared.withExclusive(feedURL: podcastFeed) {
                do {
                    let summary = try await self.performUpdatePodcastWithSummary(
                        podcastFeed,
                        policy: policy,
                        refreshRunID: refreshRunID,
                        silent: silent,
                        resolveExistingMissingDurations: resolveExistingMissingDurations,
                        processNewEpisodesDuringSilentRefresh: processNewEpisodesDuringSilentRefresh,
                        deadline: deadline,
                        initialPage: initialPage,
                        startingAt: startingAt,
                        progress: activeProgress
                    )
                    return summary
                } catch {
                    throw error
                }
            }
        }

        // Imports and page continuations carry a specific validated seed or
        // checkpoint. They still use the mutation lock, but must not join a
        // general refresh that would discard that input.
        if initialPage != nil || startingAt != nil {
            return try await operation(progress)
        }

        let profileScope: String?
        if let currentPodcast = await fetchPodcast(byFeed: podcastFeed) {
            profileScope = accessProfile(
                for: currentPodcast.metaData,
                feedURL: currentPodcast.feed
            )?.id
        } else {
            profileScope = nil
        }

        return try await FeedRefreshCoordinator.shared.run(
            feedURL: podcastFeed,
            profileScope: profileScope,
            intent: .init(
                requiresGET: policy.forceGETRegardlessOfHEAD,
                visible: silent != true,
                resolvesMissingDurations: resolveExistingMissingDurations,
                processesNewEpisodes: processNewEpisodesDuringSilentRefresh,
                deadline: deadline
            ),
            progress: progress,
            operation: operation
        )
    }

    /// Called after a validated credential was saved and the podcast's access
    /// metadata updated (by SubscriptionManager or the settings/detail repair
    /// UI). Clears authentication backoff and the feed's HTTP conditional
    /// validators, marks the credential available, then runs a full-catalogue
    /// refresh that does not stop at already-known episodes, so items missed
    /// while only a restricted catalogue was served are imported. Existing
    /// episodes and user state are preserved by the ordinary import path.
    func completeCredentialRepair(feedURL: URL) async throws -> PodcastUpdateSummary {
        guard let podcast = await fetchPodcast(byFeed: feedURL),
              let storedFeed = podcast.feed else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0)
        }
        let metadata = ensureMetadata(for: podcast)
        let profile = accessProfile(for: metadata, feedURL: storedFeed)
        if let state = blockedCredentialState(for: profile, metadataID: metadata.persistentModelID) {
            return .credentialRepairRequired(
                state,
                skipReason: PodcastUpdateSummary.credentialsUnavailableSkipReason
            )
        }

        metadata.credentialState = .available
        metadata.authenticationRetryAfter = nil
        metadata.lastFeedFailureStatusCode = nil
        metadata.lastFeedFailureMessage = nil
        metadata.feedUpdated = nil
        modelContext.saveIfNeeded()

        // Validators recorded for either the current credential or an earlier
        // unauthenticated fetch must not turn the repair into a 304.
        await PodcastHTTPValidatorStore.shared.invalidate(for: storedFeed, profile: profile)
        await PodcastHTTPValidatorStore.shared.invalidate(for: storedFeed, profile: nil)
        CrashBreadcrumbs.shared.record(
            "podcast_credential_repair_refresh",
            details: "kind=\(profile?.kind.rawValue ?? "none")"
        )

        // `.forceFullFetch` skips HEAD/conditional requests and repairs the
        // catalogue: known episode identifiers do not end the import.
        return try await updatePodcastWithSummary(storedFeed, policy: .forceFullFetch)
    }

    private func preparedCacheContainerForHistoricalCleanup() async -> ModelContainer? {
        let migrationStillNeedsCache = await MainActor.run {
            ModelContainerManager.shared.shouldWriteHistoricalCacheForMigration
        }
        guard migrationStillNeedsCache else { return nil }
        await ModelContainerManager.shared.prepareSplitStores()
        return await MainActor.run { ModelContainerManager.shared.preparedCacheContainer }
    }

    private func performUpdatePodcastWithSummary(
        _ podcastFeed: URL,
        policy: PodcastRefreshRequestPolicy,
        refreshRunID: UUID,
        silent: Bool?,
        resolveExistingMissingDurations: Bool,
        processNewEpisodesDuringSilentRefresh: Bool,
        deadline: Date?,
        initialPage: PreparedPodcastFeedSeed?,
        startingAt: URL?,
        progress: SubscriptionProgressHandler?
    ) async throws -> PodcastUpdateSummary {
        let writerDiagnosticContext = PodcastFeedWriterCorrelationContext(
            runID: refreshRunID,
            hashedFeedID: Self.feedCorrelationID(podcastFeed)
        )
        let refreshSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
        os_signpost(
            .begin,
            log: Self.refreshSignpostLog,
            name: "Podcast feed refresh",
            signpostID: refreshSignpostID
        )
        os_signpost(
            .event,
            log: Self.refreshSignpostLog,
            name: "Podcast refresh correlation",
            signpostID: refreshSignpostID,
            "run_id=%{public}@ feed_id=%{public}@",
            refreshRunID.uuidString as NSString,
            Self.feedCorrelationID(podcastFeed) as NSString
        )
        defer {
            os_signpost(
                .end,
                log: Self.refreshSignpostLog,
                name: "Podcast feed refresh",
                signpostID: refreshSignpostID
            )
        }
        let refreshStartedAt = ContinuousClock.now
        var statusDuration: Duration = .zero
        var endpointResolutionDuration: Duration = .zero
        var downloadAndParseDuration: Duration = .zero
        var databaseDuration: Duration = .zero
        var refreshStage = "snapshot"

        func logRefreshResult(_ result: String) async {
            let totalDuration = refreshStartedAt.duration(to: .now)
            Self.logRefresh(
                "feed=\(podcastFeed.redactedPodcastURLString) "
                    + "run_id=\(refreshRunID.uuidString) "
                    + "feed_id=\(Self.feedCorrelationID(podcastFeed)) "
                    + "result=\(result) "
                    + "stage=\(refreshStage) "
                    + "status=\(Self.milliseconds(statusDuration))ms "
                    + "download_parse=\(Self.milliseconds(downloadAndParseDuration))ms "
                    + "database=\(Self.milliseconds(databaseDuration))ms "
                    + "total=\(Self.milliseconds(totalDuration))ms"
            )
            let outcome: String
            if result.contains("cancelled") {
                outcome = "deferred"
            } else if result.hasPrefix("not-modified") {
                outcome = "unchanged"
            } else if result.contains("failed") {
                outcome = "failed"
            } else if result == "partial" {
                outcome = "partial"
            } else {
                outcome = "committed"
            }
            await PodcastHTTPValidatorStore.shared.recordRefreshOutcome(
                for: podcastFeed, profile: nil, outcome: outcome,
                skipReason: result == "not-modified" ? "unchanged_head" : result == "not-modified-304" ? "http_304" : result.contains("cancelled") ? "cancelled" : nil
            )
            CrashBreadcrumbs.shared.record(
                "podcast_refresh_stage_timing",
                details: "outcome=\(outcome),status_ms=\(Self.milliseconds(statusDuration)),endpoint_ms=\(Self.milliseconds(endpointResolutionDuration)),get_parse_ms=\(Self.milliseconds(downloadAndParseDuration)),persistence_downstream_ms=\(Self.milliseconds(databaseDuration)),total_ms=\(Self.milliseconds(totalDuration))"
            )
        }

        await PodcastHTTPValidatorStore.shared.recordRefreshOutcome(
            for: podcastFeed, profile: nil, outcome: "skipped", skipReason: "subscription_or_access_unavailable"
        )
        try checkRefreshDeadline(deadline)
        let snapshot: PodcastRefreshSnapshot
        do {
            guard let podcast = await fetchPodcast(byFeed: podcastFeed),
                  let feedURL = podcast.feed else {
                return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0)
            }
            guard podcast.isSubscribed else {
                return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0)
            }
            let podcastID = podcast.persistentModelID
            var metadataID = podcast.metaData?.persistentModelID
            if podcast.metaData == nil {
                let metadata = PodcastMetaData()
                modelContext.insert(metadata)
                podcast.metaData = metadata
                modelContext.saveIfNeeded()
                metadataID = metadata.persistentModelID
            }

            let profile = accessProfile(for: podcast.metaData, feedURL: feedURL)
            if let state = blockedCredentialState(for: profile, metadataID: metadataID) {
                return .credentialRepairRequired(
                    state,
                    skipReason: PodcastUpdateSummary.credentialsUnavailableSkipReason
                )
            }
            if policy.forceGETRegardlessOfHEAD == false,
               let metadataID,
               let metadata: PodcastMetaData = modelContext.existingModel(for: metadataID),
               let retryAfter = metadata.authenticationRetryAfter,
               retryAfter > Date() {
                return .credentialRepairRequired(
                    metadata.credentialState == .available ? .needsLogin : metadata.credentialState,
                    skipReason: PodcastUpdateSummary.authenticationBackoffSkipReason
                )
            }

            let liveVerificationHorizon = Date().addingTimeInterval(24 * 60 * 60)
            let liveNeedsGET = podcast.liveItems.contains { item in
                item.status == .live
                    || item.status == .pending
                        && (item.start.map { $0 <= liveVerificationHorizon } ?? true)
            }
            if silent != true, let metadataID,
               let metadata: PodcastMetaData = modelContext.existingModel(for: metadataID) {
                metadata.message = "Refreshing Podcast ..."
                metadata.isUpdating = true
            }
            snapshot = PodcastRefreshSnapshot(
                feedURL: feedURL,
                podcastID: podcastID,
                metadataID: metadataID,
                accessProfile: profile,
                hadSuccessfulImport: podcast.metaData?.lastRefresh != nil,
                title: podcast.title,
                hasTimeSensitiveLiveItem: liveNeedsGET
            )
        }
        let feedURL = snapshot.feedURL
        let podcastIDRef = snapshot.podcastID
        let metaIDRef = snapshot.metadataID
        let accessProfile = snapshot.accessProfile
        let hadSuccessfulImport = snapshot.hadSuccessfulImport
        let titleSnapshot = snapshot.title
        let hasTimeSensitiveLiveItem = snapshot.hasTimeSensitiveLiveItem
        /*
        if let freshPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
            freshPodcast.message = "Refreshing Podcast ..."
        }
         */
        await reportProgress(SubscriptionProgressUpdate(0.12, "Checking feed status"), using: progress)
        try checkRefreshDeadline(deadline)
        var headWasInconclusive = false
        let hasPendingImport = await PodcastEpisodeImportRetryQueue.shared.hasPendingImport(for: feedURL)

        // Probe the saved endpoint before downloading or parsing its body.
        // A successful unchanged HEAD should end this refresh without a GET.
        if policy.performHEAD, !hasPendingImport, startingAt == nil, initialPage?.matches(feedURL) != true {
            refreshStage = "status_check"
            let statusSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
            os_signpost(.begin, log: Self.refreshSignpostLog, name: "Podcast refresh HEAD", signpostID: statusSignpostID)
            let statusStartedAt = ContinuousClock.now
            let feedWasUpdated = await checkIfFeedHasBeenUpdated(feedURL)
            headWasInconclusive = feedWasUpdated == nil
            os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast refresh HEAD", signpostID: statusSignpostID)
            statusDuration = statusStartedAt.duration(to: .now)
            guard policy.shouldGET(
                afterHEADResult: feedWasUpdated,
                hasTimeSensitiveLiveItem: hasTimeSensitiveLiveItem
            ) else {
                print("\(titleSnapshot) not updated")

                if silent != true {
                    if let metaIDRef, let freshMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                        freshMeta.isUpdating = false
                        freshMeta.message = nil
                    }
                    if let freshPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                        freshPodcast.message = nil
                    }
                }
                if let metaIDRef {
                    if let metadata: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                        metadata.lastSuccessfulFeedCheckAt = Date()
                    }
                    if let freshPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                        PodcastReleasePredictor.updateCachedPrediction(for: freshPodcast, after: Date())
                    }
                    modelContext.saveIfNeeded()
                }
                await reportProgress(SubscriptionProgressUpdate(1.0, "Feed already up to date"), using: progress)
                await logRefreshResult("not-modified")
                return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                            outcome: .unchanged, skipReason: "unchanged_head")
            }
            modelContext.saveIfNeeded()
        }
        try checkRefreshDeadline(deadline)

        let recoveryState: ModelContainer?
        if hasPendingImport || (!policy.performHEAD && policy.forceGETRegardlessOfHEAD) {
            recoveryState = await preparedRecoveryUserStateContainer()
        } else {
            recoveryState = nil
        }

        // Only materialize the episode relationship once this refresh is
        // known to need a body. Most unchanged bulk-refresh candidates return
        // from the HEAD path above without touching their episode history.
        let existingEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers
        if let podcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
            existingEpisodeIdentifiers = self.knownEpisodeIdentifiers(for: podcast)
        } else {
            existingEpisodeIdentifiers = KnownPodcastEpisodeIdentifiers()
        }
        // Identity verification still sees the complete local history while a
        // repair parser must continue past known items to fill catalogue gaps.
        let repairsCatalogue = !policy.performHEAD && policy.forceGETRegardlessOfHEAD
        let knownEpisodeIdentifiers = hasPendingImport || repairsCatalogue
            ? KnownPodcastEpisodeIdentifiers() : existingEpisodeIdentifiers

        refreshStage = "endpoint_resolution"

        let conditionalValidator = policy.performHEAD
            && !hasPendingImport
            && policy.forceGETRegardlessOfHEAD == false
            && hasTimeSensitiveLiveItem == false
            && headWasInconclusive
            && hadSuccessfulImport
            && startingAt == nil
            && initialPage == nil
            ? await PodcastHTTPValidatorStore.shared.validated(for: feedURL, profile: accessProfile)
            : nil
        let privacyOverride: Bool?
        if let podcast = await fetchPodcast(byFeed: feedURL),
           podcast.settings?.isEnabled == true {
            privacyOverride = podcast.settings?.networkTrackingProtectionEnabled
        } else {
            privacyOverride = nil
        }
        let feedClient = PodcastHTTPClient(
            transport: URLSessionPodcastHTTPTransport(networkTrackingProtectionEnabled: privacyOverride),
            conditionalFeedURL: conditionalValidator == nil ? nil : feedURL,
            conditionalValidator: conditionalValidator,
            networkTrackingProtectionEnabled: privacyOverride
        )

        // Resolve only the stored feed URL. URLSession may follow an HTTP
        // redirect for this request, but website discovery must not choose a
        // different RSS feed during an ordinary refresh.
        let resolvedEndpoint: URL
        let resolvedAccessProfile: PodcastAccessProfile?
        let resolvedInitialPage: PreparedPodcastFeedSeed?
        if startingAt != nil {
            // A persisted continuation was created from a previously validated
            // feed. Resume at that page instead of downloading the first page
            // again just to repeat endpoint validation.
            resolvedEndpoint = feedURL
            resolvedAccessProfile = accessProfile
            resolvedInitialPage = nil
        } else if let initialPage, initialPage.matches(feedURL) {
            resolvedEndpoint = feedURL
            resolvedAccessProfile = accessProfile
            resolvedInitialPage = initialPage
        } else {
            let endpointSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
            os_signpost(.begin, log: Self.refreshSignpostLog, name: "Podcast endpoint validation", signpostID: endpointSignpostID)
            let endpointStartedAt = ContinuousClock.now
            do {
                let resolvedFeed = try await PodcastRefreshNetworkPreparer.resolveEndpoint(
                    from: feedURL,
                    profile: accessProfile,
                    knownEpisodeIdentifiers: knownEpisodeIdentifiers,
                    client: feedClient
                )
                os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast endpoint validation", signpostID: endpointSignpostID)
                endpointResolutionDuration = endpointStartedAt.duration(to: .now)
                resolvedEndpoint = resolvedFeed.url
                resolvedAccessProfile = accessProfile
                resolvedInitialPage = resolvedFeed.firstPage
            } catch {
                os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast endpoint validation", signpostID: endpointSignpostID)
                endpointResolutionDuration = endpointStartedAt.duration(to: .now)
                if error is PodcastHTTPNotModified, conditionalValidator != nil,
                   let metaIDRef,
                   let metadata: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                    metadata.feedUpdateCheckDate = Date()
                    metadata.lastSuccessfulFeedCheckAt = metadata.feedUpdateCheckDate
                    metadata.feedUpdated = false
                    metadata.isUpdating = false
                    metadata.message = nil
                    if let currentPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                        currentPodcast.message = nil
                        PodcastReleasePredictor.updateCachedPrediction(for: currentPodcast, after: Date())
                    }
                    modelContext.saveIfNeeded()
                    await reportProgress(SubscriptionProgressUpdate(1.0, "Feed already up to date"), using: progress)
                    await logRefreshResult("not-modified-304")
                    return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0,
                                                outcome: .unchanged, skipReason: "http_304")
                }
                let primaryError = error as NSError
                Self.logRefresh(
                    "endpoint_primary_failure feed=\(feedURL.redactedPodcastURLString) "
                        + "error_domain=\(primaryError.domain) error_code=\(primaryError.code) "
                        + "reason=\(Self.safeFeedFailureDescription(error))"
                )
                if error is PodcastFeedResolverError {
                    CrashBreadcrumbs.shared.record(
                        "feed_endpoint_validation_failed",
                        details: "stage=endpoint_validation"
                    )
                }
                if let metaIDRef,
                   let freshMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                    freshMeta.isUpdating = false
                    freshMeta.message = nil
                    if error is CancellationError == false {
                        freshMeta.feedUpdateCheckDate = Date()
                    }
                }
                if let freshPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                    freshPodcast.message = nil
                }
                if error is CancellationError == false, let metaIDRef {
                    recordFeedRefreshFailure(metadataID: metaIDRef, error: error)
                    if let freshMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                        freshMeta.lastFeedFailureMessage = "Feed refresh failed. \(Self.safeFeedFailureDescription(error))"
                    }
                }
                modelContext.saveIfNeeded()
                if error is CancellationError == false {
                    await PodcastEpisodeImportRetryQueue.shared.enqueue(
                        feedURL: feedURL,
                        error: error,
                        retryAfter: Self.retryAfter(from: error)
                    )
                }
                await reportProgress(
                    SubscriptionProgressUpdate(
                        1,
                        error is CancellationError
                            ? "Refresh paused"
                            : "Cannot validate feed — \(Self.safeFeedFailureDescription(error))"
                    ),
                    using: progress
                )
                let failure = error as NSError
                await logRefreshResult(
                    error is CancellationError
                        ? "cancelled"
                        : "endpoint-resolution-failed error_domain=\(failure.domain) error_code=\(failure.code)"
                )
                throw error
            }
        }
        let shouldRedactResolvedEndpoint = resolvedAccessProfile.map { $0.kind != .publicFeed } ?? false
        let persistedResolvedEndpoint = (shouldRedactResolvedEndpoint || resolvedEndpoint.isLikelyPrivatePodcastURL)
            ? resolvedEndpoint.podcastNonSecretURL
            : resolvedEndpoint
        let endpointChanged = persistedResolvedEndpoint != feedURL

        // --- Next await boundary ---
        guard
              let metaIDRef,
              let freshMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef),
              let freshPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) else {
            return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0)
        }
         
        // Safe updates again
        if silent != true {
            freshMeta.message = "Reading Podcast Feed."
            freshPodcast.message = "Reading Podcast Feed."
        }
        await reportProgress(SubscriptionProgressUpdate(0.32, "Downloading and parsing feed"), using: progress)
        try checkRefreshDeadline(deadline)

        do {
            var initialPageNewEpisodeCount = 0
            var initialPageFeedDataChanged = false
            var initialPageInboxEpisodeCount = 0
            var newestImportedPublishDate: Date?
            refreshStage = "initial_page_import"
            if endpointChanged == false,
               let resolvedInitialPage, resolvedInitialPage.matches(resolvedEndpoint),
               // A complete single-page feed is already the whole import. Defer
               // its one database pass until the parse/identity checks below
               // have completed; importing it here and then again in
               // `updateDetails` needlessly touches every episode twice and can
               // keep CloudKit's import background task alive for too long.
               resolvedInitialPage.shouldCommitBeforeContinuation {
                // Make the already validated first page visible and durable
                // before downloading the rest of a large back catalogue.
                let commitCoordinator = PodcastFeedCommitCoordinator.shared
                try await commitCoordinator.acquire(context: writerDiagnosticContext)
                guard let seedPodcast: Podcast = modelContext.existingModel(for: podcastIDRef),
                      seedPodcast.feed == feedURL else {
                    await commitCoordinator.release()
                    return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0)
                }
                do {
                    try checkRefreshDeadline(deadline)
                    let seedFeed = try resolvedInitialPage.feed.importDictionary
                    let seedImport = knownEpisodeIdentifiers.stoppingAtFirstKnownEpisode(
                        in: seedFeed
                    )
                    let seedImportResult = try await updateDetails(
                        seedPodcast,
                        fullPodcast: seedImport,
                        silent: true,
                        resolveExistingMissingDurations: false,
                        processNewEpisodesDuringSilentRefresh: false,
                        deadline: deadline,
                        writerAlreadyHeld: true,
                        deferAutomaticDownloadPolicy: true, deferCommit: true,
                        recoveryUserStateContainer: recoveryState, previousFeedURL: feedURL,
                    )
                    initialPageNewEpisodeCount = seedImportResult.newEpisodeCount
                    initialPageFeedDataChanged = seedImportResult.feedDataChanged
                    initialPageInboxEpisodeCount = seedImportResult.inboxEpisodeCount
                    newestImportedPublishDate = seedImportResult.newestImportedPublishDate
                    let seedPostCreationURLs = seedImportResult.postCreationEpisodeURLs
                    try modelContext.commitChangesIfNeeded()
                    await commitCoordinator.release()
                    await fillMissingDurations(seedImportResult.missingDurationEpisodes, deadline: deadline)
                    await publishFeedImportInvalidations(
                        newEpisodeCount: seedImportResult.newEpisodeCount,
                        feed: feedURL
                    )
                    await processCommittedNewEpisodes(
                        seedPostCreationURLs,
                        sendNotifications: silent != true || processNewEpisodesDuringSilentRefresh
                    )
                } catch {
                    modelContext.rollback()
                    await commitCoordinator.release()
                    throw error
                }
                if let checkpoint = resolvedInitialPage.nextPageURL {
                    await PodcastEpisodeImportRetryQueue.shared.checkpoint(
                        feedURL: feedURL,
                        resumeURL: checkpoint
                    )
                }
            }

            // Parse XML
            refreshStage = "feed_parse"
            let downloadAndParseStartedAt = ContinuousClock.now
            let parseSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
            os_signpost(.begin, log: Self.refreshSignpostLog, name: "Podcast refresh GET and parse", signpostID: parseSignpostID)
            let preparedOutcome: PodcastRefreshNetworkPreparer.Outcome
            do {
                preparedOutcome = try await PodcastRefreshNetworkPreparer.preparePages(
                    from: resolvedEndpoint,
                    knownEpisodeIdentifiers: knownEpisodeIdentifiers,
                    profile: resolvedAccessProfile,
                    firstPage: startingAt == nil ? resolvedInitialPage : nil,
                    startingAt: startingAt,
                    client: feedClient, deadline: deadline
                )
                os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast refresh GET and parse", signpostID: parseSignpostID)
            } catch {
                os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast refresh GET and parse", signpostID: parseSignpostID)
                throw error
            }
            let preparedFeed = preparedOutcome.feed
            downloadAndParseDuration = downloadAndParseStartedAt.duration(to: .now)
            try checkRefreshDeadline(deadline)

            let commitCoordinator = PodcastFeedCommitCoordinator.shared
            let writerWaitStartedAt = ContinuousClock.now
            try await commitCoordinator.acquire(context: writerDiagnosticContext)
            var writerHeld = true
            defer {
                if writerHeld { Task { await commitCoordinator.release() } }
            }
            os_signpost(
                .event,
                log: Self.refreshSignpostLog,
                name: "Podcast feed writer acquired",
                "wait_ms=%{public}lld buffered_bytes=%{public}lld",
                Self.milliseconds(writerWaitStartedAt.duration(to: .now)),
                Int64(preparedFeed.bufferedByteCount)
            )
            try checkRefreshDeadline(deadline)
            let fullPodcast = try preparedFeed.importDictionary

            guard
                let finalMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef),
                let finalPodcast: Podcast = modelContext.existingModel(for: podcastIDRef),
                finalPodcast.feed == feedURL
            else {
                return PodcastUpdateSummary(didUpdateFeed: false, newEpisodeCount: 0)
            }

            refreshStage = "identity_verification"
            if endpointChanged, existingEpisodeIdentifiers.isEmpty == false {
                // This is content returned by an HTTP redirect from the saved
                // URL. Verify it against known playable episodes, while
                // leaving the saved subscription URL unchanged.
                let stoppedAtKnownEpisode = resolvedInitialPage?.didStopAtKnownEpisode == true
                    || (fullPodcast["didStopAtKnownEpisode"] as? Bool == true)
                let identityVerified: Bool
                if stoppedAtKnownEpisode {
                    identityVerified = true
                } else {
                    identityVerified = recoveredEndpointMatchesExistingPodcast(
                        fullPodcast,
                        knownEpisodeIdentifiers: existingEpisodeIdentifiers
                    )
                }
                guard identityVerified else {
                    CrashBreadcrumbs.shared.record(
                        "feed_endpoint_recovery_failed",
                        details: "stage=identity_verification"
                    )
                    throw PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified
                }
            }

            let importPodcast = knownEpisodeIdentifiers.stoppingAtFirstKnownEpisode(in: fullPodcast)

            // Update podcast details safely
            if silent != true {
                finalMeta.message = "Updating Podcast details"
                finalPodcast.message = "Updating Podcast details"
            }
            await reportProgress(SubscriptionProgressUpdate(0.56, "Updating podcast details"), using: progress)

            refreshStage = "episode_import"
            let databaseStartedAt = ContinuousClock.now
            let writeSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
            os_signpost(.begin, log: Self.refreshSignpostLog, name: "Podcast refresh store commit", signpostID: writeSignpostID)
            let importResult: PodcastEpisodeImportResult
            do {
                importResult = try await updateDetails(
                    finalPodcast,
                    fullPodcast: importPodcast,
                    silent: silent,
                    resolveExistingMissingDurations: resolveExistingMissingDurations,
                    processNewEpisodesDuringSilentRefresh: processNewEpisodesDuringSilentRefresh,
                    deadline: deadline,
                    progress: progress,
                    writerAlreadyHeld: true,
                    deferAutomaticDownloadPolicy: true, deferCommit: true,
                    recoveryUserStateContainer: recoveryState, previousFeedURL: feedURL,
                    inboxLimit: PodcastEpisodeImportResult.inboxLimitPerRefresh - initialPageInboxEpisodeCount
                )
                os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast refresh store commit", signpostID: writeSignpostID)
            } catch {
                os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast refresh store commit", signpostID: writeSignpostID)
                throw error
            }
            let newEpisodeCount = importResult.newEpisodeCount
            let totalNewEpisodeCount = initialPageNewEpisodeCount + newEpisodeCount
            if let importedDate = importResult.newestImportedPublishDate {
                newestImportedPublishDate = max(newestImportedPublishDate ?? .distantPast, importedDate)
            }

            var enrichmentSources: [String] = []
            if let description = importPodcast["description"] as? String {
                enrichmentSources.append(description)
            }
            if let episodes = importPodcast["episodes"] as? [[String: Any]] {
                for episode in episodes {
                    if let content = episode["content"] as? String {
                        enrichmentSources.append(content)
                    }
                    if let description = episode["description"] as? String {
                        enrichmentSources.append(description)
                    }
                }
            }
            if silent != true {
                finalPodcast.message = nil
                finalMeta.message = nil
                finalMeta.isUpdating = false
            }
            refreshStage = "finalization"
            finalMeta.feedUpdated = true
            let importIsPartial = preparedOutcome.isPartial
            CrashBreadcrumbs.shared.record(
                "feed_refresh_import_completed",
                details: "new_episodes=\(totalNewEpisodeCount),partial=\(importIsPartial)"
                    + ",profile=\(accessProfile?.kind.rawValue ?? "none")"
                    + ",parsed_items=\((fullPodcast["episodes"] as? [[String: Any]])?.count ?? 0)"
                    + ",import_items=\((importPodcast["episodes"] as? [[String: Any]])?.count ?? 0)"
            )
            if importIsPartial {
                finalMeta.feedUpdated = false
                finalMeta.lastFeedFailureDate = Date()
                finalMeta.lastFeedFailureMessage = "Episode import is incomplete and needs to resume."
                CrashBreadcrumbs.shared.record(
                    "feed_import_partial",
                    details: "resume_available=\((fullPodcast["resumeURL"] as? String) != nil)"
                )
                let resumeURL = (fullPodcast["resumeURL"] as? String).flatMap(URL.init(string:))
                if let resumeURL {
                    await PodcastEpisodeImportRetryQueue.shared.enqueue(
                        feedURL: feedURL,
                        resumeURL: resumeURL
                    )
                } else {
                    // A partial body without a safe continuation is still
                    // unfinished work. Retry the original endpoint with the
                    // existing bounded backoff instead of trusting validators.
                    await PodcastEpisodeImportRetryQueue.shared.enqueue(feedURL: feedURL)
                }
            } else {
                recordFeedRefreshSuccess(metadataID: finalMeta.persistentModelID)
                await updateLastRefresh(for: finalMeta.persistentModelID)
            }
            let predictionDate = Date()
            PodcastReleasePredictor.updateCachedPrediction(
                for: finalPodcast,
                after: predictionDate,
                newestCommittedPublishDate: newestImportedPublishDate,
                forceRecompute: true
            )
            try modelContext.commitChangesIfNeeded()
            if !importIsPartial {
                await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: feedURL)
            }
            writerHeld = false
            await commitCoordinator.release()
            await fillMissingDurations(importResult.missingDurationEpisodes, deadline: deadline)
            await publishFeedImportInvalidations(newEpisodeCount: newEpisodeCount, feed: feedURL)
            if initialPageFeedDataChanged || importResult.feedDataChanged {
                await EpisodeActor(modelContainer: modelContainer).applyAutomaticDownloadPolicy(for: feedURL)
            }
            await processCommittedNewEpisodes(
                importResult.postCreationEpisodeURLs,
                sendNotifications: silent != true || processNewEpisodesDuringSilentRefresh
            )
            await ShownoteEnrichmentService.shared.enqueue(htmlSources: enrichmentSources)
            if importIsPartial {
                await PodcastHTTPValidatorStore.shared.invalidate(for: feedURL, profile: accessProfile)
            } else {
                await PodcastHTTPValidatorStore.shared.commit(for: feedURL, profile: accessProfile)
            }
            await reconcileLiveNotifications(for: finalPodcast)
            databaseDuration = databaseStartedAt.duration(to: .now)
            await reportProgress(
                SubscriptionProgressUpdate(1.0, importIsPartial ? "Subscribed — import needs retry" : "Subscription complete"),
                using: progress
            )
            await logRefreshResult(importIsPartial ? "partial" : "updated")

            return PodcastUpdateSummary(
                didUpdateFeed: true,
                newEpisodeCount: totalNewEpisodeCount,
                isPartial: importIsPartial
            )
        } catch is CancellationError {
            modelContext.rollback()
            if silent != true {
                if let cancelledMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                    cancelledMeta.isUpdating = false
                    cancelledMeta.message = nil
                }
                if let cancelledPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                    cancelledPodcast.message = nil
                }
                modelContext.saveIfNeeded()
            }
            await reportProgress(SubscriptionProgressUpdate(1.0, "Refresh paused"), using: progress)
            await logRefreshResult("cancelled")
            throw CancellationError()
        } catch {
            modelContext.rollback()
            let nsError = error as NSError
            print(
                "Podcast refresh failed for \(feedURL.redactedPodcastURLString):",
                "domain=\(nsError.domain)",
                "code=\(nsError.code)",
                "description=\(Self.safeFeedFailureDescription(error))"
            )
            CrashBreadcrumbs.shared.record(
                "feed_refresh_failed",
                details: "stage=\(refreshStage),http_status=\(Self.feedFailureStatusCode(from: error).map { String($0) } ?? "unavailable")"
            )
            if let failedMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                failedMeta.isUpdating = false
                if silent != true {
                    failedMeta.message = nil
                }
                failedMeta.feedUpdateCheckDate = Date()
                failedMeta.feedUpdated = nil
            }
            recordFeedRefreshFailure(metadataID: metaIDRef, error: error)
            if let failedMeta: PodcastMetaData = modelContext.existingModel(for: metaIDRef) {
                failedMeta.lastFeedFailureMessage = "Episode import failed. \(Self.safeFeedFailureDescription(error))"
            }
            if silent != true, let failedPodcast: Podcast = modelContext.existingModel(for: podcastIDRef) {
                failedPodcast.message = nil
            }
            modelContext.saveIfNeeded()
            await PodcastEpisodeImportRetryQueue.shared.enqueue(
                feedURL: feedURL,
                error: error,
                retryAfter: Self.retryAfter(from: error)
            )
            await reportProgress(
                SubscriptionProgressUpdate(1.0, "Refresh failed — \(Self.safeFeedFailureDescription(error))"),
                using: progress
            )
            await logRefreshResult("failed error_domain=\(nsError.domain) error_code=\(nsError.code)")
            throw error
        }
    }

    /// Run queueing and other post-creation work only after the feed graph is
    /// durable and its global writer is free. The task captures stable URLs,
    /// never SwiftData models, and is detached so refresh cancellation or a
    /// background expiration after commit cannot discard already committed work.
    private func processCommittedNewEpisodes(
        _ episodeURLs: [URL],
        sendNotifications: Bool
    ) async {
        guard episodeURLs.isEmpty == false else { return }
        let container = modelContainer
        let batches = stride(from: 0, to: episodeURLs.count, by: 100).map { start in
            Array(episodeURLs[start..<min(start + 100, episodeURLs.count)])
        }
        await Task.detached(priority: .utility) {
            let actor = EpisodeActor(modelContainer: container)
            for batch in batches {
                for url in batch {
                    await actor.processAfterCreation(
                        episodeURL: url,
                        sendNotification: sendNotifications
                    )
                }
            }
        }.value
    }

    private func reconcileLiveNotifications(for podcast: Podcast) async {
        guard let feed = podcast.feed else { return }
        let descriptor = FetchDescriptor<PodcastSettings>(
            predicate: #Predicate<PodcastSettings> { $0.title == "de.holgerkrupp.podbay.queue" }
        )
        let globalSettings = try? modelContext.fetch(descriptor).first
        let featureEnabled = globalSettings?.showLivePodcasts != false
        await NotificationManager.shared.reconcileLiveNotifications(
            podcastFeed: feed,
            podcastTitle: podcast.title,
            liveItems: podcast.liveItems,
            featureEnabled: featureEnabled
        )
    }

    private func publishFeedImportInvalidations(newEpisodeCount: Int, feed: URL) async {
        let podcastID = await fetchPodcast(byFeed: feed)?.persistentModelID
        await InboxChangeBroadcaster.notifyInboxDidChange()
        await PodcastFeedImportInvalidationBroadcaster.notify()
        await MainActor.run {
            ModelContainerManager.shared.playlistFeedDidCommit(feed, in: modelContainer)
            NotificationCenter.default.post(
                name: .podcastFeedImportDidCommit,
                object: feed,
                userInfo: podcastID.map { ["podcastID": $0] }
            )
        }
    }
    
    func updateDetails(
        _ podcast: Podcast,
        fullPodcast: [String : Any],
        silent: Bool? = false,
        resolveExistingMissingDurations: Bool = true,
        processNewEpisodesDuringSilentRefresh: Bool = false,
        deadline: Date? = nil,
        progress: SubscriptionProgressHandler? = nil,
        writerAlreadyHeld: Bool = false,
        deferAutomaticDownloadPolicy: Bool = false,
        deferCommit: Bool = false,
        recoveryUserStateContainer: ModelContainer? = nil,
        previousFeedURL: URL? = nil,
        inboxLimit: Int = PodcastEpisodeImportResult.inboxLimitPerRefresh
    ) async throws -> PodcastEpisodeImportResult {
        let commitCoordinator = PodcastFeedCommitCoordinator.shared
        if writerAlreadyHeld == false {
            let writerWaitStartedAt = ContinuousClock.now
            try await commitCoordinator.acquire()
            let writerWait = writerWaitStartedAt.duration(to: .now)
            os_signpost(
                .event,
                log: Self.refreshSignpostLog,
                name: "Podcast feed writer acquired",
                "wait_ms=%{public}lld",
                Self.milliseconds(writerWait)
            )
        }
        defer {
            if writerAlreadyHeld == false {
                Task { await commitCoordinator.release() }
            }
        }
        try Task.checkCancellation()
        try checkRefreshDeadline(deadline)
        let detailsSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
        os_signpost(.begin, log: Self.refreshSignpostLog, name: "Podcast updateDetails", signpostID: detailsSignpostID)
        defer {
            os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast updateDetails", signpostID: detailsSignpostID)
        }
        print("updateDetails for \(podcast.title)")
        var didFinish = false
        defer { if !didFinish { modelContext.rollback() } }
        var importResult = PodcastEpisodeImportResult()
        var feedDataChanged = false
        let recoveryStateContext = recoveryUserStateContainer.map { ModelContext($0) }

        podcast.title = fullPodcast["title"] as? String ?? ""
        podcast.author = fullPodcast["itunes:author"] as? String
        podcast.desc = fullPodcast["description"] as? String
        podcast.copyright = fullPodcast["copyright"] as? String
        podcast.language = fullPodcast["language"] as? String
        podcast.link = URL(string: fullPodcast["link"] as? String ?? "")
        if let imageURL = fullPodcast["coverImage"] as? String {
            podcast.imageURL = URL(string: imageURL)
        }
        podcast.lastBuildDate = Date.dateFromRFC1123(
            dateString: fullPodcast["lastBuildDate"] as? String ?? ""
        )

        if silent != true {
            podcast.metaData?.message = "Updating Podcast details"
            podcast.message = "Updating Podcast details"
        }

        if let fundingArr = fullPodcast["funding"] as? [[String: String]] {
            podcast.funding = fundingArr.compactMap { dict in
                guard let string = dict["url"], let url = URL(string: string), let label = dict["label"] else { return nil }
                return FundingInfo(url: url, label: label)
            }
        } else if let fundingArr = fullPodcast["funding"] as? [FundingInfo] {
            podcast.funding = fundingArr
        }

        if let socialArr = fullPodcast["socialInteract"] as? [[String: Any]] {
            podcast.social = socialArr.compactMap { dict in
                guard
                    let proto = dict["protocol"] as? String,
                    let uriStr = dict["uri"] as? String,
                    let uri = URL(string: uriStr)
                else { return nil }
                let accountId = dict["accountId"] as? String
                let accountUrlString = dict["accountUrl"] as? String
                let accountURL = accountUrlString.flatMap(URL.init(string:))
                let priority = dict["priority"] as? Int
                return SocialInfo(url: uri, socialprotocol: proto, accountId: accountId, accountURL: accountURL, priority: priority)
            }
        } else if let socialArr = fullPodcast["socialInteract"] as? [SocialInfo] {
            podcast.social = socialArr
        }

        if let peopleArr = fullPodcast["people"] as? [[String: Any]] {
            podcast.people = peopleArr.compactMap { dict in
                guard let name = dict["name"] as? String, !name.isEmpty else { return nil }
                let role = dict["role"] as? String
                let href = (dict["href"] as? String).flatMap(URL.init(string:))
                let img = (dict["img"] as? String).flatMap(URL.init(string:))
                return PersonInfo(name: name, role: role, href: href, img: img)
            }
        } else if let peopleArr = fullPodcast["people"] as? [PersonInfo] {
            podcast.people = peopleArr
        }

        if let alternativeFeeds = fullPodcast["alternativeFeeds"] as? [[String: String]] {
            var seen = Set<URL>()
            podcast.alternativeFeeds = alternativeFeeds.compactMap { dict in
                guard
                    let urlString = dict["url"],
                    let url = URL(string: urlString, relativeTo: podcast.feed)?.absoluteURL,
                    seen.insert(url).inserted
                else { return nil }

                return PodcastAlternativeFeed(
                    url: url,
                    title: dict["title"],
                    type: dict["type"]
                )
            }
        } else if let alternativeFeeds = fullPodcast["alternativeFeeds"] as? [PodcastAlternativeFeed] {
            podcast.alternativeFeeds = alternativeFeeds
        } else {
            podcast.alternativeFeeds = []
        }

        if let optionalTags = fullPodcast["optionalTags"] as? PodcastNamespaceOptionalTags,
           optionalTags.isEmpty == false {
            podcast.optionalTags = optionalTags
        } else {
            podcast.optionalTags = nil
        }

        if let episodesData = fullPodcast["episodes"] as? [[String: Any]] {
            if silent != true {
                podcast.metaData?.message = "Updating Podcast Episodes"
                podcast.message = "Updating Podcast Episodes"
            }
            await reportProgress(SubscriptionProgressUpdate(0.7, "Creating database entries"), using: progress)

            let totalEpisodes = max(episodesData.count, 1)
            let progressStep = max(1, episodesData.count / 100)
            let podcastTitle = podcast.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let progressPodcastTitle = podcastTitle.isEmpty ? "podcast" : podcastTitle
            // Silence controls UI and notification behavior. It must not
            // change classification. The persisted subscription date applies
            // equally to first imports, pagination, retries and later refreshes.
            let shouldProcessNewEpisodes = podcast.metaData?.isSubscribed == true
                && podcast.metaData?.subscriptionDate != nil
            let existingLookups = try existingEpisodeLookupMaps(
                for: podcast,
                matching: episodesData
            )
            var existingEpisodesByGUID = existingLookups.byGUID
            var existingEpisodesByURL = existingLookups.byURL

            // The feed-scoped maps cover the normal path. Only identities
            // which could not match that podcast are eligible for the legacy
            // orphan/relink path, and those misses are fetched once in
            // bounded batches for the whole import.
            var unresolvedIdentifiers = Set<String>()
            var unresolvedURLs = Set<URL>()
            for episodeData in episodesData {
                let identifier = episodeIdentifier(from: episodeData)
                let episodeURL = episodeURL(from: episodeData)
                let hasFeedScopedMatch = identifier.flatMap({ existingEpisodesByGUID[$0] }) != nil
                    || episodeURL.flatMap({ existingEpisodesByURL[$0] }) != nil
                guard hasFeedScopedMatch == false else { continue }
                if let identifier {
                    unresolvedIdentifiers.insert(identifier)
                }
                if let episodeURL {
                    unresolvedURLs.insert(episodeURL)
                }
            }
            let globalEpisodeLookups = try globalEpisodeLookupCache(
                identifiers: unresolvedIdentifiers,
                urls: unresolvedURLs
            )
            var globalCacheHits = 0
            var globalCacheMisses = 0
            var newlyPublishedEpisodes: [Episode] = []

            for (index, episodeData) in episodesData.enumerated() {
                // Commit the feed graph as one transaction. Failure must not
                // leave a saved prefix that masks the rest on a known-item retry.
                if index == 0 || index % progressStep == 0 || index == episodesData.count - 1 {
                    let episodeProgress = 0.7 + (Double(index) / Double(totalEpisodes)) * 0.25
                    await reportProgress(
                        SubscriptionProgressUpdate(
                            episodeProgress,
                            "Importing episodes for \(progressPodcastTitle) \(index + 1)/\(episodesData.count)"
                        ),
                        using: progress
                    )
                }

                let episodeIdentifier = episodeIdentifier(from: episodeData)
                let candidateEpisodeURL = episodeURL(from: episodeData)

                if let existingEpisode = episodeIdentifier.flatMap({ existingEpisodesByGUID[$0] })
                    ?? candidateEpisodeURL.flatMap({ existingEpisodesByURL[$0] }) {
                    if existingEpisode.hasSameFeedData(as: episodeData) {
                        continue
                    }
                    feedDataChanged = true
                    existingEpisode.update(from: episodeData)
                    existingEpisode.refreshFeedExternalFiles(from: episodeData)
                    existingEpisode.refreshOptionalTags(from: episodeData)
                    if let publishDate = existingEpisode.publishDate {
                        importResult.newestImportedPublishDate = max(
                            importResult.newestImportedPublishDate ?? .distantPast,
                            publishDate
                        )
                    }
                    if let guid = existingEpisode.guid, guid.isEmpty == false {
                        existingEpisodesByGUID[guid] = existingEpisode
                    }
                    if let url = existingEpisode.url {
                        existingEpisodesByURL[url] = existingEpisode
                    }
                    if silent != true, resolveExistingMissingDurations {
                        await fillMissingRemoteMP3DurationIfNeeded(
                            episodeID: existingEpisode.persistentModelID,
                            episodeURL: existingEpisode.url,
                            currentDuration: existingEpisode.duration
                        )
                    }
                    continue
                }

                if let relinkedEpisode = globalEpisodeLookups.episode(
                    identifier: episodeIdentifier,
                    episodeURL: candidateEpisodeURL
                ),
                   podcast.feed != nil {
                    globalCacheHits += 1
                    feedDataChanged = true
                    print("reusing existing episode: \(episodeData["title"] as? String ?? "")")
                    linkEpisodeToPodcast(
                        relinkedEpisode,
                        to: podcast,
                        savesImmediately: false
                    )
                    refreshFeedExternalFiles(
                        for: relinkedEpisode,
                        from: episodeData,
                        savesImmediately: false
                    )
                    if let publishDate = relinkedEpisode.publishDate {
                        importResult.newestImportedPublishDate = max(
                            importResult.newestImportedPublishDate ?? .distantPast,
                            publishDate
                        )
                    }
                    if let guid = relinkedEpisode.guid, guid.isEmpty == false {
                        existingEpisodesByGUID[guid] = relinkedEpisode
                    }
                    if let url = relinkedEpisode.url {
                        existingEpisodesByURL[url] = relinkedEpisode
                    }
                    if silent != true,
                       resolveExistingMissingDurations,
                       relinkedEpisode.url != nil {
                        await fillMissingRemoteMP3DurationIfNeeded(
                            episodeID: relinkedEpisode.persistentModelID,
                            episodeURL: relinkedEpisode.url,
                            currentDuration: relinkedEpisode.duration
                        )
                    }

                    continue
                }

                let wasGlobalLookupCandidate = episodeIdentifier.map(unresolvedIdentifiers.contains) ?? false
                    || candidateEpisodeURL.map(unresolvedURLs.contains) ?? false
                if wasGlobalLookupCandidate {
                    globalCacheMisses += 1
                }

                print("new episode: \(episodeData["title"] as? String ?? "")")
                guard let episode = Episode(from: episodeData, podcast: podcast) else { continue }

                print("newly created")
                modelContext.insert(episode)
                feedDataChanged = true
                importResult.newEpisodeCount += 1
                if let publishDate = episode.publishDate {
                    importResult.newestImportedPublishDate = max(
                        importResult.newestImportedPublishDate ?? .distantPast,
                        publishDate
                    )
                }
                if let guid = episode.guid, guid.isEmpty == false {
                    existingEpisodesByGUID[guid] = episode
                }
                if let url = episode.url {
                    existingEpisodesByURL[url] = episode
                }
                let classification = PodcastEpisodeImportClassification.classify(
                    publishDate: episode.publishDate,
                    subscriptionDate: episode.podcast?.metaData?.subscriptionDate
                )
                if let recoveryStateContext {
                    try StoreSplitCompatibilityProjectionService.applySyncedState(
                        to: episode, previousFeedURL: previousFeedURL,
                        userState: recoveryStateContext
                    )
                } else if StoreRuntimeProjection.isLibraryBackfillPending,
                   let userState = StoreRuntimeProjection.fillUserStateContainer {
                    StoreSplitCompatibilityProjectionService.applySyncedState(
                        to: episode,
                        id: episode.stableEpisodeIdentityKey,
                        userState: ModelContext(userState)
                    )
                }
                if shouldProcessNewEpisodes,
                   episode.duration == nil || episode.duration == 0,
                   episode.url?.pathExtension.lowercased() == "mp3" {
                    importResult.missingDurationEpisodes.append(episode.persistentModelID)
                }

                let alreadyConsumed = episode.metaData?.isArchived == true
                    || episode.metaData?.isHistory == true || episode.metaData?.completionDate != nil
                    || episode.isPlayed
                if alreadyConsumed {
                    episode.metaData?.setInboxMembership(false)
                } else if shouldProcessNewEpisodes {
                    // An episode this old that only now shows up in a feed is not
                    // news, even if it postdates a long-standing subscription.
                    let isLongPublished = episode.publishDate.map {
                        Date().timeIntervalSince($0) > 90 * 24 * 60 * 60
                    } ?? false
                    if classification == .backCatalog || isLongPublished
                        || StoreRuntimeProjection.isLibraryBackfillPending {
                        print("episode is old")
                        suppressFromInbox(episode, reason: .backCatalogImport)

                    } else {
                        print("episode is new")
                        newlyPublishedEpisodes.append(episode)
                    }
                } else {
                    suppressFromInbox(episode, reason: .backCatalogImport)
                }
            }

            // Feed order is not guaranteed, so pick the newest after the loop.
            // The rest get neither the Inbox nor post-creation processing.
            newlyPublishedEpisodes.sort {
                ($0.publishDate ?? .distantPast) > ($1.publishDate ?? .distantPast)
            }
            let inboxEpisodes = newlyPublishedEpisodes.prefix(max(0, inboxLimit))
            for episode in newlyPublishedEpisodes.dropFirst(inboxEpisodes.count) {
                suppressFromInbox(episode, reason: .backCatalogImport)
            }
            importResult.inboxEpisodeCount = inboxEpisodes.count
            importResult.postCreationEpisodeURLs += inboxEpisodes.compactMap(\.url)

            if unresolvedIdentifiers.isEmpty == false || unresolvedURLs.isEmpty == false {
                let feedID = podcast.feed.map { Self.feedCorrelationID($0) } ?? "unknown"
                Self.logRefresh(
                    "feed_id=\(feedID) "
                        + "episode_lookup current_queries=\(existingLookups.queryCount) "
                        + "current_rows=\(existingLookups.rowCount) "
                        + "global_queries=\(globalEpisodeLookups.queryCount) "
                        + "global_rows=\(globalEpisodeLookups.rowCount) "
                        + "cache_hits=\(globalCacheHits) "
                        + "cache_misses=\(globalCacheMisses) "
                        + "ambiguous=\(globalEpisodeLookups.ambiguityCount)"
                )
            }

            await reportProgress(SubscriptionProgressUpdate(0.96, "Finalizing library updates"), using: progress)

            if !deferCommit { try modelContext.commitChangesIfNeeded() }
            if feedDataChanged, !deferCommit, deferAutomaticDownloadPolicy == false, Task.isCancelled == false,
               deadline.map({ Date() < $0 }) ?? true,
               let podcastFeed = podcast.feed {
                await EpisodeActor(modelContainer: modelContainer).applyAutomaticDownloadPolicy(for: podcastFeed)
            }
        }

        // Feed parsing updates the durable library directly; persist even when
        // no new episodes were inserted so metadata-only refreshes are durable.

        if !deferCommit { try modelContext.commitChangesIfNeeded() }
        didFinish = true
        importResult.feedDataChanged = feedDataChanged

        return importResult
    }

    func createPodcast(
        from url: URL,
        progress: SubscriptionProgressHandler? = nil
    ) async throws -> PersistentIdentifier {
        await reportProgress(SubscriptionProgressUpdate(0.02, "Resolving podcast feed"), using: progress)
        let resolvedFeed: PodcastFeed
        switch try await PodcastFeedResolver.resolve(url: url, allowAuthenticationPrompt: false) {
        case .podcast(let feed): resolvedFeed = feed
        case .requiresBasicAuth, .requiresBearerToken:
            throw PodcastFeedResolverError.authenticationRequired(url)
        }
        if url.user != nil || url.password != nil {
            let basic = url.podcastBasicCredential
            resolvedFeed.accessCredential = .httpBasic(username: basic.username, password: basic.password)
            resolvedFeed.accessKind = .httpBasic
        } else if url.isLikelyPrivatePodcastURL {
            resolvedFeed.accessCredential = .privateURL(url)
            resolvedFeed.accessKind = .privateURL
        }
        return try await SubscriptionManager(modelContainer: modelContainer).addToLibrary(
            resolvedFeed,
            subscribe: true,
            feedWasValidated: true,
            progress: progress
        )
    }
    
    func archiveEpisodes(of podcastID: PersistentIdentifier) async throws {
        // Snapshot URLs in this context before the first suspension. The
        // podcast relationship can be invalidated while the episode actor is
        // archiving a previous item.
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              let feed = podcast.feed else { return }
        let episodeURLs = (try? modelContext.fetch(FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.podcast?.feed == feed }
        )))?.compactMap(\.url) ?? []

        let episodeActor = EpisodeActor(modelContainer: modelContainer)
        for episodeURL in episodeURLs {
            try Task.checkCancellation()
            let outcome = await episodeActor.archiveEpisode(episodeURL)
            guard outcome != .failed else {
                throw NSError(
                    domain: "PodcastClient.EpisodeArchive",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "One or more episodes could not be archived."]
                )
            }
        }
    }
    
    func removeEpisodesFromInbox(episodeURLs: [URL?]) async throws {
        try await EpisodeActor(modelContainer: modelContainer)
            .removeEpisodesFromInbox(episodeURLs: episodeURLs.compactMap { $0 })
    }
    
    func unarchiveEpisode(_ episodeID: PersistentIdentifier) async throws {
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return }
        guard let episodeURL = episode.url else { return }
        let outcome = await EpisodeActor(modelContainer: modelContainer)
            .unarchiveEpisode(episodeURL)
        guard outcome != .failed else {
            throw NSError(
                domain: "PodcastClient.EpisodeArchive",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The episode could not be unarchived."]
            )
        }
    }
    
    func deleteEpisode(_ episodeID: PersistentIdentifier) async throws {
        // Read the values needed for file cleanup in one synchronous turn, then
        // reacquire the row after the file operation. No model instance crosses
        // the await boundary.
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return }
        let source = episode.source
        let episodeURL = episode.url
        if let episodeURL {
            await Player.shared.prepareForLibraryDeletion(episodeURLs: [episodeURL])
        }
        if source != .sideLoaded {
            let outcome = await EpisodeActor(modelContainer: modelContainer).deleteFile(episodeURL: episodeURL)
            guard outcome == .removed || outcome == .alreadyMissing else {
                throw NSError(
                    domain: "PodcastClient.EpisodeDeletion",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "The episode media could not be removed from this device."]
                )
            }
        }
        let cache = await preparedCacheContainerForHistoricalCleanup()
        guard let currentEpisode: Episode = modelContext.existingModel(for: episodeID) else { return }
        // Remove the durable copy first: otherwise the next launch's rebuild
        // would bring the episode back.
        if let cache {
            try StoreSplitFeedCacheWriter.deleteEpisode(
                identity: currentEpisode.stableEpisodeIdentity,
                cacheContainer: cache
            )
        }
        currentEpisode.playSessions?.forEach { $0.detachFromEpisode() }
        modelContext.delete(currentEpisode)
        try modelContext.save()
    }
    
    func deletePodcast(_ podcastID: PersistentIdentifier) async throws {
        guard let feedURL = modelContext.existingModel(for: podcastID)?.feed else { return }

        try await PodcastMutationCoordinator.shared.withExclusive(feedURL: feedURL) {
            try await self.performDeletePodcast(podcastID)
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .spotlightLibraryDidChange, object: nil)
        }
    }

    private func performDeletePodcast(_ podcastID: PersistentIdentifier) async throws {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              let feedURL = podcast.feed else { return }
        let profile = storedPodcastAccessProfile(for: podcast)

        // A duplicate shares its feed's cache, download folder and subscription
        // record with the row that stays. Removing those for one copy would
        // unsubscribe the podcast on every device.
        let feedKeys = feedURL.podcastFeedComparisonKeys
        let sameFeedPodcasts = try modelContext.fetch(FetchDescriptor<Podcast>()).filter { other in
            other.persistentModelID != podcastID
                && other.feed.map { $0.podcastFeedComparisonKeys.isDisjoint(with: feedKeys) == false } == true
        }
        let sharesFeedData = sameFeedPodcasts.isEmpty == false
        let staysSubscribed = sameFeedPodcasts.contains { $0.metaData?.isSubscribed != false }
        if let imageURL = podcast.imageURL {
            // Before the folder holding the artwork goes away.
            await PodcastCoverArchive.shared.archive(
                imageURL: imageURL,
                feed: feedURL,
                title: podcast.title,
                profile: profile
            )
        }

        // Query children directly instead of faulting `podcast.episodes`.
        // The player must release a current episode before this cascade delete
        // can invalidate the SwiftData model it retains.
        let episodeDescriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { episode in
                episode.podcast?.persistentModelID == podcastID
            }
        )
        let episodeURLs = Set(try modelContext.fetch(episodeDescriptor).compactMap(\.url))
        await Player.shared.prepareForLibraryDeletion(episodeURLs: episodeURLs)

        if sharesFeedData == false, let cache = await preparedCacheContainerForHistoricalCleanup() {
            try StoreSplitFeedCacheWriter.deletePodcast(feedURL: feedURL, cacheContainer: cache)
        }
        // Record the unsubscribe first. Removing a large podcast takes a while,
        // and an interruption must not bring it back on the next launch.
        if staysSubscribed == false {
            _ = try await updateSplitSubscription(
                feedURL: feedURL,
                isSubscribed: false,
                accessProfile: profile
            )
        }
        try deleteEpisodesInBatches(of: podcastID)
        await Task.yield()
        guard try deletePodcastRow(podcastID, sharesFeedData: sharesFeedData) != nil else { return }
        if staysSubscribed == false {
            await SubscriptionManifestSync.publishCurrentSubscriptions(
                modelContainer: modelContainer,
                allowEmpty: true
            )
        }
    }

    /// Small saves keep the store available to the UI during a large delete. One
    /// cascade across every episode, chapter and transcript line held it for the
    /// whole operation.
    private func deleteEpisodesInBatches(of podcastID: PersistentIdentifier) throws {
        let batchSize = 25
        let identifiers = try modelContext.fetchIdentifiers(FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { episode in
                episode.podcast?.persistentModelID == podcastID
            }
        ))
        for start in stride(from: 0, to: identifiers.count, by: batchSize) {
            for identifier in identifiers[start..<min(start + batchSize, identifiers.count)] {
                if let episode: Episode = modelContext.existingModel(for: identifier) {
                    episode.playSessions?.forEach { $0.detachFromEpisode() }
                    modelContext.delete(episode)
                }
            }
            try modelContext.save()
        }
    }

    private func deletePodcastRow(
        _ podcastID: PersistentIdentifier,
        sharesFeedData: Bool
    ) throws -> URL? {
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              let feedURL = podcast.feed else { return nil }

        if sharesFeedData == false {
            // Drop the feed from the manifest before the row goes, so an
            // interruption can't leave a manifest that restores the podcast.
            SubscriptionManifestSync.forgetFeed(feedURL)
            if let episodeFolder = podcast.directoryURL {
                try? FileManager.default.removeItem(at: episodeFolder)
            }
        }
        modelContext.delete(podcast)
        try modelContext.save()
        return feedURL
    }

    private func updateSplitSubscription(
        feedURL: URL,
        isSubscribed: Bool,
        accessProfile: PodcastAccessProfile? = nil
    ) async throws -> StoreSplitSubscriptionSyncWriter.Result {
        try await PodcastSubscriptionPersistence.setSubscribed(
            feedURL: feedURL,
            isSubscribed: isSubscribed,
            accessProfile: accessProfile
        )
    }
    
    func refreshAllPodcasts(
        progress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil,
        feedResult: PodcastRefreshFeedResultHandler? = nil,
        feedTiming: PodcastRefreshFeedTimingHandler? = nil
    ) async throws {
        PreparedPodcastFeed.removeStaleSpoolFiles()
        let bulkSignpostID = OSSignpostID(log: Self.refreshSignpostLog)
        os_signpost(.begin, log: Self.refreshSignpostLog, name: "Podcast refresh all", signpostID: bulkSignpostID)
        defer {
            os_signpost(.end, log: Self.refreshSignpostLog, name: "Podcast refresh all", signpostID: bulkSignpostID)
        }
        let descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { podcast in
                podcast.metaData?.isSubscribed != false
            }
        )

        let podcasts = try modelContext.fetch(descriptor)
        let feeds = podcasts.compactMap { podcast -> (feed: URL, title: String)? in
            guard let feed = podcast.feed else { return nil }
            return (feed: feed, title: podcast.title)
        }
        let maxConcurrent = Self.maximumConcurrentRefreshes
        let refreshStartedAt = ContinuousClock.now
        let refreshRunID = UUID()
        let cpuTimeSource = SystemProcessCPUTimeSource()
        let processCPUAtStart = cpuTimeSource.sample().cpuTime
        await progress?(0, feeds.count)
        guard feeds.isEmpty == false else { return }

        let failed = await withTaskGroup(
            of: (success: Bool, didUpdate: Bool, title: String, feed: URL, newEpisodeCount: Int, errorMessage: String?, scheduledOrdinal: Int, durationMilliseconds: Int64).self,
            returning: Int.self
        ) { group in
            var nextIndex = 0
            var completed = 0
            var failed = 0

            func enqueueNext() {
                guard nextIndex < feeds.count else { return }
                let scheduledOrdinal = nextIndex
                let feed = feeds[nextIndex].feed
                let title = feeds[nextIndex].title
                nextIndex += 1
                group.addTask {
                    let worker = PodcastModelActor(modelContainer: self.modelContainer)
                    let feedStartedAt = ContinuousClock.now
                    do {
                        let summary = try await worker.updatePodcastWithSummary(
                            feed,
                            policy: .manualBulk,
                            refreshRunID: refreshRunID,
                            resolveExistingMissingDurations: false
                        )
                        let durationMilliseconds = Self.milliseconds(feedStartedAt.duration(to: .now))
                        return (
                            true,
                            summary.didUpdateFeed,
                            title,
                            feed,
                            summary.newEpisodeCount,
                            nil,
                            scheduledOrdinal,
                            durationMilliseconds
                        )
                    } catch {
                        let durationMilliseconds = Self.milliseconds(feedStartedAt.duration(to: .now))
                        return (
                            false,
                            false,
                            title,
                            feed,
                            0,
                            error.localizedDescription,
                            scheduledOrdinal,
                            durationMilliseconds
                        )
                    }
                }
            }

            for _ in 0..<min(maxConcurrent, feeds.count) {
                enqueueNext()
            }

            while let result = await group.next() {
                completed += 1
                let processCPU = cpuTimeSource.sample().cpuTime - processCPUAtStart
                let memoryFootprint = MemoryFootprint.current()
                let resultLabel = result.errorMessage == nil
                    ? (result.didUpdate ? "updated" : "unchanged")
                    : "failed"
                os_signpost(
                    .event,
                    log: Self.refreshSignpostLog,
                    name: "Podcast refresh feed completion",
                    "run_id=%{public}@ scheduled=%{public}d completed=%{public}d feed_id=%{public}@ result=%{public}@ updated=%{public}d new_episodes=%{public}d feed_ms=%{public}lld process_cpu_ms=%{public}lld footprint_bytes=%{public}llu",
                    refreshRunID.uuidString as NSString,
                    result.scheduledOrdinal + 1,
                    completed,
                    Self.feedCorrelationID(result.feed) as NSString,
                    resultLabel as NSString,
                    result.didUpdate ? 1 : 0,
                    result.newEpisodeCount,
                    result.durationMilliseconds,
                    Int64(max(0, processCPU) * 1_000),
                    memoryFootprint
                )
                if let feedResult {
                    await feedResult(
                        result.title,
                        result.feed,
                        result.didUpdate,
                        result.newEpisodeCount,
                        result.errorMessage
                    )
                }
                await feedTiming?(PodcastRefreshFeedTiming(
                    feed: result.feed,
                    scheduledOrdinal: result.scheduledOrdinal,
                    completedOrdinal: completed - 1,
                    durationMilliseconds: result.durationMilliseconds,
                    succeeded: result.success,
                    didUpdate: result.didUpdate
                ))
                if result.success == false {
                    failed += 1
                }
                await progress?(completed, feeds.count)
                enqueueNext()
            }

            let totalDuration = refreshStartedAt.duration(to: .now)
            Self.logRefresh(
                "bulk feeds=\(feeds.count) "
                    + "run_id=\(refreshRunID.uuidString) "
                    + "concurrency=\(maxConcurrent) "
                    + "failed=\(failed) "
                    + "total=\(Self.milliseconds(totalDuration))ms"
            )
            return failed
        }

        try Task.checkCancellation()

        if failed > 0 {
            throw PodcastBulkRefreshError(failedCount: failed, totalCount: feeds.count)
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000
            + Int64(components.attoseconds / 1_000_000_000_000_000)
    }
}

actor AsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        permits = value
    }

    func wait() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        if waiters.isEmpty {
            permits += 1
        } else {
            let waiter = waiters.removeFirst()
            waiter.resume()
        }
    }
}
