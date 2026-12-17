import SwiftData
import XCTest
@testable import UpNext

/// #483 / #443: prioritized, bounded, incremental second-device restore and
/// the readiness value the Queue and Settings show.
final class SubscriptionHydrationRestoreTests: XCTestCase {
    func testLateResumePromotesBufferedFeedAndReusesItsExplicitRequest() {
        typealias Work = SubscriptionHydrationScheduler.WorkItem
        let feed = URL(string: "https://example.com/show.xml")!
        let alias = URL(string: "https://EXAMPLE.com:443/show.xml")!
        let otherFeed = URL(string: "https://example.com/other.xml")!
        let generic = Work(key: feed.absoluteString, feed: feed, explicit: false, priority: .subscriptionStub)
        let unrelated = Work(key: otherFeed.absoluteString, feed: otherFeed, explicit: false, priority: .subscriptionStub)
        var stubs = [generic, unrelated]
        var explicit: [Work] = []

        SubscriptionHydrationScheduler.enqueueExplicitRequest(
            Work(key: feed.absoluteString, feed: feed, explicit: true, priority: .otherReference),
            in: &explicit, stubs: &stubs
        )
        SubscriptionHydrationScheduler.enqueueExplicitRequest(
            Work(key: PodcastFeedIdentity.normalizedFeedURLString(alias), feed: alias, explicit: true, priority: .currentEpisode),
            in: &explicit, stubs: &stubs
        )

        XCTAssertEqual(stubs.map(\.feed), [otherFeed])
        XCTAssertEqual(explicit.map(\.feed), [feed])
        XCTAssertEqual(explicit.map(\.priority), [.currentEpisode])
    }

    func testUrgentRequestDoesNotDropDistinctCaseSensitiveOrQueryFeeds() throws {
        typealias Work = SubscriptionHydrationScheduler.WorkItem
        let endpoints = try ["/Feed.xml?id=one", "/feed.xml?id=one", "/Feed.xml?id=two"].map {
            try XCTUnwrap(URL(string: "https://example.com" + $0))
        }
        var stubs = endpoints.map { feed in
            Work(key: PodcastFeedIdentity.normalizedFeedURLString(feed), feed: feed, explicit: false, priority: .subscriptionStub)
        }
        let target = try XCTUnwrap(stubs.first)
        var explicit: [Work] = []
        SubscriptionHydrationScheduler.enqueueExplicitRequest(
            Work(key: target.key, feed: target.feed, explicit: true, priority: .currentEpisode),
            in: &explicit, stubs: &stubs
        )
        XCTAssertEqual(explicit.map(\.feed), [endpoints[0]])
        XCTAssertEqual(stubs.map(\.feed), Array(endpoints.dropFirst()))
    }

    private typealias Scheduler = SubscriptionHydrationScheduler

    // MARK: Priority

    func testReferencePrioritiesRankResumeThenQueueHeadThenQueueThenPlaylists() {
        let priorities = Scheduler.ReferencePriorities(
            currentFeeds: ["https://example.com/current.xml"],
            queueFeedsInOrder: [
                "https://example.com/head-1.xml",
                "https://example.com/head-2.xml",
                "https://example.com/current.xml",
                "https://example.com/tail.xml"
            ],
            playlistFeeds: ["https://example.com/playlist.xml", "https://example.com/tail.xml"],
            queueHeadCount: 2
        )
        func rank(_ feed: String) -> Scheduler.Priority? {
            priorities.priority(for: URL(string: feed)!)
        }
        XCTAssertEqual(rank("https://example.com/current.xml"), .currentEpisode)
        XCTAssertEqual(rank("https://example.com/head-1.xml"), .queueHead)
        XCTAssertEqual(rank("https://example.com/head-2.xml"), .queueHead)
        // A feed keeps its most urgent rank.
        XCTAssertEqual(rank("https://example.com/tail.xml"), .queue)
        XCTAssertEqual(rank("https://example.com/playlist.xml"), .manualPlaylist)
        // Feed identity uses comparison keys, not exact strings.
        XCTAssertEqual(rank("HTTPS://EXAMPLE.COM/head-1.xml"), .queueHead)
        XCTAssertNil(rank("https://example.com/unrelated.xml"))

        let requests = [
            "https://example.com/unrelated.xml",
            "https://example.com/playlist.xml",
            "https://example.com/tail.xml",
            "https://example.com/current.xml",
            "https://example.com/head-2.xml"
        ].map { (key: $0, feed: URL(string: $0)!) }
        let ordered = Scheduler.orderedRequests(requests, priorities: priorities)
        XCTAssertEqual(ordered.map(\.key), [
            "https://example.com/current.xml",
            "https://example.com/head-2.xml",
            "https://example.com/tail.xml",
            "https://example.com/playlist.xml",
            "https://example.com/unrelated.xml"
        ])
        XCTAssertEqual(ordered.last?.priority, .otherReference)
    }

    @MainActor
    func testReferencePrioritiesReadQueueOrderAndPlaylistsFromUserState() throws {
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = userState.mainContext
        for (index, feed) in ["q0", "q1", "q2", "q3", "q4"].enumerated() {
            // Inserted out of order; sortIndex decides the queue head.
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID,
                feedURL: "https://example.com/\(feed).xml",
                episodeID: "e\(index)",
                sortIndex: 4 - index
            ))
        }
        context.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID,
            feedURL: "https://example.com/deleted.xml",
            episodeID: "gone",
            sortIndex: 0,
            isDeleted: true,
            deletedAt: .now
        ))
        context.insert(PlaylistEntrySync(
            playlistID: UUID().uuidString,
            feedURL: "https://example.com/playlist.xml",
            episodeID: "p",
            sortIndex: 0
        ))
        // #542: legacy Up Next records (retired ID, QueueEntrySync) give no rank.
        context.insert(PlaylistEntrySync(
            playlistID: Playlist.defaultQueueSyncID,
            feedURL: "https://example.com/legacy-alias.xml",
            episodeID: "legacy-alias",
            sortIndex: 0
        ))
        context.insert(QueueEntrySync(
            feedURL: "https://example.com/legacy-queue.xml",
            episodeID: "legacy-queue",
            sortIndex: 0
        ))
        try context.save()

        let priorities = Scheduler.referencePriorities(userState: userState)
        func rank(_ name: String) -> Scheduler.Priority? {
            priorities.priority(for: URL(string: "https://example.com/\(name).xml")!)
        }
        XCTAssertEqual(rank("q4"), .queueHead)
        XCTAssertEqual(rank("q3"), .queueHead)
        XCTAssertEqual(rank("q2"), .queueHead)
        XCTAssertEqual(rank("q1"), .queue)
        XCTAssertEqual(rank("q0"), .queue)
        XCTAssertEqual(rank("playlist"), .manualPlaylist)
        XCTAssertNil(rank("deleted"))
        XCTAssertNil(rank("legacy-alias"))
        XCTAssertNil(rank("legacy-queue"))
    }

    @MainActor
    func testDueStubsReferencedByTheQueueAreSelectedFirst() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feeds = ["a", "b", "c", "d"].map { URL(string: "https://example.com/stub-\($0).xml")! }
        for feed in feeds {
            userState.mainContext.insert(SubscriptionSync(feedURL: feed.absoluteString))
        }
        try userState.mainContext.save()
        _ = await StoreSplitUserStateImporter.apply(
            legacyContainer: library,
            userStateContainer: userState,
            changedStreams: [.subscriptions],
            cursorSuiteName: nil
        )

        let priorities = Scheduler.ReferencePriorities(
            currentFeeds: [],
            queueFeedsInOrder: [feeds[3].absoluteString],
            playlistFeeds: [feeds[2].absoluteString]
        )
        XCTAssertEqual(Scheduler.dueFeeds(in: library, limit: 10), feeds)
        XCTAssertEqual(
            Scheduler.dueFeeds(in: library, limit: 2, priorities: priorities),
            [feeds[3], feeds[2]]
        )
    }

    // MARK: First-device bootstrap (#562)

    func testBootstrapPhaseOnlySettlesWhenEmptyCanBeTrusted() {
        var inputs = LibraryBootstrapPhase.Inputs()
        // An established install, including one that never synced.
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .settled)

        inputs.isInitialRestorePending = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .checkingICloud)
        inputs.didImportFail = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .iCloudDelayed)
        inputs.isOffline = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .offline)
        inputs.isICloudAvailable = false
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .settled)

        // Relaunch after the import, with feeds still to read.
        inputs = .init()
        inputs.isInitialRestorePending = true
        inputs.hasImportedUserState = true
        inputs.completedFeeds = 1
        inputs.totalFeeds = 4
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .loadingPodcasts(completed: 1, total: 4))
        inputs.isOffline = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .offline)

        // A new user: one successful import and nothing to load.
        inputs.isOffline = false
        inputs.totalFeeds = 0
        inputs.completedFeeds = 0
        inputs.hasFinishedLoadingFeeds = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .settled)
    }

    func testFirstLibraryFillFetchesResumeTargetAndQueueFirst() {
        let feeds = ["a", "b", "c", "d"].map { URL(string: "https://example.com/\($0).xml")! }
        let priorities = Scheduler.ReferencePriorities(
            currentFeeds: [feeds[3].absoluteString],
            queueFeedsInOrder: [feeds[2].absoluteString],
            playlistFeeds: []
        )
        XCTAssertEqual(
            StoreRuntimeProjection.fillOrder(feeds, priorities: priorities).map(\.feed),
            [feeds[3], feeds[2], feeds[0], feeds[1]]
        )
    }

    private struct ReferencedFeedTransport: PodcastHTTPTransport {
        func data(
            for request: URLRequest,
            profile: PodcastAccessProfile?,
            resolver: PodcastAccessResolver
        ) async throws -> (Data, URLResponse) {
            let url = try XCTUnwrap(request.url)
            let xml = "<rss><channel><title>Referenced</title><item><guid>episode-1</guid><title>One</title><enclosure url=\"https://example.com/one.mp3\" type=\"audio/mpeg\" /></item></channel></rss>"
            return (
                Data(xml.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/rss+xml"])!
            )
        }
    }

    @MainActor
    func testReferencedUnsubscribedFeedLoadsWithoutSubscribingOrFillingTheInbox() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feed = URL(string: "https://example.com/referenced.xml")!

        let handled = try await PodcastModelActor(modelContainer: library).importReferencedFeed(
            feed,
            client: PodcastHTTPClient(transport: ReferencedFeedTransport()),
            userStateContainer: userState
        )

        XCTAssertTrue(handled)
        let context = ModelContext(library)
        let podcast = try XCTUnwrap(context.fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertFalse(podcast.isSubscribed)
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertEqual(episode.guid, "episode-1")
        XCTAssertNotEqual(episode.metaData?.isInbox, true)
    }

    // MARK: Bounded concurrency

    private actor ConcurrencyProbe {
        private(set) var current = 0
        private(set) var maximum = 0
        private(set) var finished: [Int] = []

        func enter() {
            current += 1
            maximum = max(maximum, current)
        }

        func leave(_ item: Int) {
            current -= 1
            finished.append(item)
        }
    }

    @MainActor
    func testBoundedPoolRespectsLimitAndASlowOrFailingFeedDoesNotBlockOthers() async {
        let probe = ConcurrencyProbe()
        var queue = Array(0..<8)
        var outcomes: [Int: Bool] = [:]
        await Scheduler.runBounded(
            maxConcurrent: 3,
            next: { queue.isEmpty ? nil : queue.removeFirst() },
            shouldContinue: { true },
            operation: { @Sendable (item: Int) async -> Bool in
                await probe.enter()
                if item == 0 {
                    // A slow feed: holds its slot until every other feed is done.
                    for _ in 0..<500 {
                        if await probe.finished.count == 7 { break }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                } else {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                await probe.leave(item)
                // Item 3 is malformed/unauthorized.
                return item != 3
            },
            completed: { (item: Int, succeeded: Bool) in outcomes[item] = succeeded }
        )
        let maximum = await probe.maximum
        let finished = await probe.finished
        XCTAssertLessThanOrEqual(maximum, 3)
        XCTAssertGreaterThanOrEqual(maximum, 2, "fetches should overlap")
        XCTAssertEqual(outcomes.count, 8)
        XCTAssertEqual(outcomes[3], false)
        XCTAssertEqual(outcomes.values.filter { $0 }.count, 7)
        XCTAssertEqual(finished.last, 0, "the slow feed must not hold back the others")
    }

    @MainActor
    func testBoundedPoolPullsLateHigherPriorityWorkAndStopsWhenAsked() async {
        var queue = [10, 11, 12]
        var started: [Int] = []
        var completedCount = 0
        await Scheduler.runBounded(
            maxConcurrent: 1,
            next: {
                // Work that arrives mid-run is served before older work.
                if started.count == 1 { queue.insert(1, at: 0) }
                guard queue.isEmpty == false else { return nil }
                let item = queue.removeFirst()
                started.append(item)
                return item
            },
            shouldContinue: { completedCount < 3 },
            operation: { @Sendable (item: Int) async -> Int in item },
            completed: { (_: Int, _: Int) in completedCount += 1 }
        )
        XCTAssertEqual(started, [10, 1, 11])
    }

    // MARK: Incremental publication

    @MainActor
    func testFeedCommitPublishesItsQueueEntriesInOrderWithoutTouchingOthers() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)

        let presentPodcast = Podcast(feed: URL(string: "https://example.com/present.xml")!)
        let present = Episode(
            guid: "present-b",
            title: "B",
            url: URL(string: "https://example.com/b.mp3")!,
            podcast: presentPodcast
        )
        presentPodcast.episodes = [present]
        library.mainContext.insert(presentPodcast)
        library.mainContext.insert(Playlist())
        try library.mainContext.save()

        // The late feed is not in the library yet; only its identities exist.
        let lateFeed = URL(string: "https://example.com/late.xml")!
        let latePodcast = Podcast(feed: lateFeed)
        let lateA = Episode(guid: "late-a", title: "A", url: URL(string: "https://example.com/a.mp3")!, podcast: latePodcast)
        let lateC = Episode(guid: "late-c", title: "C", url: URL(string: "https://example.com/c.mp3")!, podcast: latePodcast)

        let context = userState.mainContext
        context.insert(PlaylistSync(
            id: Playlist.upNextMembershipID,
            title: Playlist.defaultQueueTitle,
            symbolName: Playlist.defaultQueueSymbolName,
            sortIndex: 0,
            kindRawValue: Playlist.Kind.manual.rawValue
        ))
        for (index, episode) in [lateA, present, lateC].enumerated() {
            let identity = episode.stableEpisodeIdentity
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID,
                feedURL: identity.feedURL,
                episodeID: identity.episodeID,
                sortIndex: index
            ))
        }
        try context.save()

        let first = await ModelContainerManager.applyHydratedPlaylistMembership(
            runtime: library, userState: userState, cache: nil
        )
        XCTAssertEqual(first.failed, 0)
        XCTAssertEqual(first.playlistFeedsToBootstrap.map(PodcastFeedIdentity.normalizedFeedURLString),
                       [PodcastFeedIdentity.normalizedFeedURLString(lateFeed)])
        let partial = try queueGUIDs(in: library)
        XCTAssertEqual(partial.guids, ["present-b"], "resolved entries show while others are pending")

        // The feed commit lands (what PodcastModelActor's validated import saves).
        latePodcast.episodes = [lateA, lateC]
        library.mainContext.insert(latePodcast)
        try library.mainContext.save()

        let published = await ModelContainerManager.applyHydratedPlaylistMembership(
            runtime: library, userState: userState, cache: nil
        )
        XCTAssertEqual(published.failed, 0)
        XCTAssertTrue(published.playlistFeedsToBootstrap.isEmpty)
        let complete = try queueGUIDs(in: library)
        XCTAssertEqual(complete.guids, ["late-a", "present-b", "late-c"], "exact synced order")
        XCTAssertEqual(complete.entryIDs["present-b"], partial.entryIDs["present-b"], "stable entry identity")
    }

    @MainActor
    private func queueGUIDs(in library: ModelContainer) throws -> (guids: [String], entryIDs: [String: PersistentIdentifier]) {
        let context = ModelContext(library)
        let queue = try XCTUnwrap(
            try context.fetch(FetchDescriptor<Playlist>()).first { $0.title == Playlist.defaultQueueTitle }
        )
        let entries = queue.ordered
        var ids: [String: PersistentIdentifier] = [:]
        for entry in entries {
            if let guid = entry.episode?.guid { ids[guid] = entry.persistentModelID }
        }
        return (entries.compactMap { $0.episode?.guid }, ids)
    }

    // MARK: Readiness

    func testReadinessDistinguishesEmptyWaitingRestoringPartialAndComplete() {
        typealias Readiness = PlaylistRestoreReadiness
        XCTAssertEqual(Readiness.derive(.init()), .empty)
        XCTAssertEqual(Readiness.derive(.init(cloudReferenceCount: 12)), .waitingForICloud)
        XCTAssertEqual(Readiness.derive(.init(awaitingInitialImport: true)), .waitingForICloud)
        // Local-only entries with no portable references are simply shown.
        XCTAssertEqual(Readiness.derive(.init(resolvedCount: 3)), .complete)
        XCTAssertEqual(Readiness.derive(.init(referenceCount: 4, resolvedCount: 4)), .complete)
        XCTAssertEqual(Readiness.derive(.init(referenceCount: 4, resolvedCount: 6)), .complete)

        // Restoring only while this playlist's own feeds are fetched or a
        // running pass can pick up its never-fetched feeds (#519).
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, pendingFeedCount: 2, isHydrating: true)),
            .restoring(resolved: 3, total: 10)
        )
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, failedFeedCount: 1, inFlightFeedCount: 1)),
            .restoring(resolved: 3, total: 10)
        )
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, pendingFeedCount: 2)),
            .partial(resolved: 3, total: 10, blocker: .waiting)
        )
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, waitingFeedCount: 1, isHydrating: true)),
            .partial(resolved: 3, total: 10, blocker: .waiting)
        )
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, pendingFeedCount: 2, isHydrating: true, isOffline: true)),
            .partial(resolved: 3, total: 10, blocker: .offline)
        )
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, loginFeedCount: 1)),
            .partial(resolved: 3, total: 10, blocker: .needsLogin)
        )
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 10, resolvedCount: 3, failedFeedCount: 1)),
            .partial(resolved: 3, total: 10, blocker: .unavailable)
        )
        // Offline never hides a sign-in-only blocker behind a network message.
        XCTAssertEqual(
            Readiness.derive(.init(referenceCount: 2, resolvedCount: 0, loginFeedCount: 1, isOffline: true)),
            .partial(resolved: 0, total: 2, blocker: .needsLogin)
        )
        // A read failure is unknown, never "empty" or "restoring".
        XCTAssertEqual(Readiness.derive(.init(isHydrating: true, readFailed: true)), .unknown)
        XCTAssertEqual(Readiness.derive(.init(cloudReferenceCount: 3, readFailed: true)), .waitingForICloud)
        XCTAssertFalse(Readiness.unknown.isVisible)
        XCTAssertFalse(Readiness.complete.isVisible)
        XCTAssertFalse(Readiness.empty.isVisible)
        XCTAssertTrue(Readiness.waitingForICloud.isVisible)
    }

    @MainActor
    func testRestoreFactsClassifyReferencedFeeds() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)

        let fetched = Podcast(feed: URL(string: "https://example.com/fetched.xml")!)
        fetched.metaData = PodcastMetaData()
        let episode = Episode(guid: "f", title: "F", url: URL(string: "https://example.com/f.mp3")!, podcast: fetched)
        fetched.episodes = [episode]
        let locked = Podcast(feed: URL(string: "https://example.com/locked.xml")!)
        locked.metaData = PodcastMetaData()
        locked.metaData?.credentialState = .needsLogin
        let failing = Podcast(feed: URL(string: "https://example.com/failing.xml")!)
        failing.metaData = PodcastMetaData()
        failing.metaData?.lastFeedFailureDate = .now
        let unfetched = Podcast(feed: URL(string: "https://example.com/unfetched.xml")!)
        unfetched.metaData = PodcastMetaData()
        let emptyFeed = Podcast(feed: URL(string: "https://example.com/empty.xml")!)
        emptyFeed.metaData = PodcastMetaData()
        emptyFeed.metaData?.feedUpdateCheckDate = .now
        for podcast in [fetched, locked, failing, unfetched, emptyFeed] { library.mainContext.insert(podcast) }
        try library.mainContext.save()

        let playlistID = UUID().uuidString
        for (index, name) in ["fetched", "locked", "failing", "unknown", "unfetched", "empty"].enumerated() {
            userState.mainContext.insert(PlaylistEntrySync(
                playlistID: playlistID,
                feedURL: "https://example.com/\(name).xml",
                episodeID: "e\(index)",
                sortIndex: index
            ))
        }
        try userState.mainContext.save()

        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: playlistID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(facts.referenceCount, 6)
        XCTAssertEqual(facts.resolvedCount, 0)
        XCTAssertFalse(facts.readFailed)
        XCTAssertEqual(facts.loginFeedCount, 1)
        XCTAssertEqual(facts.loginFeed?.absoluteString, "https://example.com/locked.xml")
        // Fetched-without-the-episode, fetched-but-empty and not-in-library
        // feeds are not "restoring": without another fetch nothing more
        // arrives, so no indefinite spinner.
        XCTAssertEqual(facts.failedFeedCount, 3)
        XCTAssertEqual(facts.waitingFeedCount, 1, "a just-failed feed waits for its backoff")
        XCTAssertEqual(facts.pendingFeedCount, 1, "only a never-fetched local stub is pending")
        XCTAssertEqual(facts.unresolvedFeedKeys.count, 6)
        XCTAssertEqual(
            Set(facts.retryFeeds.map(\.absoluteString)),
            [
                "https://example.com/fetched.xml",
                "https://example.com/failing.xml",
                "https://example.com/unknown.xml",
                "https://example.com/unfetched.xml",
                "https://example.com/empty.xml"
            ]
        )
    }

    // MARK: Effective membership (#519)

    @MainActor
    private func makeQueueLibrary(
        _ library: ModelContainer,
        feed: URL,
        guids: [String],
        queued: Int
    ) throws -> [Episode] {
        let podcast = Podcast(feed: feed)
        podcast.metaData = PodcastMetaData()
        let episodes = guids.map {
            Episode(guid: $0, title: $0, url: URL(string: "https://example.com/\($0).mp3")!, podcast: podcast)
        }
        podcast.episodes = episodes
        let queue = Playlist()
        library.mainContext.insert(podcast)
        library.mainContext.insert(queue)
        for (index, episode) in episodes.prefix(queued).enumerated() {
            let entry = PlaylistEntry(episode: episode, order: index)
            entry.playlist = queue
            library.mainContext.insert(entry)
        }
        try library.mainContext.save()
        return episodes
    }

    /// #542 (#291): canonical records decide; retired Up Next IDs and
    /// `QueueEntrySync` are never counted. Feed URL spellings collapse.
    @MainActor
    func testEstablishedQueueIgnoresLegacyRecordsTombstonesAndFeedSpellings() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feed = URL(string: "https://example.com/feed.xml")!
        // a, b are queued here; c was removed elsewhere; f is in the library
        // and a canonical member but missing from the local queue.
        _ = try makeQueueLibrary(library, feed: feed, guids: ["a", "b", "c", "f"], queued: 2)
        let context = userState.mainContext
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        func canonical(_ feedURL: String, _ guid: String, deletedAt: Date? = nil, at date: Date) {
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID, feedURL: feedURL, episodeID: "guid:\(guid)", sortIndex: 0,
                isDeleted: deletedAt != nil, deletedAt: deletedAt, updatedAt: date
            ))
        }
        let spelling = "https://EXAMPLE.com/feed.xml/"
        context.insert(MembershipFixture.upNextHeader())
        canonical(feed.absoluteString, "a", at: new)
        // b: the same membership under two feed URL spellings.
        canonical(feed.absoluteString, "b", at: old)
        canonical(spelling, "b", at: new)
        // c: active, removed later.
        canonical(feed.absoluteString, "c", at: old)
        canonical(spelling, "c", deletedAt: new, at: new)
        // e: only ever a tombstone.
        canonical("https://example.com/gone.xml", "e", deletedAt: new, at: new)
        canonical(feed.absoluteString, "f", at: new)
        // Stale legacy records: active, newer, and never counted.
        let newest = Date(timeIntervalSince1970: 9_000)
        context.insert(PlaylistEntrySync(
            playlistID: Playlist.defaultQueueSyncID, feedURL: feed.absoluteString, episodeID: "guid:c",
            sortIndex: 0, updatedAt: newest
        ))
        context.insert(QueueEntrySync(
            feedURL: "https://example.com/gone.xml", episodeID: "guid:d", sortIndex: 0, updatedAt: newest
        ))
        try context.save()

        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: Playlist.upNextMembershipID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(facts.resolvedCount, 2)
        XCTAssertEqual(facts.referenceCount, 3, "legacy records, tombstones and spellings must not inflate the total")
        XCTAssertEqual(facts.unprojectedCount, 1)
        XCTAssertEqual(facts.localOnlyCount, 0)
        XCTAssertTrue(facts.retryFeeds.isEmpty, "an established local queue needs no feed work")
        XCTAssertTrue(facts.unresolvedFeedKeys.isEmpty)
        for isHydrating in [true, false] {
            let readiness = PlaylistRestoreReadiness.derive(.init(
                referenceCount: facts.referenceCount,
                resolvedCount: facts.resolvedCount,
                unprojectedCount: facts.unprojectedCount,
                isHydrating: isHydrating
            ))
            XCTAssertEqual(readiness, .partial(resolved: 2, total: 3, blocker: .notShownYet))
            XCTAssertNil(readiness.progress, "projection work never shows a progress bar")
        }
    }

    @MainActor
    func testSilentProjectionRepairsPopulatedQueueWithoutRewritingUserState() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feed = URL(string: "https://example.com/established.xml")!
        let guids = (0...20).map { "local-\($0)" }
        _ = try makeQueueLibrary(library, feed: feed, guids: guids, queued: 20)
        let date = Date(timeIntervalSince1970: 2_000)
        let synced = userState.mainContext
        synced.insert(MembershipFixture.upNextHeader())
        for index in 0..<11 {
            synced.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID,
                feedURL: feed.absoluteString,
                episodeID: "guid:local-\(index)",
                sortIndex: index,
                addedAt: date,
                updatedAt: date
            ))
        }
        synced.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID,
            feedURL: "https://EXAMPLE.com/established.xml/",
            episodeID: "guid:local-20",
            sortIndex: 22,
            addedAt: date,
            updatedAt: date
        ))
        try synced.save()

        let before = try queueGUIDs(in: library)
        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: Playlist.upNextMembershipID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(before.guids.count, 20)
        XCTAssertEqual(facts.referenceCount, 12)
        XCTAssertEqual(facts.resolvedCount, 11)
        XCTAssertEqual(facts.unprojectedCount, 1)
        XCTAssertEqual(facts.localOnlyCount, 9)

        let first = await ModelContainerManager.applyHydratedPlaylistMembership(
            runtime: library, userState: userState, cache: nil
        )
        XCTAssertEqual(first.failed, 0)
        XCTAssertTrue(first.playlistFeedsToBootstrap.isEmpty)
        let repaired = try queueGUIDs(in: library)
        XCTAssertEqual(repaired.guids, guids, "Absence from a partial snapshot never removes a local row")
        for guid in before.guids {
            XCTAssertEqual(repaired.entryIDs[guid], before.entryIDs[guid], "Playable rows keep their identity")
        }

        let second = await ModelContainerManager.applyHydratedPlaylistMembership(
            runtime: library, userState: userState, cache: nil
        )
        XCTAssertEqual(second.failed, 0)
        XCTAssertEqual(second.playlistEntriesApplied, 0)
        XCTAssertEqual(second.streamMetrics[.playlistEntries]?.saves ?? 0, 0)
        let portableContext = ModelContext(userState)
        let portable = try portableContext.fetch(FetchDescriptor<PlaylistEntrySync>())
        XCTAssertEqual(portable.count, 12)
        XCTAssertTrue(portable.allSatisfy { $0.updatedAt == date && $0.isDeleted == false })
    }

    @MainActor
    func testSharedGUIDFromAnotherFeedIsNotAlreadyLocalMembership() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let localFeed = URL(string: "https://example.com/first.xml")!
        _ = try makeQueueLibrary(library, feed: localFeed, guids: ["shared-guid"], queued: 1)
        let missingFeed = "https://example.com/other.xml"
        userState.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID,
            feedURL: missingFeed,
            episodeID: "guid:shared-guid",
            sortIndex: 0
        ))
        try userState.mainContext.save()

        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: Playlist.upNextMembershipID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(facts.referenceCount, 1)
        XCTAssertEqual(facts.resolvedCount, 0)
        XCTAssertEqual(facts.unprojectedCount, 0)
        XCTAssertEqual(facts.localOnlyCount, 1)
        XCTAssertEqual(facts.members.first?.feed?.absoluteString, missingFeed)
        XCTAssertNil(facts.members.first?.localKey)
    }

    /// #542 (#291): the established phone shows its 15 canonical members while
    /// 33 legacy references (stale aliases and queue records) remain.
    @MainActor
    func testFifteenShownCanonicalMembersWithThirtyThreeLegacyReferencesIsComplete() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feed = URL(string: "https://example.com/feed.xml")!
        let guids = (0..<33).map { "e\($0)" }
        _ = try makeQueueLibrary(library, feed: feed, guids: guids, queued: 15)
        let context = userState.mainContext
        context.insert(MembershipFixture.upNextHeader())
        for (index, guid) in guids.enumerated() {
            if index < 15 {
                context.insert(PlaylistEntrySync(
                    playlistID: Playlist.upNextMembershipID, feedURL: feed.absoluteString,
                    episodeID: "guid:\(guid)", sortIndex: index
                ))
            }
            context.insert(QueueEntrySync(feedURL: feed.absoluteString, episodeID: "guid:\(guid)", sortIndex: index))
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.defaultQueueSyncID, feedURL: feed.absoluteString,
                episodeID: "guid:\(guid)", sortIndex: index
            ))
        }
        try context.save()

        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: Playlist.upNextMembershipID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(facts.referenceCount, 15)
        XCTAssertEqual(facts.resolvedCount, 15)
        let readiness = PlaylistRestoreReadiness.derive(.init(
            referenceCount: facts.referenceCount,
            resolvedCount: facts.resolvedCount,
            unprojectedCount: facts.unprojectedCount,
            isHydrating: true
        ))
        XCTAssertEqual(readiness, .complete)
        XCTAssertFalse(readiness.isVisible)
    }

    /// #542 (#291): a genuine second device with 33 canonical members, 15 shown
    /// and the rest waiting for their feeds.
    @MainActor
    func testSecondDeviceWithFifteenOfThirtyThreeRestoresOnlyWhileItsFeedsHydrate() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let shownFeed = URL(string: "https://example.com/shown.xml")!
        let pendingFeed = "https://example.com/pending.xml"
        _ = try makeQueueLibrary(library, feed: shownFeed, guids: (0..<15).map { "s\($0)" }, queued: 15)
        let stub = Podcast(feed: URL(string: pendingFeed)!)
        stub.metaData = PodcastMetaData()
        library.mainContext.insert(stub)
        try library.mainContext.save()
        let context = userState.mainContext
        context.insert(MembershipFixture.upNextHeader())
        for index in 0..<33 {
            let feedURL = index < 15 ? shownFeed.absoluteString : pendingFeed
            let guid = index < 15 ? "s\(index)" : "p\(index)"
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID, feedURL: feedURL,
                episodeID: "guid:\(guid)", sortIndex: index
            ))
        }
        try context.save()

        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: Playlist.upNextMembershipID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(facts.referenceCount, 33)
        XCTAssertEqual(facts.resolvedCount, 15)
        XCTAssertEqual(facts.pendingFeedCount, 1)
        func readiness(isHydrating: Bool) -> PlaylistRestoreReadiness {
            .derive(.init(
                referenceCount: facts.referenceCount,
                resolvedCount: facts.resolvedCount,
                unprojectedCount: facts.unprojectedCount,
                pendingFeedCount: facts.pendingFeedCount,
                isHydrating: isHydrating
            ))
        }
        XCTAssertEqual(readiness(isHydrating: true), .restoring(resolved: 15, total: 33))
        XCTAssertNotNil(readiness(isHydrating: true).progress)
        XCTAssertEqual(readiness(isHydrating: false), .partial(resolved: 15, total: 33, blocker: .waiting))
        XCTAssertNil(readiness(isHydrating: false).progress)
    }

    @MainActor
    func testUnrelatedHydrationDoesNotShowThisPlaylistAsRestoring() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feed = URL(string: "https://example.com/feed.xml")!
        _ = try makeQueueLibrary(library, feed: feed, guids: ["a"], queued: 1)
        userState.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID, feedURL: feed.absoluteString, episodeID: "guid:a", sortIndex: 0
        ))
        // Fetched feed that no longer lists this episode.
        userState.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID, feedURL: feed.absoluteString, episodeID: "guid:gone", sortIndex: 1
        ))
        try userState.mainContext.save()

        let facts = PlaylistRestoreFacts.read(
            playlistSyncID: Playlist.upNextMembershipID,
            library: library,
            userState: userState
        )
        XCTAssertEqual(facts.resolvedCount, 1)
        XCTAssertEqual(facts.referenceCount, 2)
        XCTAssertEqual(facts.failedFeedCount, 1)
        XCTAssertEqual(facts.pendingFeedCount, 0)
        let otherFeeds: Set<String> = ["https://example.com/other.xml"]
        func readiness(inFlight: Set<String>) -> PlaylistRestoreReadiness {
            .derive(.init(
                referenceCount: facts.referenceCount,
                resolvedCount: facts.resolvedCount,
                pendingFeedCount: facts.pendingFeedCount,
                failedFeedCount: facts.failedFeedCount,
                inFlightFeedCount: facts.unresolvedFeedKeys.intersection(inFlight).count,
                isHydrating: true
            ))
        }
        XCTAssertEqual(readiness(inFlight: otherFeeds), .partial(resolved: 1, total: 2, blocker: .unavailable))
        XCTAssertEqual(
            readiness(inFlight: [PodcastFeedIdentity.normalizedFeedURLString(feed)]),
            .restoring(resolved: 1, total: 2)
        )
    }

    @MainActor
    func testFreshDeviceRestoreCountsProgressively() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feedA = "https://example.com/a.xml"
        let feedB = "https://example.com/b.xml"
        for (feed, guid, index) in [(feedA, "a1", 0), (feedA, "a2", 1), (feedB, "b1", 2)] {
            userState.mainContext.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID, feedURL: feed, episodeID: "guid:\(guid)", sortIndex: index
            ))
        }
        try userState.mainContext.save()
        // Subscription stubs, never fetched.
        for feed in [feedA, feedB] {
            let podcast = Podcast(feed: URL(string: feed)!)
            podcast.metaData = PodcastMetaData()
            library.mainContext.insert(podcast)
        }
        library.mainContext.insert(Playlist())
        try library.mainContext.save()

        func read() -> PlaylistRestoreFacts {
            PlaylistRestoreFacts.read(
                playlistSyncID: Playlist.upNextMembershipID,
                library: library,
                userState: userState
            )
        }
        var facts = read()
        XCTAssertEqual(facts.referenceCount, 3)
        XCTAssertEqual(facts.resolvedCount, 0)
        XCTAssertEqual(facts.pendingFeedCount, 2)

        // Feed A arrives and its entries are projected into the queue.
        let context = library.mainContext
        let podcastA = try XCTUnwrap(context.fetch(FetchDescriptor<Podcast>()).first { $0.feed?.absoluteString == feedA })
        let queue = try XCTUnwrap(context.fetch(FetchDescriptor<Playlist>()).first)
        for (index, guid) in ["a1", "a2"].enumerated() {
            let episode = Episode(guid: guid, title: guid, url: URL(string: "https://example.com/\(guid).mp3")!, podcast: podcastA)
            context.insert(episode)
            let entry = PlaylistEntry(episode: episode, order: index)
            entry.playlist = queue
            context.insert(entry)
        }
        podcastA.metaData?.feedUpdateCheckDate = .now
        try context.save()

        facts = read()
        XCTAssertEqual(facts.referenceCount, 3)
        XCTAssertEqual(facts.resolvedCount, 2)
        XCTAssertEqual(facts.pendingFeedCount, 1)
        XCTAssertEqual(
            PlaylistRestoreReadiness.derive(.init(
                referenceCount: facts.referenceCount,
                resolvedCount: facts.resolvedCount,
                pendingFeedCount: facts.pendingFeedCount,
                isHydrating: true
            )),
            .restoring(resolved: 2, total: 3)
        )
    }

    func testResolverAppliesNewestRecordPerIdentity() {
        var resolver = PlaylistMembershipResolver()
        let key = PlaylistMembershipResolver.identityKey(feedURL: "https://example.com/f.xml", episodeID: "guid:x")
        XCTAssertEqual(
            key,
            PlaylistMembershipResolver.identityKey(feedURL: "https://EXAMPLE.com/f.xml/", episodeID: "guid:x")
        )
        // Records are offered newest first: the first decides, later ones are superseded.
        XCTAssertEqual(resolver.resolve(playlistKey: "q", identityKey: key, isTombstone: false), .active)
        XCTAssertEqual(resolver.resolve(playlistKey: "q", identityKey: key, isTombstone: true), .superseded)
        XCTAssertEqual(resolver.resolve(playlistKey: "other", identityKey: key, isTombstone: true), .removed)
    }
}
