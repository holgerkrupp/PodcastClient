#if os(iOS) || os(macOS) || os(visionOS)
import Foundation
import SwiftData

/// A short-lived continuation of one public-feed episode. The receiving
/// device supplies the feed and media URLs from its own library or UserState.
struct PlaybackHandoff: Codable, Equatable, Sendable, Identifiable {
    static let activityType = "de.holgerkrupp.PodcastClient.continue-playback"
    private static let payloadKey = "playback"
    private static let lifetime: TimeInterval = 10 * 60
    private static let clockSkewAllowance: TimeInterval = 2 * 60

    let id: UUID
    let position: TimeInterval
    private let version: Int
    private let feedID: UUID
    private let episodeID: UUID
    private let mediaID: UUID
    private let issuedAt: Date

    init?(feedURL: URL, episodeID: String, mediaURL: URL, position: TimeInterval, now: Date = .now) {
        guard Self.isEligibleFeed(feedURL),
              position.isFinite, position >= 0,
              episodeID.isEmpty == false else { return nil }
        self.id = UUID()
        self.feedID = Self.feedID(for: feedURL)
        self.position = position
        self.version = 1
        self.episodeID = StableIdentityKey.uuid(for: episodeID)
        self.mediaID = Self.mediaID(for: mediaURL)
        self.issuedAt = now
    }

    init?(activity: NSUserActivity, now: Date = .now) {
        guard activity.activityType == Self.activityType,
              let data = activity.userInfo?[Self.payloadKey] as? Data, data.count <= 2_048,
              let payload = try? JSONDecoder().decode(Self.self, from: data),
              payload.version == 1,
              payload.isFresh(at: now),
              payload.position.isFinite, payload.position >= 0 else { return nil }
        self = payload
    }

    func configure(_ activity: NSUserActivity) {
        activity.title = String(localized: "Continue listening in Up Next")
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        activity.supportsContinuationStreams = false
        activity.isEligibleForHandoff = true
        activity.expirationDate = issuedAt.addingTimeInterval(Self.lifetime)
        activity.userInfo = [Self.payloadKey: try? JSONEncoder().encode(self)].compactMapValues { $0 }
        activity.requiredUserInfoKeys = [Self.payloadKey]
    }

    func isFresh(at now: Date = .now) -> Bool {
        let age = now.timeIntervalSince(issuedAt)
        return age >= -Self.clockSkewAllowance && age <= Self.lifetime
    }

    func matches(episodeID: String, mediaURL: URL) -> Bool {
        self.episodeID == StableIdentityKey.uuid(for: episodeID) && mediaID == Self.mediaID(for: mediaURL)
    }

    func matches(feedURL: URL) -> Bool {
        Self.isEligibleFeed(feedURL) && feedID == Self.feedID(for: feedURL)
    }

    enum Target: Equatable, Sendable {
        case episode(PersistentIdentifier)
        case feed(URL)
        case waitingForSubscription
        case unavailable
    }

    func resolve(in library: ModelContainer, userState: ModelContainer?) throws -> Target {
        let context = ModelContext(library)
        var knownLocalFeed: URL?
        var match: PersistentIdentifier?
        var podcastDescriptor = FetchDescriptor<Podcast>()
        podcastDescriptor.includePendingChanges = false
        for podcast in try context.fetch(podcastDescriptor, batchSize: 128) {
            try Task.checkCancellation()
            guard let feed = podcast.feed, matches(feedURL: feed),
                  podcast.metaData?.accessKindRawValue.map({ $0 == PodcastAccessKind.publicFeed.rawValue }) ?? true else { continue }
            knownLocalFeed = feed
            let podcastID = podcast.persistentModelID
            var episodes = FetchDescriptor<Episode>(predicate: #Predicate {
                $0.podcast != nil && $0.podcast!.persistentModelID == podcastID
            })
            episodes.includePendingChanges = false
            for episode in try context.fetch(episodes, batchSize: 128) {
                try Task.checkCancellation()
                guard let mediaURL = episode.url,
                      matches(episodeID: episode.stableEpisodeIdentity.episodeID, mediaURL: mediaURL) else { continue }
                guard match == nil else { return .unavailable }
                match = episode.persistentModelID
            }
        }
        if let match { return .episode(match) }
        guard let userState else { return .waitingForSubscription }
        let account = ModelContext(userState)
        var records = FetchDescriptor<SubscriptionSync>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        records.includePendingChanges = false
        var newest: SubscriptionSync?
        for record in try account.fetch(records, batchSize: 128) {
            try Task.checkCancellation()
            guard let feed = URL(string: record.feedURL), matches(feedURL: feed) else { continue }
            if let newest {
                if record.updatedAt < newest.updatedAt { break }
                if record.unsubscribedAt != nil || !record.isSubscribed { return .unavailable }
            } else {
                newest = record
            }
        }
        if let newest {
            guard newest.isSubscribed, newest.unsubscribedAt == nil,
                  newest.accessKindRawValue.map({ $0 == PodcastAccessKind.publicFeed.rawValue }) ?? true,
                  URL(string: newest.feedURL) != nil else { return .unavailable }
            // Let the authoritative subscription importer create the stub.
            // Hydration can then use it without competing to insert the feed.
            return knownLocalFeed.map(Target.feed) ?? .waitingForSubscription
        }
        if let knownLocalFeed { return .feed(knownLocalFeed) }
        return .waitingForSubscription
    }

    private static func feedID(for url: URL) -> UUID {
        StableIdentityKey.uuid(for: PodcastFeedIdentity.normalizedFeedURLString(url))
    }

    private static func mediaID(for url: URL) -> UUID {
        // Keep even query changes in the digest. A different enclosure may
        // splice ads or use a different timeline even if its GUID is the same.
        StableIdentityKey.uuid(for: url.absoluteString)
    }

    private static func isEligibleFeed(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, host.contains("."),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              url.absoluteString.utf8.count <= 1_024 else { return false }
        return PremiumPodcastProviderRegistry.detectProviderID(for: url) == nil
    }
}
#endif
