import SwiftData
import XCTest
@testable import UpNext

#if os(iOS)
@MainActor
final class PodcastDetailRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRecoveryIsThrottledAndRequiresLocalFreshnessEvidence() {
        func eligible(parsedAge: TimeInterval?, attemptedAge: TimeInterval?, pending: Bool = false,
                      authenticationRetryAfter: Date? = nil) -> Bool {
            PodcastDetailRecoveryPolicy.shouldRefresh(
                lastParsedFeedDate: parsedAge.map { now.addingTimeInterval(-$0) },
                lastCheckAttemptDate: attemptedAge.map { now.addingTimeInterval(-$0) },
                hasEpisodes: true, hasPendingImport: pending, hadImportFailure: false,
                authenticationRetryAfter: authenticationRetryAfter, now: now
            )
        }
        XCTAssertFalse(eligible(parsedAge: 60, attemptedAge: 3_600))
        XCTAssertTrue(eligible(parsedAge: 60, attemptedAge: 3_600, pending: true))
        XCTAssertFalse(eligible(parsedAge: 100_000, attemptedAge: 60, pending: true))
        XCTAssertTrue(eligible(parsedAge: 86_400, attemptedAge: 1_800))
        XCTAssertFalse(eligible(parsedAge: 86_400, attemptedAge: 1_800,
                                authenticationRetryAfter: now.addingTimeInterval(60)))
        XCTAssertTrue(eligible(parsedAge: nil, attemptedAge: nil))
    }

    func testCanonicalImportInvalidationSurvivesEndpointChangeAndPreservesFilters() async throws {
        let container = try ModelContainer(
            for: Podcast.self, PodcastMetaData.self, Episode.self, EpisodeMetaData.self,
            TranscriptLineAndTime.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let oldURL = URL(string: "https://example.com/old.xml")!
        let newURL = URL(string: "https://example.com/current.xml")!
        let podcast = Podcast(feed: oldURL)
        let other = Podcast(feed: URL(string: "https://example.com/other.xml")!)
        context.insert(podcast)
        context.insert(other)
        let archived = Episode(title: "Archived", publishDate: now,
                               url: URL(string: "https://example.com/archived.mp3")!, podcast: podcast)
        let existing = Episode(title: "Existing", publishDate: now.addingTimeInterval(-60),
                               url: URL(string: "https://example.com/existing.mp3")!, podcast: podcast)
        context.insert(archived)
        context.insert(existing)
        archived.metaData?.isArchived = true
        try context.save()
        let id = podcast.persistentModelID
        let request = PodcastEpisodeFilterRequest(
            query: "", searchInTitle: true, searchInAuthor: false,
            searchInDescription: false, searchInTranscript: false,
            hidePlayedAndArchived: true, sort: .oldestFirst
        )
        let first = try await PodcastEpisodeFilterActor(modelContainer: container)
            .episodeIDs(podcastID: id, request: request)
        XCTAssertEqual(first.episodeIDs, [existing.persistentModelID])

        // A separate writer commits while the detail's existing query results
        // remain alive. The notification selects the canonical row even if its
        // main-context URL has not yet merged the endpoint change.
        let writer = ModelContext(container)
        let importedPodcast = try XCTUnwrap(writer.model(for: id) as? Podcast)
        importedPodcast.feed = newURL
        let added = Episode(title: "New", publishDate: now.addingTimeInterval(60),
                            url: URL(string: "https://example.com/new.mp3")!, podcast: importedPodcast)
        writer.insert(added)
        try writer.save()
        XCTAssertTrue(PodcastDetailRecoveryPolicy.matchesImport(
            podcastID: id, feedURL: oldURL, importedPodcastID: id, importedFeedURL: newURL
        ))
        XCTAssertFalse(PodcastDetailRecoveryPolicy.matchesImport(
            podcastID: id, feedURL: oldURL,
            importedPodcastID: other.persistentModelID, importedFeedURL: oldURL
        ))
        let reloaded = try await PodcastEpisodeFilterActor(modelContainer: container)
            .episodeIDs(podcastID: id, request: request)
        XCTAssertEqual(reloaded.episodeIDs, [existing.persistentModelID, added.persistentModelID])
        XCTAssertEqual(reloaded.episodeURLs, [existing.url, added.url])
        XCTAssertFalse(reloaded.episodeIDs.contains(archived.persistentModelID))
    }

    func testLegacyImportNotificationMatchesNormalizedFeedURL() throws {
        let container = try ModelContainer(
            for: Podcast.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        context.insert(podcast)
        try context.save()
        XCTAssertTrue(PodcastDetailRecoveryPolicy.matchesImport(
            podcastID: podcast.persistentModelID,
            feedURL: podcast.feed, importedPodcastID: nil, importedFeedURL: podcast.feed
        ))
        XCTAssertFalse(PodcastDetailRecoveryPolicy.matchesImport(
            podcastID: podcast.persistentModelID,
            feedURL: podcast.feed, importedPodcastID: nil,
            importedFeedURL: URL(string: "https://example.com/another.xml")
        ))
    }

    func testFeedInformationRedactsProtectedEndpointAndSeparatesHTTPFromImport() async throws {
        let container = try ModelContainer(
            for: Podcast.self, PodcastMetaData.self, Episode.self, EpisodeMetaData.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let podcast = Podcast(feed: URL(string: "https://example.com/secret-path/feed.xml")!)
        context.insert(podcast)
        podcast.metaData?.accessProfileID = "fixture-profile"
        podcast.metaData?.accessKindRawValue = PodcastAccessKind.bearerToken.rawValue
        podcast.metaData?.lastRefresh = now.addingTimeInterval(-3_600)
        podcast.metaData?.lastSuccessfulFeedCheckAt = now
        let archived = Episode(title: "Archived", publishDate: now,
                               url: URL(string: "https://example.com/archived.mp3")!, podcast: podcast)
        context.insert(archived)
        archived.metaData?.isArchived = true
        try context.save()
        let loaded = await PodcastModelActor(modelContainer: container)
            .feedInformationLocalMetadata(for: podcast.persistentModelID)
        let information = try XCTUnwrap(loaded)
        XCTAssertFalse(information.storedEndpoint?.contains("secret-path") ?? true)
        XCTAssertEqual(information.latestLocalEpisodeDate, now)
        XCTAssertEqual(information.lastParsedFeedDate, now.addingTimeInterval(-3_600))
        XCTAssertEqual(information.lastSuccessfulCheckDate, now)
    }
}
#endif
