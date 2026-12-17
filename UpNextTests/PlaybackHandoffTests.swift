import SwiftData
import XCTest
@testable import UpNext

final class PlaybackHandoffTests: XCTestCase {
    func testActivityRoundTripKeepsThePositionAndOnlyOpaqueEpisodeAndMediaIdentifiers() throws {
        let feed = try XCTUnwrap(URL(string: "https://example.com/public/feed.xml"))
        let media = try XCTUnwrap(URL(string: "https://example.com/audio.mp3?token=media-secret"))
        let replacement = try XCTUnwrap(URL(string: "https://example.com/audio.mp3?token=different"))
        let now = Date()
        let payload = try XCTUnwrap(PlaybackHandoff(
            feedURL: feed, episodeID: "private-guid", mediaURL: media, position: 87.6, now: now
        ))
        let activity = NSUserActivity(activityType: PlaybackHandoff.activityType)
        payload.configure(activity)

        let transferred = try XCTUnwrap(PlaybackHandoff(activity: activity, now: now))
        XCTAssertEqual(transferred, payload)
        XCTAssertTrue(transferred.matches(feedURL: feed))
        XCTAssertTrue(transferred.matches(episodeID: "private-guid", mediaURL: media))
        XCTAssertFalse(transferred.matches(episodeID: "private-guid", mediaURL: replacement))
        XCTAssertFalse(transferred.matches(episodeID: "other-guid", mediaURL: media))
        let data = try XCTUnwrap(activity.userInfo?.values.first as? Data)
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("private-guid"))
        XCTAssertFalse(encoded.contains("media-secret"))
        XCTAssertFalse(encoded.contains("example.com"))
        XCTAssertFalse(activity.isEligibleForSearch)
        XCTAssertFalse(activity.isEligibleForPublicIndexing)
        XCTAssertFalse(activity.supportsContinuationStreams)
    }

    func testRejectsOldFutureAndPotentiallyCredentialedActivities() throws {
        let feed = try XCTUnwrap(URL(string: "https://example.com/feed.xml"))
        let media = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        let now = Date()
        let payload = try XCTUnwrap(PlaybackHandoff(
            feedURL: feed, episodeID: "guide", mediaURL: media, position: 20, now: now
        ))
        let activity = NSUserActivity(activityType: PlaybackHandoff.activityType)
        payload.configure(activity)
        XCTAssertNil(PlaybackHandoff(activity: activity, now: now.addingTimeInterval(601)))
        XCTAssertNil(PlaybackHandoff(activity: activity, now: now.addingTimeInterval(-121)))
        XCTAssertNotNil(PlaybackHandoff(activity: activity, now: now.addingTimeInterval(-60)))

        for raw in ["https://name:secret@example.com/feed", "https://example.com/feed?token=secret"] {
            let privateFeed = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(PlaybackHandoff(feedURL: privateFeed, episodeID: "guide", mediaURL: media, position: 20))
        }
        XCTAssertNil(PlaybackHandoff(feedURL: feed, episodeID: "guide", mediaURL: media, position: .infinity))
    }

    func testOpaqueActivityWaitsForPortableSubscriptionAndHonorsItsTombstone() throws {
        let feed = try XCTUnwrap(URL(string: "https://example.com/CaseSensitive/Feed.xml"))
        let media = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        let payload = try XCTUnwrap(PlaybackHandoff(
            feedURL: feed, episodeID: "guid:episode", mediaURL: media, position: 20
        ))
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let library = try ModelContainer(for: Podcast.self, configurations: configuration)
        let userState = try ModelContainer(for: SubscriptionSync.self, configurations: configuration)
        XCTAssertEqual(try payload.resolve(in: library, userState: userState), .waitingForSubscription)

        let account = ModelContext(userState)
        let active = SubscriptionSync(feedURL: feed.absoluteString)
        account.insert(active)
        try account.save()
        XCTAssertEqual(try payload.resolve(in: library, userState: userState), .waitingForSubscription)

        let local = ModelContext(library)
        local.insert(Podcast(feed: feed))
        try local.save()
        XCTAssertEqual(try payload.resolve(in: library, userState: userState), .feed(feed))

        active.isSubscribed = false
        active.unsubscribedAt = .now
        try account.save()
        XCTAssertEqual(try payload.resolve(in: library, userState: userState), .unavailable)
        XCTAssertEqual(try ModelContext(library).fetchCount(FetchDescriptor<Podcast>()), 1)
    }

    func testResolvesTheExactMixedCaseFeedAndMediaInTheLocalLibrary() throws {
        let feed = try XCTUnwrap(URL(string: "https://example.com/CaseSensitive/Feed.xml"))
        let media = try XCTUnwrap(URL(string: "https://example.com/episode.mp3"))
        let library = try ModelContainer(
            for: Podcast.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(library)
        let podcast = Podcast(feed: feed)
        let episode = Episode(guid: "episode", title: "Episode", url: media, podcast: podcast)
        context.insert(podcast)
        context.insert(episode)
        try context.save()
        let payload = try XCTUnwrap(PlaybackHandoff(
            feedURL: feed, episodeID: episode.stableEpisodeIdentity.episodeID, mediaURL: media, position: 20
        ))
        XCTAssertEqual(try payload.resolve(in: library, userState: nil), .episode(episode.persistentModelID))
    }
}
