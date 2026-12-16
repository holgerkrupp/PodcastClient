import SwiftData
import SQLite3
import XCTest
@testable import UpNext

/// Disk-backed coverage of the background copy of user data into UserState, with
/// the library in its real role: a writable local store, not a frozen source.
@MainActor
final class StoreCutoverTests: XCTestCase {
    private var directory: URL!
    private var promotionDefaultsSuiteNames: [String] = []
    private let feedURL = URL(string: "https://example.com/feed.xml")!

    private var libraryURL: URL { directory.appendingPathComponent("SharedDatabase.sqlite") }
    private var appGroupDefaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreCutoverTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        appGroupDefaults.removeObject(forKey: StoreCutoverState.deferredCompleteKey)
    }

    override func tearDownWithError() throws {
        appGroupDefaults.removeObject(forKey: StoreCutoverState.deferredCompleteKey)
        for suiteName in promotionDefaultsSuiteNames {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        promotionDefaultsSuiteNames.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    func testCopyMovesUserDataAndLeavesTheLibraryInPlace() async throws {
        let stores = try makeStores(episodeCount: 5)
        let outcome = await runCopy(stores)
        XCTAssertEqual(outcome, .committed)
        let userState = ModelContext(stores.userState)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<SubscriptionSync>()), 1)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<EpisodeStateSync>()), 5)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<BookmarkSync>()), 1)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<ListeningHistorySync>()), 1)
        XCTAssertEqual(try customEntries(stores.userState).count, 2)
        // #542: Up Next reaches UserState only through UpNextMembershipSeed.
        XCTAssertEqual(try upNextEntries(stores.userState).count, 0)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<QueueEntrySync>()), 0)
        XCTAssertEqual(try ModelContext(stores.library).fetchCount(FetchDescriptor<Episode>()), 5)
    }

    func testInterruptedCopyResumesWithoutDuplicates() async throws {
        let stores = try makeStores(episodeCount: 30)
        let gate = CutoverGate(4)
        let interrupted = await StoreCutoverCoordinator.runDeferred(
            legacyContainer: stores.library,
            userStateContainer: stores.userState,
            cacheContainer: stores.cache,
            shouldContinue: { gate.tick() },
            idle: {}
        )
        XCTAssertEqual(interrupted, .interrupted)
        let finished = await runCopy(stores)
        XCTAssertEqual(finished, .committed)
        XCTAssertEqual(try ModelContext(stores.userState).fetchCount(FetchDescriptor<EpisodeStateSync>()), 30)
    }

    func testEditsDuringTheCopyAreNotLost() async throws {
        let stores = try makeStores(episodeCount: 3)
        let gate = CutoverGate(2)
        _ = await StoreCutoverCoordinator.runDeferred(
            legacyContainer: stores.library,
            userStateContainer: stores.userState,
            cacheContainer: stores.cache,
            shouldContinue: { gate.tick() },
            idle: {}
        )
        let context = ModelContext(stores.library)
        let added = Podcast(feed: URL(string: "https://example.com/added.xml")!)
        added.metaData?.isSubscribed = true
        added.metaData?.subscriptionDate = Date(timeIntervalSince1970: 2_000)
        context.insert(added)
        try context.save()
        let finished = await runCopy(stores)
        XCTAssertEqual(finished, .committed)
        XCTAssertEqual(try ModelContext(stores.library).fetchCount(FetchDescriptor<Podcast>()), 2)
    }

    func testNewerTombstoneInUserStateSurvivesTheCopy() async throws {
        let stores = try makeStores(episodeCount: 3)
        let entry = try XCTUnwrap(ModelContext(stores.library).fetch(FetchDescriptor<PlaylistEntry>())
            .first { $0.order == 0 })
        let identity = try XCTUnwrap(entry.episode?.stableEpisodeIdentity)
        let context = ModelContext(stores.userState)
        let tombstone = PlaylistEntrySync(
            playlistID: customPlaylistSyncID,
            feedURL: identity.feedURL,
            episodeID: identity.episodeID,
            sortIndex: 0,
            addedAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 9_000_000_000)
        )
        tombstone.isDeleted = true
        tombstone.deletedAt = Date(timeIntervalSince1970: 9_000_000_000)
        context.insert(tombstone)
        try context.save()

        let outcome = await runCopy(stores)
        XCTAssertEqual(outcome, .committed)
        let rows = try customEntries(stores.userState)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.episodeID == identity.episodeID }?.isDeleted, true)
    }

    func testDuplicateYearSummariesCountOnce() async throws {
        let stores = try makeStores(episodeCount: 1)
        let context = ModelContext(stores.library)
        // The same year and feed three times, as a CloudKit re-attach leaves it.
        for seconds in [3_600.0, 3_600.0, 1_800.0] {
            context.insert(PlaySessionSummary(
                id: UUID(),
                periodKind: PlaySessionSummaryPeriod.year.rawValue,
                periodStart: Date(timeIntervalSince1970: 0),
                podcastFeed: feedURL,
                podcastName: "Example",
                totalSeconds: seconds
            ))
        }
        try context.save()
        let outcome = await runCopy(stores)
        XCTAssertEqual(outcome, .committed)
        let baselines = try ModelContext(stores.userState).fetch(FetchDescriptor<ListeningBaselineSync>())
        XCTAssertEqual(baselines.map(\.totalSeconds), [3_600])
    }

    func testFinishedEpisodesAreNotCarriedIntoPlaylists() async throws {
        let stores = try makeStores(episodeCount: 2)
        let context = ModelContext(stores.library)
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first { $0.guid == "episode-0" })
        episode.metaData?.isHistory = true
        episode.metaData?.completionDate = Date(timeIntervalSince1970: 50_000)
        try context.save()
        let outcome = await runCopy(stores)
        XCTAssertEqual(outcome, .committed)
        let active = try customEntries(stores.userState)
            .filter { $0.isDeleted == false }
        XCTAssertEqual(active.count, 1)
    }

    func testStaleActiveSubscriptionCreatesNoPodcastAfterTheLibrarySwitch() async throws {
        let stores = try makeStores(episodeCount: 1)
        StoreCutoverState.beginLocalLibrary()
        let cutoff = try XCTUnwrap(StoreCutoverState.localLibraryStartedAt)
        let context = ModelContext(stores.userState)
        context.insert(SubscriptionSync(
            feedURL: "https://example.com/stale.xml",
            isSubscribed: true,
            subscribedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_000)
        ))
        context.insert(SubscriptionSync(
            feedURL: "https://example.com/new-elsewhere.xml",
            isSubscribed: true,
            subscribedAt: cutoff.addingTimeInterval(60),
            updatedAt: cutoff.addingTimeInterval(60)
        ))
        try context.save()
        _ = await StoreSplitUserStateImporter.apply(
            legacyContainer: stores.library,
            userStateContainer: stores.userState,
            cacheContainer: stores.cache,
            authoritativePlaylists: false,
            projectListeningHistoryToLegacy: false,
            episodeStateProjectionRecencyCutoff: nil,
            isInitialRuntimeHydration: true
        )
        let feeds = try ModelContext(stores.library).fetch(FetchDescriptor<Podcast>())
            .compactMap { $0.feed?.absoluteString }
        XCTAssertFalse(feeds.contains { $0.contains("stale") })
        XCTAssertTrue(feeds.contains { $0.contains("new-elsewhere") })
        XCTAssertEqual(
            try ModelContext(stores.userState).fetch(FetchDescriptor<SubscriptionSync>()).filter(\.isSubscribed).count,
            2,
            "The synced rows are left as they are"
        )
    }

    func testCleanupTombstonesOnlyOldRowsMissingFromTheLibrary() async throws {
        let stores = try makeStores(episodeCount: 1)
        let copied = await runCopy(stores)
        XCTAssertEqual(copied, .committed)
        let cutoff = Date(timeIntervalSince1970: 5_000)
        let context = ModelContext(stores.userState)
        context.insert(SubscriptionSync(
            feedURL: "https://example.com/stale.xml",
            isSubscribed: true,
            subscribedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_000)
        ))
        context.insert(SubscriptionSync(
            feedURL: "https://example.com/new-elsewhere.xml",
            isSubscribed: true,
            subscribedAt: cutoff.addingTimeInterval(60),
            updatedAt: cutoff.addingTimeInterval(60)
        ))
        try context.save()

        let changed = try StoreSplitMigrationService.tombstoneSubscriptionsMissingFromLibrary(
            libraryContainer: stores.library,
            userStateContainer: stores.userState,
            olderThan: cutoff
        )
        XCTAssertEqual(changed, 1)
        let rows = try ModelContext(stores.userState).fetch(FetchDescriptor<SubscriptionSync>())
        XCTAssertEqual(rows.first { $0.feedURL.contains("stale") }?.isSubscribed, false)
        XCTAssertEqual(rows.first { $0.feedURL.contains("new-elsewhere") }?.isSubscribed, true)
        XCTAssertEqual(rows.first { $0.feedURL.contains("feed.xml") }?.isSubscribed, true, "A real subscription stays")

        let again = try StoreSplitMigrationService.tombstoneSubscriptionsMissingFromLibrary(
            libraryContainer: stores.library,
            userStateContainer: stores.userState,
            olderThan: cutoff
        )
        XCTAssertEqual(again, 0)
    }

    /// #394: an upgraded device whose PodcastCache.sqlite no longer opens runs
    /// the copy against empty in-memory checkpoints. Restarting from zero after
    /// a run that already published must not duplicate history, baselines or
    /// queue rows, or tombstone anything.
    func testCopyRestartedWithTemporaryCheckpointsDuplicatesAndTombstonesNothing() async throws {
        let stores = try makeStores(episodeCount: 30)
        let summaryContext = ModelContext(stores.library)
        summaryContext.insert(PlaySessionSummary(
            id: UUID(),
            periodKind: PlaySessionSummaryPeriod.year.rawValue,
            periodStart: Date(timeIntervalSince1970: 0),
            podcastFeed: feedURL,
            podcastName: "Example",
            totalSeconds: 3_600
        ))
        try summaryContext.save()
        // Part of the copy ran against the real cache before it became unreadable…
        let gate = CutoverGate(6)
        _ = await StoreCutoverCoordinator.runDeferred(
            legacyContainer: stores.library,
            userStateContainer: stores.userState,
            cacheContainer: stores.cache,
            shouldContinue: { gate.tick() },
            idle: {}
        )
        // …and also a full run, so every phase has published once.
        let fullRun = await runCopy(stores)
        XCTAssertEqual(fullRun, .committed)
        appGroupDefaults.removeObject(forKey: StoreCutoverState.deferredCompleteKey)

        let temporary = try ModelContainerManager.makeCacheContainer(isStoredInMemoryOnly: true)
        let outcome = await StoreCutoverCoordinator.runDeferred(
            legacyContainer: stores.library,
            userStateContainer: stores.userState,
            cacheContainer: temporary,
            shouldContinue: { true },
            idle: {}
        )
        XCTAssertEqual(outcome, .committed)

        let userState = ModelContext(stores.userState)
        let subscriptions = try userState.fetch(FetchDescriptor<SubscriptionSync>())
        XCTAssertEqual(subscriptions.count, 1)
        XCTAssertEqual(subscriptions.first?.isSubscribed, true)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<EpisodeStateSync>()), 30)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<BookmarkSync>()), 1)
        XCTAssertEqual(try userState.fetchCount(FetchDescriptor<ListeningHistorySync>()), 1)
        let entries = try customEntries(stores.userState)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.allSatisfy { $0.isDeleted == false })
        XCTAssertEqual(try upNextEntries(stores.userState).count, 0)
        XCTAssertEqual(
            try userState.fetch(FetchDescriptor<ListeningBaselineSync>()).map(\.totalSeconds),
            [3_600]
        )
        XCTAssertEqual(try ModelContext(stores.library).fetchCount(FetchDescriptor<Episode>()), 30)
    }

    func testStaleSubscriptionCleanupSkipsACopyFinishedWithTemporaryCheckpoints() async throws {
        let defaults = appGroupDefaults
        let startedKey = "storeSplit.localLibraryMigrationStarted.v1"
        let startedAtKey = "storeSplit.localLibraryStartedAt.v1"
        let saved = [startedKey, startedAtKey].map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip([startedKey, startedAtKey], saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            defaults.removeObject(forKey: StoreCutoverState.completedWithTemporaryCheckpointsKey)
            defaults.removeObject(forKey: StoreCutoverState.staleSubscriptionCleanupKey)
        }
        let stores = try makeStores(episodeCount: 1)
        let copied = await runCopy(stores)
        XCTAssertEqual(copied, .committed)
        defaults.set(true, forKey: startedKey)
        defaults.set(Date(timeIntervalSince1970: 5_000), forKey: startedAtKey)
        defaults.removeObject(forKey: StoreCutoverState.staleSubscriptionCleanupKey)
        let context = ModelContext(stores.userState)
        context.insert(SubscriptionSync(
            feedURL: "https://example.com/stale.xml",
            isSubscribed: true,
            subscribedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_000)
        ))
        try context.save()
        func staleIsSubscribed() throws -> Bool? {
            try ModelContext(stores.userState).fetch(FetchDescriptor<SubscriptionSync>())
                .first { $0.feedURL.contains("stale") }?.isSubscribed
        }

        StoreCutoverState.recordCopyCompletedWithTemporaryCheckpoints()
        StoreCutoverState.cleanUpStaleSubscriptionsIfNeeded(library: stores.library, userState: stores.userState)
        XCTAssertEqual(try staleIsSubscribed(), true, "no tombstone after a temporary-checkpoint copy")

        // Control: an ordinary completed copy does run the cleanup.
        defaults.removeObject(forKey: StoreCutoverState.completedWithTemporaryCheckpointsKey)
        StoreCutoverState.cleanUpStaleSubscriptionsIfNeeded(library: stores.library, userState: stores.userState)
        XCTAssertEqual(try staleIsSubscribed(), false)
    }

    func testCleanupDoesNothingWhenTheLibraryIsEmpty() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(userState)
        context.insert(SubscriptionSync(
            feedURL: "https://example.com/real.xml",
            isSubscribed: true,
            subscribedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_000)
        ))
        try context.save()
        let changed = try StoreSplitMigrationService.tombstoneSubscriptionsMissingFromLibrary(
            libraryContainer: library,
            userStateContainer: userState,
            olderThan: .now
        )
        XCTAssertEqual(changed, 0)
    }

    func testInflatedBaselineFromAnOlderTierIsCorrected() throws {
        let stores = try makeStores(episodeCount: 1)
        let library = ModelContext(stores.library)
        library.insert(PlaySessionSummary(
            id: UUID(),
            periodKind: PlaySessionSummaryPeriod.year.rawValue,
            periodStart: Date(timeIntervalSince1970: 0),
            podcastFeed: feedURL,
            totalSeconds: 3_600
        ))
        try library.save()
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        let userState = ModelContext(stores.userState)
        userState.insert(ListeningBaselineSync(feedURL: feedKey, totalSeconds: 9_000, capturedByDeviceID: ListeningDeviceIdentity.current().id))
        userState.insert(ListeningBaselineSync(feedURL: "https://example.com/old-tier.xml", totalSeconds: 9_000))
        try userState.save()

        _ = try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: stores.library,
            userStateContainer: stores.userState
        )
        let rows = try ModelContext(stores.userState).fetch(FetchDescriptor<ListeningBaselineSync>())
        XCTAssertEqual(rows.reduce(0) { $0 + $1.totalSeconds }, 3_600)
    }

    func testRebuildRestoresMissedPlaybackWritesAsLiveAndKeepsNewerAccountState() throws {
        let stores = try makeStores(episodeCount: 3)
        let cutoff = Date(timeIntervalSince1970: 5_000)
        let library = ModelContext(stores.library)
        let episodes = try library.fetch(FetchDescriptor<Episode>(sortBy: [SortDescriptor(\.guid)]))
        episodes[0].metaData?.stateUpdatedAt = cutoff.addingTimeInterval(100)
        episodes[1].metaData?.stateUpdatedAt = cutoff.addingTimeInterval(100)
        episodes[2].metaData?.stateUpdatedAt = cutoff.addingTimeInterval(-100)
        let session = PlaySession(
            id: UUID(),
            episode: episodes[0],
            startTime: cutoff.addingTimeInterval(10),
            endTime: cutoff.addingTimeInterval(70),
            startPosition: 0,
            endPosition: 60
        )
        library.insert(session)
        let old = PlaySession(
            id: UUID(),
            episode: episodes[0],
            startTime: cutoff.addingTimeInterval(-500),
            endTime: cutoff.addingTimeInterval(-400),
            startPosition: 0,
            endPosition: 60
        )
        library.insert(old)
        try library.save()

        let newerKey = episodes[1].stableEpisodeIdentity
        let userState = ModelContext(stores.userState)
        let newer = EpisodeStateSync(
            feedURL: newerKey.feedURL,
            episodeID: newerKey.episodeID,
            playPosition: 99,
            updatedAt: cutoff.addingTimeInterval(1_000)
        )
        userState.insert(newer)
        try userState.save()

        for _ in 0..<2 {
            XCTAssertTrue(try StoreSplitMigrationService.rebuildUnqueuedPlaybackWrites(
                libraryContainer: stores.library,
                userStateContainer: stores.userState,
                since: cutoff,
                shouldContinue: { true }
            ))
        }

        let account = ModelContext(stores.userState)
        let states = try account.fetch(FetchDescriptor<EpisodeStateSync>())
        XCTAssertEqual(states.count, 2, "the older change belongs to the copy, and repeats add nothing")
        XCTAssertEqual(states.first { $0.id == newerKey.key }?.playPosition, 99)
        let history = try account.fetch(FetchDescriptor<ListeningHistorySync>())
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?.isLegacyMigrated, false)
    }

    func testRebuildStoppedPartWayReportsUnfinished() throws {
        let stores = try makeStores(episodeCount: 1)
        let library = ModelContext(stores.library)
        try library.fetch(FetchDescriptor<Episode>()).first?.metaData?.stateUpdatedAt = .now
        try library.save()
        XCTAssertFalse(try StoreSplitMigrationService.rebuildUnqueuedPlaybackWrites(
            libraryContainer: stores.library,
            userStateContainer: stores.userState,
            since: .distantPast,
            shouldContinue: { false }
        ))
    }

    func testDuplicateBaselineRowsCountOnceAndDoNotInflateTheRepairedTotal() throws {
        let stores = try makeStores(episodeCount: 1)
        let library = ModelContext(stores.library)
        library.insert(PlaySessionSummary(
            id: UUID(),
            periodKind: PlaySessionSummaryPeriod.month.rawValue,
            periodStart: Date(timeIntervalSince1970: 0),
            podcastFeed: feedURL,
            totalSeconds: 3_600
        ))
        try library.save()
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        let userState = ModelContext(stores.userState)
        for _ in 0..<3 {
            userState.insert(ListeningBaselineSync(feedURL: feedKey, totalSeconds: 9_000))
        }
        try userState.save()

        _ = try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: stores.library,
            userStateContainer: stores.userState
        )
        let rows = try ModelContext(stores.userState).fetch(FetchDescriptor<ListeningBaselineSync>())
        XCTAssertEqual(rows.count, 3, "synced rows are not deleted")
        XCTAssertEqual(ListeningBaselineSync.oncePerFeed(rows).reduce(0) { $0 + $1.totalSeconds }, 3_600)
        XCTAssertEqual(try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: stores.library,
            userStateContainer: stores.userState
        ), 0, "a repaired baseline stays settled")
    }

    func testAutomaticRepairLeavesAnotherDevicesRowsAndAnExplicitRebuildCorrectsThem() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let account = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feed = URL(string: "https://example.com/owners.xml")!
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feed)
        let localOnly = "https://example.com/only-on-the-other-device.xml"
        let summary = PlaySessionSummary()
        summary.periodKind = PlaySessionSummaryPeriod.month.rawValue
        summary.periodStart = Date(timeIntervalSince1970: 1_700_000_000)
        summary.podcastFeed = feed
        summary.totalSeconds = 3_600
        library.mainContext.insert(summary)
        try library.mainContext.save()
        account.mainContext.insert(ListeningBaselineSync(feedURL: feedKey, totalSeconds: 9_000, capturedByDeviceID: "other"))
        account.mainContext.insert(ListeningBaselineSync(feedURL: localOnly, totalSeconds: 500, capturedByDeviceID: "other"))
        try account.mainContext.save()

        func total(_ feedURL: String) throws -> Double {
            try ModelContext(account).fetch(FetchDescriptor<ListeningBaselineSync>())
                .first { $0.feedURL == feedURL }?.totalSeconds ?? -1
        }
        _ = try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: library, userStateContainer: account
        )
        XCTAssertEqual(try total(feedKey), 9_000)
        XCTAssertEqual(try total(localOnly), 500)

        _ = try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: library, userStateContainer: account, includingOtherDevices: true
        )
        XCTAssertEqual(try total(feedKey), 3_600)
        XCTAssertEqual(try total(localOnly), 500)
    }

    func testBaselineCloseToTheSummariesIsLeftAlone() throws {
        let stores = try makeStores(episodeCount: 1)
        let library = ModelContext(stores.library)
        library.insert(PlaySessionSummary(
            id: UUID(),
            periodKind: PlaySessionSummaryPeriod.year.rawValue,
            periodStart: Date(timeIntervalSince1970: 0),
            podcastFeed: feedURL,
            totalSeconds: 3_000
        ))
        try library.save()
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        let userState = ModelContext(stores.userState)
        userState.insert(ListeningBaselineSync(feedURL: feedKey, totalSeconds: 3_600))
        try userState.save()
        let changed = try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: stores.library,
            userStateContainer: stores.userState
        )
        XCTAssertEqual(changed, 0)
    }

    func testMonthsWinOverUndercountingYearsAndALowBaselineIsRaised() throws {
        let stores = try makeStores(episodeCount: 1)
        let library = ModelContext(stores.library)
        library.insert(PlaySessionSummary(
            id: UUID(),
            periodKind: PlaySessionSummaryPeriod.year.rawValue,
            periodStart: Date(timeIntervalSince1970: 0),
            podcastFeed: feedURL,
            totalSeconds: 1_000
        ))
        for month in 0..<3 {
            library.insert(PlaySessionSummary(
                id: UUID(),
                periodKind: PlaySessionSummaryPeriod.month.rawValue,
                periodStart: Date(timeIntervalSince1970: Double(month) * 2_678_400),
                podcastFeed: feedURL,
                totalSeconds: 1_000
            ))
        }
        try library.save()
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        let userState = ModelContext(stores.userState)
        userState.insert(ListeningBaselineSync(feedURL: feedKey, totalSeconds: 1_000))
        try userState.save()
        _ = try StoreSplitMigrationService.repairInflatedBaseline(
            libraryContainer: stores.library,
            userStateContainer: stores.userState
        )
        let rows = try ModelContext(stores.userState).fetch(FetchDescriptor<ListeningBaselineSync>())
        XCTAssertEqual(rows.map(\.totalSeconds), [3_000])
    }

    func testYearRowsAreRebuiltFromMonths() async throws {
        let stores = try makeStores(episodeCount: 1)
        let library = ModelContext(stores.library)
        let kindYear = PlaySessionSummaryPeriod.year.rawValue
        library.insert(PlaySessionSummary(
            id: UUID(),
            periodKind: kindYear,
            periodStart: Date(timeIntervalSince1970: 1_700_000_000),
            podcastFeed: feedURL,
            totalSeconds: 100
        ))
        for offset in 0..<3 {
            library.insert(PlaySessionSummary(
                id: UUID(),
                periodKind: PlaySessionSummaryPeriod.month.rawValue,
                periodStart: Calendar.current.date(
                    from: DateComponents(year: 2026, month: offset + 1, day: 1)
                ),
                podcastFeed: feedURL,
                totalSeconds: 1_000
            ))
        }
        try library.save()
        await PlaySessionTrackerActor(modelContainer: stores.library).rebuildYearSummariesFromMonths()
        let years = try ModelContext(stores.library).fetch(FetchDescriptor<PlaySessionSummary>(
            predicate: #Predicate { $0.periodKind == kindYear }
        ))
        XCTAssertEqual(years.map(\.totalSeconds), [3_000])
    }

    func testClassificationFollowsTheLibraryFile() {
        XCTAssertEqual(StoreBootstrapMode.resolve(legacyStoreExists: true), .legacyUpgrade)
        XCTAssertEqual(StoreBootstrapMode.resolve(legacyStoreExists: false), .freshSplitInstall)
        XCTAssertEqual(
            StoreBootstrapMode.resolve(legacyStoreExists: false, installationWasPreviouslyInitialized: true),
            .existingLibraryUnavailable
        )
    }

    func testLibraryContainerIsNeverCloudKitAttached() throws {
        let container = try ModelContainerManager.makeLegacyContainer(storageURL: libraryURL)
        XCTAssertTrue(container.configurations.allSatisfy { $0.cloudKitContainerIdentifier == nil })
    }

    // MARK: - Runtime promotion

    func testRuntimePromotionMovesTheStoreAndPreservesOriginAndBackfillCursors() throws {
        let runtimeURL = directory.appendingPathComponent("LibraryRuntime.sqlite")
        let defaults = try makePromotionDefaults()
        let projectionDefaults = UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
        let projectionKeys = [
            "storeSplit.runtimeProjectionReadyVersion",
            "storeSplit.runtimeProjectionCursor",
            "storeSplit.runtimeTranscriptBackfillPending",
            "storeSplit.runtimeTranscriptBackfillCursor"
        ]
        let previousProjectionValues = Dictionary(
            uniqueKeysWithValues: projectionKeys.map { ($0, projectionDefaults.object(forKey: $0)) }
        )
        defer {
            for (key, value) in previousProjectionValues {
                if let value {
                    projectionDefaults.set(value, forKey: key)
                } else {
                    projectionDefaults.removeObject(forKey: key)
                }
            }
        }

        do {
            let runtime = try ModelContainerManager.makeLegacyContainer(storageURL: runtimeURL)
            let context = ModelContext(runtime)
            context.insert(Podcast(feed: feedURL))
            try context.save()
        }
        StoreRuntimeProjection.markReady()
        StoreRuntimeProjection.cursor = "feed-cursor"
        StoreRuntimeProjection.isLibraryBackfillPending = true
        StoreRuntimeProjection.libraryBackfillCursor = "transcript-cursor"
        defaults.set(StoreLibraryOrigin.legacy.rawValue, forKey: StoreLibraryOrigin.key)

        let outcome = try StoreRuntimePromotion.promote(
            runtimeURL: runtimeURL,
            sharedURL: libraryURL,
            containersReleased: true,
            defaults: defaults
        )

        XCTAssertEqual(outcome, .promoted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtimeURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: libraryURL.path))
        XCTAssertEqual(StoreLibraryOrigin.current(libraryFileExists: true, defaults: defaults), .built)
        XCTAssertEqual(StoreRuntimeProjection.cursor, "feed-cursor")
        XCTAssertTrue(StoreRuntimeProjection.isLibraryBackfillPending)
        XCTAssertEqual(StoreRuntimeProjection.libraryBackfillCursor, "transcript-cursor")
        XCTAssertTrue(StoreRuntimeProjection.isReady)

        do {
            let promoted = try ModelContainerManager.makeLegacyContainer(storageURL: libraryURL)
            XCTAssertEqual(try ModelContext(promoted).fetchCount(FetchDescriptor<Podcast>()), 1)
        }
    }

    func testRuntimePromotionRefusesExistingSharedDatabaseWithoutOverwritingIt() throws {
        let runtimeURL = directory.appendingPathComponent("LibraryRuntime.sqlite")
        let defaults = try makePromotionDefaults()
        do {
            let runtime = try ModelContainerManager.makeLegacyContainer(storageURL: runtimeURL)
            let context = ModelContext(runtime)
            context.insert(Podcast(feed: feedURL))
            try context.save()
        }
        let existingBytes = Data("keep existing library".utf8)
        try existingBytes.write(to: libraryURL)

        XCTAssertThrowsError(try StoreRuntimePromotion.promote(
            runtimeURL: runtimeURL,
            sharedURL: libraryURL,
            containersReleased: true,
            defaults: defaults
        )) { error in
            XCTAssertEqual(error as? StoreRuntimePromotion.PromotionError, .destinationExists)
        }
        XCTAssertEqual(try Data(contentsOf: libraryURL), existingBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: runtimeURL.path))
    }

    func testRuntimePromotionDefersWhenAnActiveReaderPreventsCheckpoint() throws {
        let runtimeURL = directory.appendingPathComponent("LibraryRuntime.sqlite")
        let defaults = try makePromotionDefaults()
        var reader: OpaquePointer?
        var writer: OpaquePointer?
        try executeSQLite("PRAGMA journal_mode=WAL; CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES ('before');", at: runtimeURL)
        XCTAssertEqual(sqlite3_open_v2(runtimeURL.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT * FROM sample;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_open_v2(runtimeURL.path, &writer, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO sample VALUES ('after');", nil, nil, nil), SQLITE_OK)
        defer {
            if let reader {
                sqlite3_exec(reader, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(reader)
            }
            if let writer { sqlite3_close(writer) }
        }

        XCTAssertThrowsError(try StoreRuntimePromotion.promote(
            runtimeURL: runtimeURL,
            sharedURL: libraryURL,
            containersReleased: true,
            defaults: defaults
        )) { error in
            XCTAssertEqual(error as? StoreRuntimePromotion.PromotionError, .checkpointFailed(.busy))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: runtimeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryURL.path))
    }

    func testRuntimePromotionLeavesTheOldSharedMemoryFileIntact() throws {
        let runtimeURL = directory.appendingPathComponent("LibraryRuntime.sqlite")
        let sidecarURL = URL(fileURLWithPath: runtimeURL.path + "-shm")
        let defaults = try makePromotionDefaults()
        try executeSQLite("CREATE TABLE sample(value TEXT);", at: runtimeURL)
        let sidecar = Data("sidecar".utf8)
        try sidecar.write(to: sidecarURL)

        let outcome = try StoreRuntimePromotion.promote(
            runtimeURL: runtimeURL,
            sharedURL: libraryURL,
            containersReleased: true,
            defaults: defaults
        )
        XCTAssertEqual(outcome, .promoted)
        XCTAssertEqual(try Data(contentsOf: sidecarURL), sidecar)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtimeURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: libraryURL.path))
    }

    func testRuntimePromotionIsIdempotentAfterTheBuiltLibraryWasPromoted() throws {
        let runtimeURL = directory.appendingPathComponent("LibraryRuntime.sqlite")
        let defaults = try makePromotionDefaults()
        do {
            let library = try ModelContainerManager.makeLegacyContainer(storageURL: libraryURL)
            let context = ModelContext(library)
            context.insert(Podcast(feed: feedURL))
            try context.save()
        }
        StoreLibraryOrigin.recordBuilt(defaults: defaults)

        let outcome = try StoreRuntimePromotion.promote(
            runtimeURL: runtimeURL,
            sharedURL: libraryURL,
            containersReleased: true,
            defaults: defaults
        )

        XCTAssertEqual(outcome, .alreadyPromoted)
        XCTAssertEqual(StoreLibraryOrigin.current(libraryFileExists: true, defaults: defaults), .built)
        do {
            let library = try ModelContainerManager.makeLegacyContainer(storageURL: libraryURL)
            XCTAssertEqual(try ModelContext(library).fetchCount(FetchDescriptor<Podcast>()), 1)
        }
    }

    private func makePromotionDefaults() throws -> UserDefaults {
        let suiteName = "StoreRuntimePromotionTests.\(UUID().uuidString)"
        promotionDefaultsSuiteNames.append(suiteName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func executeSQLite(_ sql: String, at url: URL) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { if let database { sqlite3_close(database) } }
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw NSError(domain: "StoreRuntimePromotionTests", code: Int(result))
        }
    }

    // MARK: - Fresh-install runtime

    func testFirstBuildHoldsPriorityEpisodesAndTranscriptsFillInLater() async throws {
        let cache = try ModelContainerManager.makeCacheContainer(
            storageURL: directory.appendingPathComponent("PodcastCache.sqlite")
        )
        let context = ModelContext(cache)
        let feed = feedURL.absoluteString
        context.insert(CachedPodcast(id: feed, feedURL: feed))
        for index in 0..<4 {
            context.insert(CachedEpisode(id: "\(StableIdentityKey.make(feed))\(index)", feedURL: feed, title: "E\(index)"))
        }
        let keptID = "\(StableIdentityKey.make(feed))0"
        context.insert(CachedTranscriptLine(id: "line", feedURL: feed, episodeID: keptID, text: "Hello"))
        try context.save()
        let runtime = try StoreRuntimeProjection.open(
            at: directory.appendingPathComponent("LibraryRuntime.sqlite"),
            isCurrent: true
        )
        _ = StoreSplitCompatibilityProjectionService.rebuild(
            cacheContainer: cache,
            runtimeContainer: runtime,
            includesTranscripts: false,
            priorityEpisodes: [keptID]
        )
        XCTAssertEqual(try ModelContext(runtime).fetchCount(FetchDescriptor<Podcast>()), 1)
        XCTAssertEqual(try ModelContext(cache).fetchCount(
            FetchDescriptor<CachedEpisode>()
        ), 4)
        XCTAssertLessThan(try ModelContext(runtime).fetchCount(FetchDescriptor<Episode>()), 4)
        XCTAssertEqual(try ModelContext(runtime).fetchCount(FetchDescriptor<TranscriptLineAndTime>()), 0)
    }

    func testRuntimeBuildResumesAfterInterruption() throws {
        let cache = try ModelContainerManager.makeCacheContainer(
            storageURL: directory.appendingPathComponent("PodcastCache.sqlite")
        )
        let context = ModelContext(cache)
        for index in 0..<3 {
            let feed = "https://example.com/\(index).xml"
            context.insert(CachedPodcast(id: feed, feedURL: feed))
        }
        try context.save()
        let runtime = try StoreRuntimeProjection.open(
            at: directory.appendingPathComponent("LibraryRuntime.sqlite"),
            isCurrent: true
        )
        let gate = CutoverGate(2)
        let cursor = CursorBox()
        let first = StoreSplitCompatibilityProjectionService.rebuild(
            cacheContainer: cache,
            runtimeContainer: runtime,
            shouldContinue: { gate.tick() },
            checkpoint: { cursor.value = $0 }
        )
        XCTAssertTrue(first.interrupted)
        let second = StoreSplitCompatibilityProjectionService.rebuild(
            cacheContainer: cache,
            runtimeContainer: runtime,
            resumeAfter: try XCTUnwrap(cursor.value)
        )
        XCTAssertFalse(second.interrupted)
        XCTAssertEqual(try ModelContext(runtime).fetchCount(FetchDescriptor<Podcast>()), 3)
    }

    func testExistingLocalLibrarySurvivesAStaleProjectionMarker() throws {
        for file in ["LibraryRuntime.sqlite", "SharedDatabase.sqlite"] {
            let url = directory.appendingPathComponent(file)
            do {
                let container = try ModelContainerManager.makeLegacyContainer(storageURL: url)
                let context = ModelContext(container)
                context.insert(Podcast(feed: feedURL))
                try context.save()
            }
            let reopened = try StoreRuntimeProjection.open(at: url, isCurrent: false)
            XCTAssertEqual(try ModelContext(reopened).fetchCount(FetchDescriptor<Podcast>()), 1)
        }
    }

    // MARK: - Helpers

    private final class CutoverGate: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        init(_ remaining: Int) { self.remaining = remaining }
        func tick() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }

    private final class CursorBox: @unchecked Sendable {
        var value: String?
    }

    private struct Stores {
        let library: ModelContainer
        let userState: ModelContainer
        let cache: ModelContainer
    }

    private func runCopy(_ stores: Stores) async -> StoreCutoverOutcome {
        await StoreCutoverCoordinator.runDeferred(
            legacyContainer: stores.library,
            userStateContainer: stores.userState,
            cacheContainer: stores.cache,
            shouldContinue: { true },
            idle: {}
        )
    }

    /// A manual playlist the copy carries (Up Next is seeded instead, #542).
    private let customPlaylistSyncID = "6F1C2E64-5B1D-4C2A-9E1F-3A7B8C9D0E21"

    private func customEntries(_ container: ModelContainer) throws -> [PlaylistEntrySync] {
        let id = customPlaylistSyncID
        return try ModelContext(container).fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate { $0.playlistID == id }
        ))
    }

    /// Canonical Up Next membership records (#542).
    private func upNextEntries(_ container: ModelContainer) throws -> [PlaylistEntrySync] {
        let id = Playlist.upNextMembershipID
        return try ModelContext(container).fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate { $0.playlistID == id }
        ))
    }

    private func makeStores(episodeCount: Int) throws -> Stores {
        let library = try ModelContainerManager.makeLegacyContainer(storageURL: libraryURL)
        let context = ModelContext(library)
        let podcast = Podcast(feed: feedURL)
        podcast.title = "Example"
        podcast.metaData?.isSubscribed = true
        podcast.metaData?.subscriptionDate = Date(timeIntervalSince1970: 1_000)
        context.insert(podcast)
        var episodes: [Episode] = []
        for index in 0..<episodeCount {
            let episode = Episode(
                guid: "episode-\(index)",
                title: "Episode \(index)",
                publishDate: Date(timeIntervalSince1970: Double(index) * 86_400),
                url: URL(string: "https://example.com/\(index).mp3")!,
                podcast: podcast,
                duration: 120
            )
            episode.metaData?.playPosition = Double(index + 1)
            episode.metaData?.maxPlayposition = Double(index + 2)
            episode.metaData?.lastPlayed = Date(timeIntervalSince1970: 1_000 + Double(index))
            episodes.append(episode)
            context.insert(episode)
        }
        podcast.episodes = episodes
        let queue = Playlist()
        queue.title = Playlist.defaultQueueTitle
        var entries: [PlaylistEntry] = []
        for index in 0..<min(2, episodes.count) {
            let entry = PlaylistEntry(episode: episodes[index], order: index)
            entry.dateAdded = Date(timeIntervalSince1970: 100 + Double(index))
            entry.playlist = queue
            entries.append(entry)
        }
        queue.items = entries
        context.insert(queue)
        let custom = Playlist()
        custom.title = "Commute"
        custom.syncID = customPlaylistSyncID
        custom.deleteable = true
        custom.removesEpisodesPlayedElsewhere = true
        var customItems: [PlaylistEntry] = []
        for index in 0..<min(2, episodes.count) {
            let entry = PlaylistEntry(episode: episodes[index], order: index)
            entry.dateAdded = Date(timeIntervalSince1970: 100 + Double(index))
            entry.playlist = custom
            customItems.append(entry)
        }
        custom.items = customItems
        context.insert(custom)
        if let first = episodes.first {
            let bookmark = Bookmark(start: 30, title: "Remember", type: .bookmark)
            bookmark.uuid = UUID()
            bookmark.creationtime = Date(timeIntervalSince1970: 5_000)
            bookmark.bookmarkEpisode = first
            first.bookmarks = [bookmark]
            context.insert(bookmark)
            context.insert(PlaySession(
                id: UUID(),
                episode: first,
                startTime: Date(timeIntervalSince1970: 3_000),
                endTime: Date(timeIntervalSince1970: 3_120),
                startPosition: 0,
                endPosition: 120,
                endedCleanly: true
            ))
        }
        try context.save()
        return Stores(
            library: library,
            userState: try ModelContainerManager.makeUserStateContainer(
                storageURL: directory.appendingPathComponent("UserState.sqlite")
            ),
            cache: try ModelContainerManager.makeCacheContainer(
                storageURL: directory.appendingPathComponent("PodcastCache.sqlite")
            )
        )
    }
}
