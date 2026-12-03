import Foundation
import SwiftData
import XCTest
@testable import UpNext

/// Discovery has already fetched and validated these offline RSS documents.
/// Reserved .invalid endpoints ensure a second download cannot make a test pass.
@MainActor
final class PodcastCatalogueReconciliationTests: XCTestCase {
    private func endpoint(_ path: String) -> URL {
        URL(string: "https://catalogue-\(UUID().uuidString.lowercased()).invalid/\(path).xml")!
    }

    private func seed(
        url: URL, ids: [String], partial: Bool = false,
        publicationDate: String = "Mon, 01 Jan 2024 12:00:00 GMT"
    ) async throws -> PreparedPodcastFeedSeed {
        let items = ids.map { id in
            """
            <item><guid>\(id)</guid><title>Fixture \(id)</title>
            <pubDate>\(publicationDate)</pubDate>
            <itunes:duration>600</itunes:duration>
            <enclosure url="https://media.example.invalid/\(id).mp3" type="audio/mpeg" /></item>
            """
        }.joined()
        let rss = """
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
        <title>Fixture podcast</title><link>https://publisher.example.invalid/show</link>
        \(items)</channel></rss>
        """
        let page = try await PodcastParser.parsePage(
            from: PodcastFeedDocument(data: Data(rss.utf8), sourceURL: url)
        )
        let fixturePage = PodcastFeedPage(
            parsedFeed: page.parsedFeed, feed: page.feed, episodes: page.episodes,
            extensionElements: page.extensionElements, nextPageURL: nil,
            isPartial: partial, didStopAtKnownEpisode: false
        )
        return try PreparedPodcastFeedSeed(PodcastFeedImportSeed(page: fixturePage, sourceURL: url))
    }

    private func library(feed: URL) throws -> (ModelContainer, PersistentIdentifier, PersistentIdentifier) {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let podcast = Podcast(feed: feed)
        podcast.title = "Fixture podcast"
        podcast.link = URL(string: "https://publisher.example.invalid/show")!
        podcast.metaData?.isSubscribed = true
        podcast.metaData?.subscriptionDate = Date(timeIntervalSince1970: 1_735_689_600)
        podcast.metaData?.lastRefresh = Date(timeIntervalSince1970: 1_735_689_700)
        let settings = PodcastSettings()
        settings.playbackSpeed = 1.7
        settings.autoDownload = false
        settings.cutFront = 19
        podcast.settings = settings
        let trailer = Episode(guid: "trailer", title: "Fixture trailer",
                              url: URL(string: "https://media.example.invalid/trailer.mp3")!,
                              podcast: podcast, duration: 600)
        trailer.metaData?.playPosition = 123
        trailer.metaData?.maxPlayposition = 321
        trailer.metaData?.totalListenTime = 87
        trailer.metaData?.isHistory = true
        trailer.metaData?.setInboxMembership(false)
        trailer.metaData?.setArchived(true, at: Date(timeIntervalSince1970: 1_735_689_800))
        trailer.metaData?.isAvailableLocally = true
        let bookmark = Bookmark(start: 45, title: "Fixture bookmark")
        bookmark.bookmarkEpisode = trailer
        trailer.bookmarks = [bookmark]
        podcast.episodes = [trailer]
        context.insert(podcast)
        context.insert(trailer)
        context.insert(bookmark)
        let queue = Playlist()
        let entry = PlaylistEntry(episode: trailer, order: 4)
        entry.playlist = queue
        queue.items = [entry]
        context.insert(queue)
        context.insert(entry)
        try context.save()
        return (container, podcast.persistentModelID, trailer.persistentModelID)
    }

    func testVerifiedCatalogueReplacesStillValidTrailerEndpointWithoutReplacingModels() async throws {
        let oldURL = endpoint("old-trailer")
        let newURL = endpoint("current")
        let (container, podcastID, trailerID) = try library(feed: oldURL)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let page = try await seed(url: newURL, ids: ["trailer", "missing"])

        let result = try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
            podcastID: podcastID, candidateURL: newURL, initialPage: page,
            userStateContainer: userState
        )

        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(result.newEpisodeCount, 1)
        let context = ModelContext(container)
        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        XCTAssertEqual(podcasts.count, 1)
        let podcast = try XCTUnwrap(podcasts.first)
        XCTAssertEqual(podcast.persistentModelID, podcastID)
        XCTAssertEqual(podcast.feed, newURL)
        XCTAssertEqual(podcast.metaData?.isSubscribed, true)
        XCTAssertEqual(podcast.settings?.playbackSpeed, 1.7)
        XCTAssertEqual(podcast.settings?.cutFront, 19)
        XCTAssertEqual(podcast.settings?.autoDownload, false)
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 2)
        let trailer = try XCTUnwrap(episodes.first { $0.guid == "trailer" })
        XCTAssertEqual(trailer.persistentModelID, trailerID)
        XCTAssertEqual(trailer.podcast?.persistentModelID, podcastID)
        XCTAssertEqual(trailer.metaData?.playPosition, 123)
        XCTAssertEqual(trailer.metaData?.maxPlayposition, 321)
        XCTAssertEqual(trailer.metaData?.totalListenTime, 87)
        XCTAssertEqual(trailer.metaData?.isHistory, true)
        XCTAssertEqual(trailer.metaData?.isArchived, true)
        XCTAssertEqual(trailer.metaData?.isInbox, false)
        XCTAssertEqual(trailer.metaData?.isAvailableLocally, true)
        XCTAssertEqual(trailer.localFile, EpisodeDownloadDestination.fileURL(
            for: URL(string: "https://media.example.invalid/trailer.mp3")!,
            in: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        ))
        XCTAssertEqual(trailer.bookmarks?.first?.title, "Fixture bookmark")
        let entries = try context.fetch(FetchDescriptor<PlaylistEntry>())
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.episode?.persistentModelID, trailerID)
        XCTAssertEqual(entries.first?.order, 4)
        let missing = try XCTUnwrap(episodes.first { $0.guid == "missing" })
        XCTAssertEqual(missing.podcast?.persistentModelID, podcastID)
        XCTAssertEqual(missing.metaData?.isInbox, false, "Recovered back catalogue must not become news")
        XCTAssertEqual(missing.metaData?.isAvailableLocally, false, "Disabled automatic downloads remain disabled")
    }

    func testSameEndpointImportsGapAfterKnownTrailerUsingFetchedSeed() async throws {
        let url = endpoint("same")
        let (container, podcastID, _) = try library(feed: url)
        let page = try await seed(url: url, ids: ["trailer", "missing", "another-missing"])
        let actor = PodcastModelActor(modelContainer: container)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["ETag": "\"unchanged\""])!
        await PodcastHTTPValidatorStore.shared.stage(response, for: url, profile: nil)
        await PodcastHTTPValidatorStore.shared.commit(for: url, profile: nil)

        let first = try await actor.reconcileDiscoveredFeed(podcastID: podcastID, candidateURL: url, initialPage: page)
        let second = try await actor.reconcileDiscoveredFeed(podcastID: podcastID, candidateURL: url, initialPage: page)

        XCTAssertEqual(first.outcome, .committed)
        XCTAssertEqual(first.newEpisodeCount, 2)
        XCTAssertEqual(second.newEpisodeCount, 0)
        XCTAssertEqual(second.skipReason, "catalogue_matches")
        let episodes = try ModelContext(container).fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(Set(episodes.compactMap(\.guid)), ["trailer", "missing", "another-missing"])
        XCTAssertTrue(episodes.allSatisfy { $0.podcast?.persistentModelID == podcastID })
        await PodcastHTTPValidatorStore.shared.invalidate(for: url, profile: nil)
    }

    func testSameTitleAndWebsiteWithoutEpisodeOverlapCannotMigrate() async throws {
        let oldURL = endpoint("unrelated-old")
        let candidateURL = endpoint("unrelated-new")
        let (container, podcastID, trailerID) = try library(feed: oldURL)
        let page = try await seed(url: candidateURL, ids: ["unrelated-episode"])
        do {
            _ = try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
                podcastID: podcastID, candidateURL: candidateURL, initialPage: page
            )
            XCTFail("Matching display metadata is not endpoint identity evidence")
        } catch PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified { }
        let context = ModelContext(container)
        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        XCTAssertEqual(podcasts.count, 1)
        XCTAssertEqual(podcasts.first?.feed, oldURL)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Episode>()).map(\.persistentModelID), [trailerID])
    }

    func testReconciliationCannotStealAnotherPodcastsGUID() async throws {
        let url = endpoint("owner")
        let (container, podcastID, _) = try library(feed: url)
        let context = ModelContext(container)
        let other = Podcast(feed: endpoint("other"))
        let ownedEpisode = Episode(guid: "collision", title: "Other programme",
                                   url: URL(string: "https://elsewhere.example.invalid/other.mp3")!,
                                   podcast: other, duration: 600)
        other.episodes = [ownedEpisode]
        context.insert(other)
        context.insert(ownedEpisode)
        try context.save()
        let otherID = other.persistentModelID
        let ownedID = ownedEpisode.persistentModelID
        let page = try await seed(url: url, ids: ["trailer", "collision"])

        _ = try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
            podcastID: podcastID, candidateURL: url, initialPage: page
        )

        let episodes = try ModelContext(container).fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 3)
        XCTAssertEqual(episodes.first { $0.persistentModelID == ownedID }?.podcast?.persistentModelID, otherID)
        XCTAssertEqual(episodes.filter { $0.guid == "collision" && $0.podcast?.persistentModelID == podcastID }.count, 1)
    }

    func testConcurrentDiscoveryRepairsCommitMissingEpisodesOnce() async throws {
        let url = endpoint("concurrent")
        let (container, podcastID, _) = try library(feed: url)
        let page = try await seed(url: url, ids: ["trailer", "missing"])
        let first = PodcastModelActor(modelContainer: container)
        let second = PodcastModelActor(modelContainer: container)
        async let one = first.reconcileDiscoveredFeed(podcastID: podcastID, candidateURL: url, initialPage: page)
        async let two = second.reconcileDiscoveredFeed(podcastID: podcastID, candidateURL: url, initialPage: page)
        let results = try await [one, two]
        XCTAssertTrue(results.allSatisfy { $0.outcome == .committed || $0.skipReason == "catalogue_matches" })
        let episodes = try ModelContext(container).fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 2)
        XCTAssertEqual(episodes.filter { $0.guid == "missing" }.count, 1)
    }

    func testCancelledReconciliationLeavesSubscriptionAndCatalogueIntact() async throws {
        let oldURL = endpoint("cancel-old")
        let (container, podcastID, trailerID) = try library(feed: oldURL)
        let page = try await seed(url: oldURL, ids: ["trailer", "missing"])
        let actor = PodcastModelActor(modelContainer: container)
        let writer = PodcastFeedCommitCoordinator.shared
        try await writer.acquire()
        let task = Task {
            try await actor.reconcileDiscoveredFeed(podcastID: podcastID, candidateURL: oldURL, initialPage: page)
        }
        // The fetched page is ready, but the normal serialized writer is busy.
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        await writer.release()
        switch result {
        case .success:
            XCTFail("Cancelled reconciliation must not commit")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError)
        }
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Podcast>()).first?.feed, oldURL)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Episode>()).map(\.persistentModelID), [trailerID])
    }

    func testPartialCatalogueRemainsRetryableWithoutClaimingSuccessfulFullImport() async throws {
        let url = endpoint("partial")
        let (container, podcastID, _) = try library(feed: url)
        let previousRefresh = Date(timeIntervalSince1970: 1_735_689_700)
        let page = try await seed(url: url, ids: ["trailer", "missing"], partial: true)
        let result = try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
            podcastID: podcastID, candidateURL: url, initialPage: page
        )

        XCTAssertEqual(result.outcome, .partial)
        XCTAssertTrue(result.isPartial)
        let pending = await PodcastEpisodeImportRetryQueue.shared.hasPendingImport(for: url)
        XCTAssertTrue(pending)
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Episode>()).count, 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Podcast>()).first?.metaData?.lastRefresh, previousRefresh)
        await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: url)
    }

    func testFailedFinalCommitRollsBackEndpointAndEpisodeGraphAndRetainsRetry() async throws {
        struct FullStorage: Error { }
        let oldURL = endpoint("failed-old")
        let newURL = endpoint("failed-new")
        let (container, podcastID, trailerID) = try library(feed: oldURL)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let page = try await seed(url: newURL, ids: ["trailer", "missing"])

        do {
            _ = try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
                podcastID: podcastID, candidateURL: newURL, initialPage: page,
                userStateContainer: userState, beforeCommit: { throw FullStorage() }
            )
            XCTFail("A failed final save must not report a committed catalogue")
        } catch is FullStorage { }

        let context = ModelContext(container)
        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        XCTAssertEqual(podcasts.count, 1)
        XCTAssertEqual(podcasts.first?.persistentModelID, podcastID)
        XCTAssertEqual(podcasts.first?.feed, oldURL)
        XCTAssertEqual(podcasts.first?.metaData?.isSubscribed, true)
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.map(\.persistentModelID), [trailerID])
        XCTAssertEqual(episodes.first?.metaData?.playPosition, 123)
        XCTAssertEqual(episodes.first?.metaData?.isArchived, true)
        let pending = await PodcastEpisodeImportRetryQueue.shared.hasPendingImport(for: oldURL)
        XCTAssertTrue(pending, "The old canonical feed must remain eligible for repair")
        let validator = await PodcastHTTPValidatorStore.shared.validated(for: newURL, profile: nil)
        XCTAssertNil(validator, "A rolled-back import must not commit HTTP validators")
        await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: oldURL)
    }

    func testFailedEndpointCommitRetriesVerifiedCandidateWhileOldEndpointStillReturnsRSS() async throws {
        struct FullStorage: Error { }
        let base = ProcessInfo.processInfo.environment["PODCAST_REFRESH_FIXTURE_BASE"]
            ?? "http://127.0.0.1:8787"
        let oldURL = try XCTUnwrap(URL(string: base + "/trailer-only/0?durations=1"))
        let newURL = try XCTUnwrap(URL(string: base + "/recovered-catalogue/0?durations=1"))
        var probe = URLRequest(url: oldURL)
        probe.timeoutInterval = 1
        do {
            let (_, response) = try await URLSession.shared.data(for: probe)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw XCTSkip("Start the current Scripts/podcast-refresh-fixture-server.py")
            }
        } catch is XCTSkip {
            throw XCTSkip("Start the current Scripts/podcast-refresh-fixture-server.py")
        } catch {
            throw XCTSkip("Start Scripts/podcast-refresh-fixture-server.py before the endpoint retry fixture")
        }
        let (container, podcastID, trailerID) = try library(feed: oldURL)
        let context = ModelContext(container)
        let storedTrailer: Episode? = context.existingModel(for: trailerID)
        let trailer = try XCTUnwrap(storedTrailer)
        trailer.guid = "catalogue-recovery-0-0"
        trailer.url = URL(string: "https://media.example.invalid/catalogue-recovery/0/0.mp3")!
        try context.save()
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let fetched = try await PodcastParser.fetchPage(from: newURL)
        let page = try PreparedPodcastFeedSeed(PodcastFeedImportSeed(page: fetched, sourceURL: newURL))
        let actor = PodcastModelActor(modelContainer: container)
        do {
            _ = try await actor.reconcileDiscoveredFeed(
                podcastID: podcastID, candidateURL: newURL, initialPage: page,
                userStateContainer: userState, beforeCommit: { throw FullStorage() }
            )
            XCTFail("Expected simulated final save failure")
        } catch is FullStorage { }
        let pendingBeforeRetry = await PodcastEpisodeImportRetryQueue.shared.hasPendingImport(for: oldURL)
        XCTAssertTrue(pendingBeforeRetry)

        await PodcastEpisodeImportRetryQueue.shared.processDue(
            modelContainer: container, force: true, userStateContainer: userState
        )

        let reopened = ModelContext(container)
        let podcasts = try reopened.fetch(FetchDescriptor<Podcast>())
        XCTAssertEqual(podcasts.count, 1)
        XCTAssertEqual(podcasts.first?.persistentModelID, podcastID)
        XCTAssertEqual(podcasts.first?.feed, newURL)
        let episodes = try reopened.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 2, "Retry must fetch the candidate instead of accepting the valid obsolete feed")
        XCTAssertEqual(episodes.first { $0.guid == "catalogue-recovery-0-0" }?.persistentModelID, trailerID)
        let pendingAfterRetry = await PodcastEpisodeImportRetryQueue.shared.hasPendingImport(for: oldURL)
        XCTAssertFalse(pendingAfterRetry)
        await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: oldURL)
        await PodcastEpisodeImportRetryQueue.shared.remove(feedURL: newURL)
    }

    func testMissingEpisodeRestoresPortablePlayedAndArchiveStateBeforeNewEpisodeProcessing() async throws {
        let oldURL = endpoint("restore-old")
        let newURL = endpoint("restore-new")
        let (container, podcastID, _) = try library(feed: oldURL)
        let settingsContext = ModelContext(container)
        let podcast = try XCTUnwrap(settingsContext.fetch(FetchDescriptor<Podcast>()).first)
        podcast.settings?.playnextPosition = .end
        let global = PodcastSettings(defaultSettings: true)
        global.playnextPosition = .end
        global.autoDownload = false
        settingsContext.insert(global)
        try settingsContext.save()
        let state = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let now = Date()
        state.mainContext.insert(EpisodeStateSync(
            feedURL: oldURL.absoluteString, episodeID: "guid:missing",
            playPosition: 200, maxPlayPosition: 250,
            isPlayed: true, isArchived: true, completedAt: now.addingTimeInterval(-30),
            updatedAt: now.addingTimeInterval(-10)
        ))
        state.mainContext.insert(EpisodeStateSync(
            feedURL: newURL.absoluteString, episodeID: "guid:missing",
            playPosition: 321, maxPlayPosition: 400,
            isPlayed: true, isArchived: true, isSavedForLater: true, isFavorite: true,
            completedAt: now.addingTimeInterval(-20), updatedAt: now
        ))
        try state.mainContext.save()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        // A recent publication would normally enter Inbox and automatic routing.
        let page = try await seed(url: newURL, ids: ["trailer", "missing"],
                                  publicationDate: formatter.string(from: now))

        _ = try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
            podcastID: podcastID, candidateURL: newURL, initialPage: page, userStateContainer: state
        )

        let context = ModelContext(container)
        let missing = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first { $0.guid == "missing" })
        XCTAssertEqual(missing.podcast?.persistentModelID, podcastID)
        XCTAssertEqual(missing.metaData?.playPosition, 321)
        XCTAssertEqual(missing.metaData?.maxPlayposition, 400)
        XCTAssertEqual(missing.metaData?.isHistory, true)
        XCTAssertEqual(missing.metaData?.isArchived, true)
        XCTAssertEqual(missing.metaData?.isInbox, false)
        XCTAssertEqual(missing.metaData?.isSavedForLater, true)
        XCTAssertEqual(missing.metaData?.isFavorite, true)
        XCTAssertEqual(missing.metaData?.completionDate, now.addingTimeInterval(-20))
        XCTAssertEqual(try context.fetch(FetchDescriptor<PlaylistEntry>()).count, 1,
                       "Restored completed episodes must not re-enter automatic queue routing")
        XCTAssertEqual(missing.metaData?.isAvailableLocally, false)
    }
}
