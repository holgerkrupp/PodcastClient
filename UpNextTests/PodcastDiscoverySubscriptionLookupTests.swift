import Foundation
import SwiftData
import XCTest
@testable import UpNext

final class PodcastDiscoverySubscriptionLookupTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Podcast.self,
            PodcastMetaData.self,
            PodcastSettings.self,
            Episode.self,
            EpisodeMetaData.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
    }

    func testCanonicalAndAlternativeFeedURLsMatchFromOneIndex() throws {
        let context = ModelContext(try makeContainer())
        let podcast = Podcast(feed: URL(string: "https://example.com/main.xml")!)
        podcast.title = "Saved Show"
        podcast.alternativeFeeds = [
            PodcastAlternativeFeed(url: URL(string: "https://example.com/alternate.xml")!, title: "Alternate", type: nil)
        ]
        context.insert(podcast)
        try context.save()
        let lookup = PodcastDiscoverySubscriptionLookup(podcasts: [podcast])

        let canonical = PodcastFeed(url: URL(string: "http://EXAMPLE.com/main.xml/")!, fetchMetadataIfNeeded: false)
        let alternate = PodcastFeed(url: URL(string: "https://example.com/alternate.xml")!, fetchMetadataIfNeeded: false)

        XCTAssertTrue(lookup.existingPodcast(for: canonical, context: context) === podcast)
        XCTAssertTrue(lookup.existingPodcast(for: alternate, context: context) === podcast)
    }

    func testAmbiguousTitleKeepsFirstExistingBehavior() throws {
        let context = ModelContext(try makeContainer())
        let first = Podcast(feed: URL(string: "https://first.example/feed.xml")!)
        first.title = "Same Title"
        let second = Podcast(feed: URL(string: "https://second.example/feed.xml")!)
        second.title = "Same Title"
        context.insert(first)
        context.insert(second)
        try context.save()
        let lookup = PodcastDiscoverySubscriptionLookup(podcasts: [first, second])

        let feed = PodcastFeed(url: URL(string: "https://new.example/feed.xml")!, title: "Same Title", fetchMetadataIfNeeded: false)
        XCTAssertTrue(lookup.existingPodcast(for: feed, context: context) === first)
    }

    func testKnownEpisodeFallbackUsesTargetedEpisodeQuery() throws {
        let context = ModelContext(try makeContainer())
        let podcast = Podcast(feed: URL(string: "https://saved.example/feed.xml")!)
        podcast.title = "Saved Podcast"
        let episodeURL = URL(string: "https://saved.example/old-episode.mp3")!
        let episode = Episode(title: "Old Episode", url: episodeURL, podcast: podcast)
        context.insert(podcast)
        context.insert(episode)
        try context.save()
        let lookup = PodcastDiscoverySubscriptionLookup(podcasts: [podcast])
        let imported = PodcastFeed(title: "Imported Name", fetchMetadataIfNeeded: false)
        imported.importedLastEpisodeURL = episodeURL

        XCTAssertTrue(lookup.existingPodcast(for: imported, context: context) === podcast)
    }

    func testExactFeedIdentityWinsOverEarlierWeakTitleCandidate() throws {
        let context = ModelContext(try makeContainer())
        let weak = Podcast(feed: URL(string: "https://unrelated.example/feed.xml")!)
        weak.title = "Shared Title"
        let canonicalURL = URL(string: "https://canonical.example/feed.xml")!
        let canonical = Podcast(feed: canonicalURL)
        canonical.title = "Original Title"
        context.insert(weak)
        context.insert(canonical)
        try context.save()
        let lookup = PodcastDiscoverySubscriptionLookup(podcasts: [weak, canonical])
        let feed = PodcastFeed(url: canonicalURL, title: "Shared Title", fetchMetadataIfNeeded: false)

        XCTAssertTrue(lookup.existingPodcast(for: feed, context: context) === canonical)
        XCTAssertEqual(feed.discoveryMatchEvidence(for: weak), .title)
        XCTAssertEqual(feed.discoveryMatchEvidence(for: canonical), .feedURL)
        XCTAssertFalse(try XCTUnwrap(feed.discoveryMatchEvidence(for: weak)).isVerified)
    }

    func testEpisodeIdentityWinsOverWeakTitleCandidate() throws {
        let context = ModelContext(try makeContainer())
        let weak = Podcast(feed: URL(string: "https://unrelated.example/feed.xml")!)
        weak.title = "Shared Title"
        let canonical = Podcast(feed: URL(string: "https://canonical.example/feed.xml")!)
        canonical.title = "Original Title"
        let episodeURL = URL(string: "https://media.example/episode.mp3")!
        let episode = Episode(title: "Known episode", url: episodeURL, podcast: canonical)
        context.insert(weak)
        context.insert(canonical)
        context.insert(episode)
        try context.save()
        let lookup = PodcastDiscoverySubscriptionLookup(podcasts: [weak, canonical])
        let feed = PodcastFeed(url: URL(string: "https://new.example/feed.xml")!, title: "Shared Title", fetchMetadataIfNeeded: false)
        feed.importedLastEpisodeURL = episodeURL

        XCTAssertTrue(lookup.existingPodcast(for: feed, context: context) === canonical)
        let match = try XCTUnwrap(feed.discoverySubscriptionMatch(for: canonical, context: context))
        XCTAssertEqual(match.podcastID, canonical.persistentModelID)
        XCTAssertEqual(match.storedFeedURL, canonical.feed)
        XCTAssertEqual(match.evidence, .episode)
        XCTAssertTrue(match.evidence.isVerified)
    }

    func testSharedWebsiteIsExplicitlyWeakEvidence() throws {
        let context = ModelContext(try makeContainer())
        let podcast = Podcast(feed: URL(string: "https://publisher.example/show-a.xml")!)
        podcast.title = "Show A"
        podcast.link = URL(string: "https://publisher.example/podcasts")!
        context.insert(podcast)
        try context.save()
        let feed = PodcastFeed(url: URL(string: "https://publisher.example/show-b.xml")!, title: "Show B", fetchMetadataIfNeeded: false)
        feed.link = podcast.link

        let match = try XCTUnwrap(feed.discoverySubscriptionMatch(for: podcast))
        XCTAssertEqual(match.evidence, .website)
        XCTAssertFalse(match.evidence.isVerified)
    }

    @MainActor
    func testBrowseReusesValidatedSeedWithoutDownloadingAgain() async throws {
        let url = URL(string: "https://never-download.invalid/feed.xml")!
        let xml = """
        <rss version="2.0"><channel><title>Fixture Show</title>
        <item><title>Fixture episode</title><guid>fixture-guid</guid>
        <enclosure url="https://media.invalid/fixture.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let page = try await PodcastParser.parsePage(from: PodcastFeedDocument(data: Data(xml.utf8), sourceURL: url))
        let feed = page.feed
        feed.initialImportSeed = PodcastFeedImportSeed(page: page, sourceURL: url)
        let model = PodcastBrowseViewModel(feed: feed, modelContainer: try makeContainer())

        await model.loadInitialPageIfNeeded()

        XCTAssertEqual(model.episodes.map(\.id), ["fixture-guid"])
        XCTAssertNil(model.errorMessage, "A second download would fail for the reserved .invalid hostname")
        XCTAssertEqual(model.podcastFeed.initialImportSeed?.episodes.map(\.id), ["fixture-guid"])
        XCTAssertFalse(model.isLoading)
    }


    @MainActor
    func testBrowseKeepsCanonicalIdentityWhenValidatedPreviewReplacesFeedModel() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let url = URL(string: "https://canonical.invalid/feed.xml")!
        let xml = """
        <rss version="2.0"><channel><title>Updated Publisher Title</title>
        <item><title>Known episode</title><guid>known-guid</guid>
        <enclosure url="https://media.invalid/known.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let podcast = Podcast(feed: url)
        podcast.title = "Old Publisher Title"
        let episode = Episode(title: "Known episode", url: URL(string: "https://media.invalid/known.mp3")!, podcast: podcast)
        episode.guid = "known-guid"
        context.insert(podcast)
        context.insert(episode)
        try context.save()
        let page = try await PodcastParser.parsePage(from: PodcastFeedDocument(data: Data(xml.utf8), sourceURL: url))
        let preview = PodcastFeed(url: url, title: "Directory Title", fetchMetadataIfNeeded: false)
        preview.initialImportSeed = PodcastFeedImportSeed(page: page, sourceURL: url)
        let match = try XCTUnwrap(preview.discoverySubscriptionMatch(for: podcast))
        let model = PodcastBrowseViewModel(feed: preview, modelContainer: container, subscriptionMatch: match)

        await model.loadInitialPageIfNeeded()

        XCTAssertEqual(model.podcastFeed.title, "Updated Publisher Title")
        XCTAssertEqual(model.subscriptionMatch?.podcastID, podcast.persistentModelID)
        XCTAssertEqual(model.subscriptionMatch?.evidence, .feedURL)
        XCTAssertFalse(model.requiresConfirmedReplacement)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1)
    }


    @MainActor
    func testWeakTitleMatchRequiresReviewInsteadOfCreatingAnotherSubscription() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let podcast = Podcast(feed: URL(string: "https://original.invalid/feed.xml")!)
        podcast.title = "Shared Title"
        context.insert(podcast)
        try context.save()
        let candidate = PodcastFeed(url: URL(string: "https://unrelated.invalid/feed.xml")!, title: "Shared Title", fetchMetadataIfNeeded: false)
        let match = try XCTUnwrap(candidate.discoverySubscriptionMatch(for: podcast))
        let model = PodcastBrowseViewModel(feed: candidate, modelContainer: container, subscriptionMatch: match)

        let subscribed = await model.subscribe()

        XCTAssertFalse(subscribed)
        XCTAssertTrue(model.requiresConfirmedReplacement)
        XCTAssertEqual(podcast.feed?.absoluteString, "https://original.invalid/feed.xml")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1)
    }

}
