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
    private(set) var playbackSpeed: Double = 1
    private(set) var continuousPlay = true

    private let container: ModelContainer
    private var progress: [String: TVProgress] = [:]
    private var session: RemotePlaybackSession?
    private var subscribedFeeds: [URL] = []
    private var queue: [TVQueueEntry] = []
    /// Feeds by comparison key, including queued-only feeds.
    private var feeds: [String: TVPodcast] = [:]
    private var fetchedAt: [String: Date] = [:]

    private static let feedLifetime: TimeInterval = 30 * 60

    init(container: ModelContainer) {
        self.container = container
    }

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
        subscribedFeeds = records.subscribedFeeds
        // A save made while reading is newer than what was read.
        progress = records.progress.merging(progress) { $0.updatedAt >= $1.updatedAt ? $0 : $1 }
        queue = records.queue
        session = records.session
        playbackSpeed = records.playbackSpeed
        continuousPlay = records.continuousPlay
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
        records.queue = readQueue(in: context)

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

        let global = StableIdentityKey.make("global")
        let preference = try? context.fetch(FetchDescriptor<PodcastPreferenceSync>(
            predicate: #Predicate { $0.id == global }
        )).first
        records.playbackSpeed = preference?.playbackSpeed ?? 1
        records.continuousPlay = preference?.continuousPlayEnabled ?? true
        return records
    }

    /// Up Next membership, resolved by the rules in `UpNextMembership.md`: the
    /// newest record per episode wins and a tombstone removes it.
    private nonisolated static func readQueue(in context: ModelContext) -> [TVQueueEntry] {
        let playlistID = upNextID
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
        let queueFeeds = queue.compactMap { URL(string: $0.identity.feedURL) }
        for url in subscribedFeeds + queueFeeds { wanted[Self.key(url)] = url }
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
            for await (key, podcast) in group {
                // Keep what was already shown if a later refresh fails.
                if podcast.loadFailed == false || feeds[key] == nil {
                    feeds[key] = podcast
                }
                if podcast.loadFailed == false { fetchedAt[key] = .now }
                publish()
                addNext()
            }
        }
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
                    title: draft.title,
                    podcastTitle: title,
                    summary: TVEpisode.plainText(draft.desc ?? draft.content),
                    mediaURL: draft.episodeURL,
                    artworkURL: draft.imageURL ?? artwork,
                    publishDate: draft.publishDate,
                    duration: draft.duration,
                    chapters: TVEpisode.chapters(from: draft.rawEpisodeData)
                )
            }
            return TVPodcast(
                feedURL: url,
                title: title,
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

    func record(
        _ episode: TVEpisode,
        position: TimeInterval,
        duration: TimeInterval?,
        isPlaying: Bool,
        finished: Bool = false
    ) async {
        guard position.isFinite, position >= 0 else { return }
        let now = Date.now
        var state = progress[episode.membershipKey] ?? TVProgress(
            position: 0, maxPosition: 0, duration: nil, isPlayed: false, isArchived: false,
            wasSkipped: false, isSavedForLater: false, isFavorite: false,
            completedAt: nil, archivedAt: nil, firstPlayedAt: nil, lastPlayedAt: nil, updatedAt: now
        )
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
        _ = try? await StoreSplitEpisodeStateSyncWriter(modelContainer: container).upsert(snapshot, at: now)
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
