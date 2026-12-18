import Foundation
import SwiftData

/// A subscribed podcast as the sync engine sees it.
struct GPodderLocalSubscription: Sendable, Equatable {
    /// Normalized feed identity used to compare with server URLs.
    var key: String
    var url: String
    /// False for private, authenticated or token-bearing feeds. Those never
    /// leave the device.
    var isEligible: Bool
}

/// A coalesced local progress commit (one per episode, not per tick).
struct GPodderLocalPlayback: Sendable, Equatable {
    var feedURL: URL
    var episodeURL: URL
    var position: Double
    var duration: Double?
    var lastPlayed: Date
}

/// One bounded scan. `newestScanned` covers excluded (private) rows too, so
/// the watermark still moves past them.
struct GPodderPlaybackScan: Sendable, Equatable {
    var items: [GPodderLocalPlayback]
    var newestScanned: Date?
}

enum GPodderApplyOutcome: Sendable, Equatable {
    case applied(Date)
    case notNewer
    case unmatched
    case failed
}

/// The engine's only access to the library. The SwiftData implementation
/// below goes through the app's existing subscribe/delete/progress APIs.
protocol GPodderLibrary: Sendable {
    /// `nil` means the library could not be read; the engine then does
    /// nothing rather than inferring removals.
    func subscriptions() async -> [GPodderLocalSubscription]?
    func subscribe(feedURL: URL) async throws
    func removePodcast(feedKey: String) async throws
    /// Eligible (non-private) progress commits newer than `since`, oldest
    /// first. `nil` means the library could not be read.
    func playbackChanges(since: Date, limit: Int) async -> GPodderPlaybackScan?
    func applyRemotePlay(feedURL: URL, episodeURL: URL, position: Double, at date: Date) async -> GPodderApplyOutcome
}

enum GPodderPrivacy {
    /// Fails closed: anything that carries or needs a credential, or that is
    /// not a plain http(s) URL, is excluded.
    static func isEligibleFeed(_ url: URL?, accessProfileID: String?, accessKindRawValue: String?) -> Bool {
        guard let url, isPlainWebURL(url), url.isLikelyPrivatePodcastURL == false else { return false }
        if accessProfileID != nil { return false }
        if let accessKindRawValue, accessKindRawValue != PodcastAccessKind.publicFeed.rawValue { return false }
        return true
    }

    static func isEligibleEpisodeURL(_ url: URL?) -> Bool {
        guard let url, isPlainWebURL(url) else { return false }
        return url.isLikelyPrivatePodcastURL == false
    }

    private static func isPlainWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else { return false }
        return url.user == nil && url.password == nil
    }

    static func feedKey(_ url: URL) -> String {
        PodcastFeedIdentity.normalizedFeedURLString(url)
    }

    static func feedKey(_ string: String) -> String? {
        URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)).map(feedKey)
    }
}

@ModelActor
actor GPodderSwiftDataLibrary: GPodderLibrary {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "GPodderSwiftDataLibrary")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func subscriptions() async -> [GPodderLocalSubscription]? {
        let descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.metaData?.isSubscribed ?? true == true }
        )
        guard let podcasts = try? modelContext.fetch(descriptor) else { return nil }
        return podcasts.compactMap { podcast in
            guard let feed = podcast.feed else { return nil }
            let eligible = GPodderPrivacy.isEligibleFeed(
                feed,
                accessProfileID: podcast.metaData?.accessProfileID,
                accessKindRawValue: podcast.metaData?.accessKindRawValue
            )
            return GPodderLocalSubscription(
                key: GPodderPrivacy.feedKey(feed),
                url: feed.absoluteString,
                isEligible: eligible
            )
        }
    }

    func subscribe(feedURL: URL) async throws {
        // The same canonical path as subscribing from a pasted feed URL.
        _ = try await PodcastModelActor(modelContainer: modelContainer).createPodcast(from: feedURL)
    }

    func removePodcast(feedKey: String) async throws {
        let descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.metaData?.isSubscribed ?? true == true }
        )
        let match = try modelContext.fetch(descriptor).first {
            $0.feed.map(GPodderPrivacy.feedKey) == feedKey
        }
        guard let podcastID = match?.persistentModelID else { return }
        // Same path as deleting a podcast from the Library.
        try await PodcastModelActor(modelContainer: modelContainer).deletePodcast(podcastID)
    }

    func playbackChanges(since: Date, limit: Int) async -> GPodderPlaybackScan? {
        var descriptor = FetchDescriptor<EpisodeMetaData>(
            predicate: #Predicate<EpisodeMetaData> { metadata in
                metadata.lastPlayed != nil && metadata.lastPlayed! > since
            },
            sortBy: [SortDescriptor(\EpisodeMetaData.lastPlayed, order: .forward)]
        )
        descriptor.fetchLimit = limit
        guard let rows = try? modelContext.fetch(descriptor) else { return nil }
        let items: [GPodderLocalPlayback] = rows.compactMap { metadata in
            guard let lastPlayed = metadata.lastPlayed,
                  let episode = metadata.episode,
                  let episodeURL = episode.url,
                  let podcast = episode.podcast,
                  let feed = podcast.feed,
                  GPodderPrivacy.isEligibleFeed(
                      feed,
                      accessProfileID: podcast.metaData?.accessProfileID,
                      accessKindRawValue: podcast.metaData?.accessKindRawValue
                  ),
                  GPodderPrivacy.isEligibleEpisodeURL(episodeURL) else {
                return nil
            }
            return GPodderLocalPlayback(
                feedURL: feed,
                episodeURL: episodeURL,
                position: max(0, metadata.playPosition ?? 0),
                duration: episode.duration,
                lastPlayed: lastPlayed
            )
        }
        return GPodderPlaybackScan(items: items, newestScanned: rows.compactMap(\.lastPlayed).max())
    }

    func applyRemotePlay(feedURL: URL, episodeURL: URL, position: Double, at date: Date) async -> GPodderApplyOutcome {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.url == episodeURL }
        )
        guard let candidates = try? modelContext.fetch(descriptor) else { return .failed }
        let feedKeys = feedURL.podcastFeedComparisonKeys
        guard let episode = candidates.first(where: { candidate in
            guard let podcast = candidate.podcast else { return false }
            return podcast.matchesFeedURL(feedURL)
                || podcast.feed.map { $0.podcastFeedComparisonKeys.isDisjoint(with: feedKeys) == false } == true
        }) else {
            return .unmatched
        }
        if let localLastPlayed = episode.metaData?.lastPlayed, localLastPlayed >= date {
            return .notNewer
        }
        let didApply = await EpisodeActor(modelContainer: modelContainer).applyCachedPlaybackProgress(
            episodeURL: episodeURL,
            playPosition: max(0, position),
            maxPlayPosition: max(0, position),
            chapterProgresses: [:],
            lastPlayed: date
        )
        return didApply ? .applied(date) : .failed
    }
}
