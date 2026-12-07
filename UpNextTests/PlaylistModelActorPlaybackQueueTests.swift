import SwiftData
import XCTest
@testable import UpNext

@MainActor
final class PlaylistModelActorPlaybackQueueTests: XCTestCase {
    func testNextEpisodeAfterCurrentWhenCurrentIsFirst() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1, 2], in: fixture.selectedPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(modelContainer: fixture.container,
            storeManager: fixture.storeManager, playlistID: fixture.selectedPlaylist.id)

        let nextURL = try await actor.nextEpisodeURL(after: try XCTUnwrap(fixture.episodes[0].url))

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
    }

    func testNextEpisodeAfterCurrentWhenCurrentIsInMiddle() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1, 2], in: fixture.selectedPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(modelContainer: fixture.container,
            storeManager: fixture.storeManager, playlistID: fixture.selectedPlaylist.id)

        let nextURL = try await actor.nextEpisodeURL(after: try XCTUnwrap(fixture.episodes[1].url))

        XCTAssertEqual(nextURL, fixture.episodes[2].url)
    }

    func testNextEpisodeFallsBackToFirstWhenCurrentIsAbsent() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([1, 2], in: fixture.selectedPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(modelContainer: fixture.container,
            storeManager: fixture.storeManager, playlistID: fixture.selectedPlaylist.id)

        let nextURL = try await actor.nextEpisodeURL(after: try XCTUnwrap(fixture.episodes[0].url))

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
    }

    func testNextEpisodeReturnsNilForEmptySelectedPlaylist() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let actor = try PlaylistModelActor(modelContainer: fixture.container,
            storeManager: fixture.storeManager, playlistID: fixture.selectedPlaylist.id)

        let nextURL = try await actor.nextEpisodeURL(after: try XCTUnwrap(fixture.episodes[0].url))

        XCTAssertNil(nextURL)
    }

    func testFinishingEpisodeAtomicallyDequeuesItAndReturnsSuccessor() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1, 2], in: fixture.selectedPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        let nextURL = try await actor.dequeueFinishedEpisodeAndReturnNext(
            after: try XCTUnwrap(fixture.episodes[0].url)
        )
        let orderedURLs = try await actor.orderedEpisodeURLs()
        let containsFinishedEpisode = try await actor.containsEpisodeURL(
            try XCTUnwrap(fixture.episodes[0].url)
        )

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
        XCTAssertEqual(
            orderedURLs,
            [fixture.episodes[1].url, fixture.episodes[2].url].compactMap { $0 }
        )
        XCTAssertFalse(containsFinishedEpisode)
    }

    func testFinishingLastEpisodeDequeuesItAndReturnsNil() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0], in: fixture.selectedPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        let nextURL = try await actor.dequeueFinishedEpisodeAndReturnNext(
            after: try XCTUnwrap(fixture.episodes[0].url)
        )
        let orderedURLs = try await actor.orderedEpisodeURLs()

        XCTAssertNil(nextURL)
        XCTAssertEqual(orderedURLs, [])
    }

    func testFinishedEpisodeCommitPersistsFinalStateBeforeQueueMutation() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1], in: fixture.selectedPlaylist, fixture: fixture)
        let finishedURL = try XCTUnwrap(fixture.episodes[0].url)
        let completionDate = Date.now
        let episodeActor = EpisodeActor(modelContainer: fixture.container)

        try await episodeActor.commitFinishedEpisode(
            episodeURL: finishedURL,
            finalPlaybackPosition: 321,
            completionDate: completionDate
        )

        let beforeQueueMutation = try fetchEpisode(url: finishedURL, container: fixture.container)
        XCTAssertEqual(beforeQueueMutation.metaData?.playPosition, 321)
        XCTAssertEqual(beforeQueueMutation.metaData?.maxPlayposition, 321)
        XCTAssertEqual(beforeQueueMutation.metaData?.completionDate, completionDate)
        XCTAssertEqual(beforeQueueMutation.metaData?.lastPlayed, completionDate)
        XCTAssertTrue(beforeQueueMutation.metaData?.isHistory == true)
        XCTAssertEqual(beforeQueueMutation.metaData?.status, .history)

        let playlistActor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        let nextURL = try await playlistActor.dequeueFinishedEpisodeAndReturnNext(after: finishedURL)

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
        let containsFinishedEpisode = try await playlistActor.containsEpisodeURL(finishedURL)
        XCTAssertFalse(containsFinishedEpisode)
    }

    func testFinishingEpisodeRemovesDuplicateEntriesAndNormalizesOrder() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 0, 1, 2], in: fixture.selectedPlaylist, fixture: fixture)
        try queueEpisodes([2, 0, 1], in: fixture.defaultPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        let nextURL = try await actor.dequeueFinishedEpisodeAndReturnNext(
            after: try XCTUnwrap(fixture.episodes[0].url)
        )

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
        let context = ModelContext(fixture.container)
        let playlistID = fixture.selectedPlaylist.id
        let entries = try context.fetch(FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == playlistID },
            sortBy: [SortDescriptor(\PlaylistEntry.order)]
        ))
        XCTAssertEqual(entries.compactMap { $0.episode?.url }, [
            fixture.episodes[1].url,
            fixture.episodes[2].url
        ].compactMap { $0 })
        XCTAssertEqual(entries.map(\.order), [0, 1])

        let defaultPlaylistID = fixture.defaultPlaylist.id
        let defaultEntries = try context.fetch(FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == defaultPlaylistID },
            sortBy: [SortDescriptor(\PlaylistEntry.order)]
        ))
        XCTAssertEqual(defaultEntries.compactMap { $0.episode?.url }, [
            fixture.episodes[2].url,
            fixture.episodes[1].url
        ].compactMap { $0 })
        XCTAssertEqual(defaultEntries.map(\.order), [0, 1])
    }

    /// Removing an episode that sits in several playlists has to reindex each of
    /// them. Reindexing the actor's own playlist repeatedly left every other
    /// affected playlist with a gap in `order`, which a later append then
    /// collided with.
    func testRemovingFromAllPlaylistsReindexesEveryAffectedPlaylist() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([1, 0, 2], in: fixture.selectedPlaylist, fixture: fixture)
        try queueEpisodes([2, 0, 1], in: fixture.defaultPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        try await actor.removeFromAllPlaylists(
            episodeURL: try XCTUnwrap(fixture.episodes[0].url)
        )

        let context = ModelContext(fixture.container)
        func orders(of playlist: Playlist) throws -> [Int] {
            let playlistID = playlist.id
            return try context.fetch(FetchDescriptor<PlaylistEntry>(
                predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == playlistID },
                sortBy: [SortDescriptor(\PlaylistEntry.order)]
            )).map(\.order)
        }

        XCTAssertEqual(try orders(of: fixture.selectedPlaylist), [0, 1])
        XCTAssertEqual(try orders(of: fixture.defaultPlaylist), [0, 1])
    }

    func testFinishingAlreadyDequeuedEpisodeReturnsFirstQueuedEpisode() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([1, 2], in: fixture.selectedPlaylist, fixture: fixture)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        let nextURL = try await actor.dequeueFinishedEpisodeAndReturnNext(
            after: try XCTUnwrap(fixture.episodes[0].url)
        )
        let orderedURLs = try await actor.orderedEpisodeURLs()

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
        XCTAssertEqual(
            orderedURLs,
            [fixture.episodes[1].url, fixture.episodes[2].url].compactMap { $0 }
        )
    }

    func testActivePlaybackPlaylistFallsBackToDefaultWhenStoredSelectionIsStale() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let defaults = makeDefaults()
        defaults.set(UUID().uuidString, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        try queueEpisodes([1], in: fixture.defaultPlaylist, fixture: fixture)

        let selectedPlaylistID = try Playlist.resolvedSelectedManualPlaylistID(
            in: fixture.context,
            defaults: defaults
        )
        let activeActor = try PlaylistModelActor(modelContainer: fixture.container,
            storeManager: fixture.storeManager, playlistID: selectedPlaylistID)
        let nextURL = try await activeActor.nextEpisodeURL(after: try XCTUnwrap(fixture.episodes[0].url))

        XCTAssertEqual(nextURL, fixture.episodes[1].url)
        XCTAssertEqual(defaults.string(forKey: PlaylistPreferenceKeys.selectedPlaylistID), fixture.defaultPlaylist.id.uuidString)
    }

    /// #546: views observe this key through `@AppStorage`, so a repair made
    /// by a background resolver must reach `UserDefaults` on the main thread.
    func testBackgroundSelectionRepairIsWrittenOnTheMainThread() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        // UserDefaults is thread-safe but not marked Sendable.
        nonisolated(unsafe) let defaults = makeDefaults()
        let staleValue = UUID().uuidString
        defaults.set(staleValue, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        let container = fixture.container
        let expectedValue = fixture.defaultPlaylist.id.uuidString

        let repaired = expectation(description: "selection repaired")
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { _ in
            guard defaults.string(forKey: PlaylistPreferenceKeys.selectedPlaylistID) == expectedValue else { return }
            XCTAssertTrue(Thread.isMainThread, "Selection repair published off the main thread")
            repaired.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let resolvedID = try await Task.detached {
            try Playlist.resolvedSelectedManualPlaylistID(in: ModelContext(container), defaults: defaults)
        }.value

        XCTAssertEqual(resolvedID, fixture.defaultPlaylist.id)
        await fulfillment(of: [repaired], timeout: 2)
    }

    func testBackgroundSelectionRepairDoesNotOverwriteANewerChoice() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        // UserDefaults is thread-safe but not marked Sendable.
        nonisolated(unsafe) let defaults = makeDefaults()
        let staleValue = UUID().uuidString
        defaults.set(staleValue, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        let newerChoice = fixture.selectedPlaylist.id.uuidString
        let defaultID = fixture.defaultPlaylist.id

        // The background repair is queued; the user picks a playlist first.
        await Task.detached {
            PlaylistPreferenceKeys.storeRepairedSelection(defaultID, replacing: staleValue, defaults: defaults)
        }.value
        defaults.set(newerChoice, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        for _ in 0..<5 { await Task.yield() }

        XCTAssertEqual(defaults.string(forKey: PlaylistPreferenceKeys.selectedPlaylistID), newerChoice)
    }

    func testActivePlaybackPlaylistUsesStoredSelectedPlaylist() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let defaults = makeDefaults()
        defaults.set(fixture.selectedPlaylist.id.uuidString, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        try queueEpisodes([2], in: fixture.selectedPlaylist, fixture: fixture)

        let selectedPlaylistID = try Playlist.resolvedSelectedManualPlaylistID(
            in: fixture.context,
            defaults: defaults
        )
        let activeActor = try PlaylistModelActor(modelContainer: fixture.container,
            storeManager: fixture.storeManager, playlistID: selectedPlaylistID)
        let nextURL = try await activeActor.nextEpisodeURL(after: try XCTUnwrap(fixture.episodes[0].url))

        XCTAssertEqual(nextURL, fixture.episodes[2].url)
    }

    func testAddingToPlaylistRemovesFromInboxAndPreservesArchiveState() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let episode = fixture.episodes[0]
        episode.metaData?.setArchived(true, at: Date(timeIntervalSince1970: 1_000))
        episode.metaData?.systemSuppressionReason = .manualPlaylistRemoval
        try fixture.context.save()

        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        try await actor.add(
            episodeURL: try XCTUnwrap(episode.url),
            to: .end,
            startDownload: false
        )

        let refreshed = try fetchEpisode(
            url: try XCTUnwrap(episode.url),
            container: fixture.container
        )
        XCTAssertEqual(refreshed.metaData?.isInbox, false)
        XCTAssertEqual(refreshed.metaData?.isArchived, true)
        XCTAssertEqual(refreshed.metaData?.status, .archived)
        XCTAssertNil(refreshed.metaData?.systemSuppressionReason)
        let isQueued = try await actor.containsEpisodeURL(try XCTUnwrap(episode.url))
        XCTAssertTrue(isQueued)
    }

    func testUserPlaylistRemovalPreservesEpisodeStateAndPreventsAutomaticRequeue() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let episode = fixture.episodes[0]
        try queueEpisodes([0], in: fixture.selectedPlaylist, fixture: fixture)

        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        try await actor.remove(episodeURL: try XCTUnwrap(episode.url))

        let refreshed = try fetchEpisode(
            url: try XCTUnwrap(episode.url),
            container: fixture.container
        )
        XCTAssertEqual(refreshed.metaData?.isInbox, true)
        XCTAssertEqual(refreshed.metaData?.isArchived, false)
        XCTAssertEqual(refreshed.metaData?.status, .inbox)
        XCTAssertEqual(
            refreshed.metaData?.systemSuppressionReason,
            .manualPlaylistRemoval
        )
        let isQueued = try await actor.containsEpisodeURL(try XCTUnwrap(episode.url))
        XCTAssertFalse(isQueued)
    }

    func testAutomaticInsertionSkipsAnAlreadyPlayedEpisode() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let episode = fixture.episodes[0]
        episode.metaData?.completionDate = Date(timeIntervalSince1970: 1_000)
        try fixture.context.save()

        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        try await actor.add(
            episodeURL: try XCTUnwrap(episode.url),
            to: .front,
            startDownload: false,
            origin: .automatic
        )

        let isQueued = try await actor.containsEpisodeURL(try XCTUnwrap(episode.url))
        XCTAssertFalse(isQueued)
    }

    func testUserInsertionStillQueuesAnAlreadyPlayedEpisode() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let episode = fixture.episodes[0]
        episode.metaData?.completionDate = Date(timeIntervalSince1970: 1_000)
        try fixture.context.save()

        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        try await actor.add(
            episodeURL: try XCTUnwrap(episode.url),
            to: .front,
            startDownload: false
        )

        let isQueued = try await actor.containsEpisodeURL(try XCTUnwrap(episode.url))
        XCTAssertTrue(isQueued)
    }

    func testFinishingEpisodeStampsCompletionSoARacingRequeueIsRejected() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1], in: fixture.selectedPlaylist, fixture: fixture)
        let finishedURL = try XCTUnwrap(fixture.episodes[0].url)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        _ = try await actor.dequeueFinishedEpisodeAndReturnNext(after: finishedURL)

        let refreshed = try fetchEpisode(url: finishedURL, container: fixture.container)
        XCTAssertNotNil(refreshed.metaData?.completionDate)

        // A deferred "move now playing to the front" task landing after the finish
        // handler must not put the finished episode back at the top of the queue.
        try await actor.add(
            episodeURL: finishedURL,
            to: .front,
            startDownload: false,
            origin: .automatic
        )

        let orderedURLs = try await actor.orderedEpisodeURLs()
        XCTAssertEqual(orderedURLs, [fixture.episodes[1].url])
    }

    func testCompletionRetryPreservesEpisodeExplicitlyRequeuedAfterCompletion() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let finishedURL = try XCTUnwrap(fixture.episodes[0].url)
        let episode = fixture.episodes[0]
        let completedAt = Date(timeIntervalSince1970: 2_000)
        episode.metaData?.completionDate = completedAt
        let requeuedAt = Date(timeIntervalSince1970: 3_000)
        let requeuedEntry = PlaylistEntry(
            episode: episode,
            order: 0
        )
        requeuedEntry.playlist = fixture.selectedPlaylist
        requeuedEntry.dateAdded = requeuedAt
        fixture.context.insert(requeuedEntry)
        try fixture.context.save()

        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        _ = try await actor.dequeueFinishedEpisodeAndReturnNext(after: finishedURL)

        let orderedURLs = try await actor.orderedEpisodeURLs()
        XCTAssertEqual(orderedURLs, [finishedURL])
        XCTAssertEqual(requeuedEntry.dateAdded, requeuedAt)
    }

    func testPrunerRemovesPlayedEpisodesButKeepsADeliberateRelisten() async throws {
        // The pruner ships disabled; this test covers the removal path itself.
        UserDefaults.standard.set(
            true,
            forKey: PlayedEpisodePlaylistPruner.isEnabledKey
        )
        defer {
            UserDefaults.standard.removeObject(
                forKey: PlayedEpisodePlaylistPruner.isEnabledKey
            )
        }
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1, 2], in: fixture.selectedPlaylist, fixture: fixture)

        let completedAt = Date(timeIntervalSince1970: 2_000)
        let staleEntry = try XCTUnwrap(
            fixture.selectedPlaylist.ordered.first { $0.episode?.url == fixture.episodes[0].url }
        )
        staleEntry.dateAdded = Date(timeIntervalSince1970: 1_000)
        fixture.episodes[0].metaData?.completionDate = completedAt

        let relistenEntry = try XCTUnwrap(
            fixture.selectedPlaylist.ordered.first { $0.episode?.url == fixture.episodes[1].url }
        )
        relistenEntry.dateAdded = Date(timeIntervalSince1970: 3_000)
        fixture.episodes[1].metaData?.completionDate = completedAt
        try fixture.context.save()

        let result = await PlayedEpisodePlaylistPruner(
            legacyContainer: fixture.container
        ).prune()

        XCTAssertEqual(result.removedEntryCount, 1)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )
        let orderedURLs = try await actor.orderedEpisodeURLs()
        XCTAssertEqual(orderedURLs, [fixture.episodes[1].url, fixture.episodes[2].url])
    }
}

private extension PlaylistModelActorPlaybackQueueTests {
    // MARK: - Value-only row membership (#552)

    func testMembershipIndexReflectsAddMoveAndRemove() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        let playlistID = fixture.selectedPlaylist.id
        let url0 = try XCTUnwrap(fixture.episodes[0].url)
        let url1 = try XCTUnwrap(fixture.episodes[1].url)
        let index = EpisodePlaylistMembershipIndex(coalescingDelay: .zero)

        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url0), .unknown)
        index.ensureLoaded(playlistID, in: fixture.container)
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url0), .nonMember)

        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: playlistID
        )
        try await actor.add(episodeURL: url0, to: .end)
        try await actor.add(episodeURL: url1, to: .end)
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url0), .member)
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url1), .member)

        try await actor.moveEntry(from: 1, to: 0)
        try await actor.insert(episodeURL: url0, after: nil)
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url0), .member)
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url1), .member)

        try await actor.remove(episodeURL: url0)
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url0), .nonMember)
        XCTAssertEqual(index.membership(playlistID: playlistID, episodeURL: url1), .member)
        // Another playlist that was never requested stays unknown.
        XCTAssertEqual(index.membership(playlistID: fixture.defaultPlaylist.id, episodeURL: url1), .unknown)
    }

    func testMembershipLookupStaysCorrectAfterAnotherContextDeletesOrRepointsTheEntry() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1], in: fixture.selectedPlaylist, fixture: fixture)
        let selectedID = fixture.selectedPlaylist.id
        let defaultID = fixture.defaultPlaylist.id
        let url0 = try XCTUnwrap(fixture.episodes[0].url)
        let url1 = try XCTUnwrap(fixture.episodes[1].url)
        // The "visible row" context has materialized the inverse relationship.
        XCTAssertEqual(fixture.episodes[0].playlist?.count, 1)

        let index = EpisodePlaylistMembershipIndex(coalescingDelay: .zero)
        index.ensureLoaded(selectedID, in: fixture.container)
        index.ensureLoaded(defaultID, in: fixture.container)
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: selectedID, episodeURL: url0), .member)
        XCTAssertEqual(index.membership(playlistID: defaultID, episodeURL: url0), .nonMember)

        // Another context (import / pruner) deletes episode 0's entry and
        // repoints episode 1's entry to the default queue, then commits.
        let other = ModelContext(fixture.container)
        let entries = try other.fetch(FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { $0.playlist != nil && $0.playlist!.id == selectedID }
        ))
        let defaultPlaylist = try XCTUnwrap(other.fetch(FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == defaultID }
        )).first)
        for entry in entries {
            if entry.episode?.url == url0 {
                other.delete(entry)
            } else {
                entry.playlist = defaultPlaylist
            }
        }
        try other.save()

        // The lookup never reads the row context's stale relationship graph.
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: selectedID, episodeURL: url0), .nonMember)
        XCTAssertEqual(index.membership(playlistID: selectedID, episodeURL: url1), .nonMember)
        XCTAssertEqual(index.membership(playlistID: defaultID, episodeURL: url1), .member)

        // Actor-confirmed classification uses its own fresh context too.
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: selectedID
        )
        let containsDeleted = try await actor.containsEpisodeURL(url0)
        XCTAssertFalse(containsDeleted)
        // Removing an already-deleted entry and re-adding it must not trap.
        try await actor.remove(episodeURL: url0)
        try await actor.add(episodeURL: url0, to: .front)
        await index.refreshNow()
        XCTAssertEqual(index.membership(playlistID: selectedID, episodeURL: url0), .member)
    }

    func testAddingOverDuplicateEntriesKeepsOneWithoutReadingDeletedRows() async throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0, 1, 0], in: fixture.selectedPlaylist, fixture: fixture)
        let url0 = try XCTUnwrap(fixture.episodes[0].url)
        let actor = try PlaylistModelActor(
            modelContainer: fixture.container,
            storeManager: fixture.storeManager,
            playlistID: fixture.selectedPlaylist.id
        )

        try await actor.add(episodeURL: url0, to: .end)

        let orderedURLs = try await actor.orderedEpisodeURLs()
        XCTAssertEqual(orderedURLs, [fixture.episodes[1].url, url0].compactMap { $0 })
    }

    func testOnlyPlaylistSavesInvalidateTheMembershipIndex() throws {
        let fixture = try makeFixture(selectedPlaylistTitle: "Selected")
        try queueEpisodes([0], in: fixture.selectedPlaylist, fixture: fixture)
        let entryID = try XCTUnwrap(fixture.episodes[0].playlist?.first?.persistentModelID)
        let episodeID = fixture.episodes[0].persistentModelID
        let updated = ModelContext.NotificationKey.updatedIdentifiers.rawValue
        let deleted = ModelContext.NotificationKey.deletedIdentifiers.rawValue

        XCTAssertFalse(EpisodePlaylistMembershipIndex.saveTouchesMembership([updated: [episodeID]]))
        XCTAssertTrue(EpisodePlaylistMembershipIndex.saveTouchesMembership([deleted: [entryID]]))
        XCTAssertTrue(EpisodePlaylistMembershipIndex.saveTouchesMembership(nil))
    }

    struct Fixture {
        let container: ModelContainer
        let storeManager: ModelContainerManager
        let context: ModelContext
        let defaultPlaylist: Playlist
        let selectedPlaylist: Playlist
        let episodes: [Episode]
    }

    func makeDefaults() -> UserDefaults {
        let suiteName = "PlaylistModelActorPlaybackQueueTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func makeFixture(selectedPlaylistTitle: String) throws -> Fixture {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(
            for: Podcast.self,
            PodcastMetaData.self,
            Episode.self,
            EpisodeMetaData.self,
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
        let defaultPlaylist = Playlist.ensureDefaultQueue(in: context)
        let selectedPlaylist = Playlist()
        selectedPlaylist.title = selectedPlaylistTitle
        selectedPlaylist.deleteable = true
        selectedPlaylist.hidden = false
        selectedPlaylist.sortIndex = 1
        selectedPlaylist.kind = .manual
        context.insert(selectedPlaylist)

        let episodes = (0..<3).map { index in
            Episode(
                guid: "episode-\(index)",
                title: "Episode \(index)",
                url: URL(string: "https://example.com/episode-\(index).mp3")!,
                duration: 100
            )
        }
        episodes.forEach(context.insert)
        try context.save()

        // Durable queue writes go to private stores, never the host app's. A separate
        // runtime keeps its rebuild from UserState out of the graph under test.
        let storeManager = ModelContainerManager(
            runtimeContainer: try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true),
            userStateContainer: try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true),
            cacheContainer: try ModelContainerManager.makeCacheContainer(isStoredInMemoryOnly: true)
        )

        return Fixture(
            container: container,
            storeManager: storeManager,
            context: context,
            defaultPlaylist: defaultPlaylist,
            selectedPlaylist: selectedPlaylist,
            episodes: episodes
        )
    }

    func queueEpisodes(_ episodeIndexes: [Int], in playlist: Playlist, fixture: Fixture) throws {
        for (order, episodeIndex) in episodeIndexes.enumerated() {
            let entry = PlaylistEntry(episode: fixture.episodes[episodeIndex], order: order)
            fixture.context.insert(entry)
            entry.playlist = playlist
        }
        try fixture.context.save()
    }

    func fetchEpisode(url: URL, container: ModelContainer) throws -> Episode {
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.url == url }
        )
        return try XCTUnwrap(context.fetch(descriptor).first)
    }
}
