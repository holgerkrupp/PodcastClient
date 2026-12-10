import XCTest

#if os(iOS)
import Intents
@testable import UpNext

@MainActor
final class SiriMediaInteractionTests: XCTestCase {
    func testDonationIdentifiersAreOpaqueAndStable() {
        let stableKey = "feed:example/episode:123"

        let first = SiriMediaIdentifier.episode(forStableIdentityKey: stableKey)
        let second = SiriMediaIdentifier.episode(forStableIdentityKey: stableKey)

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("episode-"))
        XCTAssertFalse(first.contains("example"))
        XCTAssertNotEqual(first, SiriMediaIdentifier.episode(forStableIdentityKey: "feed:example/episode:456"))
    }

    func testIntentContainsEpisodeAndPodcastMetadata() {
        let snapshot = SiriMediaPlaybackSnapshot(
            episodeIdentifier: "episode-abc",
            episodeTitle: "An Episode",
            podcastIdentifier: "podcast-def",
            podcastTitle: "A Podcast",
            podcastAuthor: "An Author",
            artworkData: Data([1, 2, 3]),
            resumePlayback: true,
            playbackSpeed: 1.25,
            interactionGeneration: 7
        )

        let intent = SiriMediaInteractionIntentFactory.makeIntent(snapshot: snapshot)

        XCTAssertEqual(intent.mediaItems?.first?.identifier, "episode-abc")
        XCTAssertEqual(intent.mediaItems?.first?.title, "An Episode")
        XCTAssertEqual(intent.mediaItems?.first?.type, .podcastEpisode)
        XCTAssertEqual(intent.mediaContainer?.identifier, "podcast-def")
        XCTAssertEqual(intent.mediaContainer?.type, .podcastShow)
        XCTAssertNotNil(intent.mediaItems?.first?.artwork)
        XCTAssertEqual(intent.resumePlayback, true)
        XCTAssertEqual(intent.playbackSpeed, 1.25)
    }

    func testCoordinatorDonatesOncePerInteractionGeneration() {
        let mock = MockSiriMediaInteractionDonator()
        let coordinator = SiriMediaInteractionDonationCoordinator(donator: mock)
        let snapshot = SiriMediaPlaybackSnapshot(
            episodeIdentifier: "episode-abc",
            episodeTitle: "An Episode",
            podcastIdentifier: nil,
            podcastTitle: nil,
            podcastAuthor: nil,
            artworkData: nil,
            resumePlayback: false,
            playbackSpeed: 1,
            interactionGeneration: 1
        )

        coordinator.donateIfNeeded(snapshot)
        coordinator.donateIfNeeded(snapshot)
        coordinator.donateIfNeeded(
            SiriMediaPlaybackSnapshot(
                episodeIdentifier: snapshot.episodeIdentifier,
                episodeTitle: snapshot.episodeTitle,
                podcastIdentifier: nil,
                podcastTitle: nil,
                podcastAuthor: nil,
                artworkData: nil,
                resumePlayback: false,
                playbackSpeed: 1,
                interactionGeneration: 2
            )
        )

        XCTAssertEqual(mock.snapshots.map(\.interactionGeneration), [1, 2])
    }
}

@MainActor
private final class MockSiriMediaInteractionDonator: SiriMediaInteractionDonating {
    private(set) var snapshots: [SiriMediaPlaybackSnapshot] = []

    func donate(snapshot: SiriMediaPlaybackSnapshot) {
        snapshots.append(snapshot)
    }
}
#endif
