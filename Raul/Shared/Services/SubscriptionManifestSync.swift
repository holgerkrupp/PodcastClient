import Foundation
import SwiftData

extension Notification.Name {
    static let userStateSubscriptionsDidProject = Notification.Name("userStateSubscriptionsDidProject")
}

struct SubscriptionManifest: Codable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var updatedAt: Date
    var resetGeneration: Int64?
    var entries: [SubscriptionManifestEntry]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        updatedAt: Date = Date(),
        resetGeneration: Int64? = DeleteAllDataService.appliedGeneration,
        entries: [SubscriptionManifestEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.resetGeneration = resetGeneration
        self.entries = entries
    }
}

struct SubscriptionManifestEntry: Codable, Hashable, Sendable {
    var feedURL: String
    var accessProfileID: String?
    var accessKindRawValue: String?
    var accessProviderID: String?
    var title: String?
    var author: String?
    var description: String?
    var artworkURL: String?
    var lastRefresh: Date?
    var lastEpisodeDate: Date?
    var lastEpisodeURL: String?

    init(
        feedURL: String,
        accessProfileID: String? = nil,
        accessKindRawValue: String? = nil,
        accessProviderID: String? = nil,
        title: String? = nil,
        author: String? = nil,
        description: String? = nil,
        artworkURL: String? = nil,
        lastRefresh: Date? = nil,
        lastEpisodeDate: Date? = nil,
        lastEpisodeURL: String? = nil
    ) {
        self.feedURL = feedURL
        self.accessProfileID = accessProfileID
        self.accessKindRawValue = accessKindRawValue
        self.accessProviderID = accessProviderID
        self.title = title
        self.author = author
        self.description = description
        self.artworkURL = artworkURL
        self.lastRefresh = lastRefresh
        self.lastEpisodeDate = lastEpisodeDate
        self.lastEpisodeURL = lastEpisodeURL
    }
}

struct SubscriptionManifestRestoreResult: Sendable, Equatable {
    var feedsToBootstrap: [URL] = []
    var feedsAwaitingCredentials: [URL] = []
    var credentialRequiredProfileIDs: [String] = []
}

enum SubscriptionManifestSync {
    private static let key = "subscriptionManifest.v1"
    /// Feeds the user deleted on this device, keyed by feed and stamped with the
    /// deletion date. Local only - the manifest itself lives in iCloud, and a
    /// copy of it that predates the deletion must not restore the podcast.
    private static let deletedFeedsKey = "subscriptionManifest.deletedFeeds.v1"
    private static let maximumRememberedDeletions = 250
    private static let deletionMemoryDuration: TimeInterval = 180 * 24 * 60 * 60
    static func loadManifest(
        credentialStore: any PodcastCredentialStore = PodcastCredentialStoreProvider.current,
        persistsSanitization: Bool = true
    ) -> SubscriptionManifest? {
        let store = NSUbiquitousKeyValueStore.default
        store.synchronize()

        guard let data = store.data(forKey: key) else { return nil }
        guard let manifest = try? JSONDecoder().decode(SubscriptionManifest.self, from: data) else {
            return nil
        }
        let resetGeneration = DeleteAllDataService.appliedGeneration
        guard resetGeneration == 0 || manifest.resetGeneration == resetGeneration else {
            return nil
        }

        var didSanitize = false
        let sanitizedEntries = manifest.entries.map { original -> SubscriptionManifestEntry in
            guard let legacyURL = URL(string: original.feedURL) else { return original }
            var entry = original

            if legacyURL.isLikelyPrivatePodcastURL {
                let kind: PodcastAccessKind = legacyURL.user != nil || legacyURL.password != nil
                    ? .httpBasic
                    : .privateURL
                let profile = PodcastAccessProfile.make(for: legacyURL, kind: kind)
                let basicCredential = legacyURL.podcastBasicCredential
                let credential: PodcastCredential = kind == .httpBasic
                    ? .httpBasic(username: basicCredential.username, password: basicCredential.password)
                    : .privateURL(legacyURL)
                try? credentialStore.save(credential, for: profile)
                entry.accessProfileID = profile.id
                entry.accessKindRawValue = profile.kind.rawValue
                entry.accessProviderID = profile.providerID?.rawValue
                entry.feedURL = normalizedFeedKey(legacyURL)
                if let episodeURL = entry.lastEpisodeURL.flatMap(URL.init(string:)),
                   episodeURL.isLikelyPrivatePodcastURL {
                    entry.lastEpisodeURL = nil
                }
                didSanitize = true
            }

            return entry
        }

        guard didSanitize == false else {
            var sanitizedManifest = manifest
            sanitizedManifest.entries = sanitizedEntries
            sanitizedManifest.resetGeneration = resetGeneration
            if persistsSanitization { save(sanitizedManifest) }
            return sanitizedManifest
        }
        return manifest
    }

    static func publishCurrentSubscriptions(
        modelContainer: ModelContainer,
        allowEmpty: Bool = false
    ) async {
        // A still-restoring device can have provisional manifest stubs. Its
        // local subscription list cannot replace the last complete manifest.
        guard await LibraryBootstrapMonitor.shared.isInitialRestorePending == false else { return }
        // The previously published entries carry the newest episode of every
        // feed. Handing them to the actor lets it skip the episode lookup for
        // podcasts that have not been refreshed since.
        let previousEntries = entriesByFeedKey(in: loadManifest())
        let manifest = await SubscriptionManifestModelActor(modelContainer: modelContainer)
            .makeManifest(previousEntries: previousEntries, deletedFeeds: deletedFeeds())
        guard await LibraryBootstrapMonitor.shared.isInitialRestorePending == false,
              DeleteAllDataService.hasPendingLocalReset == false,
              DeleteAllDataService.hasPendingCloudReset == false else { return }
        guard allowEmpty || manifest.entries.isEmpty == false else { return }
        forgetDeletions(for: manifest.entries)
        save(manifest)
    }

    /// Removes a feed from the published manifest and remembers the deletion.
    ///
    /// Deleting a podcast cascades through every episode, chapter and bookmark
    /// it owns; if that work is interrupted - or the app is killed before the
    /// manifest is republished - the stale manifest would bootstrap the podcast
    /// straight back on the next launch. Dropping the entry up front is cheap
    /// and makes the deletion stick either way.
    static func forgetFeed(_ feedURL: URL) {
        rememberDeletion(of: feedURL)

        guard var manifest = loadManifest() else { return }
        let removedKey = normalizedFeedKey(feedURL)
        let remaining = manifest.entries.filter { entry in
            guard let url = URL(string: entry.feedURL) else { return true }
            return normalizedFeedKey(url) != removedKey
        }

        guard remaining.count != manifest.entries.count else { return }
        manifest.entries = remaining
        manifest.updatedAt = Date()
        save(manifest)
    }

    static func restoreSubscriptionsAndBootstrap(
        modelContainer: ModelContainer,
        credentialStore: any PodcastCredentialStore = PodcastCredentialStoreProvider.current
    ) async -> SubscriptionManifestRestoreResult? {
        guard DeleteAllDataService.hasPendingLocalReset == false,
              DeleteAllDataService.hasPendingCloudReset == false,
              await LibraryBootstrapMonitor.shared.isInitialRestorePending else { return nil }
        let manager = await MainActor.run { ModelContainerManager.shared }
        await manager.prepareSplitStores()
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed(),
              Task.isCancelled == false,
              let userState = await MainActor.run(body: {
                  manager.preparedContainer === modelContainer ? manager.preparedUserStateContainer : nil
              }),
              let manifest = loadManifest(credentialStore: credentialStore, persistsSanitization: false),
              manifest.entries.isEmpty == false else { return nil }

        let confirmed = filteringKnownSubscriptionTombstones(in: manifest, userStateContainer: userState)
        let local = ModelContext(modelContainer)
        let projectedKeys = Set(((try? local.fetch(FetchDescriptor<Podcast>())) ?? []).compactMap { podcast -> String? in
            guard podcast.isSubscribed, let feed = podcast.feed,
                  podcast.metaData?.accessKindRawValue.map({ $0 == PodcastAccessKind.publicFeed.rawValue }) ?? true else { return nil }
            return normalizedFeedKey(feed)
        })
        let feeds = confirmed.entries.compactMap { entry -> URL? in
            guard let feed = URL(string: entry.feedURL),
                  projectedKeys.contains(normalizedFeedKey(feed)),
                  feed.isLikelyPrivatePodcastURL == false,
                  entry.accessKindRawValue == PodcastAccessKind.publicFeed.rawValue
                    || (entry.accessKindRawValue == nil && entry.accessProfileID == nil) else {
                return nil
            }
            return feed
        }
        guard !feeds.isEmpty, !Task.isCancelled,
              DeleteAllDataService.hasPendingLocalReset == false else { return nil }

        // The manifest supplies feed requests for already projected stubs.
        // UserState alone creates subscriptions and applies deletions.
        await manager.hydratePendingSubscriptions(
            requestedFeeds: feeds, in: modelContainer, reason: "subscription_manifest"
        )
        return SubscriptionManifestRestoreResult(feedsToBootstrap: feeds)
    }

    static func filteringKnownSubscriptionTombstones(
        in manifest: SubscriptionManifest,
        userStateContainer: ModelContainer
    ) -> SubscriptionManifest {
        var filtered = manifest
        let context = ModelContext(userStateContainer)
        do {
            filtered.entries = try manifest.entries.filter { entry in
                guard let feedURL = URL(string: entry.feedURL) else { return false }
                let keys = Array(feedURL.podcastFeedComparisonKeys.union([normalizedFeedKey(feedURL)]))
                var records = try context.fetch(FetchDescriptor<SubscriptionSync>(
                    predicate: #Predicate<SubscriptionSync> { keys.contains($0.id) }
                ))
                var profileIDs = Set(records.compactMap(\.accessProfileID))
                if let profileID = entry.accessProfileID { profileIDs.insert(profileID) }
                for profileID in profileIDs {
                    records += try context.fetch(FetchDescriptor<SubscriptionSync>(
                        predicate: #Predicate<SubscriptionSync> { $0.accessProfileID == profileID }
                    ))
                }
                guard let newest = records.max(by: { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                    let lhsActive = lhs.isSubscribed && lhs.unsubscribedAt == nil
                    let rhsActive = rhs.isSubscribed && rhs.unsubscribedAt == nil
                    return lhsActive == rhsActive ? lhs.id < rhs.id : lhsActive
                }) else { return false }
                // If this profile moved, UserState will provide the current
                // endpoint. A former alias must not become a second feed.
                return newest.isSubscribed && newest.unsubscribedAt == nil && keys.contains(newest.id)
            }
        } catch {
            // An unreadable authority cannot prove that a stale manifest is safe.
            filtered.entries = []
        }
        return filtered
    }

    static func normalizedFeedKey(_ url: URL) -> String {
        PodcastFeedIdentity.normalizedFeedURLString(url)
    }

    private static func entriesByFeedKey(
        in manifest: SubscriptionManifest?
    ) -> [String: SubscriptionManifestEntry] {
        guard let manifest else { return [:] }

        return manifest.entries.reduce(into: [:]) { result, entry in
            guard let url = URL(string: entry.feedURL) else { return }
            result[normalizedFeedKey(url)] = entry
        }
    }

    private static func save(_ manifest: SubscriptionManifest) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }

        let store = NSUbiquitousKeyValueStore.default
        store.set(data, forKey: key)
        store.synchronize()
    }

    // MARK: - Deleted feeds

    static func deletedFeeds() -> [String: Date] {
        let stored = UserDefaults.standard.dictionary(forKey: deletedFeedsKey) as? [String: Date]
        return stored ?? [:]
    }

    private static func rememberDeletion(of feedURL: URL) {
        let feedKey = normalizedFeedKey(feedURL)
        guard feedKey.isEmpty == false else { return }

        var deletions = deletedFeeds()
        deletions[feedKey] = Date()
        store(deletions)
    }

    /// A feed that is subscribed again - here or on another device - is no
    /// longer a deletion worth remembering.
    private static func forgetDeletions(for entries: [SubscriptionManifestEntry]) {
        var deletions = deletedFeeds()
        guard deletions.isEmpty == false else { return }

        for entry in entries {
            guard let url = URL(string: entry.feedURL) else { continue }
            deletions.removeValue(forKey: normalizedFeedKey(url))
        }

        store(deletions)
    }

    private static func store(_ deletions: [String: Date]) {
        let cutoff = Date().addingTimeInterval(-deletionMemoryDuration)
        let recent = deletions
            .filter { $0.value > cutoff }
            .sorted { $0.value > $1.value }
            .prefix(maximumRememberedDeletions)

        UserDefaults.standard.set(
            Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) }),
            forKey: deletedFeedsKey
        )
    }

}

@ModelActor
actor SubscriptionManifestModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "SubscriptionManifestModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func makeManifest(
        previousEntries: [String: SubscriptionManifestEntry] = [:],
        deletedFeeds: [String: Date] = [:]
    ) -> SubscriptionManifest {
        let descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { podcast in
                podcast.metaData?.isSubscribed != false
            },
            sortBy: [SortDescriptor(\.title)]
        )

        let podcasts = (try? modelContext.fetch(descriptor)) ?? []
        var entriesByFeed: [String: SubscriptionManifestEntry] = [:]

        for podcast in podcasts {
            guard let feed = podcast.feed else { continue }
            let feedKey = SubscriptionManifestSync.normalizedFeedKey(feed)
            guard feedKey.isEmpty == false else { continue }

            // A publish can overlap the delete that is still cascading through
            // the podcast's episodes. Republishing the feed in that window would
            // undo the deletion, so a podcast that has not been subscribed again
            // since it was deleted stays out of the manifest.
            if let deletedAt = deletedFeeds[feedKey],
               deletedAt > (podcast.metaData?.subscriptionDate ?? .distantPast) {
                continue
            }

            let lastRefresh = podcast.metaData?.lastRefresh
            let latest = latestEpisode(
                of: podcast,
                lastRefresh: lastRefresh,
                cachedEntry: previousEntries[feedKey]
            )
            let accessProfile = Self.accessProfile(for: podcast, feed: feed)
            let safeLastEpisodeURL: String? = latest.url.flatMap { episodeURL in
                guard let episodeURL = URL(string: episodeURL) else {
                    return nil
                }
                guard accessProfile?.kind != .privateURL,
                      accessProfile?.kind != .httpBasic,
                      accessProfile?.kind != .bearerToken,
                      episodeURL.isLikelyPrivatePodcastURL == false else {
                    return nil
                }
                return episodeURL.absoluteString
            }

            entriesByFeed[feedKey] = SubscriptionManifestEntry(
                feedURL: feedKey,
                accessProfileID: accessProfile?.id,
                accessKindRawValue: accessProfile?.kind.rawValue,
                accessProviderID: accessProfile?.providerID?.rawValue,
                title: podcast.title,
                author: podcast.author,
                description: podcast.desc,
                artworkURL: podcast.imageURL?.absoluteString,
                lastRefresh: lastRefresh,
                lastEpisodeDate: latest.date,
                lastEpisodeURL: safeLastEpisodeURL
            )
        }

        return SubscriptionManifest(
            entries: entriesByFeed.values.sorted {
                ($0.title ?? $0.feedURL).localizedCaseInsensitiveCompare($1.title ?? $1.feedURL) == .orderedAscending
            }
        )
    }

    /// The newest episode of `podcast`, as plain values.
    ///
    /// Walking `podcast.episodes` here used to materialise every episode row of
    /// every subscribed podcast on each publish - and a publish runs after every
    /// refresh, subscribe and delete. Besides being the slowest part of the
    /// publish it also reads rows another context may have just deleted, which
    /// traps inside the generated property getter. Both problems go away by
    /// letting the store do the sorting and by reusing what was published last.
    private func latestEpisode(
        of podcast: Podcast,
        lastRefresh: Date?,
        cachedEntry: SubscriptionManifestEntry?
    ) -> (date: Date?, url: String?) {
        if let cachedEntry,
           cachedEntry.lastEpisodeDate != nil,
           cachedEntry.lastRefresh == lastRefresh {
            return (cachedEntry.lastEpisodeDate, cachedEntry.lastEpisodeURL)
        }

        let podcastID = podcast.persistentModelID
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { episode in
                episode.podcast?.persistentModelID == podcastID
            },
            sortBy: [SortDescriptor(\.publishDate, order: .reverse)]
        )
        descriptor.fetchLimit = 1

        guard let episode = try? modelContext.fetch(descriptor).first else {
            return (nil, nil)
        }

        return (episode.publishDate, episode.url?.absoluteString)
    }

    func restore(
        _ manifest: SubscriptionManifest,
        deletedFeeds: [String: Date] = [:],
        credentialStore: any PodcastCredentialStore = PodcastCredentialStoreProvider.current
    ) -> [URL] {
        restoreWithStatus(
            manifest,
            deletedFeeds: deletedFeeds,
            credentialStore: credentialStore
        ).feedsToBootstrap
    }

    func libraryHasSubscriptions() -> Bool {
        var descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.metaData?.isSubscribed != false }
        )
        descriptor.fetchLimit = 1
        return ((try? modelContext.fetchCount(descriptor)) ?? 0) > 0
    }

    func restoreWithStatus(
        _ manifest: SubscriptionManifest,
        deletedFeeds: [String: Date] = [:],
        credentialStore: any PodcastCredentialStore = PodcastCredentialStoreProvider.current
    ) -> SubscriptionManifestRestoreResult {
        guard manifest.schemaVersion <= SubscriptionManifest.currentSchemaVersion else {
            return SubscriptionManifestRestoreResult()
        }

        let validEntries = deduplicatedEntries(from: manifest)
        guard validEntries.isEmpty == false else { return SubscriptionManifestRestoreResult() }

        var result = SubscriptionManifestRestoreResult()
        let accessResolver = PodcastAccessResolver(credentialStore: credentialStore)

        for entry in validEntries {
            guard let manifestFeed = URL(string: entry.feedURL) else { continue }

            // A manifest written before the user deleted this feed still lists
            // it. Restoring from it would resurrect the podcast the user just
            // removed, so wait for a manifest that knows about the deletion.
            if let deletedAt = deletedFeeds[SubscriptionManifestSync.normalizedFeedKey(manifestFeed)],
               deletedAt > manifest.updatedAt {
                continue
            }

            let existingPodcast = fetchPodcast(feed: manifestFeed)
            let profile = existingPodcast.flatMap(storedPodcastAccessProfile(for:))
                ?? accessProfile(for: entry, resourceURL: manifestFeed)
            let bootstrapDecision = accessResolver.bootstrapDecision(
                for: profile,
                fallbackURL: manifestFeed
            )
            let resolvedFeed: URL
            let hasCredential: Bool
            switch bootstrapDecision {
            case .publicFeed(let url), .ready(let url):
                resolvedFeed = url
                hasCredential = true
            case .credentialsRequired(let profileID, let feedURL):
                resolvedFeed = feedURL
                hasCredential = false
                result.feedsAwaitingCredentials.append(feedURL)
                result.credentialRequiredProfileIDs.append(profileID)
            }

            let podcast = existingPodcast ?? fetchPodcast(feed: resolvedFeed) ?? {
                let podcast = Podcast(feed: resolvedFeed)
                modelContext.insert(podcast)
                if hasCredential {
                    result.feedsToBootstrap.append(resolvedFeed)
                }
                return podcast
            }()

            apply(
                entry,
                to: podcast,
                profile: profile,
                hasCredential: hasCredential,
                manifestUpdatedAt: manifest.updatedAt
            )

            if podcast.episodes?.isEmpty != false && hasCredential {
                result.feedsToBootstrap.append(resolvedFeed)
            }
        }

        modelContext.saveIfNeeded()
        result.feedsToBootstrap = Array(Set(result.feedsToBootstrap)).sorted {
            $0.absoluteString < $1.absoluteString
        }
        result.feedsAwaitingCredentials = Array(Set(result.feedsAwaitingCredentials)).sorted {
            $0.absoluteString < $1.absoluteString
        }
        result.credentialRequiredProfileIDs = Array(Set(result.credentialRequiredProfileIDs)).sorted()
        return result
    }

    /// Gives subscriptions that iCloud delivered but whose feed was not read yet
    /// their title and artwork. Only touches podcasts that already exist and are
    /// subscribed; the manifest never creates or resubscribes one.
    @discardableResult
    func fillUnreadSubscriptionDetails(from manifest: SubscriptionManifest) async -> Int {
        guard manifest.schemaVersion <= SubscriptionManifest.currentSchemaVersion else { return 0 }
        var entriesByKey: [String: SubscriptionManifestEntry] = [:]
        for entry in manifest.entries {
            guard let feed = URL(string: entry.feedURL) else { continue }
            for key in feed.podcastFeedComparisonKeys { entriesByKey[key] = entry }
        }
        let gate = PodcastFeedCommitCoordinator.shared
        guard (try? await gate.acquire()) != nil else { return 0 }
        var filled = 0
        for podcast in (try? modelContext.fetch(FetchDescriptor<Podcast>())) ?? [] {
            guard podcast.metaData?.isSubscribed == true, let feed = podcast.feed,
                  podcast.title == feed.absoluteString.removingPercentEncoding
                    || podcast.title == feed.absoluteString || podcast.title == "Loading...",
                  let entry = feed.podcastFeedComparisonKeys.lazy.compactMap({ entriesByKey[$0] }).first,
                  let title = nonEmpty(entry.title) else { continue }
            podcast.title = title
            if podcast.author == nil { podcast.author = nonEmpty(entry.author) }
            if podcast.desc == nil { podcast.desc = nonEmpty(entry.description) }
            if podcast.imageURL == nil { podcast.imageURL = entry.artworkURL.flatMap(URL.init(string:)) }
            filled += 1
        }
        if filled > 0 { modelContext.saveIfNeeded() }
        await gate.release()
        return filled
    }

    private func deduplicatedEntries(from manifest: SubscriptionManifest) -> [SubscriptionManifestEntry] {
        var entriesByFeed: [String: SubscriptionManifestEntry] = [:]

        for entry in manifest.entries {
            guard let feed = URL(string: entry.feedURL) else { continue }
            let feedKey = SubscriptionManifestSync.normalizedFeedKey(feed)
            guard feedKey.isEmpty == false else { continue }

            entriesByFeed[feedKey] = entry
        }

        return Array(entriesByFeed.values)
    }

    private func fetchPodcast(feed: URL) -> Podcast? {
        let candidates = (try? modelContext.fetch(FetchDescriptor<Podcast>())) ?? []
        return candidates.first { podcast in
            guard let existingFeed = podcast.feed else { return false }
            return existingFeed.podcastFeedComparisonKeys
                .intersection(feed.podcastFeedComparisonKeys)
                .isEmpty == false
        }
    }

    private func apply(
        _ entry: SubscriptionManifestEntry,
        to podcast: Podcast,
        profile: PodcastAccessProfile?,
        hasCredential: Bool,
        manifestUpdatedAt: Date
    ) {
        if podcast.title == "Loading..." || podcast.title == podcast.feed?.absoluteString {
            podcast.title = nonEmpty(entry.title) ?? podcast.title
        }

        if podcast.author == nil {
            podcast.author = nonEmpty(entry.author)
        }

        if podcast.desc == nil {
            podcast.desc = nonEmpty(entry.description)
        }

        if podcast.imageURL == nil,
           let artworkURL = entry.artworkURL.flatMap(URL.init(string:)) {
            podcast.imageURL = artworkURL
        }

        let metaData = ensureMetadata(for: podcast)
        metaData.isSubscribed = true
        // Older manifests omit access metadata. An absent field is not an
        // explicit request to make a protected local feed public.
        if let profile {
            metaData.accessProfileID = profile.id
            metaData.accessKindRawValue = profile.kind.rawValue
            metaData.accessProviderID = profile.providerID?.rawValue
            metaData.credentialState = hasCredential ? .available : .missing
        } else if metaData.accessProfileID == nil {
            metaData.accessKindRawValue = nil
            metaData.accessProviderID = nil
            metaData.credentialState = .available
        }
        metaData.subscriptionDate = metaData.subscriptionDate ?? manifestUpdatedAt
        metaData.lastRefresh = metaData.lastRefresh ?? entry.lastRefresh
    }

    private func ensureMetadata(for podcast: Podcast) -> PodcastMetaData {
        if let metaData = podcast.metaData {
            return metaData
        }

        let metaData = PodcastMetaData()
        modelContext.insert(metaData)
        podcast.metaData = metaData
        return metaData
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.isEmpty == false else {
            return nil
        }

        return value
    }

    private func accessProfile(
        for entry: SubscriptionManifestEntry,
        resourceURL: URL
    ) -> PodcastAccessProfile? {
        guard let id = entry.accessProfileID,
              let rawKind = entry.accessKindRawValue,
              let kind = PodcastAccessKind(rawValue: rawKind) else {
            return nil
        }
        return PodcastAccessProfile(
            id: id,
            kind: kind,
            resourceURL: resourceURL,
            providerID: entry.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        )
    }

    private static func accessProfile(
        for podcast: Podcast,
        feed: URL
    ) -> PodcastAccessProfile? {
        if let metadata = podcast.metaData,
           let profileID = metadata.accessProfileID,
           let rawKind = metadata.accessKindRawValue,
           let kind = PodcastAccessKind(rawValue: rawKind) {
            return PodcastAccessProfile(
                id: profileID,
                kind: kind,
                resourceURL: feed,
                providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
            )
        }

        return legacyAccessProfile(for: feed)
    }

    private static func legacyAccessProfile(for feed: URL) -> PodcastAccessProfile? {
        guard feed.isLikelyPrivatePodcastURL else { return nil }
        let kind: PodcastAccessKind = feed.user != nil || feed.password != nil
            ? .httpBasic
            : .privateURL
        let profile = PodcastAccessProfile.make(for: feed, kind: kind)
        let credential: PodcastCredential
        switch kind {
        case .privateURL:
            credential = .privateURL(feed)
        case .httpBasic:
            let basicCredential = feed.podcastBasicCredential
            credential = .httpBasic(
                username: basicCredential.username,
                password: basicCredential.password
            )
        case .publicFeed, .bearerToken:
            return nil
        }
        try? PodcastCredentialStoreProvider.current.save(credential, for: profile)
        return profile
    }
}
