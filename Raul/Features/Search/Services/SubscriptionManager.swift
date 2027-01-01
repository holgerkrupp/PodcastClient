//
//  SubscriptionManager.swift
//  PodcastClient
//
//  Created by Holger Krupp on 27.12.23.
//

import Foundation
import Darwin
import os
import SwiftData
import CryptoKit


actor BackgroundFeedRefreshStateStore {
    static let shared = BackgroundFeedRefreshStateStore()

    private struct Entry: Codable {
        var lastAttempt: Date?
        var lastSuccessfulCheck: Date?
    }

    private let defaults: UserDefaults
    private let key: String
    private let maximumEntries = 1_000
    private var cachedData: Data?
    private var cachedEntries: [String: Entry]?

    init(suiteName: String? = nil, key: String = "BackgroundFeedRefreshState.v1") {
        self.defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.key = key
    }

    func state(for feed: URL) -> (lastAttempt: Date?, lastSuccessfulCheck: Date?)? {
        load()[identity(for: feed)].map { ($0.lastAttempt, $0.lastSuccessfulCheck) }
    }

    /// One read for ranking a whole library, instead of an actor hop per feed.
    func states(for feeds: [URL]) -> [URL: (lastAttempt: Date?, lastSuccessfulCheck: Date?)] {
        let entries = load()
        return feeds.reduce(into: [:]) { result, feed in
            guard let entry = entries[identity(for: feed)] else { return }
            result[feed] = (entry.lastAttempt, entry.lastSuccessfulCheck)
        }
    }

    func recordAttempt(for feed: URL, at date: Date = Date()) {
        var entries = load()
        var entry = entries[identity(for: feed)] ?? Entry()
        entry.lastAttempt = date
        entries[identity(for: feed)] = entry
        save(entries)
    }

    func recordSuccessfulCheck(for feed: URL, at date: Date = Date()) {
        var entries = load()
        var entry = entries[identity(for: feed)] ?? Entry()
        entry.lastAttempt = date
        entry.lastSuccessfulCheck = date
        entries[identity(for: feed)] = entry
        save(entries)
    }

    func latestSuccessfulCheckDate() -> Date? {
        load().values.compactMap(\.lastSuccessfulCheck).max()
    }

    func pendingWorkSummary(at now: Date = Date()) -> (feedCount: Int, pendingCount: Int, oldestAge: Int?) {
        let entries = load().values
        let pendingAttempts = entries.compactMap { entry -> Date? in
            guard let lastAttempt = entry.lastAttempt,
                  lastAttempt > (entry.lastSuccessfulCheck ?? .distantPast) else { return nil }
            return lastAttempt
        }
        let oldestAge = pendingAttempts.map { max(0, Int(now.timeIntervalSince($0))) }.max()
        return (entries.count, pendingAttempts.count, oldestAge)
    }

    private func identity(for feed: URL) -> String {
        let canonical = feed.podcastFeedComparisonKeys.sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func load() -> [String: Entry] {
        let data = defaults.data(forKey: key)
        if data == cachedData, let cachedEntries {
            return cachedEntries
        }
        cachedData = data
        cachedEntries = data.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        return cachedEntries ?? [:]
    }

    private func save(_ entries: [String: Entry]) {
        let cutoff = Date().addingTimeInterval(-365 * 24 * 60 * 60)
        let retained = entries
            .filter { ($0.value.lastAttempt ?? $0.value.lastSuccessfulCheck ?? .distantPast) >= cutoff }
            .sorted {
                ($0.value.lastAttempt ?? $0.value.lastSuccessfulCheck ?? .distantPast)
                    > ($1.value.lastAttempt ?? $1.value.lastSuccessfulCheck ?? .distantPast)
            }
            .prefix(maximumEntries)
        guard let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: retained.map { ($0.key, $0.value) })) else { return }
        defaults.set(data, forKey: key)
        cachedData = data
        cachedEntries = Dictionary(uniqueKeysWithValues: retained.map { ($0.key, $0.value) })
    }
}

/// Durable, device-local state for the small number of targeted attempts made
/// for one predicted release slot. This deliberately lives beside the
/// existing refresh state rather than in another store: it is scheduling
/// bookkeeping, not portable user state.
struct PredictedReleaseSlotAttempt: Codable, Sendable, Equatable {
    let releaseDate: Date
    let attemptCount: Int
    let lastAttempt: Date?
}

actor PredictedReleaseSlotStateStore {
    static let shared = PredictedReleaseSlotStateStore()

    private struct Entry: Codable {
        var releaseDate: Date
        var attemptCount: Int
        var lastAttempt: Date?
    }

    private static let key = "PredictedReleaseSlotState.v1"
    private let defaults: UserDefaults
    private var cachedData: Data?
    private var cachedEntries: [String: Entry]?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func snapshot(for feeds: [URL]) -> [String: PredictedReleaseSlotAttempt] {
        let entries = load()
        var result: [String: PredictedReleaseSlotAttempt] = [:]
        for feed in feeds {
            let key = identity(for: feed)
            guard let entry = entries[key] else { continue }
            result[key] = PredictedReleaseSlotAttempt(
                releaseDate: entry.releaseDate,
                attemptCount: entry.attemptCount,
                lastAttempt: entry.lastAttempt
            )
        }
        return result
    }

    func recordAttempt(for feed: URL, releaseDate: Date, at date: Date = Date()) {
        var entries = load()
        let key = identity(for: feed)
        var entry = entries[key]
        if entry?.releaseDate != releaseDate {
            entry = Entry(releaseDate: releaseDate, attemptCount: 0, lastAttempt: nil)
        }
        if var entry {
            entry.attemptCount = min(3, entry.attemptCount + 1)
            entry.lastAttempt = date
            entries[key] = entry
        }
        save(entries)
    }

    func markFulfilled(for feed: URL, releaseDate: Date) {
        var entries = load()
        let key = identity(for: feed)
        if entries[key]?.releaseDate == releaseDate {
            entries.removeValue(forKey: key)
            save(entries)
        }
    }

    func clear(for feed: URL) {
        var entries = load()
        entries.removeValue(forKey: identity(for: feed))
        save(entries)
    }

    private func identity(for feed: URL) -> String {
        feed.podcastFeedComparisonKeys.sorted().joined(separator: "\n")
    }

    private func load() -> [String: Entry] {
        let data = defaults.data(forKey: Self.key)
        if data == cachedData, let cachedEntries { return cachedEntries }
        cachedData = data
        cachedEntries = data.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        return cachedEntries ?? [:]
    }

    private func save(_ entries: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.key)
        cachedData = data
        cachedEntries = entries
    }
}


@ModelActor
actor SubscriptionManager:NSObject{
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "SubscriptionManager")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    private static let refreshPerformanceLog = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: .pointsOfInterest
    )
    

    var podcasts : [Podcast] = []
    var opmlParser = OPMLParser()
   // var podcastParser = PodcastParser()

    private func ensureMetadata(for podcast: Podcast) -> PodcastMetaData {
        if let metaData = podcast.metaData {
            return metaData
        }

        let metaData = PodcastMetaData()
        modelContext.insert(metaData)
        podcast.metaData = metaData
        return metaData
    }

    private func applyFeedPreview(_ podcastFeed: PodcastFeed, to podcast: Podcast) {
        podcast.title = podcastFeed.title ?? podcast.title
        podcast.desc = podcastFeed.description ?? podcast.desc
        podcast.author = podcastFeed.artist ?? podcast.author

        if let artworkURL = podcastFeed.artworkURL {
            podcast.imageURL = artworkURL
        }
        podcast.alternativeFeeds = podcastFeed.alternativeFeeds
    }
    
     func fetchData() {
        
        let descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.metaData?.isSubscribed ?? true == true },
            sortBy: [SortDescriptor(\.title)]
        )
        if let fetchresult = try? modelContext.fetch(descriptor){
            podcasts = fetchresult
        }
        
    }
    
    
    func contains(url: URL) -> Bool{
        existingFeedComparisonKeys.contains { url.podcastFeedComparisonKeys.contains($0) }
    }

    private var existingFeedComparisonKeys: Set<String> {
        podcasts.reduce(into: Set<String>()) { keys, podcast in
            if let feed = podcast.feed {
                keys.formUnion(feed.podcastFeedComparisonKeys)
            }

            for alternativeFeed in podcast.alternativeFeeds {
                keys.formUnion(alternativeFeed.url.podcastFeedComparisonKeys)
            }
        }
    }
    
    func read(file url: URL, progress: SubscriptionProgressHandler? = nil) async -> [PodcastFeed]?{
        var newPodcasts: [PodcastFeed] = []
        
        // print("subscriptionmanager: read \(url.absoluteString)")
        // A fileImporter URL may be security-scoped, but URLs already inside
        // the app container (or a locally accessible Files provider) can be
        // readable without a security scope. Do not reject those valid files.
        let accessedSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if accessedSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if let progress {
            await progress(SubscriptionProgressUpdate(0.05, String(localized: "Opening OPML file")))
        }

        if let data = try? Data(contentsOf: url){
            if let progress {
                await progress(SubscriptionProgressUpdate(0.2, String(localized: "Reading subscriptions")))
            }
            fetchData()
            if let progress {
                await progress(SubscriptionProgressUpdate(0.35, String(localized: "Parsing OPML")))
            }
            if parseOPMLData(data) || parseSanitizedOPMLData(data) {
                let feeds = opmlParser.podcastFeeds
                if feeds.isEmpty == false {
                    if let progress {
                        await progress(SubscriptionProgressUpdate(0.65, String(localized: "Comparing with library")))
                    }
                    newPodcasts = feeds
                    for index in newPodcasts.indices {
                        newPodcasts[index].existing = podcasts.contains { newPodcasts[index].matchesExistingPodcast($0) }
                    }
                    if let progress {
                        await progress(SubscriptionProgressUpdate(0.8, String(localized: "Preparing import preview")))
                    }
                    
                }
                return newPodcasts
            }
            
            
        }else{
            // print("could not read data from OPML file")
        }
        return nil
    }

    private func parseOPMLData(_ data: Data) -> Bool {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        // OPML is subscription metadata only. Never resolve external entities
        // from a user-selected document or follow its external references.
        parser.shouldResolveExternalEntities = false
        parser.delegate = opmlParser
        return parser.parse()
    }

    private func parseSanitizedOPMLData(_ data: Data) -> Bool {
        guard let sanitizedData = OPMLImportSanitizer.sanitizedDataIfNeeded(from: data) else {
            return false
        }

        return parseOPMLData(sanitizedData)
    }
    

    enum PrivateFeedCredentialCommitError: LocalizedError {
        case storageUnavailable

        var errorDescription: String? {
            String(localized: "Up Next couldn’t save this podcast’s credentials in secure storage on this device. Unlock your device and try again.")
        }
    }

    enum SubscribeError: Error {
        case existing, parsing, loadfeed
        
        var localizedDescription:String{
            switch self {
            case .existing:
                String(localized: "Podcast already subscribed to")
            case .parsing:
                String(localized: "Could not parse feed")
            case .loadfeed:
                String(localized: "Could not load feed")
            }
        }
        
        
        
    }

    
    func addToLibrary(
        _ podcastFeed: PodcastFeed,
        subscribe: Bool,
        feedWasValidated: Bool = false,
        knownSubscriptionStatus: Bool? = nil,
        progress: SubscriptionProgressHandler? = nil
    ) async throws -> PersistentIdentifier {
        // URL user-info is the same typed HTTP Basic credential as the form
        // path, so both reach the same profile identity and commit flow.
        if podcastFeed.accessCredential == nil,
           let sourceURL = podcastFeed.url,
           let embedded = PodcastTransientAccess.embeddedBasicCredential(in: sourceURL) {
            podcastFeed.accessCredential = embedded.credential
            podcastFeed.accessKind = .httpBasic
            podcastFeed.url = embedded.url
        }
        // The uncommitted credential lives only in this in-memory context
        // until a real authenticated GET and parse has succeeded.
        let transientAccess = podcastFeed.transientAccess
        guard let url = transientAccess?.requestURL ?? podcastFeed.url else {
            throw SubscribeError.loadfeed
        }

        let wasSubscribed: Bool
        if subscribe {
            if let knownSubscriptionStatus {
                wasSubscribed = knownSubscriptionStatus
            } else {
                wasSubscribed = await PodcastSubscriptionPersistence.isSubscribed(
                    feedURL: url,
                    legacyContainer: modelContainer
                )
            }
        } else {
            wasSubscribed = false
        }

        // A new credential for an already subscribed podcast is a repair or
        // rotation; it must reach the in-place repair below, not be dropped.
        if subscribe, wasSubscribed, transientAccess == nil,
           let existing = fetchPodcast(by: url),
           existing.metaData?.lastRefresh != nil {
            await MainActor.run {
                podcastFeed.existing = true
                podcastFeed.added = true
                podcastFeed.isImportingEpisodes = false
                podcastFeed.importNeedsRetry = false
            }
            return existing.persistentModelID
        }

        let accessProfile = transientAccess?.profile

        if subscribe, feedWasValidated == false {
            if let progress {
                await progress(SubscriptionProgressUpdate(0.02, String(localized: "Checking podcast feed")))
            }
            // A real feed GET and parse is authoritative. HEAD support is
            // optional and does not affect whether the feed can be subscribed.
            let validatedFeed = try await PodcastFeedResolver.resolveExistingEndpoint(
                from: url,
                profile: accessProfile,
                client: transientAccess?.client ?? .shared
            )
            podcastFeed.initialImportSeed = validatedFeed.initialImportSeed
            // A credentialed feed keeps the credential-free endpoint whose
            // profile was validated; it is the committed profile identity.
            if transientAccess == nil, let resolvedURL = validatedFeed.url {
                podcastFeed.url = resolvedURL
            }
        }

        let preparedInitialPage = try podcastFeed.initialImportSeed.map(PreparedPodcastFeedSeed.init)

        // Keep ordinary public query parameters in the stored feed identity.
        // Only a private/authenticated flow treats the URL query as sensitive
        // credential material.
        // The transient request URL is already credential-free and keeps
        // ordinary query parameters for Basic/Bearer feeds.
        let safeURL = transientAccess == nil && url.isLikelyPrivatePodcastURL
            ? url.podcastNonSecretURL
            : url
        let existingPodcast = fetchPodcast(by: safeURL)
        let hadLocalPodcast = existingPodcast != nil
        var repairedCredential = false
        do {
            let podcast: Podcast
            if let existingPodcast {
                podcast = existingPodcast
                applyFeedPreview(podcastFeed, to: existingPodcast)

                if let transientAccess {
                    // Validated above (or by the caller's resolver); commit
                    // in place without touching episodes or user state. A
                    // failed write leaves the previous credential untouched.
                    try commitValidatedCredential(transientAccess)
                    if existingPodcast.feed == nil || existingPodcast.feed?.isLikelyPrivatePodcastURL == true {
                        existingPodcast.feed = transientAccess.requestURL
                    }
                    let metadata = ensureMetadata(for: existingPodcast)
                    metadata.accessProfileID = transientAccess.profile.id
                    metadata.accessKindRawValue = transientAccess.profile.kind.rawValue
                    metadata.accessProviderID = transientAccess.profile.providerID?.rawValue
                    metadata.credentialState = .available
                    metadata.authenticationRetryAfter = nil
                    repairedCredential = true
                }

                _ = ensureMetadata(for: existingPodcast)
            } else {
                if let transientAccess {
                    // Commit before creating the model so a secure-store
                    // failure never produces an apparently authenticated
                    // subscription.
                    try commitValidatedCredential(transientAccess)
                }
                let newPodcast = Podcast(from: podcastFeed)
                let metadata = newPodcast.metaData ?? PodcastMetaData()
                newPodcast.metaData = metadata
                // A new subscribe is not reflected in the compatibility
                // projection until the authoritative row has committed.
                metadata.isSubscribed = false
                metadata.subscriptionDate = nil
                modelContext.insert(newPodcast)
                podcast = newPodcast
            }

            let subscriptionResult: StoreSplitSubscriptionSyncWriter.Result?
            if subscribe, let feed = podcast.feed {
                let resolvedAccessProfile = storedPodcastAccessProfile(for: podcast) ?? accessProfile
                let podcastID = podcast.persistentModelID
                let result = try await PodcastMutationCoordinator.shared.withExclusive(feedURL: feed) {
                    try await self.commitSubscription(
                        podcastID: podcastID,
                        feedURL: feed,
                        accessProfile: resolvedAccessProfile
                    )
                }
                subscriptionResult = result
                guard result.isSubscribed else {
                    throw PodcastSubscriptionMutationError.supersededByNewerState
                }
            } else {
                subscriptionResult = nil
            }

            try modelContext.save()
            await MainActor.run {
                NotificationCenter.default.post(name: .spotlightLibraryDidChange, object: nil)
            }
            await SubscriptionManifestSync.publishCurrentSubscriptions(
                modelContainer: modelContainer,
                allowEmpty: subscribe == false
            )

            if let progress {
                await progress(
                    SubscriptionProgressUpdate(
                        0.08,
                        subscribe ? String(localized: "Preparing subscription") : String(localized: "Preparing podcast")
                    )
                )
            }

            if let feed = podcast.feed {
                if subscribe, repairedCredential {
                    // Replaces the ordinary import: the repair hook clears
                    // auth backoff/validators and imports the full catalogue.
                    await MainActor.run {
                        podcastFeed.isImportingEpisodes = true
                        podcastFeed.importNeedsRetry = false
                    }
                    scheduleCredentialRepair(feedURL: feed, podcastFeed: podcastFeed)
                    return podcast.persistentModelID
                }
                if subscribe {
                    let needsImport = subscriptionResult?.didChange == true
                        || ((wasSubscribed == false || hadLocalPodcast == false)
                            && podcast.metaData?.lastRefresh == nil
                            && (podcast.episodes?.isEmpty ?? true))
                    guard needsImport else { return podcast.persistentModelID }
                    await MainActor.run {
                        podcastFeed.isImportingEpisodes = true
                        podcastFeed.importNeedsRetry = false
                    }
                    scheduleEpisodeImport(
                        feedURL: feed,
                        firstPage: preparedInitialPage,
                        podcastFeed: podcastFeed
                    )
                    if let progress {
                        await progress(SubscriptionProgressUpdate(1, String(localized: "Subscribed — importing episodes")))
                    }
                } else {
                    let worker = PodcastModelActor(modelContainer: modelContainer)
                    _ = try await worker.updatePodcastWithSummary(
                        feed,
                        policy: .validatedImport,
                        silent: true,
                        initialPage: preparedInitialPage,
                        progress: progress
                    )
                }
                await SubscriptionManifestSync.publishCurrentSubscriptions(
                    modelContainer: modelContainer,
                    allowEmpty: subscribe == false
                )
            }

            if subscribe == false {
                let metadata = ensureMetadata(for: podcast)
                metadata.isSubscribed = false
                metadata.subscriptionDate = nil
                modelContext.saveIfNeeded()
                await SubscriptionManifestSync.publishCurrentSubscriptions(
                    modelContainer: modelContainer,
                    allowEmpty: true
                )
                if let feedURL = podcast.feed {
                    await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: feedURL)
                }
            }

            return podcast.persistentModelID
        } catch {
            CrashBreadcrumbs.shared.record(
                "subscription_add_to_library_failed",
                details: "feed=\(url.redactedPodcastURLString)"
            )
            throw error
        }
    }

    /// Saves an already validated onboarding credential to the production
    /// store. Storage failures surface as a localized, recoverable error.
    private func commitValidatedCredential(_ access: PodcastTransientAccess) throws {
        do {
            try PodcastCredentialStoreProvider.current.save(access.credential, for: access.profile)
        } catch {
            CrashBreadcrumbs.shared.record(
                "subscription_credential_save_failed",
                details: "kind=\(access.profile.kind.rawValue)"
            )
            throw PrivateFeedCredentialCommitError.storageUnavailable
        }
    }

    /// A repaired or rotated credential re-imports the full catalogue so
    /// items missed while only a restricted catalogue was served appear.
    private nonisolated func scheduleCredentialRepair(feedURL: URL, podcastFeed: PodcastFeed) {
        let container = modelContainer
        Task.detached(priority: .utility) {
            let succeeded: Bool
            do {
                _ = try await PodcastModelActor(modelContainer: container)
                    .completeCredentialRepair(feedURL: feedURL)
                succeeded = true
            } catch {
                succeeded = false
            }
            await MainActor.run {
                podcastFeed.isImportingEpisodes = false
                podcastFeed.importNeedsRetry = succeeded == false
            }
        }
    }

    private func commitSubscription(
        podcastID: PersistentIdentifier,
        feedURL: URL,
        accessProfile: PodcastAccessProfile?
    ) async throws -> StoreSplitSubscriptionSyncWriter.Result {
        let result = try await PodcastSubscriptionPersistence.setSubscribed(
            feedURL: feedURL,
            isSubscribed: true,
            accessProfile: accessProfile
        )
        guard let podcast: Podcast = modelContext.existingModel(for: podcastID),
              podcast.feed != nil else {
            throw PodcastSubscriptionMutationError.missingPodcast
        }
        let metadata = ensureMetadata(for: podcast)
        metadata.isSubscribed = result.isSubscribed
        if result.didChange || metadata.subscriptionDate == nil {
            metadata.subscriptionDate = result.isSubscribed ? result.committedAt : nil
        }
        try modelContext.save()
        return result
    }
    
    
    

    private func fetchPodcast(by feedURL: URL) -> Podcast? {
        for key in feedURL.podcastFeedComparisonKeys {
            guard let candidate = URL(string: key) else { continue }
            let descriptor = FetchDescriptor<Podcast>(
                predicate: #Predicate<Podcast> { $0.feed == candidate }
            )
            if let podcast = try? modelContext.fetch(descriptor).first {
                return podcast
            }
        }
        return nil
    }

    private func fetchPodcast(by id: PersistentIdentifier) -> Podcast? {
        modelContext.existingModel(for: id)
    }

    private func fetchEpisode(by episodeURL: URL) -> Episode? {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.url == episodeURL }
        )
        return try? modelContext.fetch(descriptor).first
    }

    private func upsertEpisode(
        from draft: PodcastEpisodeDraft,
        in podcast: Podcast
    ) -> Episode? {
        let existingByGUID: Episode? = draft.guid.flatMap { guid in
            guard guid.isEmpty == false else { return nil }
            return podcast.episodes?.first {
                $0.guid?.caseInsensitiveCompare(guid) == .orderedSame
            }
        }

        if let existingEpisode = fetchEpisode(by: draft.episodeURL) ?? existingByGUID {
            if existingEpisode.podcast?.feed != podcast.feed {
                existingEpisode.podcast = podcast
            }
            existingEpisode.update(from: draft.rawEpisodeData)
            return existingEpisode
        }

        guard let episode = Episode(from: draft.rawEpisodeData, podcast: podcast) else {
            return nil
        }

        modelContext.insert(episode)
        return episode
    }

    private func materializeBrowseEpisode(
        _ draft: PodcastEpisodeDraft,
        from podcastFeed: PodcastFeed
    ) throws -> Episode {
        guard let feedURL = podcastFeed.url else {
            throw SubscribeError.loadfeed
        }

        let existingPodcast = fetchPodcast(by: feedURL)
        let podcast: Podcast
        if let existingPodcast {
            podcast = existingPodcast
            applyFeedPreview(podcastFeed, to: existingPodcast)
        } else {
            let newPodcast = Podcast(from: podcastFeed)
            modelContext.insert(newPodcast)
            podcast = newPodcast
        }

        let metadata = ensureMetadata(for: podcast)
        if existingPodcast == nil {
            metadata.isSubscribed = false
            metadata.subscriptionDate = nil
        }

        guard let episode = upsertEpisode(from: draft, in: podcast) else {
            throw SubscribeError.parsing
        }
        return episode
    }

    /// Creates only the unsubscribed feed and episode rows required by the
    /// player. This intentionally does not add the episode to any playlist.
    func prepareBrowseEpisodeForPlayback(
        _ draft: PodcastEpisodeDraft,
        from podcastFeed: PodcastFeed
    ) throws -> URL {
        let episode = try materializeBrowseEpisode(draft, from: podcastFeed)
        modelContext.saveIfNeeded()
        return episode.url ?? draft.episodeURL
    }

    func queueBrowseEpisode(
        _ draft: PodcastEpisodeDraft,
        from podcastFeed: PodcastFeed,
        to position: Playlist.Position = .end
    ) async throws {
        let episode = try materializeBrowseEpisode(draft, from: podcastFeed)
        modelContext.saveIfNeeded()

        let playlistActor = try PlaylistModelActor(modelContainer: modelContainer)
        try await playlistActor.add(episodeURL: episode.url ?? draft.episodeURL, to: position)
    }

    func subscribe_old(all newPodcasts: [PodcastFeed]) async {
        let podcastSemaphore = AsyncSemaphore(value: 1)
        await withTaskGroup(of: Void.self) { group in
            for podcast in newPodcasts {
                if let url = podcast.url {
                    group.addTask {
                        await podcastSemaphore.wait()
                        do {
                            let worker = PodcastModelActor(modelContainer: self.modelContainer)
                            _ = try await worker.createPodcast(from: url)
                        } catch {
                            print(error)
                        }
                        await podcastSemaphore.signal()
                    }
                }
            }
        }
    }
    
    
    private static let maximumConcurrentFeedChecks = 6

    private enum FeedCheck: Sendable {
        case subscribed
        /// Downloaded and parsed. `addToLibrary` needs no request of its own.
        case validated
        case needsValidation
        case failed(any Error)
    }

    /// The slow part of subscribing. It runs for several feeds at once, so one
    /// slow or broken address does not hold up the others.
    private nonisolated static func check(_ feed: PodcastFeed, modelContainer: ModelContainer) async -> FeedCheck {
        guard let url = feed.url else { return .failed(SubscribeError.loadfeed) }
        if await PodcastSubscriptionPersistence.isSubscribed(feedURL: url, legacyContainer: modelContainer) {
            return .subscribed
        }
        // Credentials are validated and committed together in `addToLibrary`.
        guard feed.accessCredential == nil, url.user() == nil else { return .needsValidation }
        do {
            let validated = try await PodcastFeedResolver.resolveExistingEndpoint(from: url)
            feed.initialImportSeed = validated.initialImportSeed
            if let resolvedURL = validated.url { feed.url = resolvedURL }
            return .validated
        } catch {
            return .failed(error)
        }
    }

    func subscribe(all newPodcasts: [PodcastFeed], progress: SubscriptionProgressHandler? = nil) async {
        let total = max(newPodcasts.count, 1)
        var subscribed = 0
        var alreadyPresent = 0
        var rejected = 0
        var pendingImports = 0
        var completed = 0
        let container = modelContainer

        await withTaskGroup(of: (PodcastFeed, FeedCheck).self) { group in
            var waiting = newPodcasts.makeIterator()
            for _ in 0..<Self.maximumConcurrentFeedChecks {
                guard let feed = waiting.next() else { break }
                group.addTask { (feed, await Self.check(feed, modelContainer: container)) }
            }

            // Saving stays one feed at a time.
            while let (feed, check) = await group.next() {
                do {
                    if case .failed(let error) = check { throw error }
                    var wasSubscribed = false
                    var wasValidated = false
                    switch check {
                    case .subscribed: wasSubscribed = true
                    case .validated: wasValidated = true
                    case .needsValidation, .failed: break
                    }
                    _ = try await addToLibrary(
                        feed,
                        subscribe: true,
                        feedWasValidated: wasValidated,
                        knownSubscriptionStatus: wasSubscribed
                    )
                    await MainActor.run {
                        feed.added = true
                        feed.existing = true
                        feed.subscriptionErrorMessage = nil
                    }
                    if wasSubscribed {
                        alreadyPresent += 1
                    } else {
                        subscribed += 1
                    }
                    if feed.importNeedsRetry || feed.isImportingEpisodes { pendingImports += 1 }
                } catch {
                    let message = Self.subscriptionErrorMessage(for: error)
                    await MainActor.run {
                        feed.added = false
                        feed.subscriptionErrorMessage = message
                    }
                    rejected += 1
                }
                completed += 1
                if let progress {
                    await progress(SubscriptionProgressUpdate(
                        Double(completed) / Double(total),
                        String(localized: "Subscribing \(completed) of \(newPodcasts.count)")
                    ))
                }
                if let next = waiting.next() {
                    group.addTask { (next, await Self.check(next, modelContainer: container)) }
                }
            }
        }
        await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: modelContainer)
        if let progress {
            await progress(SubscriptionProgressUpdate(
                1,
                String(localized: "\(subscribed) subscribed, \(alreadyPresent) already present, \(rejected) could not validate, \(pendingImports) imports pending")
            ))
        }
    }

    private nonisolated static func subscriptionErrorMessage(for error: any Error) -> String {
        switch error {
        case PodcastFeedResolverError.bearerAuthenticationRequired:
            String(localized: "This feed requires a bearer token.")
        case PodcastFeedResolverError.authenticationRequired,
             PodcastParserError.couldNotLoad(_, 401, _),
             PodcastParserError.couldNotLoad(_, 403, _):
            String(localized: "This feed requires authentication.")
        default:
            String(localized: "Could not validate this feed.")
        }
    }

    private nonisolated func scheduleEpisodeImport(
        feedURL: URL,
        firstPage: PreparedPodcastFeedSeed?,
        podcastFeed: PodcastFeed
    ) {
        let container = modelContainer
        Task.detached(priority: .utility) {
            do {
                let summary = try await PodcastModelActor(modelContainer: container)
                    .updatePodcastWithSummary(
                        feedURL,
                        policy: .validatedImport,
                        silent: true,
                        initialPage: firstPage
                    )
                await MainActor.run {
                    podcastFeed.isImportingEpisodes = false
                    podcastFeed.importNeedsRetry = summary.isPartial
                }
            } catch {
                // The model actor records a durable retry before throwing.
                await MainActor.run {
                    podcastFeed.isImportingEpisodes = false
                    podcastFeed.importNeedsRetry = true
                }
            }
            await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: container)
        }
    }

    private nonisolated func scheduleBackgroundFeedImport(for feeds: [URL]) {
        let modelContainer = self.modelContainer
        Task.detached(priority: .utility) {
            let worker = PodcastModelActor(modelContainer: modelContainer)

            for feed in feeds {
                do {
                    print("background importing podcast: \(feed.redactedPodcastURLString)")
                    _ = try await worker.updatePodcast(feed, policy: .validatedImport, silent: true)
                } catch {
                    print("could not import podcast feed \(feed.redactedPodcastURLString): \(error)")
                }
            }

            await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: modelContainer)
        }
    }
    
    func deleteAllPodcasts() async {
        let descriptor = FetchDescriptor<Podcast>()
        do {
            let all = try modelContext.fetch(descriptor)
            for podcast in all {
                modelContext.delete(podcast)
            }
            try modelContext.save()
            await PodcastEpisodeImportRetryQueue.shared.removeAll()
            await SubscriptionManifestSync.publishCurrentSubscriptions(
                modelContainer: modelContainer,
                allowEmpty: true
            )
        } catch {
            print("Failed to delete all podcasts: \(error)")
        }
        let downloadedFilesManager = DownloadedFilesManager(folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0])
        try? downloadedFilesManager.deleteAllFiles()
    }
    
    
    //MARK: Background
    //the next functions are for background refresh activites. but could be also used in other occations
    
    private enum TimedPodcastUpdateResult: Sendable {
        case completed(Bool?)
        case timedOut
    }

    enum FeedRefreshReason {
        case foregroundQuiet
        /// Repeated while the app stays open, until every feed had its daily check.
        case foregroundCatchUp
        case appRefresh
        case processing
    }

    struct PredictedReleaseRefreshTarget: Identifiable, Sendable, Equatable {
        let title: String
        let feed: URL
        let releaseDate: Date
        let refreshStart: Date
        let refreshEnd: Date
        let lastCheck: Date?
        let lastRefresh: Date?
        let score: Int
        let reliability: PodcastReleasePredictor.Reliability
        let attemptCount: Int

        var id: String { feed.absoluteString }

        func nextAttemptDate(releaseDelay: TimeInterval, retryDelay: TimeInterval) -> Date {
            _ = retryDelay // Kept for source compatibility with existing callers.
            switch attemptCount {
            case 0:
                return releaseDate.addingTimeInterval(releaseDelay)
            case 1:
                return releaseDate.addingTimeInterval(5 * 60)
            case 2:
                return releaseDate.addingTimeInterval(15 * 60)
            default:
                return .distantFuture
            }
        }
    }

    struct PredictedReleaseInfo: Sendable, Equatable {
        let releaseDate: Date
        let cadenceLabel: String
        let reliability: PodcastReleasePredictor.Reliability
        let refreshWindow: PodcastReleasePredictor.RefreshWindow
        let targetedRefreshEligible: Bool
        let predictionUpdatedAt: Date?
    }

    private static let predictedReleaseRefreshRuntimeLimit: TimeInterval = 25
    private static let predictedReleaseRefreshPerPodcastRuntimeLimit: TimeInterval = 5
    private static let predictedReleaseRefreshMinimumRuntimeRemaining: TimeInterval = 2

    struct BackgroundFeedRefreshPolicy: Sendable {
        let maxPodcastsPerRun: Int
        let maxConcurrentPodcastUpdates: Int
        let maxRuntime: TimeInterval
        let candidateSelectionBudget: TimeInterval
        let perPodcastRuntimeLimit: TimeInterval
        let minimumRuntimeRemainingBeforeStartingFeed: TimeInterval
        let notifyNewEpisodes: Bool

        static func forReason(
            _ reason: FeedRefreshReason,
            playbackActive: Bool = false
        ) -> BackgroundFeedRefreshPolicy {
            if playbackActive {
                // Keep audio ahead of feed work. One serial check may still
                // discover and import a new episode, but the pass yields quickly.
                return .init(
                    maxPodcastsPerRun: 1,
                    maxConcurrentPodcastUpdates: 1,
                    maxRuntime: 8,
                    candidateSelectionBudget: 1.5,
                    perPodcastRuntimeLimit: 4,
                    minimumRuntimeRemainingBeforeStartingFeed: 2,
                    notifyNewEpisodes: true
                )
            }

            switch reason {
            case .foregroundQuiet:
                return .init(
                    maxPodcastsPerRun: 10,
                    maxConcurrentPodcastUpdates: 1,
                    maxRuntime: 24,
                    candidateSelectionBudget: 4,
                    perPodcastRuntimeLimit: 7,
                    minimumRuntimeRemainingBeforeStartingFeed: 2,
                    notifyNewEpisodes: true
                )
            case .foregroundCatchUp:
                // No background grant to respect here, so slow or large feeds
                // that never finish within 7 seconds get a realistic chance.
                return .init(
                    maxPodcastsPerRun: 20,
                    maxConcurrentPodcastUpdates: 1,
                    maxRuntime: 45,
                    candidateSelectionBudget: 4,
                    perPodcastRuntimeLimit: 20,
                    minimumRuntimeRemainingBeforeStartingFeed: 2,
                    notifyNewEpisodes: true
                )
            case .appRefresh:
                return .init(
                    maxPodcastsPerRun: 20,
                    maxConcurrentPodcastUpdates: 1,
                    maxRuntime: 25,
                    candidateSelectionBudget: 4,
                    perPodcastRuntimeLimit: 7,
                    minimumRuntimeRemainingBeforeStartingFeed: 2,
                    notifyNewEpisodes: true
                )
            case .processing:
                return .init(
                    // BGProcessingTask is a scheduling grant, not permission
                    // to consume a full two-minute CPU window. Core Data feed
                    // imports can fan out into CloudKit persistent-history
                    // work; keeping one pass below the watchdog window lets
                    // iOS stop and reschedule cleanly instead of killing the
                    // app after roughly 48 seconds of CPU.
                    maxPodcastsPerRun: 20,
                    maxConcurrentPodcastUpdates: 1,
                    maxRuntime: 24,
                    candidateSelectionBudget: 4,
                    perPodcastRuntimeLimit: 7,
                    minimumRuntimeRemainingBeforeStartingFeed: 4,
                    notifyNewEpisodes: true
                )
            }
        }
    }

    private struct BackgroundFeedRefreshCandidate: Sendable {
        let title: String
        let feed: URL
        let lastCheckAge: Int
        let forceParse: Bool
    }

    private struct BackgroundFeedRefreshResult: Sendable {
        let title: String
        let feed: URL
        let lastCheckAge: Int
        let result: TimedPodcastUpdateResult
        let newEpisodeCount: Int
        let errorMessage: String?
    }

    private func backgroundRefreshCandidates() -> [Podcast] {
        podcasts
            .filter { $0.metaData?.isSubscribed != false }
            .sorted { lhs, rhs in
                let lhsCheckDate = lhs.metaData?.feedUpdateCheckDate ?? .distantPast
                let rhsCheckDate = rhs.metaData?.feedUpdateCheckDate ?? .distantPast
                if lhsCheckDate != rhsCheckDate {
                    return lhsCheckDate < rhsCheckDate
                }

                return (lhs.metaData?.lastRefresh ?? .distantPast) < (rhs.metaData?.lastRefresh ?? .distantPast)
            }
    }

    private func makeBackgroundFeedRefreshCandidates(
        startedAt: Date,
        policy: BackgroundFeedRefreshPolicy
    ) async -> [BackgroundFeedRefreshCandidate] {
        var candidates: [BackgroundFeedRefreshCandidate] = []
        let selectionDeadline = startedAt.addingTimeInterval(policy.candidateSelectionBudget)

        for ranked in await podcastsPrioritizedForBackgroundRefresh(now: startedAt) {
            if candidates.count >= policy.maxPodcastsPerRun {
                break
            }

            if Task.isCancelled || Date() >= selectionDeadline {
                CrashBreadcrumbs.shared.record(
                    "bgupdate_feeds_stopped",
                    details: "reason=selection_budget,candidates=\(candidates.count)"
                )
                break
            }

            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= policy.maxRuntime - policy.minimumRuntimeRemainingBeforeStartingFeed {
                CrashBreadcrumbs.shared.record("bgupdate_feeds_stopped", details: "reason=runtime_remaining")
                break
            }

            let podcast = ranked.podcast
            guard let feed = podcast.feed else { continue }
            guard await isBackgroundFeedCheckEligible(podcast.metaData, feed: feed, now: startedAt) else {
                continue
            }
            guard Date() < selectionDeadline else { break }

            let lastCheckAge = podcast.metaData?.feedUpdateCheckDate.map { Int(Date().timeIntervalSince($0)) } ?? -1
            candidates.append(
                BackgroundFeedRefreshCandidate(
                    title: podcast.title,
                    feed: feed,
                    lastCheckAge: lastCheckAge,
                    forceParse: ranked.forceParse
                )
            )
        }

        return candidates
    }

    private func updatePodcastWithTimeBudget(
        _ feed: URL,
        refreshRunID: UUID,
        timeBudget: TimeInterval,
        notifyNewEpisodes: Bool,
        forceParse: Bool = false
    ) async -> (TimedPodcastUpdateResult, Int, String?) {
        await BackgroundFeedRefreshStateStore.shared.recordAttempt(for: feed)
        let worker = PodcastModelActor(modelContainer: modelContainer)
        let deadline = Date().addingTimeInterval(timeBudget)

        do {
            let summary = try await worker.updatePodcastWithSummary(
                feed,
                policy: forceParse ? .dueRelease : .regular,
                refreshRunID: refreshRunID,
                silent: true,
                processNewEpisodesDuringSilentRefresh: notifyNewEpisodes,
                deadline: deadline
            )
            let result: TimedPodcastUpdateResult = Date() >= deadline && summary.didUpdateFeed == false
                ? .timedOut
                : .completed(summary.didUpdateFeed)
            if case .completed = result {
                await BackgroundFeedRefreshStateStore.shared.recordSuccessfulCheck(for: feed)
            }
            return (result, summary.newEpisodeCount, nil)
        } catch is CancellationError {
            return (.timedOut, 0, nil)
        } catch {
            return (.completed(false), 0, error.localizedDescription)
        }
    }

    

    func nextPredictedFeedRefreshDate(after now: Date = Date()) async -> Date? {
        fetchData()
        guard Task.isCancelled == false else { return nil }
        let attempts = await slotAttempts()
        let targets = predictedReleaseRefreshTargetsFromLoadedPodcasts(
            after: now,
            attempts: attempts
        )
        let predictedRefreshDates = targets.map { $0.refreshStart }
        guard Task.isCancelled == false else { return nil }
        modelContext.saveIfNeeded()
        return predictedRefreshDates.min()
    }

    func predictedReleaseDate(
        for podcastID: PersistentIdentifier,
        after now: Date = Date()
    ) async -> Date? {
        guard let podcast = fetchPodcast(by: podcastID) else { return nil }

        _ = ensureMetadata(for: podcast)
        let prediction = PodcastReleasePredictor.updateCachedPrediction(
            for: podcast,
            after: now,
            allowRelationshipFallback: true
        )
        modelContext.saveIfNeeded()

        return prediction?.releaseDate ?? podcast.metaData?.nextPredictedReleaseDate
    }

    func predictedReleaseInfo(
        for podcastID: PersistentIdentifier,
        after now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) async -> PredictedReleaseInfo? {
        guard let podcast = fetchPodcast(by: podcastID) else { return nil }

        _ = ensureMetadata(for: podcast)
        guard let prediction = PodcastReleasePredictor.updateCachedPrediction(
            for: podcast,
            after: now,
            allowRelationshipFallback: true
        ) else {
            modelContext.saveIfNeeded()
            return nil
        }
        modelContext.saveIfNeeded()

        return PredictedReleaseInfo(
            releaseDate: prediction.releaseDate,
            cadenceLabel: prediction.cadence.label(calendar: calendar),
            reliability: prediction.reliability,
            refreshWindow: prediction.window,
            targetedRefreshEligible: prediction.reliability.isEligibleForTargetedRefresh,
            predictionUpdatedAt: podcast.metaData?.releasePredictionUpdatedAt
        )
    }

    func nextPredictedReleaseRefreshTarget(
        after now: Date = Date(),
        releaseDelay: TimeInterval = 0,
        retryDelay: TimeInterval = 0
    ) async -> PredictedReleaseRefreshTarget? {
        guard Task.isCancelled == false else { return nil }
        fetchData()
        guard Task.isCancelled == false else { return nil }
        let attempts = await slotAttempts()
        let target = nextPredictedReleaseRefreshTargetFromLoadedPodcasts(
            after: now,
            releaseDelay: releaseDelay,
            retryDelay: retryDelay,
            attempts: attempts
        )
        guard Task.isCancelled == false else { return nil }
        modelContext.saveIfNeeded()
        return target
    }

    func predictedReleaseRefreshCandidates(
        after now: Date = Date(),
        limit: Int? = nil
    ) async -> [PredictedReleaseRefreshTarget] {
        guard Task.isCancelled == false else { return [] }
        fetchData()
        guard Task.isCancelled == false else { return [] }
        let attempts = await slotAttempts()
        let targets = predictedReleaseRefreshCandidatesFromLoadedPodcasts(
            after: now,
            limit: limit,
            attempts: attempts
        )
        guard Task.isCancelled == false else { return [] }
        modelContext.saveIfNeeded()
        return targets
    }

    private func nextPredictedReleaseRefreshTargetFromLoadedPodcasts(
        after now: Date,
        releaseDelay: TimeInterval,
        retryDelay: TimeInterval,
        attempts: [String: PredictedReleaseSlotAttempt]
    ) -> PredictedReleaseRefreshTarget? {
        predictedReleaseRefreshScheduleCandidatesFromLoadedPodcasts(
            after: now,
            releaseDelay: releaseDelay,
            retryDelay: retryDelay,
            attempts: attempts
        ).first
    }

    private func predictedReleaseRefreshCandidatesFromLoadedPodcasts(
        after now: Date,
        limit: Int? = nil,
        attempts: [String: PredictedReleaseSlotAttempt]
    ) -> [PredictedReleaseRefreshTarget] {
        let sortedTargets = predictedReleaseRefreshTargetsFromLoadedPodcasts(
            after: now,
            attempts: attempts
        )
            .sorted { lhs, rhs in
                // Urgency first (overdue / in-window beats merely soon), then the
                // earliest predicted release, then the least-recently refreshed.
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.releaseDate != rhs.releaseDate {
                    return lhs.releaseDate < rhs.releaseDate
                }
                return (lhs.lastRefresh ?? .distantPast) < (rhs.lastRefresh ?? .distantPast)
            }

        guard let limit else { return sortedTargets }
        return Array(sortedTargets.prefix(max(0, limit)))
    }

    private func predictedReleaseRefreshScheduleCandidatesFromLoadedPodcasts(
        after now: Date,
        releaseDelay: TimeInterval,
        retryDelay: TimeInterval,
        attempts: [String: PredictedReleaseSlotAttempt]
    ) -> [PredictedReleaseRefreshTarget] {
        predictedReleaseRefreshTargetsFromLoadedPodcasts(after: now, attempts: attempts)
            .sorted { lhs, rhs in
                let lhsAttempt = lhs.nextAttemptDate(
                    releaseDelay: releaseDelay,
                    retryDelay: retryDelay
                )
                let rhsAttempt = rhs.nextAttemptDate(
                    releaseDelay: releaseDelay,
                    retryDelay: retryDelay
                )
                if lhsAttempt != rhsAttempt { return lhsAttempt < rhsAttempt }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.releaseDate != rhs.releaseDate { return lhs.releaseDate < rhs.releaseDate }
                return (lhs.lastRefresh ?? .distantPast) < (rhs.lastRefresh ?? .distantPast)
            }
    }

    private func predictedReleaseRefreshTargetsFromLoadedPodcasts(
        after now: Date,
        attempts: [String: PredictedReleaseSlotAttempt]
    ) -> [PredictedReleaseRefreshTarget] {
        var targets: [PredictedReleaseRefreshTarget] = []
        for podcast in podcasts {
            guard Task.isCancelled == false else { break }
            guard podcast.metaData?.isSubscribed != false,
                  let feed = podcast.feed else { continue }

            let window: PodcastReleasePredictor.RefreshWindow
            let reliability: PodcastReleasePredictor.Reliability
            if let cachedWindow = PodcastReleasePredictor.cachedRefreshWindow(for: podcast, now: now),
               let cachedReliability = cachedWindow.reliability {
                guard cachedReliability.isEligibleForTargetedRefresh else { continue }
                window = cachedWindow
                reliability = cachedReliability
            } else {
                guard let prediction = PodcastReleasePredictor.updateCachedPrediction(
                    for: podcast,
                    after: now,
                    allowRelationshipFallback: true
                ), prediction.reliability.isEligibleForTargetedRefresh else {
                    continue
                }
                window = prediction.window
                reliability = prediction.reliability
            }
            let attempt = attempts[slotStateKey(for: feed)]
            guard (attempt?.attemptCount ?? 0) < 3 else { continue }

            targets.append(
                PredictedReleaseRefreshTarget(
                    title: podcast.title,
                    feed: feed,
                    releaseDate: window.releaseDate,
                    refreshStart: window.refreshStart,
                    refreshEnd: window.refreshEnd,
                    lastCheck: podcast.metaData?.feedUpdateCheckDate,
                    lastRefresh: podcast.metaData?.lastRefresh,
                    score: backgroundRefreshScore(
                        for: podcast,
                        window: window,
                        now: now
                    ),
                    reliability: reliability,
                    attemptCount: attempt?.releaseDate == window.releaseDate
                        ? (attempt?.attemptCount ?? 0)
                        : 0
                )
            )
        }
        return targets
    }

    private func slotAttempts() async -> [String: PredictedReleaseSlotAttempt] {
        await PredictedReleaseSlotStateStore.shared.snapshot(
            for: podcasts.compactMap { $0.feed }
        )
    }

    private func slotStateKey(for feed: URL) -> String {
        feed.podcastFeedComparisonKeys.sorted().joined(separator: "\n")
    }

    @discardableResult
    func refreshNextPredictedReleasePodcast(
        releaseDelay: TimeInterval,
        now: Date = Date()
    ) async -> Bool {
        await refreshNextPredictedReleasePodcasts(
            limit: 1,
            releaseDelay: releaseDelay,
            now: now
        ) > 0
    }

    @discardableResult
    func refreshNextPredictedReleasePodcasts(
        limit: Int,
        releaseDelay: TimeInterval,
        retryDelay: TimeInterval = BackgroundTaskConfiguration.predictedReleaseRefreshRetryDelay,
        now: Date = Date()
    ) async -> Int {
        let signpostID = OSSignpostID(log: Self.refreshPerformanceLog)
        os_signpost(.begin, log: Self.refreshPerformanceLog, name: "Predicted podcast refresh run", signpostID: signpostID)
        defer {
            os_signpost(.end, log: Self.refreshPerformanceLog, name: "Predicted podcast refresh run", signpostID: signpostID)
        }
        guard await MainActor.run(body: {
            Player.hasActivePlaybackInProcess == false
                && ModelContainerManager.shared.isCloudKitExportInProgress == false
        }) else {
            CrashBreadcrumbs.shared.record(
                "predicted_release_refresh_skipped",
                details: "reason=playback_or_cloudkit_export"
            )
            return 0
        }
        guard await FeedRefreshRunCoordinator.shared.begin() else {
            CrashBreadcrumbs.shared.record(
                "predicted_release_refresh_skipped",
                details: "reason=already_running"
            )
            return 0
        }

        let startedAt = Date()
        let refreshRunID = UUID()
        let maxPodcasts = max(1, limit)
#if DEBUG
        var checkedPodcasts: [RefreshHistoryPodcastCheck] = []
#endif
        fetchData()
        let attempts = await slotAttempts()
        let candidates = predictedReleaseRefreshCandidatesFromLoadedPodcasts(
            after: now,
            attempts: attempts
        )
        modelContext.saveIfNeeded()

        guard candidates.isEmpty == false else {
            CrashBreadcrumbs.shared.record(
                "predicted_release_refresh_skipped",
                details: "reason=no_prediction"
            )
#if DEBUG
            await RefreshHistoryStore.shared.record(
                RefreshHistoryEntry(
                    startedAt: startedAt,
                    finishedAt: Date(),
                    trigger: .backgroundPredictedRelease,
                    checkedPodcasts: checkedPodcasts
                )
            )
#endif
            await FeedRefreshRunCoordinator.shared.finish()
            return 0
        }

        let dueTargets = candidates.filter {
            now >= $0.nextAttemptDate(
                releaseDelay: releaseDelay,
                retryDelay: retryDelay
            )
        }
        guard dueTargets.isEmpty == false else {
            let nextTarget = candidates.min {
                let lhsAttempt = $0.nextAttemptDate(
                    releaseDelay: releaseDelay,
                    retryDelay: retryDelay
                )
                let rhsAttempt = $1.nextAttemptDate(
                    releaseDelay: releaseDelay,
                    retryDelay: retryDelay
                )
                if lhsAttempt != rhsAttempt { return lhsAttempt < rhsAttempt }
                return $0.releaseDate < $1.releaseDate
            }
            let nextDueDate = nextTarget?.nextAttemptDate(
                releaseDelay: releaseDelay,
                retryDelay: retryDelay
            )
            CrashBreadcrumbs.shared.record(
                "predicted_release_refresh_skipped",
                details: "reason=too_early,release=\(nextTarget?.releaseDate.description ?? "unknown"),due=\(nextDueDate?.description ?? "unknown"),now=\(now)"
            )
            await FeedRefreshRunCoordinator.shared.finish()
            return 0
        }

        var attemptedCount = 0
        var updatedCount = 0
        var timedOutCount = 0

        for target in dueTargets.prefix(maxPodcasts) {
            if Task.isCancelled {
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_stopped",
                    details: "reason=cancelled,attempted=\(attemptedCount)"
                )
                break
            }
            if await MainActor.run(body: {
                Player.hasActivePlaybackInProcess
                    || ModelContainerManager.shared.isCloudKitExportInProgress
            }) {
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_stopped",
                    details: "reason=playback_or_cloudkit_export,attempted=\(attemptedCount)"
                )
                break
            }

            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= Self.predictedReleaseRefreshRuntimeLimit {
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_stopped",
                    details: "reason=max_runtime,attempted=\(attemptedCount)"
                )
                break
            }
            if Self.predictedReleaseRefreshRuntimeLimit - elapsed
                < Self.predictedReleaseRefreshMinimumRuntimeRemaining {
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_stopped",
                    details: "reason=runtime_remaining,attempted=\(attemptedCount)"
                )
                break
            }

            guard let podcast = podcasts.first(where: { $0.feed == target.feed }) else {
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_skipped",
                    details: "reason=podcast_missing,feed=\(target.feed.redactedPodcastURLString)"
                )
                continue
            }

            let lastCheckAge = podcast.metaData?.feedUpdateCheckDate
                .map { Int(Date().timeIntervalSince($0)) } ?? -1

            let plannedAttempt = target.nextAttemptDate(
                releaseDelay: releaseDelay,
                retryDelay: retryDelay
            )
            let actualStart = Date()
            CrashBreadcrumbs.shared.record(
                "predicted_release_refresh_started",
                    details: "feed=\(target.feed.redactedPodcastURLString),release=\(target.releaseDate),attempt=\(target.attemptCount + 1),planned=\(plannedAttempt),lateness_seconds=\(Int(actualStart.timeIntervalSince(plannedAttempt)))"
            )

            let remainingRuntime = Self.predictedReleaseRefreshRuntimeLimit
                - Date().timeIntervalSince(startedAt)
            let timeBudget = min(
                Self.predictedReleaseRefreshPerPodcastRuntimeLimit,
                max(1, remainingRuntime)
            )
            await PredictedReleaseSlotStateStore.shared.recordAttempt(
                for: target.feed,
                releaseDate: target.releaseDate,
                at: actualStart
            )
            // These targets are overdue / inside their predicted window, so parse
            // the feed in full rather than trusting a possibly-stale Last-Modified.
            let (result, newEpisodeCount, errorMessage) = await updatePodcastWithTimeBudget(
                target.feed,
                refreshRunID: refreshRunID,
                timeBudget: timeBudget,
                notifyNewEpisodes: true,
                forceParse: true
            )
            attemptedCount += 1

            switch result {
            case .completed(let didUpdate):
                if didUpdate == true { updatedCount += 1 }
                if newEpisodeCount > 0 {
                    await PredictedReleaseSlotStateStore.shared.markFulfilled(
                        for: target.feed,
                        releaseDate: target.releaseDate
                    )
                }
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_completed",
                    details: "updated=\(didUpdate == true),new_episodes=\(newEpisodeCount),fulfilled=\(newEpisodeCount > 0),attempt=\(target.attemptCount + 1),last_check_age=\(lastCheckAge)s"
                )
#if DEBUG
                let podcastResult: RefreshHistoryPodcastResult
                if let errorMessage {
                    podcastResult = .failed(errorMessage)
                } else if didUpdate == true {
                    podcastResult = .refreshed(newEpisodeCount: newEpisodeCount)
                } else {
                    podcastResult = .feedNotUpdated
                }
                checkedPodcasts.append(
                    RefreshHistoryPodcastCheck(
                        title: target.title,
                        feedURL: target.feed,
                        result: podcastResult
                    )
                )
#endif
            case .timedOut:
                timedOutCount += 1
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_timed_out",
                    details: "feed=\(target.feed.redactedPodcastURLString),last_check_age=\(lastCheckAge)s"
                )
#if DEBUG
                checkedPodcasts.append(
                    RefreshHistoryPodcastCheck(
                        title: target.title,
                        feedURL: target.feed,
                        result: .timedOut
                    )
                )
#endif
            }
        }

        CrashBreadcrumbs.shared.record(
            "predicted_release_refresh_completed_batch",
            details: "attempted=\(attemptedCount),updated=\(updatedCount),timed_out=\(timedOutCount)"
        )
#if DEBUG
        await RefreshHistoryStore.shared.record(
            RefreshHistoryEntry(
                startedAt: startedAt,
                finishedAt: Date(),
                trigger: .backgroundPredictedRelease,
                checkedPodcasts: checkedPodcasts
            )
        )
#endif
        if attemptedCount > 0 {
            WatchSyncCoordinator.refreshSoon()
        }
        await FeedRefreshRunCoordinator.shared.finish()
        return attemptedCount
    }

    /// Whether another catch-up pass would still find a feed that missed its
    /// daily check and may be contacted now.
    func hasFeedsDueForDailyCheck(now: Date = Date()) async -> Bool {
        fetchData()
        for due in await podcastsDueForDailyCheck(now: now) {
            guard Task.isCancelled == false else { return false }
            if await isBackgroundFeedCheckEligible(due.podcast.metaData, feed: due.feed, now: now) {
                return true
            }
        }
        return false
    }

    /// Feeds that missed their daily check, longest-waiting attempt first, so
    /// a feed that keeps failing moves to the back instead of blocking others.
    private func podcastsDueForDailyCheck(now: Date) async -> [(podcast: Podcast, feed: URL)] {
        let states = await BackgroundFeedRefreshStateStore.shared.states(for: podcasts.compactMap(\.feed))
        return podcasts
            .compactMap { podcast -> (podcast: Podcast, feed: URL, lastAttempt: Date)? in
                guard podcast.metaData?.isSubscribed != false, let feed = podcast.feed else { return nil }
                let state = states[feed]
                // Manual refreshes only update the podcast metadata.
                let lastSuccess = [state?.lastSuccessfulCheck, podcast.metaData?.lastSuccessfulFeedCheckAt]
                    .compactMap(\.self).max()
                let lastAttempt = [state?.lastAttempt, podcast.metaData?.feedUpdateCheckDate]
                    .compactMap(\.self).max()
                guard PodcastBackgroundRefreshPriority.isDailyCheckDue(
                    lastSuccess: lastSuccess,
                    lastAttempt: lastAttempt,
                    now: now
                ) else { return nil }
                return (podcast, feed, lastAttempt ?? .distantPast)
            }
            .sorted { $0.lastAttempt < $1.lastAttempt }
            .map { ($0.podcast, $0.feed) }
    }

    private func podcastsPrioritizedForBackgroundRefresh(
        now: Date
    ) async -> [(podcast: Podcast, forceParse: Bool)] {
        let liveFeatureEnabled = showLivePodcastsEnabled()
        let rankedPodcasts = podcasts
            .filter { $0.metaData?.isSubscribed != false }
            .map { podcast -> (podcast: Podcast, window: PodcastReleasePredictor.RefreshWindow?, score: Int) in
                // Selection must stay cheap enough to leave time for feed checks.
                // Recomputing predictions here traverses every episode relationship
                // and can consume an entire background task on a large library.
                let window = PodcastReleasePredictor.cachedRefreshWindow(for: podcast, now: now)
                return (
                    podcast: podcast,
                    window: window,
                    score: backgroundRefreshScore(for: podcast, window: window, now: now)
                        + (liveFeatureEnabled ? liveRefreshPriority(for: podcast, now: now) : 0)
                )
            }

        let ranked = rankedPodcasts
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }

                // A HEAD-only unchanged result still counts as an actual
                // check. Older feeds break ties between equally urgent feeds.
                let lhsCheck = lhs.podcast.metaData?.feedUpdateCheckDate ?? .distantPast
                let rhsCheck = rhs.podcast.metaData?.feedUpdateCheckDate ?? .distantPast
                if lhsCheck != rhsCheck { return lhsCheck < rhsCheck }
                return (lhs.podcast.metaData?.lastRefresh ?? .distantPast)
                    < (rhs.podcast.metaData?.lastRefresh ?? .distantPast)
            }
            .map { entry in
                (
                    podcast: entry.podcast,
                    forceParse: (liveFeatureEnabled
                        && liveRefreshPriority(for: entry.podcast, now: now) > 0)
                        || (entry.window.map { now >= $0.refreshStart } ?? false)
                )
            }
        // Every other slot goes to a feed that missed its daily check, so
        // release urgency cannot starve the rest of the library, and a large
        // backlog cannot starve expected releases.
        let dueIDs = await podcastsDueForDailyCheck(now: now).map(\.podcast.persistentModelID)
        let rankedByID = Dictionary(
            ranked.map { ($0.podcast.persistentModelID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let dueSet = Set(dueIDs)
        return PodcastBackgroundRefreshPriority.alternating(
            dueIDs.compactMap { rankedByID[$0] },
            ranked.filter { dueSet.contains($0.podcast.persistentModelID) == false }
        )
    }

    private func isBackgroundFeedCheckEligible(_ metadata: PodcastMetaData?, feed: URL, now: Date) async -> Bool {
        if let retryAfter = metadata?.authenticationRetryAfter, retryAfter > now { return false }

        if let failureDate = metadata?.lastFeedFailureDate {
            let status = metadata?.lastFeedFailureStatusCode ?? 0
            let retryDelay: TimeInterval
            if status == 401 || status == 403 {
                retryDelay = 6 * 60 * 60
            } else if status == 429 || (500...599).contains(status) {
                retryDelay = 60 * 60
            } else {
                let failures = max(1, metadata?.consecutiveFeedFailureCount ?? 0)
                retryDelay = min(15 * 60 * pow(2, Double(min(failures - 1, 4))), 4 * 60 * 60)
            }
            if now.timeIntervalSince(failureDate) < retryDelay { return false }
        }

        let state = await BackgroundFeedRefreshStateStore.shared.state(for: feed)
        if let lastAttempt = state?.lastAttempt,
           now.timeIntervalSince(lastAttempt) < 15 * 60 {
            return false
        }
        let lastSuccessfulCheck: Date?
        if let state {
            lastSuccessfulCheck = state.lastSuccessfulCheck
        } else {
            // Older installs only have feedUpdateCheckDate, which may be an
            // attempt. Use it once as a conservative migration baseline.
            lastSuccessfulCheck = metadata?.feedUpdateCheckDate
        }
        guard let lastSuccessfulCheck else { return true }
        return now.timeIntervalSince(lastSuccessfulCheck) >= BackgroundTaskConfiguration.backgroundFeedCheckInterval
    }

    private func showLivePodcastsEnabled() -> Bool {
        let descriptor = FetchDescriptor<PodcastSettings>(
            predicate: #Predicate<PodcastSettings> { $0.title == "de.holgerkrupp.podbay.queue" }
        )
        let globalSettings = try? modelContext.fetch(descriptor).first
        return globalSettings?.showLivePodcasts != false
    }

    private func liveRefreshPriority(for podcast: Podcast, now: Date) -> Int {
        let relevantItems = podcast.liveItems.filter { item in
            switch item.status {
            case .live:
                return true
            case .pending:
                guard let start = item.start else { return true }
                return start.timeIntervalSince(now) <= 2 * 60 * 60 && start.timeIntervalSince(now) > -30 * 60
            case .ended, .unknown(_):
                return false
            }
        }
        guard relevantItems.isEmpty == false else { return 0 }
        return relevantItems.contains(where: { $0.status == .live }) ? 10_000 : 5_000
    }

    private func backgroundRefreshScore(
        for podcast: Podcast,
        prediction: PodcastReleasePredictor.Prediction?,
        now: Date
    ) -> Int {
        backgroundRefreshScore(for: podcast, window: prediction?.window, now: now)
    }

    private func backgroundRefreshScore(
        for podcast: Podcast,
        window: PodcastReleasePredictor.RefreshWindow?,
        now: Date
    ) -> Int {
        PodcastBackgroundRefreshPriority.score(
            window: window,
            now: now,
            lastRefresh: podcast.metaData?.lastRefresh
        )
    }

    func bgupdateFeeds(reason: FeedRefreshReason = .foregroundQuiet) async{
        // An episode still waiting to be filled in would look new to a refresh.
        guard StoreRuntimeProjection.isLibraryBackfillPending == false else {
            CrashBreadcrumbs.shared.record("bgupdate_feeds_skipped", details: "reason=library_backfill_pending")
#if DEBUG
            await recordSkippedFeedRefresh("library_backfill_pending", for: reason)
#endif
            return
        }
        let signpostID = OSSignpostID(log: Self.refreshPerformanceLog)
        os_signpost(.begin, log: Self.refreshPerformanceLog, name: "Background podcast refresh run", signpostID: signpostID)
        defer {
            os_signpost(.end, log: Self.refreshPerformanceLog, name: "Background podcast refresh run", signpostID: signpostID)
        }
        guard Task.isCancelled == false else {
#if DEBUG
            await recordSkippedFeedRefresh("cancelled", for: reason)
#endif
            return
        }
        guard Task.isCancelled == false,
              await MainActor.run(body: {
            ModelContainerManager.shared.isCloudKitExportInProgress == false
        }) else {
            CrashBreadcrumbs.shared.record("bgupdate_feeds_skipped", details: "reason=cloudkit_export")
#if DEBUG
            await recordSkippedFeedRefresh(Task.isCancelled ? "cancelled" : "cloudkit_export", for: reason)
#endif
            return
        }
        guard Task.isCancelled == false,
              await FeedRefreshRunCoordinator.shared.begin() else {
            CrashBreadcrumbs.shared.record("bgupdate_feeds_skipped", details: "reason=already_running")
#if DEBUG
            await recordSkippedFeedRefresh(Task.isCancelled ? "cancelled" : "already_running", for: reason)
#endif
            return
        }
        guard Task.isCancelled == false else {
            await FeedRefreshRunCoordinator.shared.finish()
#if DEBUG
            await recordSkippedFeedRefresh("cancelled", for: reason)
#endif
            return
        }

        // this updates the feeds. It takes more time
        // check only those that are not marked as old during the last run

       //  AppDiagnostics.log("bgupdateFeeds")
        
        let startedAt = Date()
        let cpuStartedAt = Self.processCPUTime()
        let refreshRunID = UUID()
        let playbackWasActive = await MainActor.run { Player.hasActivePlaybackInProcess }
        let policy = BackgroundFeedRefreshPolicy.forReason(reason, playbackActive: playbackWasActive)
        fetchData()
        var updated = 0
        var processed = 0
        var successfulChecks = 0
        var timedOut = 0
#if DEBUG
        var checkedPodcasts: [RefreshHistoryPodcastCheck] = []
#endif
        var stopReason = "candidate_pool_exhausted"

        CrashBreadcrumbs.shared.record(
            "bgupdate_feeds_started",
            details: "reason=\(reason),podcasts=\(podcasts.count),limit=\(policy.maxPodcastsPerRun),playback_limited=\(playbackWasActive)"
        )

        let candidates = await makeBackgroundFeedRefreshCandidates(startedAt: startedAt, policy: policy)
        let candidatePreparationDuration = Date().timeIntervalSince(startedAt)
        if candidates.isEmpty {
            stopReason = candidatePreparationDuration >= policy.candidateSelectionBudget
                ? "selection_budget"
                : "no_eligible_feeds"
        }
        CrashBreadcrumbs.shared.record(
            "bgupdate_feeds_candidates_prepared",
            details: "candidates=\(candidates.count),concurrency=\(policy.maxConcurrentPodcastUpdates)"
        )

        var candidateIndex = 0
        while candidateIndex < candidates.count {
            if Task.isCancelled {
                stopReason = "cancelled"
                CrashBreadcrumbs.shared.record("bgupdate_feeds_stopped", details: "reason=cancelled")
                break
            }
            if playbackWasActive == false,
               await MainActor.run(body: { Player.hasActivePlaybackInProcess }) {
                stopReason = "playback_started"
                CrashBreadcrumbs.shared.record(
                    "bgupdate_feeds_stopped",
                    details: "reason=playback_started"
                )
                break
            }
            if await MainActor.run(body: {
                ModelContainerManager.shared.isCloudKitExportInProgress
            }) {
                stopReason = "cloudkit_export"
                CrashBreadcrumbs.shared.record(
                    "bgupdate_feeds_stopped",
                    details: "reason=cloudkit_export"
                )
                break
            }
            if Task.isCancelled { break }

            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= policy.maxRuntime {
                stopReason = "max_runtime"
                CrashBreadcrumbs.shared.record("bgupdate_feeds_stopped", details: "reason=max_runtime")
                break
            }
            if policy.maxRuntime - elapsed < policy.minimumRuntimeRemainingBeforeStartingFeed {
                stopReason = "runtime_remaining"
                CrashBreadcrumbs.shared.record("bgupdate_feeds_stopped", details: "reason=runtime_remaining")
                break
            }

            let startingCandidateIndex = candidateIndex
            candidateIndex = await withTaskGroup(of: BackgroundFeedRefreshResult.self) { group in
                var nextCandidateIndex = startingCandidateIndex
                func addNextCandidate() {
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let remainingRuntime = policy.maxRuntime - elapsed
                    guard nextCandidateIndex < candidates.count,
                          Task.isCancelled == false,
                          remainingRuntime >= policy.minimumRuntimeRemainingBeforeStartingFeed else { return }
                    let candidate = candidates[nextCandidateIndex]
                    nextCandidateIndex += 1
                    let timeBudget = min(
                        policy.perPodcastRuntimeLimit,
                        max(1, remainingRuntime - policy.minimumRuntimeRemainingBeforeStartingFeed)
                    )
                    group.addTask(priority: .background) {
                        let (result, newEpisodeCount, errorMessage) = await self.updatePodcastWithTimeBudget(
                            candidate.feed,
                            refreshRunID: refreshRunID,
                            timeBudget: timeBudget,
                            notifyNewEpisodes: policy.notifyNewEpisodes,
                            forceParse: candidate.forceParse
                        )
                        return BackgroundFeedRefreshResult(
                            title: candidate.title,
                            feed: candidate.feed,
                            lastCheckAge: candidate.lastCheckAge,
                            result: result,
                            newEpisodeCount: newEpisodeCount,
                            errorMessage: errorMessage
                        )
                    }
                }

                for _ in 0..<policy.maxConcurrentPodcastUpdates { addNextCandidate() }

                while let refreshResult = await group.next() {
                    processed += 1
                    switch refreshResult.result {
                    case .completed(let new):
                        if refreshResult.errorMessage == nil {
                            successfulChecks += 1
                            if new == true { updated += 1 }
                        }
#if DEBUG
                        let podcastResult: RefreshHistoryPodcastResult
                        if let errorMessage = refreshResult.errorMessage {
                            podcastResult = .failed(errorMessage)
                        } else if new == true {
                            podcastResult = .refreshed(newEpisodeCount: refreshResult.newEpisodeCount)
                        } else {
                            podcastResult = .feedNotUpdated
                        }
                        checkedPodcasts.append(
                            RefreshHistoryPodcastCheck(
                                title: refreshResult.title,
                                feedURL: refreshResult.feed,
                                result: podcastResult
                            )
                        )
#endif
                    case .timedOut:
                        timedOut += 1
                        CrashBreadcrumbs.shared.record(
                            "bgupdate_feed_timed_out",
                            details: "feed=\(refreshResult.feed.redactedPodcastURLString),last_check_age=\(refreshResult.lastCheckAge)s"
                        )
#if DEBUG
                        checkedPodcasts.append(
                            RefreshHistoryPodcastCheck(
                                title: refreshResult.title,
                                feedURL: refreshResult.feed,
                                result: .timedOut
                            )
                        )
#endif
                    }
                    if Task.isCancelled {
                        stopReason = "cancelled"
                    } else if playbackWasActive == false,
                              await MainActor.run(body: { Player.hasActivePlaybackInProcess }) {
                        stopReason = "playback_started"
                    } else if await MainActor.run(body: { ModelContainerManager.shared.isCloudKitExportInProgress }) {
                        stopReason = "cloudkit_export"
                    } else if Date().timeIntervalSince(startedAt) >= policy.maxRuntime {
                        stopReason = "max_runtime"
                    } else {
                        addNextCandidate()
                    }
                }
                return nextCandidateIndex
            }
            if candidateIndex < candidates.count,
               Date().timeIntervalSince(startedAt) >= policy.maxRuntime {
                stopReason = "max_runtime"
            } else if candidateIndex < candidates.count,
                      policy.maxRuntime - Date().timeIntervalSince(startedAt)
                        < policy.minimumRuntimeRemainingBeforeStartingFeed {
                stopReason = "runtime_remaining"
            }
        }

        if candidateIndex == candidates.count, processed < candidates.count, stopReason == "candidate_pool_exhausted" {
            stopReason = Task.isCancelled ? "cancelled" : "runtime_or_cancellation"
        }

        let finishedAt = Date()
        let cpuDuration = max(0, Self.processCPUTime() - cpuStartedAt)

        CrashBreadcrumbs.shared.record(
            "bgupdate_feeds_completed",
            details: "candidates=\(candidates.count),attempted=\(processed),checked=\(successfulChecks),failed=\(max(0, processed - successfulChecks)),remaining=\(max(0, candidates.count - processed)),updated=\(updated),timed_out=\(timedOut),stop=\(stopReason),selection_ms=\(Int(candidatePreparationDuration * 1000)),wall_ms=\(Int(finishedAt.timeIntervalSince(startedAt) * 1000)),cpu_ms=\(Int(cpuDuration * 1000))"
        )
#if DEBUG
        await RefreshHistoryStore.shared.record(
            RefreshHistoryEntry(
                startedAt: startedAt,
                finishedAt: finishedAt,
                trigger: refreshHistoryTrigger(for: reason),
                checkedPodcasts: checkedPodcasts,
                diagnostics: RefreshHistoryDiagnostics(
                    candidatePreparationDuration: candidatePreparationDuration,
                    processCPUTime: cpuDuration,
                    stopReason: stopReason,
                    candidates: candidates.count,
                    remaining: max(0, candidates.count - processed)
                )
            )
        )
#endif
        guard Task.isCancelled == false else {
            await FeedRefreshRunCoordinator.shared.finish()
            return
        }
        // A sweep that did not actually start a feed leaves the ordinary
        // cadence eligible for the next grant.
        // Freshness is tracked per feed by feedUpdateCheckDate. Failed and
        // timed-out attempts never make the whole library appear current.
        WatchSyncCoordinator.refreshSoon()
        await FeedRefreshRunCoordinator.shared.finish()
    }

    private static func processCPUTime() -> TimeInterval {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }

#if DEBUG
    private func recordSkippedFeedRefresh(_ stopReason: String, for reason: FeedRefreshReason) async {
        let now = Date()
        await RefreshHistoryStore.shared.record(
            RefreshHistoryEntry(
                startedAt: now,
                finishedAt: now,
                trigger: refreshHistoryTrigger(for: reason),
                checkedPodcasts: [],
                diagnostics: RefreshHistoryDiagnostics(
                    candidatePreparationDuration: 0,
                    processCPUTime: 0,
                    stopReason: stopReason,
                    candidates: 0,
                    remaining: 0
                )
            )
        )
    }

    private func refreshHistoryTrigger(for reason: FeedRefreshReason) -> RefreshHistoryTrigger {
        switch reason {
        case .foregroundQuiet, .foregroundCatchUp:
            .backgroundForegroundQuiet
        case .appRefresh:
            .backgroundAppRefresh
        case .processing:
            .backgroundProcessing
        }
    }
#endif
    
    private func latestFetchedEpisode(for podcast: Podcast) -> Episode? {
        podcast.episodes?.max {
            ($0.publishDate ?? .distantPast) < ($1.publishDate ?? .distantPast)
        }
    }

    private func opmlAttribute(_ name: String, _ value: String?) -> String {
        guard let value, value.isEmpty == false else { return "" }
        return " \(name)=\"\(value.xmlEscaped)\""
    }

    func generateOPML() -> String {
        fetchData()
        // print("generate OPML")
        var opmlString = """
    <?xml version="1.0" encoding="UTF-8"?>\n
    <opml version="1.1">\n
        <head>\n
            <title>Up Next Podcasts</title>\n
        </head>\n
        <body>\n
    """
        
        for podcast in podcasts {
            guard let feedURL = podcast.feed,
                  feedURL.isLikelyPrivatePodcastURL == false else {
                // Tokenized/private feeds are intentionally omitted from the
                // default OPML export. The feed URL is the credential.
                continue
            }
            let latestEpisode = latestFetchedEpisode(for: podcast)
            let lastRefresh = podcast.metaData?.lastRefresh?.opmlMetadataString()
            let lastEpisodeDate = latestEpisode?.publishDate?.opmlMetadataString()
            let lastEpisodeURL = latestEpisode?.url.flatMap {
                $0.isLikelyPrivatePodcastURL ? nil : $0.absoluteString
            }

            opmlString += """
            <outline text="\(podcast.title.xmlEscaped)" type="rss" xmlUrl="\(feedURL.absoluteString.xmlEscaped)"\(opmlAttribute("upnextLastRefresh", lastRefresh))\(opmlAttribute("upnextLastEpisodeDate", lastEpisodeDate))\(opmlAttribute("upnextLastEpisodeURL", lastEpisodeURL)) />\n
        """
        }
        
        opmlString += """
        </body>\n
    </opml>\n
    """
        
        return opmlString
    }
    



}

actor FeedRefreshRunCoordinator {
    static let shared = FeedRefreshRunCoordinator()

    private var isRunning = false
    private var isSchedulePredictionRunning = false

    func hasActiveRefreshRun() -> Bool {
        isRunning
    }

    func begin() async -> Bool {
        while isSchedulePredictionRunning {
            guard Task.isCancelled == false else { return false }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return false
            }
        }
        guard isRunning == false else { return false }
        isRunning = true
        return true
    }

    func beginSchedulePrediction() -> Bool {
        guard isRunning == false,
              isSchedulePredictionRunning == false else { return false }
        isSchedulePredictionRunning = true
        return true
    }

    func finishSchedulePrediction() {
        isSchedulePredictionRunning = false
    }

    func finish() {
        isRunning = false
    }
}

extension String {
    var xmlEscaped: String {
        var escaped = self
        escaped = escaped.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "'", with: "&apos;")
        return escaped
    }
}

struct PodcastReleasePredictor {
    struct Reliability: Sendable, Equatable {
        enum Status: String, Sendable, Equatable {
            case highConfidence
            case insufficientHistory
            case lowAccuracy
            case unstableCadence
            case unstableTimeOfDay
            case missedRelease
            case changedSchedule
            case ambiguousTimeZone
        }

        let status: Status
        let comparableReleaseCount: Int
        let evaluatedReleaseCount: Int
        let accurateReleaseCount: Int
        let accuracy: Double
        let medianAbsoluteError: TimeInterval?

        var isHighConfidence: Bool { status == .highConfidence }
        var isEligibleForTargetedRefresh: Bool { isHighConfidence }
    }

    struct Prediction: Sendable, Equatable {
        let releaseDate: Date
        let refreshStart: Date
        let refreshEnd: Date
        let cadence: ReleaseCadence
        let reliability: Reliability

        var window: RefreshWindow {
            RefreshWindow(
                releaseDate: releaseDate,
                refreshStart: refreshStart,
                refreshEnd: refreshEnd,
                reliability: reliability
            )
        }
    }

    /// The scheduling-relevant part of a `Prediction`, which is all the
    /// background-refresh passes need and all that is persisted.
    struct RefreshWindow: Sendable, Equatable {
        let releaseDate: Date
        let refreshStart: Date
        let refreshEnd: Date
        let reliability: Reliability?

        init(
            releaseDate: Date,
            refreshStart: Date,
            refreshEnd: Date,
            reliability: Reliability? = nil
        ) {
            self.releaseDate = releaseDate
            self.refreshStart = refreshStart
            self.refreshEnd = refreshEnd
            self.reliability = reliability
        }
    }

    struct ReleasePattern: Sendable, Equatable {
        let latestReleaseDate: Date
        let cadence: ReleaseCadence
        let estimatedInterval: TimeInterval
    }

    enum ReleaseCadence: Sendable, Equatable {
        case daily
        case weekly(weekday: Int)
        case weekdays([Int])
        case interval(days: Int)
        case frequent
        case irregular(days: Int)

        func label(calendar: Calendar = .autoupdatingCurrent) -> String {
            switch self {
            case .daily:
                return String(localized: "Daily")
            case .weekly(let weekday):
                return String(localized: "Weekly on \(Self.fullWeekdayName(for: weekday))")
            case .weekdays(let weekdays):
                return Self.sortedWeekdays(weekdays, calendar: calendar)
                    .map(Self.shortWeekdayName(for:))
                    .joined(separator: ", ")
            case .interval(let days):
                if days <= 1 { return String(localized: "Daily") }
                if days.isMultiple(of: 7) {
                    let weeks = max(1, days / 7)
                    return weeks == 1 ? String(localized: "Weekly") : String(localized: "Every \(weeks) weeks")
                }
                return String(localized: "Every \(days) days")
            case .frequent:
                return String(localized: "Several times a day")
            case .irregular(let days):
                if days <= 1 { return String(localized: "Irregular, about daily") }
                if days.isMultiple(of: 7) {
                    let weeks = max(1, days / 7)
                    return weeks == 1
                        ? String(localized: "Irregular, about weekly")
                        : String(localized: "Irregular, about every \(weeks) weeks")
                }
                return String(localized: "Irregular, about every \(days) days")
            }
        }

        var isIrregular: Bool {
            if case .irregular = self { return true }
            return false
        }

        var estimatedInterval: TimeInterval {
            let day: TimeInterval = 24 * 60 * 60
            switch self {
            case .frequent:
                return 12 * 60 * 60
            case .daily:
                return day
            case .weekly:
                return 7 * day
            case .weekdays(let weekdays):
                return 7 * day / Double(max(1, weekdays.count))
            case .interval(let days), .irregular(let days):
                return TimeInterval(max(1, days)) * day
            }
        }

        static func sortedWeekdays(_ weekdays: [Int], calendar: Calendar) -> [Int] {
            let firstWeekday = calendar.firstWeekday
            return weekdays.sorted { lhs, rhs in
                weekdaySortIndex(lhs, firstWeekday: firstWeekday)
                    < weekdaySortIndex(rhs, firstWeekday: firstWeekday)
            }
        }

        private static func weekdaySortIndex(_ weekday: Int, firstWeekday: Int) -> Int {
            (weekday - firstWeekday + 7) % 7
        }

        private static func fullWeekdayName(for weekday: Int) -> String {
            weekdayName(weekday, in: Calendar.autoupdatingCurrent.weekdaySymbols)
        }

        private static func shortWeekdayName(for weekday: Int) -> String {
            weekdayName(weekday, in: Calendar.autoupdatingCurrent.shortWeekdaySymbols)
        }

        /// Calendar weekdays are 1-based and always start on Sunday.
        private static func weekdayName(_ weekday: Int, in symbols: [String]) -> String {
            symbols.indices.contains(weekday - 1) ? symbols[weekday - 1] : "?"
        }
    }

    private struct WeeklySlot {
        let weekday: Int
        let minuteOfDay: Int
    }

    private static let maximumEpisodes = 32
    private static let minimumEpisodes = 3
    private static let refreshLeadTime: TimeInterval = 30 * 60
    private static let minimumInterval: TimeInterval = 6 * 60 * 60
    private static let maximumInterval: TimeInterval = 45 * 24 * 60 * 60
    private static let minimumIrregularIntervals = 4
    private static let irregularIntervalPercentile = 0.75
    private static let minimumFollowUpTime: TimeInterval = 3 * 60 * 60
    private static let maximumFollowUpTime: TimeInterval = 24 * 60 * 60
    private static let minimumReliableEpisodes = 8
    private static let minimumReliabilitySamples = 5
    private static let reliableErrorTolerance: TimeInterval = 10 * 60

    static func prediction(
        for podcast: Podcast,
        after now: Date,
        newestCommittedPublishDate: Date? = nil,
        allowRelationshipFallback: Bool = false
    ) -> Prediction? {
        let dates = recentPublishDates(
            for: podcast,
            before: now.addingTimeInterval(24 * 60 * 60),
            limit: maximumEpisodes,
            allowRelationshipFallback: allowRelationshipFallback
        )
        let committedDates = newestCommittedPublishDate.map { dates + [$0] } ?? dates
        return prediction(
            from: committedDates,
            after: now,
            calendar: .autoupdatingCurrent
        )
    }

    static func releasePattern(
        for podcast: Podcast,
        before now: Date,
        allowRelationshipFallback: Bool = false
    ) -> ReleasePattern? {
        let dates = recentPublishDates(
            for: podcast,
            before: now.addingTimeInterval(24 * 60 * 60),
            limit: maximumEpisodes,
            allowRelationshipFallback: allowRelationshipFallback
        )
        return releasePattern(
            from: dates,
            before: now,
            calendar: .autoupdatingCurrent
        )
    }

    static func releasePattern(
        from publishDates: [Date],
        before now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> ReleasePattern? {
        let dates = normalizedPublishDates(publishDates, before: now.addingTimeInterval(24 * 60 * 60))
        guard dates.count >= minimumEpisodes, let latestRelease = dates.last else { return nil }

        let intervals = zip(dates.dropFirst(), dates)
            .map { newer, older in newer.timeIntervalSince(older) }
            .filter { $0 >= minimumInterval && $0 <= maximumInterval }
        guard intervals.count >= minimumEpisodes - 1 else { return nil }

        let typicalInterval = median(intervals)
        let cadence: ReleaseCadence
        let estimatedInterval: TimeInterval
        if let slots = recurringWeeklySlots(
            from: dates,
            typicalInterval: typicalInterval,
            calendar: calendar
        ) {
            cadence = releaseCadence(from: slots, calendar: calendar)
            estimatedInterval = cadence.estimatedInterval
        } else if intervalIsConsistent(intervals, around: typicalInterval) {
            cadence = releaseCadence(fromInterval: typicalInterval, isIrregular: false)
            estimatedInterval = typicalInterval
        } else if let irregularInterval = irregularReleaseInterval(from: intervals) {
            cadence = releaseCadence(fromInterval: irregularInterval, isIrregular: true)
            estimatedInterval = irregularInterval
        } else {
            return nil
        }

        return ReleasePattern(
            latestReleaseDate: latestRelease,
            cadence: cadence,
            estimatedInterval: estimatedInterval
        )
    }

    /// How long a persisted prediction stays usable without recomputing.
    static let cachedWindowLifetime: TimeInterval = 6 * 60 * 60

    /// The refresh window `updateCachedPrediction` last persisted, read straight
    /// off the metadata.
    ///
    /// The scheduling passes run over every subscribed podcast on every
    /// background transition and on every background-task launch. Recomputing
    /// each one fetches that podcast's episode rows, and CoreData populates the
    /// inverse to-many relationship while it does — with a large library that
    /// held the main thread past the 5s suspension deadline and tripped the
    /// launch watchdog. Only the dates are cached: `cadence` is display-only, so
    /// the display paths keep recomputing.
    static func cachedRefreshWindow(
        for podcast: Podcast,
        now: Date,
        maxAge: TimeInterval = cachedWindowLifetime
    ) -> RefreshWindow? {
        guard let metaData = podcast.metaData,
              let updatedAt = metaData.releasePredictionUpdatedAt,
              updatedAt <= now,
              now.timeIntervalSince(updatedAt) < maxAge,
              // A feed parsed since the cache was written may have landed the
              // episode this prediction was anchored on.
              (metaData.lastRefresh ?? .distantPast) <= updatedAt,
              let releaseDate = metaData.nextPredictedReleaseDate,
              let refreshStart = metaData.nextPredictedRefreshStartDate,
              let refreshEnd = metaData.nextPredictedRefreshEndDate,
              // A window that has already lapsed needs a fresh prediction.
              now < refreshEnd
        else {
            return nil
        }

        return RefreshWindow(
            releaseDate: releaseDate,
            refreshStart: refreshStart,
            refreshEnd: refreshEnd,
            reliability: cachedReliability(for: metaData)
        )
    }

    private static func cachedReliability(for metaData: PodcastMetaData) -> Reliability? {
        guard let rawValue = metaData.releasePredictionReliabilityStatusRawValue,
              let status = Reliability.Status(rawValue: rawValue) else {
            return nil
        }
        return Reliability(
            status: status,
            comparableReleaseCount: metaData.releasePredictionComparableReleaseCount,
            evaluatedReleaseCount: metaData.releasePredictionEvaluatedReleaseCount,
            accurateReleaseCount: metaData.releasePredictionAccurateReleaseCount,
            accuracy: metaData.releasePredictionAccuracy,
            medianAbsoluteError: metaData.releasePredictionMedianAbsoluteError
        )
    }

    @discardableResult
    static func updateCachedPrediction(
        for podcast: Podcast,
        after now: Date,
        newestCommittedPublishDate: Date? = nil,
        forceRecompute: Bool = false,
        allowRelationshipFallback: Bool = false
    ) -> Prediction? {
        let prediction = prediction(
            for: podcast,
            after: now,
            newestCommittedPublishDate: newestCommittedPublishDate,
            allowRelationshipFallback: allowRelationshipFallback
        )

        guard let metaData = podcast.metaData else {
            return prediction
        }

        let releaseDate = prediction?.releaseDate
        let refreshStart = prediction?.refreshStart
        let refreshEnd = prediction?.refreshEnd
        let reliability = prediction?.reliability

        guard forceRecompute
            || metaData.nextPredictedReleaseDate != releaseDate
            || metaData.nextPredictedRefreshStartDate != refreshStart
            || metaData.nextPredictedRefreshEndDate != refreshEnd
            || metaData.releasePredictionReliabilityStatusRawValue != reliability?.status.rawValue
            || metaData.releasePredictionComparableReleaseCount != (reliability?.comparableReleaseCount ?? 0)
            || metaData.releasePredictionEvaluatedReleaseCount != (reliability?.evaluatedReleaseCount ?? 0)
            || metaData.releasePredictionAccurateReleaseCount != (reliability?.accurateReleaseCount ?? 0)
            || metaData.releasePredictionAccuracy != (reliability?.accuracy ?? 0)
            || metaData.releasePredictionMedianAbsoluteError != reliability?.medianAbsoluteError
        else {
            return prediction
        }

        metaData.nextPredictedReleaseDate = releaseDate
        metaData.nextPredictedRefreshStartDate = refreshStart
        metaData.nextPredictedRefreshEndDate = refreshEnd
        metaData.releasePredictionUpdatedAt = now
        metaData.releasePredictionReliabilityStatusRawValue = reliability?.status.rawValue
        metaData.releasePredictionComparableReleaseCount = reliability?.comparableReleaseCount ?? 0
        metaData.releasePredictionEvaluatedReleaseCount = reliability?.evaluatedReleaseCount ?? 0
        metaData.releasePredictionAccurateReleaseCount = reliability?.accurateReleaseCount ?? 0
        metaData.releasePredictionAccuracy = reliability?.accuracy ?? 0
        metaData.releasePredictionMedianAbsoluteError = reliability?.medianAbsoluteError
        return prediction
    }

    static func prediction(
        from publishDates: [Date],
        after now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Prediction? {
        let dates = normalizedPublishDates(publishDates, before: now.addingTimeInterval(24 * 60 * 60))
        guard dates.count >= minimumEpisodes else { return nil }

        guard let core = predictionCore(from: dates, after: now, calendar: calendar) else {
            return nil
        }

        return Prediction(
            releaseDate: core.releaseDate,
            refreshStart: core.refreshStart,
            refreshEnd: core.refreshEnd,
            cadence: core.cadence,
            reliability: assessReliability(
                from: dates,
                prediction: core,
                calendar: calendar
            )
        )
    }

    private struct CorePrediction {
        let releaseDate: Date
        let refreshStart: Date
        let refreshEnd: Date
        let cadence: ReleaseCadence
    }

    private static func predictionCore(
        from dates: [Date],
        after now: Date,
        calendar: Calendar
    ) -> CorePrediction? {
        guard dates.count >= minimumEpisodes, let latestRelease = dates.last else { return nil }

        let intervals = zip(dates.dropFirst(), dates)
            .map { newer, older in newer.timeIntervalSince(older) }
            .filter { $0 >= minimumInterval && $0 <= maximumInterval }
        guard intervals.count >= minimumEpisodes - 1 else { return nil }

        let typicalInterval = median(intervals)
        let followUpTime = min(
            maximumFollowUpTime,
            max(minimumFollowUpTime, typicalInterval * 0.25)
        )

        let nextRelease: Date
        let cadence: ReleaseCadence
        if let slots = recurringWeeklySlots(
            from: dates,
            typicalInterval: typicalInterval,
            calendar: calendar
        ), let scheduledRelease = nextScheduledRelease(
            in: slots,
            afterLatestRelease: latestRelease,
            now: now,
            followUpTime: followUpTime,
            calendar: calendar
        ) {
            nextRelease = scheduledRelease
            cadence = releaseCadence(from: slots, calendar: calendar)
        } else {
            let interval: TimeInterval
            let isIrregular: Bool
            if intervalIsConsistent(intervals, around: typicalInterval) {
                interval = typicalInterval
                isIrregular = false
            } else if let irregularInterval = irregularReleaseInterval(from: intervals) {
                interval = irregularInterval
                isIrregular = true
            } else {
                return nil
            }

            nextRelease = nextIntervalRelease(
                afterLatestRelease: latestRelease,
                interval: interval,
                now: now,
                followUpTime: followUpTime
            )
            cadence = releaseCadence(fromInterval: interval, isIrregular: isIrregular)
        }

        return CorePrediction(
            releaseDate: nextRelease,
            refreshStart: nextRelease.addingTimeInterval(-refreshLeadTime),
            refreshEnd: nextRelease.addingTimeInterval(followUpTime),
            cadence: cadence
        )
    }

    private static func assessReliability(
        from dates: [Date],
        prediction: CorePrediction,
        calendar: Calendar
    ) -> Reliability {
        let intervals = zip(dates.dropFirst(), dates)
            .map { newer, older in newer.timeIntervalSince(older) }
        let comparableCount = dates.count

        guard comparableCount >= minimumReliableEpisodes else {
            return Reliability(
                status: .insufficientHistory,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: 0,
                accurateReleaseCount: 0,
                accuracy: 0,
                medianAbsoluteError: nil
            )
        }

        // Each evaluation only sees dates before the release being checked.
        // This rolling pass is intentionally separate from the final fit so a
        // schedule cannot earn confidence by looking ahead at its own answer.
        let seedCount = minimumEpisodes
        var evaluated = 0
        var accurate = 0
        var errors: [TimeInterval] = []
        if dates.count > seedCount {
            for index in seedCount..<dates.count {
                let actual = dates[index]
                let training = Array(dates[..<index])
                guard let lastTrainingDate = training.last else { continue }
                guard let expected = predictionCore(
                    from: training,
                    // Anchor the evaluation at the end of the training set.
                    // Using the actual release as `now` would let the
                    // predictor skip a missed slot and leak future knowledge
                    // into the score.
                    after: lastTrainingDate.addingTimeInterval(1),
                    calendar: calendar
                ) else { continue }
                let error = abs(actual.timeIntervalSince(expected.releaseDate))
                evaluated += 1
                errors.append(error)
                if error <= reliableErrorTolerance { accurate += 1 }
            }
        }

        let accuracy = evaluated == 0 ? 0 : Double(accurate) / Double(evaluated)
        let medianAbsoluteError = errors.isEmpty ? nil : median(errors)
        guard evaluated >= minimumReliabilitySamples, accuracy >= 0.9 else {
            return Reliability(
                status: .lowAccuracy,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: evaluated,
                accurateReleaseCount: accurate,
                accuracy: accuracy,
                medianAbsoluteError: medianAbsoluteError
            )
        }

        if prediction.cadence.isIrregular {
            return Reliability(
                status: .unstableCadence,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: evaluated,
                accurateReleaseCount: accurate,
                accuracy: accuracy,
                medianAbsoluteError: medianAbsoluteError
            )
        }

        let typicalInterval = median(intervals)
        let recentIntervals = Array(intervals.suffix(min(3, intervals.count)))
        let olderIntervals = Array(intervals.dropLast(min(3, intervals.count)))
        if let olderTypical = olderIntervals.isEmpty ? nil : median(olderIntervals),
           abs(median(recentIntervals) - olderTypical) > max(10 * 60, olderTypical * 0.2) {
            return Reliability(
                status: .changedSchedule,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: evaluated,
                accurateReleaseCount: accurate,
                accuracy: accuracy,
                medianAbsoluteError: medianAbsoluteError
            )
        }

        if let latestInterval = intervals.last,
           latestInterval > typicalInterval * 1.5 {
            return Reliability(
                status: .missedRelease,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: evaluated,
                accurateReleaseCount: accurate,
                accuracy: accuracy,
                medianAbsoluteError: medianAbsoluteError
            )
        }

        let minutes = dates.map { minuteOfDay(for: $0, calendar: calendar) }
        let typicalMinute = median(minutes.map(TimeInterval.init))
        let timeOfDayError = minutes.map {
            TimeInterval(circularMinuteDistance($0, Int(typicalMinute)))
        }
        let localDateTimeKeys = dates.map { date in
            let components = calendar.dateComponents(
                [.era, .year, .month, .day, .hour, .minute],
                from: date
            )
            return "\(components.era ?? 0)-\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)-\(components.hour ?? 0)-\(components.minute ?? 0)"
        }
        if Set(localDateTimeKeys).count != localDateTimeKeys.count {
            return Reliability(
                status: .ambiguousTimeZone,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: evaluated,
                accurateReleaseCount: accurate,
                accuracy: accuracy,
                medianAbsoluteError: medianAbsoluteError
            )
        }
        if median(timeOfDayError) > reliableErrorTolerance / 60 {
            return Reliability(
                status: .unstableTimeOfDay,
                comparableReleaseCount: comparableCount,
                evaluatedReleaseCount: evaluated,
                accurateReleaseCount: accurate,
                accuracy: accuracy,
                medianAbsoluteError: medianAbsoluteError
            )
        }

        return Reliability(
            status: .highConfidence,
            comparableReleaseCount: comparableCount,
            evaluatedReleaseCount: evaluated,
            accurateReleaseCount: accurate,
            accuracy: accuracy,
            medianAbsoluteError: medianAbsoluteError
        )
    }

    /// The most recent episode publish dates for the podcast, fetched with a
    /// bounded query rather than faulting the whole `podcast.episodes`
    /// relationship. Only `publishDate` is fetched, so the episodes' expensive
    /// transformable attributes (deeplinks/funding/social/people/tags) are never
    /// decoded — faulting every episode of every podcast here previously blocked
    /// the main thread long enough to trip the 10s scene-update watchdog.
    private static func recentPublishDates(
        for podcast: Podcast,
        before cutoff: Date,
        limit: Int,
        allowRelationshipFallback: Bool
    ) -> [Date] {
        guard podcast.feed != nil, let context = podcast.modelContext else {
            // Fallback for a detached podcast with no backing context.
            return relationshipPublishDates(for: podcast, before: cutoff, limit: limit)
        }
        let podcastID = podcast.persistentModelID
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { episode in
                // Stable podcast identity avoids missing a just-committed episode
                // when feed metadata is refreshed in the same import transaction.
                episode.podcast?.persistentModelID == podcastID
                    && episode.publishDate != nil
            },
            sortBy: [SortDescriptor(\Episode.publishDate, order: .reverse)]
        )
        let pageSize = max(limit, 64)
        descriptor.fetchLimit = pageSize
        descriptor.propertiesToFetch = [\Episode.publishDate]

        do {
            var dates: [Date] = []
            repeat {
                let signpostID = PodcastDetailFetchSignposts.begin(
                    "Podcast detail release prediction fetch"
                )
                let page: [Episode]
                do {
                    page = try context.fetch(descriptor)
                    PodcastDetailFetchSignposts.end(
                        "Podcast detail release prediction fetch",
                        id: signpostID,
                        count: page.count
                    )
                } catch {
                    PodcastDetailFetchSignposts.end(
                        "Podcast detail release prediction fetch",
                        id: signpostID
                    )
                    throw error
                }
                dates.append(contentsOf: page.compactMap(\.publishDate).filter { $0 < cutoff })
                if page.count < pageSize || dates.count >= limit { break }
                descriptor.fetchOffset = (descriptor.fetchOffset ?? 0) + page.count
            } while true
            // Never fall back to `podcast.episodes` from a UI-accessible
            // model context. That relationship can fault thousands of
            // episodes and their transformable fields synchronously on the
            // main actor, which is enough to trip the scene watchdog. An
            // empty bounded query simply means there is not enough evidence
            // for an abandonment assessment yet.
            return Array(dates.prefix(limit))
        } catch {
            return []
        }
    }

    private static func relationshipPublishDates(
        for podcast: Podcast,
        before cutoff: Date,
        limit: Int
    ) -> [Date] {
        Array(
            (podcast.episodes ?? [])
                .compactMap(\.publishDate)
                .filter { $0 < cutoff }
                .sorted(by: >)
                .prefix(limit)
        )
    }

    private static func normalizedPublishDates(_ dates: [Date], before cutoff: Date) -> [Date] {
        let sorted = dates
            .filter { $0 < cutoff }
            .sorted()
            .suffix(maximumEpisodes)

        return sorted.reduce(into: [Date]()) { result, date in
            guard let previous = result.last else {
                result.append(date)
                return
            }

            // Bonus episodes and corrected feed entries published within a few
            // hours should not look like a new recurring release slot.
            if date.timeIntervalSince(previous) >= minimumInterval {
                result.append(date)
            }
        }
    }

    private static func recurringWeeklySlots(
        from dates: [Date],
        typicalInterval: TimeInterval,
        calendar: Calendar
    ) -> [WeeklySlot]? {
        guard typicalInterval <= 8 * 24 * 60 * 60 else { return nil }

        let grouped = Dictionary(grouping: dates) { calendar.component(.weekday, from: $0) }
        guard let maximumCount = grouped.values.map(\.count).max(), maximumCount >= 2 else {
            return nil
        }

        let minimumWeekdayCount = max(2, Int(ceil(Double(maximumCount) * 0.6)))
        let activeGroups = grouped.filter { $0.value.count >= minimumWeekdayCount }
        let representedDates = activeGroups.values.reduce(0) { $0 + $1.count }
        guard Double(representedDates) / Double(dates.count) >= 0.75 else { return nil }

        if activeGroups.count == 1, let weekdayDates = activeGroups.values.first {
            let sameWeekdayIntervals = zip(weekdayDates.dropFirst(), weekdayDates)
                .map { newer, older in newer.timeIntervalSince(older) }
            guard sameWeekdayIntervals.isEmpty == false,
                  median(sameWeekdayIntervals) <= 9 * 24 * 60 * 60 else {
                // A fortnightly show happens on the same weekday too, but must
                // remain an interval schedule rather than being checked weekly.
                return nil
            }
        }

        let slots = activeGroups.compactMap { weekday, weekdayDates -> WeeklySlot? in
            let minutes = weekdayDates.map { minuteOfDay(for: $0, calendar: calendar) }
            let typicalMinute = Int(median(minutes.map(TimeInterval.init)))
            let deviations = minutes.map { circularMinuteDistance($0, typicalMinute) }
            guard median(deviations.map(TimeInterval.init)) <= 3 * 60 else { return nil }
            return WeeklySlot(weekday: weekday, minuteOfDay: typicalMinute)
        }

        guard slots.count == activeGroups.count else { return nil }

        // A show that has not skipped a day yet is daily. Until every weekday has
        // appeared twice, the slots would otherwise read as e.g. "Mon-Fri".
        if slots.count < 7,
           zip(dates.dropFirst(), dates).allSatisfy({ $0.timeIntervalSince($1) <= 30 * 60 * 60 }) {
            return nil
        }
        return slots
    }

    private static func releaseCadence(
        from slots: [WeeklySlot],
        calendar: Calendar
    ) -> ReleaseCadence {
        let weekdays = Array(Set(slots.map(\.weekday)))
        if weekdays.count >= 7 { return .daily }
        if weekdays.count == 1, let weekday = weekdays.first {
            return .weekly(weekday: weekday)
        }
        return .weekdays(ReleaseCadence.sortedWeekdays(weekdays, calendar: calendar))
    }

    private static func releaseCadence(
        fromInterval interval: TimeInterval,
        isIrregular: Bool
    ) -> ReleaseCadence {
        let day: TimeInterval = 24 * 60 * 60
        guard interval >= day else { return .frequent }

        let days = max(1, Int(round(interval / day)))
        return isIrregular ? .irregular(days: days) : .interval(days: days)
    }

    /// The predicted slot anchors to the episode we have *not yet fetched*: it
    /// stays on the slot following the latest known release until either that
    /// episode actually lands (advancing `latestRelease`) or the follow-up
    /// window lapses (treating it as a skipped week). It deliberately does *not*
    /// consult `feedUpdateCheckDate` — a bare HEAD/"not modified" probe must not
    /// look like the release was handled, otherwise an in-window episode behind a
    /// stale `Last-Modified` header would be dropped from the refresh queue.
    private static func nextScheduledRelease(
        in slots: [WeeklySlot],
        afterLatestRelease latestRelease: Date,
        now: Date,
        followUpTime: TimeInterval,
        calendar: Calendar
    ) -> Date? {
        guard var candidate = nextWeeklySlot(
            in: slots,
            after: latestRelease.addingTimeInterval(minimumInterval),
            calendar: calendar
        ) else {
            return nil
        }

        while candidate < now.addingTimeInterval(-followUpTime) {
            guard let following = nextWeeklySlot(in: slots, after: candidate, calendar: calendar) else {
                return nil
            }
            candidate = following
        }

        return candidate
    }

    private static func nextWeeklySlot(
        in slots: [WeeklySlot],
        after lowerBound: Date,
        calendar: Calendar
    ) -> Date? {
        let startOfDay = calendar.startOfDay(for: lowerBound)
        var candidates: [Date] = []

        for dayOffset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: startOfDay) else {
                continue
            }
            let weekday = calendar.component(.weekday, from: day)
            for slot in slots where slot.weekday == weekday {
                guard let candidate = calendar.date(
                    bySettingHour: slot.minuteOfDay / 60,
                    minute: slot.minuteOfDay % 60,
                    second: 0,
                    of: day
                ), candidate > lowerBound else {
                    continue
                }
                candidates.append(candidate)
            }
        }

        return candidates.min()
    }

    private static func nextIntervalRelease(
        afterLatestRelease latestRelease: Date,
        interval: TimeInterval,
        now: Date,
        followUpTime: TimeInterval
    ) -> Date {
        var candidate = latestRelease.addingTimeInterval(interval)
        while candidate < now.addingTimeInterval(-followUpTime) {
            candidate = candidate.addingTimeInterval(interval)
        }
        return candidate
    }

    private static func intervalIsConsistent(
        _ intervals: [TimeInterval],
        around typicalInterval: TimeInterval
    ) -> Bool {
        let deviations = intervals.map { abs($0 - typicalInterval) }
        let allowedDeviation = max(2 * 60 * 60, typicalInterval * 0.25)
        return median(deviations) <= allowedDeviation
    }

    private static func irregularReleaseInterval(from intervals: [TimeInterval]) -> TimeInterval? {
        guard intervals.count >= minimumIrregularIntervals else { return nil }
        return upperPercentile(intervals, percentile: irregularIntervalPercentile)
    }

    private static func upperPercentile(
        _ values: [TimeInterval],
        percentile: Double
    ) -> TimeInterval {
        let sorted = values.sorted()
        let clampedPercentile = min(1, max(0, percentile))
        let index = Int(ceil(Double(sorted.count - 1) * clampedPercentile))
        return sorted[min(sorted.count - 1, max(0, index))]
    }

    private static func minuteOfDay(for date: Date, calendar: Calendar) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    private static func circularMinuteDistance(_ lhs: Int, _ rhs: Int) -> Int {
        let direct = abs(lhs - rhs)
        return min(direct, 24 * 60 - direct)
    }

    private static func median(_ values: [TimeInterval]) -> TimeInterval {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }
}

struct PodcastBackgroundRefreshPriority {
    /// Feeds that have not actually been parsed within this interval earn a
    /// baseline boost on general-purpose runs, providing the "every podcast at
    /// least daily" floor regardless of whether the feed is modelled.
    static let dailyStalenessInterval: TimeInterval = 24 * 60 * 60
    static let postReleaseRetryInterval: TimeInterval = 30 * 60
    /// Due a little before a full day, so the check itself lands within 24 hours.
    static let dailyCheckInterval: TimeInterval = 20 * 60 * 60
    /// A due feed whose last attempt failed or timed out waits this long before
    /// it claims another daily slot. Its normal ranking still applies.
    static let dailyCheckRetryInterval: TimeInterval = 4 * 60 * 60

    static func isDailyCheckDue(lastSuccess: Date?, lastAttempt: Date?, now: Date) -> Bool {
        if let lastSuccess, now.timeIntervalSince(lastSuccess) < dailyCheckInterval { return false }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < dailyCheckRetryInterval { return false }
        return true
    }

    /// Takes from both lists in turn, starting with the first.
    static func alternating<Element>(_ first: [Element], _ second: [Element]) -> [Element] {
        var result: [Element] = []
        result.reserveCapacity(first.count + second.count)
        for index in 0..<max(first.count, second.count) {
            if index < first.count { result.append(first[index]) }
            if index < second.count { result.append(second[index]) }
        }
        return result
    }

    /// Priority tiers, highest first.
    enum Tier: Int {
        case overdue = 100        // inside the window and the episode is already due
        case imminentWindow = 70  // inside the window, episode not quite due yet
        case withinHour = 60      // window opens within the hour
        case withinThreeHours = 40
        case staleFloor = 50      // not parsed in a day — the daily catch-up floor
        case idle = 0
    }

    /// `lastRefresh` is the last time the feed was *actually parsed* (not a bare
    /// HEAD probe), so the staleness floor reflects real fetches. The prediction
    /// stays anchored on an unfetched in-window release, so "inside the window"
    /// already implies "episode not yet captured" — no separate check-date guard
    /// is needed (and using one would mis-handle stale `Last-Modified` headers).
    static func score(
        prediction: PodcastReleasePredictor.Prediction?,
        now: Date,
        lastRefresh: Date?,
        retryDelay: TimeInterval = postReleaseRetryInterval
    ) -> Int {
        score(
            window: prediction?.window,
            now: now,
            lastRefresh: lastRefresh,
            retryDelay: retryDelay
        )
    }

    /// Same scoring from the persisted window alone, so a pass that reuses the
    /// cached prediction never has to recompute one just to rank a feed.
    static func score(
        window prediction: PodcastReleasePredictor.RefreshWindow?,
        now: Date,
        lastRefresh: Date?,
        retryDelay: TimeInterval = postReleaseRetryInterval
    ) -> Int {
        let isStale = lastRefresh.map { now.timeIntervalSince($0) >= dailyStalenessInterval } ?? true
        let staleFloor = isStale ? Tier.staleFloor.rawValue : Tier.idle.rawValue

        guard let prediction else {
            return staleFloor
        }

        // At or past the window opening we expect an episode we have not fetched
        // yet (the predictor only advances once the real episode lands or the
        // window lapses). Overdue outranks not-yet-due.
        if now >= prediction.refreshStart {
            if let lastRefresh,
               lastRefresh >= prediction.releaseDate,
               now < lastRefresh.addingTimeInterval(retryDelay) {
                return staleFloor
            }

            return now >= prediction.releaseDate
                ? Tier.overdue.rawValue
                : Tier.imminentWindow.rawValue
        }

        let secondsUntilWindow = prediction.refreshStart.timeIntervalSince(now)
        if secondsUntilWindow <= 60 * 60 { return max(Tier.withinHour.rawValue, staleFloor) }
        if secondsUntilWindow <= 3 * 60 * 60 { return max(Tier.withinThreeHours.rawValue, staleFloor) }

        // A reliable but distant prediction is scheduling information, not refresh
        // urgency; fall back to the daily staleness floor.
        return staleFloor
    }

    /// Whether a podcast is inside (or past) its predicted refresh window and so
    /// should be parsed in full, bypassing the `Last-Modified` short-circuit.
    static func shouldForceParse(
        prediction: PodcastReleasePredictor.Prediction?,
        now: Date
    ) -> Bool {
        guard let prediction else { return false }
        return now >= prediction.refreshStart
    }
}
