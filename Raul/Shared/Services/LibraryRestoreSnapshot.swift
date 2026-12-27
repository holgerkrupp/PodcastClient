import Foundation
import SwiftData

// Second-device restore: what another device published about the library, so a
// new installation can show the saved Up Next and honest totals within seconds,
// long before CloudKit has delivered the records themselves.

/// A small preview in the iCloud key-value store. Display data only: it never
/// creates playlist entries, subscriptions or episodes. `UserState.sqlite`
/// stays the only authority for all of those.
struct LibraryRestoreSnapshot: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        /// `PlaylistMembershipResolver` identity key.
        var id: String
        var episodeTitle: String?
        var podcastTitle: String?
        var artworkURL: URL?
    }

    static let currentSchemaVersion = 1
    /// The key-value store holds 1 MB in total, shared with the subscription list.
    static let maximumItems = 60

    var schemaVersion = Self.currentSchemaVersion
    var resetGeneration: Int64
    var upNext: [Item]
    var upNextMembers: Int
    var subscriptions: Int
    var episodeStates: Int
    var historyEntries: Int

    /// Episode state and history grow all day. Small changes there are not
    /// worth another upload.
    func isWorthPublishing(over previous: LibraryRestoreSnapshot?) -> Bool {
        guard let previous else { return true }
        func moved(_ new: Int, _ old: Int) -> Bool { abs(new - old) > max(20, old / 20) }
        return schemaVersion != previous.schemaVersion
            || resetGeneration != previous.resetGeneration
            || upNext != previous.upNext
            || upNextMembers != previous.upNextMembers
            || subscriptions != previous.subscriptions
            || moved(episodeStates, previous.episodeStates)
            || moved(historyEntries, previous.historyEntries)
    }

    /// Reads the current saved state. Episodes from private feeds are left out.
    static func make(
        library: ModelContainer,
        userState: ModelContainer,
        resetGeneration: Int64
    ) throws -> LibraryRestoreSnapshot {
        let state = ModelContext(userState)
        let local = ModelContext(library)
        let upNextID = Playlist.upNextMembershipID
        let records = try state.fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate<PlaylistEntrySync> { $0.playlistID == upNextID },
            sortBy: PlaylistMembershipResolver.playlistEntryOrder
        ))
        let members = PlaylistMembershipResolver.ordered(
            PlaylistMembershipResolver.effectiveMembership(playlistEntries: records, aliasIDs: [upNextID])
        )

        let podcasts = try local.fetch(FetchDescriptor<Podcast>())
        var privateFeedKeys = Set<String>()
        for podcast in podcasts {
            guard let feed = podcast.feed,
                  let kind = podcast.metaData?.accessKindRawValue,
                  kind != PodcastAccessKind.publicFeed.rawValue else { continue }
            privateFeedKeys.formUnion(feed.podcastFeedComparisonKeys)
        }
        let publicMembers = members.lazy.filter { member in
            guard let feed = URL(string: member.feedURL) else { return false }
            return feed.isLikelyPrivatePodcastURL == false
                && feed.podcastFeedComparisonKeys.isDisjoint(with: privateFeedKeys)
        }.prefix(maximumItems)
        let shown = Array(publicMembers)
        let details = PlaylistRestoreFacts.locallyAvailableReferences(for: shown, in: local)
        let items = shown.compactMap { member -> Item? in
            guard case .available(let episodeTitle, let podcastTitle, let artworkURL)? = details[member.identityKey] else {
                return nil
            }
            return Item(
                id: member.identityKey,
                episodeTitle: episodeTitle,
                podcastTitle: podcastTitle,
                artworkURL: artworkURL.flatMap { $0.isLikelyPrivatePodcastURL ? nil : $0 }
            )
        }
        return LibraryRestoreSnapshot(
            resetGeneration: resetGeneration,
            upNext: items,
            upNextMembers: members.count,
            subscriptions: podcasts.count { $0.metaData?.isSubscribed == true },
            episodeStates: try state.fetchCount(FetchDescriptor<EpisodeStateSync>()),
            historyEntries: try state.fetchCount(FetchDescriptor<ListeningHistorySync>())
        )
    }
}

enum LibraryRestoreSnapshotStore {
    private static let key = "libraryRestoreSnapshot.v1"

    static func load() -> LibraryRestoreSnapshot? {
        let store = NSUbiquitousKeyValueStore.default
        guard let data = store.data(forKey: key) else { return nil }
        return decode(data, appliedGeneration: DeleteAllDataService.appliedGeneration)
    }

    /// Ignores a newer format and anything published before a full reset.
    static func decode(_ data: Data, appliedGeneration: Int64) -> LibraryRestoreSnapshot? {
        guard let snapshot = try? JSONDecoder().decode(LibraryRestoreSnapshot.self, from: data),
              snapshot.schemaVersion <= LibraryRestoreSnapshot.currentSchemaVersion,
              appliedGeneration == 0 || snapshot.resetGeneration == appliedGeneration else { return nil }
        return snapshot
    }

    static func publish(_ snapshot: LibraryRestoreSnapshot) {
        guard snapshot.isWorthPublishing(over: load()),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        NSUbiquitousKeyValueStore.default.set(data, forKey: key)
    }
}

/// Totals another device reported. Older versions publish only some of them.
struct LibraryRestoreExpectation: Equatable, Sendable {
    var upNext: Int?
    var subscriptions: Int?
    var episodeStates: Int?
    var historyEntries: Int?
}

/// Everything a new device can learn from the key-value store.
struct LibraryRestoreReference: Sendable {
    var expectation = LibraryRestoreExpectation()
    var savedUpNext: [PlaylistRestoreMember] = []
    var manifest: SubscriptionManifest?

    var isEmpty: Bool { expectation == LibraryRestoreExpectation() }

    static func load() -> LibraryRestoreReference {
        // Reading the manifest also synchronizes the key-value store.
        let manifest = SubscriptionManifestSync.loadManifest(persistsSanitization: false)
        let snapshot = LibraryRestoreSnapshotStore.load()
        var reference = LibraryRestoreReference(manifest: manifest)
        reference.expectation = LibraryRestoreExpectation(
            upNext: snapshot?.upNextMembers
                ?? StoreSplitPlaylistPresenceStore.cloudReferenceCount(forDefaultQueue: true),
            subscriptions: snapshot?.subscriptions ?? manifest?.entries.count,
            episodeStates: snapshot?.episodeStates,
            historyEntries: snapshot?.historyEntries
        )
        reference.savedUpNext = (snapshot?.upNext ?? []).map {
            PlaylistRestoreMember(
                id: $0.id, episodeTitle: $0.episodeTitle,
                podcastTitle: $0.podcastTitle, artworkURL: $0.artworkURL
            )
        }
        return reference
    }
}

/// UserState rows that have reached this device so far. Counts only.
struct LibraryRestoreArrival: Equatable, Sendable {
    /// Rows that decide which podcasts and playlist entries can be shown.
    struct Membership: Equatable, Sendable {
        var subscriptions = 0
        var playlists = 0
        var playlistEntries = 0

        var isEmpty: Bool { subscriptions + playlistEntries == 0 }
    }

    var membership = Membership()
    var episodeStates = 0
    var historyEntries = 0

    static func read(userState: ModelContainer) -> LibraryRestoreArrival {
        let context = ModelContext(userState)
        func count<Model: PersistentModel>(_ type: Model.Type) -> Int {
            (try? context.fetchCount(FetchDescriptor<Model>())) ?? 0
        }
        return LibraryRestoreArrival(
            membership: Membership(
                subscriptions: count(SubscriptionSync.self),
                playlists: count(PlaylistSync.self),
                playlistEntries: count(PlaylistEntrySync.self)
            ),
            episodeStates: count(EpisodeStateSync.self),
            historyEntries: count(ListeningHistorySync.self)
        )
    }
}

enum LibraryRestoreRetry {
    /// Seconds until the finished import is applied again. A pass reads the
    /// whole restored state, so repeated failures back off.
    static func delay(afterAttempts attempts: Int) -> TimeInterval {
        min(300, 30 * Double(max(1, attempts)))
    }
}

enum LibraryRestoreFeedSelection {
    /// Playlist feeds that may load before the import is complete: subscribed
    /// here already, or known not to be a subscription at all.
    static func ready(_ feeds: [URL], subscribed: [URL], listed: [URL]?) -> [URL] {
        func keys(_ feeds: [URL]) -> Set<String> {
            feeds.reduce(into: []) { $0.formUnion($1.podcastFeedComparisonKeys) }
        }
        let subscribedKeys = keys(subscribed)
        let listedKeys = listed.map(keys)
        return feeds.filter { feed in
            let feedKeys = feed.podcastFeedComparisonKeys
            if feedKeys.isDisjoint(with: subscribedKeys) == false { return true }
            return listedKeys.map(feedKeys.isDisjoint(with:)) ?? false
        }
    }
}

// MARK: - Progress

/// What the first restore has brought to this device, by kind of data.
struct LibraryRestoreProgress: Equatable, Sendable {
    enum Kind: CaseIterable, Sendable {
        case upNext, podcasts, episodeLists, playbackProgress, listeningHistory
    }

    struct Category: Equatable, Identifiable, Sendable {
        let kind: Kind
        let received: Int
        /// Unknown until another device's total or the finished import tells.
        let expected: Int?

        var id: Kind { kind }
        var fraction: Double? {
            guard let expected, expected > 0 else { return nil }
            return min(1, Double(received) / Double(expected))
        }
    }

    struct Inputs: Equatable, Sendable {
        var expectation = LibraryRestoreExpectation()
        var playableUpNext = 0
        var savedUpNext = 0
        var podcasts = 0
        var loadedPodcasts = 0
        var episodeStates = 0
        var historyEntries = 0
        /// iCloud delivered everything and it was applied: its records are now
        /// the truth, not another device's older totals.
        var hasFinishedImport = false
        /// Every saved subscription was applied. Several records can name one
        /// podcast, so the podcasts here are the total, not the record count.
        var hasAllSubscriptions = false
    }

    var categories: [Category] = []

    /// Every kind of data counts the same, so a long listening history does
    /// not hide that the queue is already there. Nil while nothing is known.
    var fraction: Double? {
        let known = categories.compactMap(\.fraction)
        guard known.isEmpty == false else { return nil }
        return known.reduce(0, +) / Double(known.count)
    }

    /// The first kind of data that is still incomplete, in the order it matters.
    var current: Category? {
        categories.first { $0.fraction.map { $0 < 1 } ?? true } ?? categories.last
    }

    static func derive(_ inputs: Inputs) -> LibraryRestoreProgress {
        let finished = inputs.hasFinishedImport
        let expectation = inputs.expectation

        func total(known: Int, expected: Int?) -> Int? {
            if finished { return known }
            let total = max(known, expected ?? 0)
            // Without a reported total, "3 of 3" would claim to be complete.
            return expected == nil || total == 0 ? nil : total
        }

        let podcastTotal = inputs.hasAllSubscriptions
            ? inputs.podcasts
            : total(known: inputs.podcasts, expected: expectation.subscriptions)

        let all = [
            Category(kind: .upNext, received: inputs.playableUpNext,
                     expected: total(known: inputs.savedUpNext, expected: expectation.upNext)),
            Category(kind: .podcasts, received: inputs.podcasts, expected: podcastTotal),
            Category(kind: .episodeLists, received: inputs.loadedPodcasts, expected: podcastTotal),
            Category(kind: .playbackProgress, received: inputs.episodeStates,
                     expected: total(known: inputs.episodeStates, expected: expectation.episodeStates)),
            Category(kind: .listeningHistory, received: inputs.historyEntries,
                     expected: total(known: inputs.historyEntries, expected: expectation.historyEntries))
        ]
        // Leave out what the account simply does not have.
        return LibraryRestoreProgress(categories: all.filter { $0.received > 0 || ($0.expected ?? 0) > 0 })
    }
}

// MARK: - Up Next preview

enum SavedUpNextPreview {
    /// Combines the published preview with the members iCloud has delivered.
    /// Until the import is complete the preview supplies places and titles;
    /// afterwards only delivered members count and the preview adds titles.
    static func merge(
        delivered: [PlaylistRestoreMember],
        preview: [PlaylistRestoreMember],
        isImportComplete: Bool
    ) -> [PlaylistRestoreMember] {
        guard preview.isEmpty == false else { return delivered }
        let previewByID = Dictionary(preview.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let detailed = delivered.map { member -> PlaylistRestoreMember in
            guard let saved = previewByID[member.id] else { return member }
            var member = member
            member.episodeTitle = member.episodeTitle ?? saved.episodeTitle
            // A podcast that was never fetched has no real title of its own.
            member.podcastTitle = saved.podcastTitle ?? member.podcastTitle
            member.artworkURL = member.artworkURL ?? saved.artworkURL
            return member
        }
        guard isImportComplete == false else { return detailed }
        let deliveredByID = Dictionary(detailed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return preview.map { deliveredByID[$0.id] ?? $0 }
            + detailed.filter { previewByID[$0.id] == nil }
    }
}
