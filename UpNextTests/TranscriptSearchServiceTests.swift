import Foundation
import SwiftData
import XCTest
@testable import UpNext

final class TranscriptSearchServiceTests: XCTestCase {
    func testSearchIncludesSavedPartialTranscriptWithoutDuplicatingFullTranscript() async throws {
        let fixture = try makeFixture()
        let partial = insertEpisode(title: "Partial", guid: "partial", podcast: fixture.firstPodcast, lines: [], in: fixture.context)
        partial.publishDate = Date(timeIntervalSince1970: 2_000)
        partial.liveTranscriptData = try liveData("A searchable live passage", start: 10)
        let full = insertEpisode(title: "Full", guid: "full", podcast: fixture.firstPodcast,
            lines: [TranscriptLineAndTime(text: "A searchable full passage", startTime: 20)], in: fixture.context)
        full.publishDate = Date(timeIntervalSince1970: 1_000)
        full.liveTranscriptData = try liveData("A searchable duplicate passage", start: 20)
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let passages = try await allPassages(service, query: "searchable", limit: 1)
        XCTAssertEqual(passages.map(\.startTime), [10, 20])
        XCTAssertEqual(passages.map(\.text), ["A searchable live passage", "A searchable full passage"])
    }

    func testCorruptLiveDataIsIgnored() async throws {
        let fixture = try makeFixture()
        let episode = insertEpisode(title: "Corrupt", guid: "corrupt", podcast: fixture.firstPodcast, lines: [], in: fixture.context)
        episode.liveTranscriptData = Data("not json".utf8)
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let passages = try await allPassages(service, query: "json")
        XCTAssertTrue(passages.isEmpty)
        let available = try await service.hasSearchableTranscripts(in: .library)
        XCTAssertFalse(available)
    }

    func testSearchReadsCanonicalLinesWithTextAndSpeakerMatches() async throws {
        let fixture = try makeFixture()
        let first = insertEpisode(
            title: "First episode",
            guid: "first",
            podcast: fixture.firstPodcast,
            lines: [
                TranscriptLineAndTime(speaker: "Anna", text: "The local archive is searchable.", startTime: 12, endTime: 18),
                TranscriptLineAndTime(speaker: "Localhost", text: "Spoken words.", startTime: 30)
            ],
            in: fixture.context
        )
        _ = insertEpisode(
            title: "Second episode",
            guid: "second",
            podcast: fixture.secondPodcast,
            lines: [TranscriptLineAndTime(text: "A different subject.", startTime: 4, endTime: 8)],
            in: fixture.context
        )
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let passages = try await allPassages(service, query: "local")

        XCTAssertEqual(passages.map(\.startTime), [12, 30])
        XCTAssertEqual(passages.first?.episode.key, first.stableEpisodeIdentity.key)
        XCTAssertEqual(passages.first?.endTime, 18)
        XCTAssertEqual(passages.first?.snippet.highlights.isEmpty, false)
        XCTAssertEqual(passages.last?.speaker, "Localhost")
        XCTAssertEqual(passages.last?.snippet.highlights.isEmpty, true)
    }

    func testEqualTimePassagesPageWithoutLossOrDuplicates() async throws {
        let fixture = try makeFixture()
        var expected = Set<String>()
        for index in 0..<3 {
            let lines = (0..<7).map { TranscriptLineAndTime(text: "tie \($0)", startTime: $0 < 5 ? 0 : 1) }
            let episode = insertEpisode(title: "Tie \(index)", guid: "tie-\(index)", podcast: fixture.firstPodcast, lines: lines, in: fixture.context)
            // Two episodes share a date and one has none.
            episode.publishDate = index < 2 ? Date(timeIntervalSince1970: 1_000) : nil
            expected.formUnion(lines.map(\.id.uuidString))
        }
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let paged = try await allPassages(service, query: "tie", limit: 2)
        let whole = try await allPassages(service, query: "tie", limit: 100)

        XCTAssertEqual(paged.count, expected.count)
        XCTAssertEqual(Set(paged.map(\.id)), expected)
        XCTAssertEqual(paged.map(\.id), whole.map(\.id))
    }

    func testLibraryScopeFiltersBySubscription() async throws {
        let fixture = try makeFixture()
        fixture.secondPodcast.metaData?.isSubscribed = false
        _ = insertEpisode(title: "Subscribed", guid: "subscribed", podcast: fixture.firstPodcast,
            lines: [TranscriptLineAndTime(text: "filter phrase", startTime: 1)], in: fixture.context)
        _ = insertEpisode(title: "Unsubscribed", guid: "unsubscribed", podcast: fixture.secondPodcast,
            lines: [TranscriptLineAndTime(text: "filter phrase", startTime: 2)], in: fixture.context)
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let subscribed = try await allPassages(service, query: "filter", libraryScope: .subscribed)
        let unsubscribed = try await allPassages(service, query: "filter", libraryScope: .unsubscribed)
        let all = try await allPassages(service, query: "filter", libraryScope: .all)

        XCTAssertEqual(subscribed.map(\.startTime), [1])
        XCTAssertEqual(unsubscribed.map(\.startTime), [2])
        XCTAssertEqual(all.count, 2)
    }

    func testPodcastAndEpisodeScopesUseCanonicalRelationships() async throws {
        let fixture = try makeFixture()
        let episode = insertEpisode(
            title: "Scoped episode",
            guid: "scoped",
            podcast: fixture.firstPodcast,
            lines: [
                TranscriptLineAndTime(text: "scope phrase", startTime: 20),
                TranscriptLineAndTime(text: "another phrase", startTime: 40)
            ],
            in: fixture.context
        )
        _ = insertEpisode(
            title: "Other podcast episode",
            guid: "other",
            podcast: fixture.secondPodcast,
            lines: [TranscriptLineAndTime(text: "scope phrase", startTime: 2)],
            in: fixture.context
        )
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let podcastPassages = try await allPassages(
            service, query: "scope", scope: .podcast(fixture.firstPodcast.stablePodcastIdentityKey)
        )
        let episodePassages = try await allPassages(
            service, query: "phrase", scope: .episode(episode.stableEpisodeIdentity.key)
        )

        XCTAssertEqual(podcastPassages.map(\.episode.key), [episode.stableEpisodeIdentity.key])
        XCTAssertEqual(episodePassages.map(\.startTime), [20, 40])
    }

    func testReplacementIsImmediatelyVisibleWithoutIndexLifecycle() async throws {
        let fixture = try makeFixture()
        let episode = insertEpisode(
            title: "Replacement",
            guid: "replacement",
            podcast: fixture.firstPodcast,
            lines: [TranscriptLineAndTime(text: "old text", startTime: 1)],
            in: fixture.context
        )
        try fixture.context.save()

        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let scope = TranscriptSearchScope.episode(episode.stableEpisodeIdentity.key)
        let oldPassages = try await allPassages(service, query: "old", scope: scope)
        XCTAssertEqual(oldPassages.count, 1)

        let oldLine = try XCTUnwrap(episode.transcriptLines?.first)
        fixture.context.delete(oldLine)
        let replacement = TranscriptLineAndTime(text: "new text", startTime: 3)
        replacement.episode = episode
        fixture.context.insert(replacement)
        try fixture.context.save()

        let newPassages = try await allPassages(service, query: "new", scope: scope)
        XCTAssertEqual(newPassages.map(\.startTime), [3])
    }

    func testCancelledSearchThrows() async throws {
        let fixture = try makeFixture()
        let service = TranscriptSearchActor(modelContainer: fixture.container)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.page(TranscriptPageRequest(query: "anything", scope: .library))
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled search must not return a page")
        } catch is CancellationError {}
    }

    private func allPassages(
        _ service: TranscriptSearchActor,
        query: String,
        scope: TranscriptSearchScope = .library,
        libraryScope: LibrarySearchScope = .all,
        limit: Int = 50
    ) async throws -> [TranscriptSearchPassage] {
        var passages: [TranscriptSearchPassage] = []
        var cursor: TranscriptSearchCursor?
        repeat {
            let page = try await service.page(TranscriptPageRequest(
                query: query, scope: scope, libraryScope: libraryScope, cursor: cursor, limit: limit
            ))
            XCTAssertLessThanOrEqual(page.passages.count, limit)
            passages += page.passages
            cursor = page.next
        } while cursor != nil
        return passages
    }

    private func liveData(_ text: String, start: TimeInterval) throws -> Data {
        var state = LiveTranscriptState(mediaFingerprint: "media")
        state.append(cues: [.init(id: UUID(), text: text, start: start, end: start + 2, spans: [])],
                     coverage: .init(start: start - 1, end: start + 4))
        return try JSONEncoder().encode(state)
    }

    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let firstPodcast: Podcast
        let secondPodcast: Podcast
    }

    private func makeFixture() throws -> Fixture {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(
            for: Podcast.self,
            PodcastMetaData.self,
            Episode.self,
            EpisodeMetaData.self,
            TranscriptLineAndTime.self,
            Playlist.self,
            PlaylistEntry.self,
            Marker.self,
            Bookmark.self,
            RateSegment.self,
            PlaySession.self,
            ListeningStat.self,
            PlaySessionSummary.self,
            TranscriptionRecord.self,
            configurations: configuration
        )
        let context = ModelContext(container)
        let firstPodcast = Podcast(feed: URL(string: "https://example.com/first.xml")!)
        firstPodcast.title = "First podcast"
        let secondPodcast = Podcast(feed: URL(string: "https://example.com/second.xml")!)
        secondPodcast.title = "Second podcast"
        context.insert(firstPodcast)
        context.insert(secondPodcast)
        return Fixture(
            container: container,
            context: context,
            firstPodcast: firstPodcast,
            secondPodcast: secondPodcast
        )
    }

    @discardableResult
    private func insertEpisode(
        title: String,
        guid: String,
        podcast: Podcast,
        lines: [TranscriptLineAndTime],
        in context: ModelContext
    ) -> Episode {
        let episode = Episode(
            guid: guid,
            title: title,
            url: URL(string: "https://example.com/\(guid).mp3")!,
            podcast: podcast
        )
        context.insert(episode)
        for line in lines {
            line.episode = episode
            context.insert(line)
        }
        return episode
    }
}
