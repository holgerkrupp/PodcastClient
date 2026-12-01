import SwiftData
import XCTest
@testable import UpNext

@MainActor
final class StoreSplitListeningAnalyticsTests: XCTestCase {
    /// Device attribution has to survive in the session rows, because the
    /// per-device breakdown is derived from them now rather than from per-device
    /// rollups. A retried publish must not add a second copy.
    func testSessionsRetainDeviceAttributionAndRetryDoesNotDuplicate() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let writer = StoreSplitListeningHistorySyncWriter(modelContainer: userState)
        let feed = "https://example.com/feed.xml"
        let first = historySnapshot(
            id: "phone-session",
            feed: feed,
            deviceID: "phone",
            deviceName: "iPhone",
            start: Date(timeIntervalSince1970: 1_000),
            duration: 60
        )
        let second = historySnapshot(
            id: "mac-session",
            feed: feed,
            deviceID: "mac",
            deviceName: "Mac",
            start: Date(timeIntervalSince1970: 2_000),
            duration: 120
        )

        try await writer.upsert(first)
        try await writer.upsert(second)
        try await writer.upsert(first)

        let rows = try ModelContext(userState)
            .fetch(FetchDescriptor<ListeningHistorySync>())
        XCTAssertEqual(Set(rows.map(\.sourceDeviceID)), ["phone", "mac"])
        XCTAssertEqual(
            ListeningHistoryAggregation.globalStatistics(from: rows).totalSeconds,
            180,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ListeningHistoryAggregation.globalStatistics(
                from: rows,
                sourceDeviceID: "mac"
            ).totalSeconds,
            120,
            accuracy: 0.001
        )
    }

    /// The synced store keeps one row per session, whatever calendar boundaries
    /// the session crosses. Splitting it into calendar buckets is a reader's job
    /// and happens locally, which is why a session spanning midnight is still one
    /// record and still one total.
    func testSessionCrossingMidnightStaysOneRecord() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let writer = StoreSplitListeningHistorySyncWriter(modelContainer: userState)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 1,
            day: 15,
            hour: 23
        )))

        try await writer.upsert(historySnapshot(
            id: "cross-midnight",
            feed: "https://example.com/feed.xml",
            deviceID: "phone",
            deviceName: "iPhone",
            start: start,
            duration: 7_200
        ))

        let rows = try ModelContext(userState)
            .fetch(FetchDescriptor<ListeningHistorySync>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].listenedSeconds, 7_200, accuracy: 0.001)
    }

    func testCrossDeviceHistoryProjectsOnceAndRebuildsStatistics() async throws {
        let runtime = try ModelContainerManager.makeLegacyContainer(
            isStoredInMemoryOnly: true
        )
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let context = runtime.mainContext
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        let episode = Episode(
            guid: "episode",
            title: "Episode",
            publishDate: Date(timeIntervalSince1970: 100),
            url: URL(string: "https://example.com/episode.mp3")!,
            podcast: podcast,
            duration: 3_600,
            author: "Author",
            source: .feedDownload
        )
        context.insert(podcast)
        context.insert(episode)
        try context.save()

        let writer = StoreSplitListeningHistorySyncWriter(modelContainer: userState)
        try await writer.upsert(historySnapshot(
            id: "phone",
            feed: podcast.feed!.absoluteString,
            deviceID: "phone",
            deviceName: "iPhone",
            start: Date(timeIntervalSince1970: 1_000),
            duration: 60
        ))
        try await writer.upsert(historySnapshot(
            id: "mac",
            feed: podcast.feed!.absoluteString,
            deviceID: "mac",
            deviceName: "Mac",
            start: Date(timeIntervalSince1970: 2_000),
            duration: 120
        ))

        _ = await StoreSplitUserStateImporter.apply(
            legacyContainer: runtime,
            userStateContainer: userState,
            projectListeningHistoryToLegacy: true
        )
        await PlaySessionTrackerActor(modelContainer: runtime).rebuildListeningStats()

        let projected = ModelContext(runtime)
        let sessions = try projected.fetch(FetchDescriptor<PlaySession>())
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(Set(sessions.compactMap(\.sourceDeviceName)), ["iPhone", "Mac"])
        let stats = try projected.fetch(FetchDescriptor<ListeningStat>())
        XCTAssertEqual(
            stats.reduce(0) { $0 + ($1.totalSeconds ?? 0) },
            180,
            accuracy: 0.001
        )
    }

    /// A migrated row is already inside the frozen baseline, so it must stay
    /// excluded from the live total no matter what a later upsert does to it.
    func testMigratedHistoryStaysOutOfTheLiveTotal() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let context = userState.mainContext
        let migrated = ListeningHistorySync(
            id: "migrated",
            feedURL: "https://example.com/feed.xml",
            episodeID: "guid:episode",
            sourceDeviceID: "phone",
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_060),
            listenedSeconds: 60,
            isLegacyMigrated: true
        )
        context.insert(migrated)
        try context.save()

        let writer = StoreSplitListeningHistorySyncWriter(modelContainer: userState)
        try await writer.upsert(historySnapshot(
            id: "new",
            feed: migrated.feedURL,
            deviceID: "phone",
            deviceName: "iPhone",
            start: Date(timeIntervalSince1970: 2_000),
            duration: 120
        ))

        let rows = try ModelContext(userState)
            .fetch(FetchDescriptor<ListeningHistorySync>())
        XCTAssertEqual(rows.count, 2)
        let live = rows.filter { $0.isLegacyMigrated == false }
        XCTAssertEqual(
            ListeningHistoryAggregation.globalStatistics(from: live).totalSeconds,
            120,
            accuracy: 0.001
        )
        XCTAssertTrue(
            rows.contains { $0.isLegacyMigrated },
            "the migrated row must survive for per-episode display; it is only excluded from totals"
        )
    }

    func testLegacyMigrationBackfillsLocalRawAnalyticsAndMarksHistory() async throws {
        let legacy = try ModelContainerManager.makeLegacyContainer(
            isStoredInMemoryOnly: true
        )
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let cache = try ModelContainerManager.makeCacheContainer(
            isStoredInMemoryOnly: true
        )
        let context = legacy.mainContext
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        let episode = Episode(
            guid: "legacy-episode",
            title: "Legacy episode",
            publishDate: Date(timeIntervalSince1970: 100),
            url: URL(string: "https://example.com/legacy.mp3")!,
            podcast: podcast,
            duration: 600,
            author: "Author",
            source: .feedDownload
        )
        let start = Date(timeIntervalSince1970: 1_000)
        let end = start.addingTimeInterval(180)
        let session = PlaySession(
            id: UUID(),
            episode: episode,
            sourceDeviceID: "legacy-phone",
            sourceDeviceName: "Old iPhone",
            startTime: start,
            endTime: end,
            startPosition: 0,
            endPosition: 180,
            segments: [RateSegment(
                rate: 1.5,
                startTime: start,
                startPosition: 0,
                endTime: end,
                endPosition: 180
            )],
            endedCleanly: true
        )
        context.insert(podcast)
        context.insert(episode)
        context.insert(session)
        try context.save()

        _ = await StoreSplitMigrationService.migrate(
            legacyContainer: legacy,
            userStateContainer: userState,
            cacheContainer: cache,
            includeAIContent: false
        )

        let user = ModelContext(userState)
        let histories = try user.fetch(FetchDescriptor<ListeningHistorySync>())
        XCTAssertEqual(histories.count, 1)
        XCTAssertTrue(histories[0].isLegacyMigrated)
        let local = ModelContext(cache)
        XCTAssertEqual(try local.fetchCount(FetchDescriptor<CachedPlaySession>()), 1)
        XCTAssertEqual(try local.fetchCount(FetchDescriptor<CachedRateSegment>()), 1)
        XCTAssertEqual(
            try local.fetch(FetchDescriptor<CachedHourlyListeningStat>())
                .reduce(0) { $0 + $1.totalSeconds },
            180,
            accuracy: 0.001
        )
    }

    func testRecoveryBackfillsMissingCanonicalHistoryIdempotently() throws {
        let legacy = try ModelContainerManager.makeLegacyContainer(
            isStoredInMemoryOnly: true
        )
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let context = legacy.mainContext
        let podcast = Podcast(feed: URL(string: "https://example.com/recovery.xml")!)
        let episode = Episode(
            guid: "recovery-episode",
            title: "Recovered episode",
            publishDate: Date(timeIntervalSince1970: 100),
            url: URL(string: "https://example.com/recovery.mp3")!,
            podcast: podcast,
            duration: 600,
            author: "Author",
            source: .feedDownload
        )
        let start = Date(timeIntervalSince1970: 1_000)
        context.insert(podcast)
        context.insert(episode)
        context.insert(PlaySession(
            id: UUID(),
            episode: episode,
            sourceDeviceID: "old-phone",
            sourceDeviceName: "Old iPhone",
            startTime: start,
            endTime: start.addingTimeInterval(180),
            startPosition: 0,
            endPosition: 180,
            endedCleanly: true
        ))
        try context.save()

        let first = try StoreSplitMigrationService.recoverListeningHistory(
            libraryContainer: legacy,
            userStateContainer: userState,
            shouldContinue: { true }
        )
        XCTAssertEqual(first.inserted, 1)
        XCTAssertEqual(first.changedCount, 1)

        let second = try StoreSplitMigrationService.recoverListeningHistory(
            libraryContainer: legacy,
            userStateContainer: userState,
            shouldContinue: { true }
        )
        XCTAssertEqual(second.changedCount, 0)

        let rows = try ModelContext(userState).fetch(FetchDescriptor<ListeningHistorySync>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.sourceDeviceID, "old-phone")
        XCTAssertTrue(rows.first?.isLegacyMigrated == true)
    }

    private func historySnapshot(
        id: String,
        feed: String,
        deviceID: String,
        deviceName: String,
        start: Date,
        duration: TimeInterval
    ) -> StoreSplitListeningHistorySnapshot {
        StoreSplitListeningHistorySnapshot(
            id: id,
            identity: EpisodeStableIdentity(
                feedURL: feed,
                episodeID: "guid:episode"
            ),
            podcastName: "Podcast",
            episodeTitle: "Episode",
            sourceDeviceID: deviceID,
            sourceDeviceName: deviceName,
            deviceModel: deviceName,
            startedAt: start,
            endedAt: start.addingTimeInterval(duration),
            startPosition: 0,
            endPosition: duration,
            listenedSeconds: duration,
            silenceGapTimeSavedSeconds: 0,
            playbackRateTimeSavedSeconds: 0,
            endedCleanly: true
        )
    }
}
