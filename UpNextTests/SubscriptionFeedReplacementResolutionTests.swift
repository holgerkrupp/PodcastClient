import Foundation
import SwiftData
import XCTest
@testable import UpNext

@MainActor
final class SubscriptionFeedReplacementResolutionTests: XCTestCase {
    private let oldURL = URL(string: "https://example.invalid/old.xml")!
    private let currentURL = URL(string: "https://example.invalid/current.xml")!
    private let profileID = "verified-public-endpoint-alias"

    private func fixtures(includeCanonicalEpisode: Bool = true) throws -> (
        library: ModelContainer, userState: ModelContainer, podcastID: PersistentIdentifier
    ) {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let podcast = Podcast(feed: currentURL)
        podcast.metaData?.isSubscribed = true
        podcast.metaData?.accessProfileID = profileID
        podcast.metaData?.accessKindRawValue = PodcastAccessKind.publicFeed.rawValue
        library.mainContext.insert(podcast)
        if includeCanonicalEpisode {
            let episode = Episode(guid: "episode", title: "Fixture episode",
                                  url: URL(string: "https://media.example.invalid/episode.mp3")!,
                                  podcast: podcast, duration: 600)
            podcast.episodes = [episode]
            library.mainContext.insert(episode)
            let queue = Playlist()
            let entry = PlaylistEntry(episode: episode, order: 0)
            entry.playlist = queue
            queue.items = [entry]
            library.mainContext.insert(queue)
            library.mainContext.insert(entry)
        }
        try library.mainContext.save()
        let now = Date()
        for (index, url) in [oldURL, currentURL].enumerated() {
            userState.mainContext.insert(SubscriptionSync(
                feedURL: url.absoluteString, accessProfileID: profileID,
                accessKindRawValue: PodcastAccessKind.publicFeed.rawValue,
                subscribedAt: now.addingTimeInterval(-1_000),
                updatedAt: now.addingTimeInterval(Double(index))
            ))
        }
        try userState.mainContext.save()
        return (library, userState, podcast.persistentModelID)
    }

    func testOldEndpointKeysRestoreStateQueueBookmarkAndHistoryToCanonicalEpisode() async throws {
        let fixtures = try fixtures()
        let state = fixtures.userState
        let stamp = Date()
        state.mainContext.insert(EpisodeStateSync(
            feedURL: oldURL.absoluteString, episodeID: "guid:episode",
            playPosition: 123, maxPlayPosition: 150, isArchived: true,
            lastPlayedAt: stamp, updatedAt: stamp
        ))
        // #542: Up Next membership is canonical PlaylistEntrySync.
        state.mainContext.insert(MembershipFixture.upNextHeader())
        state.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID,
            feedURL: oldURL.absoluteString, episodeID: "guid:episode",
            sortIndex: 7, addedAt: stamp, updatedAt: stamp
        ))
        state.mainContext.insert(BookmarkSync(
            id: UUID().uuidString, feedURL: oldURL.absoluteString,
            episodeID: "guid:episode", time: 42, title: "Portable bookmark", updatedAt: stamp
        ))
        state.mainContext.insert(ListeningHistorySync(
            id: UUID().uuidString, feedURL: oldURL.absoluteString,
            episodeID: "guid:episode", sourceDeviceID: "fixture-other-device",
            startedAt: stamp.addingTimeInterval(-60), endedAt: stamp,
            startPosition: 63, endPosition: 123, listenedSeconds: 60,
            endedCleanly: true, updatedAt: stamp
        ))
        try state.mainContext.save()

        for _ in 0..<2 {
            let result = await StoreSplitUserStateImporter.apply(
                legacyContainer: fixtures.library, userStateContainer: state,
                credentialStore: InMemoryPodcastCredentialStore(),
                changedStreams: [.episodeState, .playlists, .playlistEntries, .bookmarks, .listeningHistory],
                cursorSuiteName: nil
            )
            XCTAssertEqual(result.failed, 0)
            let context = ModelContext(fixtures.library)
            let episodes = try context.fetch(FetchDescriptor<Episode>())
            XCTAssertEqual(episodes.count, 1)
            let episode = try XCTUnwrap(episodes.first)
            XCTAssertEqual(episode.podcast?.persistentModelID, fixtures.podcastID)
            XCTAssertEqual(episode.metaData?.playPosition, 123)
            XCTAssertEqual(episode.metaData?.maxPlayposition, 150)
            XCTAssertEqual(episode.metaData?.isArchived, true)
            XCTAssertEqual(episode.bookmarks?.count, 1)
            XCTAssertEqual(episode.bookmarks?.first?.title, "Portable bookmark")
            let entries = try context.fetch(FetchDescriptor<PlaylistEntry>())
            XCTAssertEqual(entries.count, 1, "Old endpoint membership must reuse the existing local entry")
            XCTAssertEqual(entries.first?.episode?.persistentModelID, episode.persistentModelID)
            XCTAssertEqual(entries.first?.order, 7)
            let sessions = try context.fetch(FetchDescriptor<PlaySession>())
            XCTAssertEqual(sessions.count, 1)
            XCTAssertEqual(sessions.first?.episode?.persistentModelID, episode.persistentModelID)
        }
    }

    func testOldEndpointAliasNeverResolvesSameGUIDOwnedByAnotherPodcast() async throws {
        let fixtures = try fixtures(includeCanonicalEpisode: false)
        let other = Podcast(feed: URL(string: "https://unrelated.example.invalid/feed.xml")!)
        let episode = Episode(guid: "episode", title: "Unrelated programme",
                              url: URL(string: "https://unrelated.example.invalid/episode.mp3")!,
                              podcast: other, duration: 600)
        other.episodes = [episode]
        fixtures.library.mainContext.insert(other)
        fixtures.library.mainContext.insert(episode)
        try fixtures.library.mainContext.save()
        let unrelatedID = other.persistentModelID
        fixtures.userState.mainContext.insert(EpisodeStateSync(
            feedURL: oldURL.absoluteString, episodeID: "guid:episode",
            playPosition: 123, maxPlayPosition: 150, lastPlayedAt: Date(), updatedAt: Date()
        ))
        try fixtures.userState.mainContext.save()

        _ = await StoreSplitUserStateImporter.apply(
            legacyContainer: fixtures.library, userStateContainer: fixtures.userState,
            credentialStore: InMemoryPodcastCredentialStore(),
            projectListeningHistoryToLegacy: false,
            changedStreams: [.episodeState], cursorSuiteName: nil
        )

        let episodes = try ModelContext(fixtures.library).fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes.first?.podcast?.persistentModelID, unrelatedID)
        XCTAssertEqual(episodes.first?.metaData?.playPosition, 0)
    }

    func testOldEndpointQueueTombstoneRemovesCurrentEndpointMembership() async throws {
        let fixtures = try fixtures()
        fixtures.userState.mainContext.insert(MembershipFixture.upNextHeader())
        fixtures.userState.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID,
            feedURL: oldURL.absoluteString, episodeID: "guid:episode", sortIndex: 0,
            isDeleted: true, deletedAt: Date(), updatedAt: Date()
        ))
        try fixtures.userState.mainContext.save()

        let result = await StoreSplitUserStateImporter.apply(
            legacyContainer: fixtures.library, userStateContainer: fixtures.userState,
            credentialStore: InMemoryPodcastCredentialStore(),
            projectListeningHistoryToLegacy: false,
            changedStreams: [.playlists, .playlistEntries], cursorSuiteName: nil
        )

        XCTAssertEqual(result.failed, 0)
        let context = ModelContext(fixtures.library)
        XCTAssertTrue(try context.fetch(FetchDescriptor<PlaylistEntry>()).isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Episode>()).count, 1)
    }
}
