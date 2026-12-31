#if os(tvOS)
import CoreData
import Foundation
import Observation
import SwiftData

/// Joins the synced records with the feeds, which each device fetches itself.
@MainActor
@Observable
final class TVLibrary {
    private(set) var podcasts: [TVPodcast] = []
    private(set) var upNext: [TVEpisode] = []
    /// The episode last played on any device.
    private(set) var continueEpisode: TVEpisode?
    private(set) var isRefreshing = false
    private(set) var lastSync: Date?
    private(set) var playlists: [TVPlaylist] = []
    private(set) var bookmarks: [TVBookmark] = []
    private(set) var latest: [TVEpisode] = []
    private(set) var favorites: [TVEpisode] = []
    private(set) var history: [TVEpisode] = []

    /// Choices made on this Apple TV; `nil` follows the synced setting. They
    /// stay local so the TV can never overwrite settings from other devices.
    var localPlaybackSpeed: Double? {
        didSet { UserDefaults.standard.set(localPlaybackSpeed, forKey: Self.speedKey) }
    }
    var localContinuousPlay: Bool? {
        didSet { UserDefaults.standard.set(localContinuousPlay, forKey: Self.continuousKey) }
    }

    private let container: ModelContainer
    private var progress: [String: TVProgress] = [:]
    private var session: RemotePlaybackSession?
    private var subscribedFeeds: [URL] = []
    private var queue: [TVQueueEntry] = []
    private var records = TVRecords()
    private var subscribedKeys: Set<String> = []
    private var episodesByKey: [String: TVEpisode] = [:]
    /// Feeds by comparison key, including queued-only and previewed feeds.
    private var feeds: [String: TVPodcast] = [:]
    private var fetchedAt: [String: Date] = [:]

    private static let feedLifetime: TimeInterval = 30 * 60
    private static let speedKey = "tv.playbackSpeed"
    private static let continuousKey = "tv.continuousPlay"

    init(container: ModelContainer) {
        self.container = container
        localPlaybackSpeed = UserDefaults.standard.object(forKey: Self.speedKey) as? Double
        localContinuousPlay = UserDefaults.standard.object(forKey: Self.continuousKey) as? Bool
    }

    var continuousPlay: Bool { localContinuousPlay ?? records.continuousPlay }

    // MARK: Lifecycle

    func start() async {
        // Records keep arriving from iCloud, above all on the first launch.
        // Listen before the first load so none of them is missed.
        let changes = NotificationCenter.default.notifications(
            named: NSPersistentCloudKitContainer.eventChangedNotification
        )
        await loadRecords()
        await refreshFeeds()
        for await notification in changes {
            guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event,
                  event.type == .import, event.endDate != nil, event.succeeded else { continue }
            lastSync = event.endDate
            await loadRecords()
            await refreshFeeds()
        }
    }

    func refresh(force: Bool = false) async {
        await loadRecords()
        await refreshFeeds(force: force)
    }

    // MARK: Synced records

    /// Listening history can hold many thousands of records, so they are read
    /// away from the main actor.
    private func loadRecords() async {
        let records = await Self.readRecords(from: container)
        self.records = records
        subscribedFeeds = records.subscribedFeeds
        subscribedKeys = Set(records.subscribedFeeds.flatMap(\.podcastFeedComparisonKeys))
        // A save made while reading is newer than what was read.
        progress = records.progress.merging(progress) { $0.updatedAt >= $1.updatedAt ? $0 : $1 }
        queue = records.queue
        playlists = records.playlists
        bookmarks = records.bookmarks
        session = records.session
        publish()
    }

    @concurrent
    private nonisolated static func readRecords(from container: ModelContainer) async -> TVRecords {
        let context = ModelContext(container)
        var records = TVRecords()

        let subscriptions = (try? context.fetch(FetchDescriptor<SubscriptionSync>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))) ?? []
        var seen = Set<String>()
        records.subscriptionRecords = subscriptions.compactMap { URL(string: $0.feedURL) }
        records.subscribedFeeds = subscriptions.compactMap { record in
            guard let url = URL(string: record.feedURL),
                  seen.insert(key(url)).inserted,
                  record.isSubscribed, record.unsubscribedAt == nil else { return nil }
            return url
        }

        let states = (try? context.fetch(FetchDescriptor<EpisodeStateSync>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))) ?? []
        for state in states {
            let key = PlaylistMembershipResolver.identityKey(feedURL: state.feedURL, episodeID: state.episodeID)
            guard records.progress[key] == nil else { continue }
            records.progress[key] = TVProgress(
                position: state.playPosition,
                maxPosition: state.maxPlayPosition,
                duration: state.duration,
                isPlayed: state.isPlayed,
                isArchived: state.isArchived,
                wasSkipped: state.wasSkipped,
                isSavedForLater: state.isSavedForLater,
                isFavorite: state.isFavorite,
                completedAt: state.completedAt,
                archivedAt: state.archivedAt,
                firstPlayedAt: state.firstPlayedAt,
                lastPlayedAt: state.lastPlayedAt,
                updatedAt: state.updatedAt
            )
        }
        records.queue = readEntries(of: upNextID, in: context)

        let playlists = (try? context.fetch(FetchDescriptor<PlaylistSync>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))) ?? []
        var seenPlaylists: Set<String> = [upNextID]
        records.playlists = playlists
            .filter { seenPlaylists.insert($0.id).inserted }
            // Smart playlists are rules the phone evaluates; they have no entries.
            .filter { $0.isDeleted == false && $0.deletedAt == nil && $0.isHidden == false && $0.kindRawValue == "manual" }
            .sorted { $0.sortIndex < $1.sortIndex }
            .map { TVPlaylist(id: $0.id, title: $0.title, symbolName: $0.symbolName) }
        for playlist in records.playlists {
            records.playlistEntries[playlist.id] = readEntries(of: playlist.id, in: context)
        }

        records.bookmarks = ((try? context.fetch(FetchDescriptor<BookmarkSync>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        ))) ?? [])
            .filter { $0.isDeleted == false && $0.deletedAt == nil }
            .map {
                TVBookmark(
                    id: $0.id,
                    identity: EpisodeStableIdentity(feedURL: $0.feedURL, episodeID: $0.episodeID),
                    time: $0.time,
                    title: $0.title ?? "",
                    createdAt: $0.createdAt
                )
            }

        let sessions = FetchDescriptor<PlaybackSessionSync>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        records.session = (try? context.fetch(sessions))?.first.map {
            RemotePlaybackSession(
                episodeURL: $0.episodeURL,
                position: $0.position,
                isPlaying: $0.isPlaying,
                updatedAt: $0.updatedAt,
                feedURL: $0.feedURL,
                episodeID: $0.episodeID
            )
        }

        let preferences = (try? context.fetch(FetchDescriptor<PodcastPreferenceSync>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))) ?? []
        for preference in preferences {
            guard let feed = preference.feedURL.flatMap(URL.init(string:)) else {
                if preference.id == StableIdentityKey.make("global") {
                    records.playbackSpeed = preference.playbackSpeed ?? 1
                    records.continuousPlay = preference.continuousPlayEnabled
                }
                continue
            }
            guard preference.isEnabled, records.feedPreferences[key(feed)] == nil else { continue }
            records.feedPreferences[key(feed)] = TVFeedPreference(
                playbackSpeed: preference.playbackSpeed,
                introSkip: preference.cutFront ?? 0,
                outroSkip: preference.cutEnd ?? 0,
                trackingProtection: preference.networkTrackingProtectionEnabled
            )
        }
        return records
    }

    /// Playlist membership, resolved by the rules in `UpNextMembership.md`: the
    /// newest record per episode wins and a tombstone removes it.
    private nonisolated static func readEntries(of playlistID: String, in context: ModelContext) -> [TVQueueEntry] {
        let records = ((try? context.fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate { $0.playlistID == playlistID }
        ))) ?? []).sorted(by: PlaylistMembershipResolver.isNewer)

        var resolver = PlaylistMembershipResolver()
        var members: [(record: PlaylistEntrySync, key: String)] = []
        for record in records {
            let key = PlaylistMembershipResolver.identityKey(feedURL: record.feedURL, episodeID: record.episodeID)
            if resolver.resolve(
                playlistKey: playlistID,
                identityKey: key,
                isTombstone: record.isDeleted || record.deletedAt != nil
            ) == .active {
                members.append((record, key))
            }
        }
        members.sort {
            if $0.record.sortIndex != $1.record.sortIndex { return $0.record.sortIndex < $1.record.sortIndex }
            if $0.record.addedAt != $1.record.addedAt { return $0.record.addedAt < $1.record.addedAt }
            return $0.key < $1.key
        }
        return members.map {
            TVQueueEntry(
                key: $0.key,
                identity: EpisodeStableIdentity(feedURL: $0.record.feedURL, episodeID: $0.record.episodeID),
                addedAt: $0.record.addedAt
            )
        }
    }

    /// The sync ID of the built-in Up Next playlist (`Playlist.upNextMembershipID`).
    nonisolated static let upNextID = "475C5B77-7861-4BC5-85CF-7247DC943DBA"

    // MARK: Feeds

    private nonisolated static func key(_ url: URL) -> String {
        url.podcastFeedComparisonKeys.sorted().first ?? PodcastFeedIdentity.normalizedFeedURLString(url)
    }

    private func refreshFeeds(force: Bool = false) async {
        var wanted: [String: URL] = [:]
        let identities = queue.map(\.identity)
            + records.playlistEntries.values.flatMap { $0.map(\.identity) }
            + bookmarks.map(\.identity)
        let referenced = identities.compactMap { URL(string: $0.feedURL) }
        for url in subscribedFeeds + referenced where wanted[Self.key(url)] == nil {
            wanted[Self.key(url)] = url
        }
        let stale = wanted.filter { key, _ in
            force || fetchedAt[key].map { Date.now.timeIntervalSince($0) > Self.feedLifetime } ?? true
        }
        guard stale.isEmpty == false else {
            publish()
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }
        await withTaskGroup(of: (String, TVPodcast).self) { group in
            var pending = Array(stale)
            func addNext() {
                guard let (key, url) = pending.popLast() else { return }
                group.addTask { (key, await Self.load(url)) }
            }
            for _ in 0..<4 { addNext() }
            var published = ContinuousClock.now
            for await (key, podcast) in group {
                // Keep what was already shown if a later refresh fails.
                if podcast.loadFailed == false || feeds[key] == nil {
                    feeds[key] = podcast
                }
                if podcast.loadFailed == false { fetchedAt[key] = .now }
                // Every publish goes through all episodes, so a large library
                // must not do it once per feed.
                if published.duration(to: .now) > .milliseconds(500) {
                    publish()
                    published = .now
                }
                addNext()
            }
        }
        publish()
    }

    @concurrent
    private nonisolated static func load(_ url: URL) async -> TVPodcast {
        let host = url.host() ?? url.absoluteString
        do {
            let document = try await PodcastParser.downloadFeed(from: url)
            // No episode limit: Up Next may hold an old episode of a long show.
            let page = try await PodcastParser.parsePage(from: document)
            let header = page.parsedFeed
            let title = header["title"] as? String ?? host
            let artwork = (header["coverImage"] as? String).flatMap(URL.init(string:))
            let episodes = page.episodes.map { draft in
                TVEpisode(
                    identity: EpisodeStableIdentity.make(
                        feedURL: url,
                        episodeGUID: draft.guid,
                        enclosureURL: draft.episodeURL,
                        episodeURL: draft.episodeURL,
                        linkURL: draft.link,
                        title: draft.title,
                        publishDate: draft.publishDate
                    ),
                    feedURL: url,
                    title: draft.title,
                    podcastTitle: title,
                    summary: TVEpisode.plainText(draft.desc ?? draft.content),
                    mediaURL: draft.episodeURL,
                    artworkURL: draft.imageURL ?? artwork,
                    publishDate: draft.publishDate,
                    duration: draft.duration,
                    chapters: TVEpisode.chapters(from: draft.rawEpisodeData),
                    transcriptURL: TVEpisode.transcriptURL(from: draft.rawEpisodeData)
                )
            }
            return TVPodcast(
                feedURL: url,
                title: title,
                summary: TVEpisode.plainText(
                    (header["description"] ?? header["itunes:summary"]) as? String
                ),
                artworkURL: artwork,
                episodes: episodes.sorted { ($0.publishDate ?? .distantPast) > ($1.publishDate ?? .distantPast) }
            )
        } catch {
            return TVPodcast(feedURL: url, title: host, artworkURL: nil, episodes: [], loadFailed: true)
        }
    }

    private func publish() {
        podcasts = subscribedFeeds
            .compactMap { feeds[Self.key($0)] }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        var byKey: [String: TVEpisode] = [:]
        for podcast in feeds.values {
            for episode in podcast.episodes { byKey[episode.membershipKey] = episode }
        }
        episodesByKey = byKey
        upNext = queue.compactMap { entry in
            guard let episode = byKey[entry.key] else { return nil }
            // A finished episode stays out unless it was queued again later.
            if let state = progress[entry.key], state.isPlayed,
               state.completedAt.map({ entry.addedAt <= $0 }) ?? true {
                return nil
            }
            return episode
        }
        continueEpisode = session.flatMap { session in
            byKey[PlaylistMembershipResolver.identityKey(feedURL: session.feedURL, episodeID: session.episodeID)]
        }.flatMap { isPlayed($0) ? nil : $0 }

        // Episodes are sorted per podcast, so only its newest can make the list.
        latest = Array(podcasts.flatMap { podcast in
            podcast.episodes.lazy
                .filter { [progress] in progress[$0.membershipKey].map { $0.isPlayed == false && $0.isArchived == false } ?? true }
                .prefix(60)
        }
            .sorted { ($0.publishDate ?? .distantPast) > ($1.publishDate ?? .distantPast) }
            .prefix(60))
        favorites = progress
            .filter { $0.value.isFavorite || $0.value.isSavedForLater }
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .compactMap { byKey[$0.key] }
        history = Array(progress
            .filter { $0.value.lastPlayedAt != nil }
            .sorted { $0.value.lastPlayedAt ?? .distantPast > $1.value.lastPlayedAt ?? .distantPast }
            .compactMap { byKey[$0.key] }
            .prefix(60))
    }

    // MARK: Lookup

    func isSubscribed(_ feedURL: URL) -> Bool {
        subscribedKeys.isDisjoint(with: feedURL.podcastFeedComparisonKeys) == false
    }

    /// The loaded feed, whether or not it is subscribed.
    func podcast(for feedURL: URL) -> TVPodcast? {
        feeds[Self.key(feedURL)]
    }

    /// Loads a feed for browsing. Nothing is written until the user subscribes.
    func preview(_ feedURL: URL) async {
        let key = Self.key(feedURL)
        if let fetched = fetchedAt[key], Date.now.timeIntervalSince(fetched) < Self.feedLifetime { return }
        let podcast = await Self.load(feedURL)
        if podcast.loadFailed == false || feeds[key] == nil { feeds[key] = podcast }
        if podcast.loadFailed == false { fetchedAt[key] = .now }
        publish()
    }

    func episode(for bookmark: TVBookmark) -> TVEpisode? {
        episodesByKey[bookmark.episodeKey]
    }

    func bookmarks(for episode: TVEpisode) -> [TVBookmark] {
        bookmarks.filter { $0.episodeKey == episode.membershipKey }.sorted { $0.time < $1.time }
    }

    func episodes(in playlist: TVPlaylist) -> [TVEpisode] {
        (records.playlistEntries[playlist.id] ?? []).compactMap { episodesByKey[$0.key] }
    }

    func isInPlaylist(_ episode: TVEpisode, _ playlist: TVPlaylist) -> Bool {
        records.playlistEntries[playlist.id]?.contains { $0.key == episode.membershipKey } ?? false
    }

    func preference(for feedURL: URL) -> TVFeedPreference {
        records.feedPreferences[Self.key(feedURL)] ?? TVFeedPreference()
    }

    func playbackSpeed(for feedURL: URL) -> Double {
        preference(for: feedURL).playbackSpeed ?? localPlaybackSpeed ?? records.playbackSpeed
    }

    // MARK: Subscriptions

    /// Returns `false` when the change could not be saved.
    @discardableResult
    func setSubscribed(_ isSubscribed: Bool, feedURL: URL) async -> Bool {
        // Unsubscribing must reach every spelling another device recorded.
        var targets = [feedURL]
        if isSubscribed == false {
            let keys = feedURL.podcastFeedComparisonKeys
            let recorded = records.subscriptionRecords.filter {
                keys.isDisjoint(with: $0.podcastFeedComparisonKeys) == false
            }
            if recorded.isEmpty == false { targets = recorded }
        }
        let writer = StoreSplitSubscriptionSyncWriter(modelContainer: container)
        var saved = true
        for url in targets {
            do {
                _ = try await writer.setSubscribed(feedURL: url, isSubscribed: isSubscribed)
            } catch {
                saved = false
            }
        }
        await loadRecords()
        await refreshFeeds()
        return saved
    }

    // MARK: Playback state

    func isPlayed(_ episode: TVEpisode) -> Bool {
        progress[episode.membershipKey]?.isPlayed ?? false
    }

    func isQueued(_ episode: TVEpisode) -> Bool {
        upNext.contains { $0.membershipKey == episode.membershipKey }
    }

    /// Where to resume: the newer of the episode record and the last session.
    func resumePosition(for episode: TVEpisode) -> TimeInterval {
        let state = progress[episode.membershipKey]
        if let session,
           PlaylistMembershipResolver.identityKey(feedURL: session.feedURL, episodeID: session.episodeID)
            == episode.membershipKey,
           session.updatedAt > (state?.updatedAt ?? .distantPast) {
            return session.position
        }
        guard let state else { return 0 }
        // A replay of a finished episode resumes; a finished one starts over.
        if state.isPlayed, let duration = state.duration ?? episode.duration,
           state.position >= duration * 0.99 {
            return 0
        }
        return state.position
    }

    /// How much of a started episode was heard, for progress bars.
    func fractionPlayed(_ episode: TVEpisode) -> Double? {
        guard isPlayed(episode) == false, let duration = episode.duration, duration > 0 else { return nil }
        let position = resumePosition(for: episode)
        return position > 1 ? min(position / duration, 1) : nil
    }

    func record(
        _ episode: TVEpisode,
        position: TimeInterval,
        duration: TimeInterval?,
        isPlaying: Bool,
        finished: Bool = false
    ) async {
        guard position.isFinite, position >= 0 else { return }
        let now = Date.now
        var state = progress[episode.membershipKey] ?? TVProgress(updatedAt: now)
        state.position = position
        state.maxPosition = max(state.maxPosition, position)
        state.duration = duration ?? state.duration
        state.firstPlayedAt = state.firstPlayedAt ?? now
        state.lastPlayedAt = now
        state.updatedAt = now
        if finished {
            state.isPlayed = true
            state.completedAt = now
        }
        await save(state, for: episode, at: now)
        _ = try? await PlaybackSessionSyncWriter(modelContainer: container).upsert(
            PlaybackSessionSnapshot(
                identity: episode.identity,
                episodeURL: episode.mediaURL.absoluteString,
                position: position,
                isPlaying: isPlaying
            ),
            at: now
        )
        session = RemotePlaybackSession(
            episodeURL: episode.mediaURL.absoluteString,
            position: position,
            isPlaying: isPlaying,
            updatedAt: now,
            feedURL: episode.identity.feedURL,
            episodeID: episode.identity.episodeID
        )

        // The visible list may already hide it; the synced queue decides.
        if finished, queue.contains(where: { $0.key == episode.membershipKey }) {
            await removeFromUpNext(episode)
        } else {
            publish()
        }
    }

    private func save(_ state: TVProgress, for episode: TVEpisode, at date: Date) async {
        progress[episode.membershipKey] = state
        let snapshot = StoreSplitEpisodeStateSnapshot(
            identity: episode.identity,
            playPosition: state.position,
            maxPlayPosition: state.maxPosition,
            duration: state.duration,
            isPlayed: state.isPlayed,
            isArchived: state.isArchived,
            wasSkipped: state.wasSkipped,
            isSavedForLater: state.isSavedForLater,
            isFavorite: state.isFavorite,
            completedAt: state.completedAt,
            archivedAt: state.archivedAt,
            firstPlayedAt: state.firstPlayedAt,
            lastPlayedAt: state.lastPlayedAt
        )
        _ = try? await StoreSplitEpisodeStateSyncWriter(modelContainer: container).upsert(snapshot, at: date)
    }

    func isFavorite(_ episode: TVEpisode) -> Bool {
        progress[episode.membershipKey]?.isFavorite ?? false
    }

    /// Marking is not listening: the playback session stays untouched.
    func setPlayed(_ played: Bool, for episode: TVEpisode) async {
        let now = Date.now
        var state = progress[episode.membershipKey] ?? TVProgress(updatedAt: now)
        state.isPlayed = played
        state.completedAt = played ? now : nil
        if played == false { state.position = 0 }
        state.updatedAt = now
        await save(state, for: episode, at: now)
        if played, queue.contains(where: { $0.key == episode.membershipKey }) {
            await removeFromUpNext(episode)
        } else {
            publish()
        }
    }

    func setFavorite(_ favorite: Bool, for episode: TVEpisode) async {
        let now = Date.now
        var state = progress[episode.membershipKey] ?? TVProgress(updatedAt: now)
        state.isFavorite = favorite
        if favorite == false { state.isSavedForLater = false }
        state.updatedAt = now
        await save(state, for: episode, at: now)
        publish()
    }

    // MARK: Bookmarks

    func addBookmark(to episode: TVEpisode, at time: TimeInterval) async {
        let chapter = episode.chapters.last { $0.start <= time }?.title
        _ = try? await StoreSplitBookmarkSyncWriter(modelContainer: container).upsert(
            StoreSplitBookmarkSnapshot(
                id: UUID().uuidString,
                identity: episode.identity,
                time: time,
                title: chapter ?? episode.title,
                createdAt: .now
            )
        )
        await loadRecords()
    }

    func removeBookmark(_ bookmark: TVBookmark) async {
        _ = try? await StoreSplitBookmarkSyncWriter(modelContainer: container).tombstone(id: bookmark.id)
        await loadRecords()
    }

    // MARK: Playlists

    func add(_ episode: TVEpisode, to playlist: TVPlaylist) async {
        var order = (records.playlistEntries[playlist.id] ?? []).map(\.identity)
        order.append(episode.identity)
        await apply(PlaylistMembershipChange(
            playlistID: playlist.id,
            order: order,
            upserts: [.init(identity: episode.identity, addedAt: .now)]
        ))
    }

    func remove(_ episode: TVEpisode, from playlist: TVPlaylist) async {
        let identity = records.playlistEntries[playlist.id]?
            .first { $0.key == episode.membershipKey }?.identity ?? episode.identity
        await apply(PlaylistMembershipChange(playlistID: playlist.id, removals: [identity]))
    }

    // MARK: Up Next

    func addToUpNext(_ episode: TVEpisode, next: Bool) async {
        var order = upNext.map(\.identity).filter { $0 != episode.identity }
        order.insert(episode.identity, at: next ? 0 : order.count)
        await apply(PlaylistMembershipChange(
            playlistID: Self.upNextID,
            order: order,
            upserts: [.init(identity: episode.identity, addedAt: .now)]
        ))
    }

    func removeFromUpNext(_ episode: TVEpisode) async {
        // The record may carry another spelling of the feed URL.
        let identity = queue.first { $0.key == episode.membershipKey }?.identity ?? episode.identity
        await apply(PlaylistMembershipChange(playlistID: Self.upNextID, removals: [identity]))
    }

    private func apply(_ change: PlaylistMembershipChange) async {
        _ = try? await StoreSplitPlaylistSyncWriter(modelContainer: container).apply(change)
        await loadRecords()
    }

    func nextEpisode(after episode: TVEpisode) -> TVEpisode? {
        upNext.first { $0.membershipKey != episode.membershipKey }
    }
}
#endif
