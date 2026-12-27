import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import UpNext

/// Restoring a library on a second device while iCloud is still delivering it.
final class LibraryRestoreProgressTests: XCTestCase {
    private let feed = URL(string: "https://example.com/feed.xml")!

    private func member(_ id: String, title: String? = nil, localKey: String? = nil) -> PlaylistRestoreMember {
        PlaylistRestoreMember(id: id, localKey: localKey, episodeTitle: title)
    }

    // MARK: Progress

    func testProgressUsesReportedTotalsUntilTheImportIsComplete() {
        var inputs = LibraryRestoreProgress.Inputs()
        inputs.expectation = .init(upNext: 10, subscriptions: 20)
        inputs.playableUpNext = 5
        inputs.savedUpNext = 6
        inputs.podcasts = 10
        inputs.historyEntries = 40

        var progress = LibraryRestoreProgress.derive(inputs)
        XCTAssertEqual(progress.categories.map(\.kind), [.upNext, .podcasts, .episodeLists, .listeningHistory])
        // The history total is unknown, so it is shown but not measured.
        XCTAssertNil(progress.categories.last?.expected)
        XCTAssertEqual(progress.fraction ?? -1, (0.5 + 0.5 + 0) / 3, accuracy: 0.001)

        inputs.hasFinishedImport = true
        inputs.savedUpNext = 6
        inputs.playableUpNext = 6
        inputs.loadedPodcasts = 10
        progress = LibraryRestoreProgress.derive(inputs)
        XCTAssertEqual(progress.fraction, 1)
    }

    func testProgressCompletesWhenTwoRecordsNameOnePodcast() {
        var inputs = LibraryRestoreProgress.Inputs()
        inputs.expectation = .init(subscriptions: 58)
        inputs.podcasts = 57
        inputs.loadedPodcasts = 57
        XCTAssertLessThan(LibraryRestoreProgress.derive(inputs).fraction ?? 1, 1)
        inputs.hasAllSubscriptions = true
        XCTAssertEqual(LibraryRestoreProgress.derive(inputs).fraction, 1)
    }

    func testApplyingTheImportIsRetriedWithIncreasingDelays() {
        XCTAssertEqual([0, 1, 2, 50].map(LibraryRestoreRetry.delay), [30, 30, 60, 300])
    }

    func testProgressIsUnknownWithoutAnyReportedTotal() {
        var inputs = LibraryRestoreProgress.Inputs()
        inputs.podcasts = 3
        inputs.episodeStates = 12
        XCTAssertNil(LibraryRestoreProgress.derive(inputs).fraction)
    }

    // MARK: Timings (DEBUG)

    func testTimelineKeepsFirstTimesAndAddsUpRepeatedWork() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        var timeline = LibraryRestoreTimeline(startedAt: start)
        timeline.reached(.fullImportApplied, at: start.addingTimeInterval(90))
        timeline.reached(.membershipReceived, at: start.addingTimeInterval(4))
        timeline.reached(.membershipReceived, at: start.addingTimeInterval(50))
        timeline.add(.podcastFeed, milliseconds: 1_000, items: 0)
        timeline.add(.podcastFeed, milliseconds: 3_000, items: 0)

        XCTAssertEqual(timeline.entries.map(\.milestone), [.membershipReceived, .fullImportApplied])
        XCTAssertEqual(timeline.entries.map(\.elapsed), [4, 90])
        XCTAssertEqual(timeline.entries.map(\.step), [4, 86])
        XCTAssertEqual(timeline.total(of: .podcastFeed)?.runs, 2)
        XCTAssertEqual(timeline.total(of: .podcastFeed)?.longestMilliseconds, 3_000)
        // Podcasts are still loading, so there is more to record.
        XCTAssertFalse(timeline.isComplete)
        timeline.reached(.restoreFinished, at: start.addingTimeInterval(95))
        XCTAssertTrue(timeline.isComplete)

        let decoded = try JSONDecoder().decode(LibraryRestoreTimeline.self, from: JSONEncoder().encode(timeline))
        XCTAssertEqual(decoded, timeline)
    }

    // MARK: Up Next preview

    func testPreviewFillsPlacesOnlyUntilTheImportIsComplete() {
        let preview = [member("a", title: "A"), member("b", title: "B"), member("c", title: "C")]
        let delivered = [member("b", localKey: "b"), member("d")]

        let during = SavedUpNextPreview.merge(delivered: delivered, preview: preview, isImportComplete: false)
        XCTAssertEqual(during.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(during[1].localKey, "b")

        let after = SavedUpNextPreview.merge(delivered: delivered, preview: preview, isImportComplete: true)
        XCTAssertEqual(after.map(\.id), ["b", "d"])
    }

    func testMemberThatBecameLocalIsNotShownTwice() {
        let rows = QueueRestoreRows.merge(localKeys: ["b"], members: [member("a"), member("b"), member("c")])
        XCTAssertEqual(rows, [.placeholder(member("a")), .local(0), .placeholder(member("c"))])
    }

    // MARK: Snapshot

    @MainActor
    func testSnapshotKeepsOrderAndLeavesOutPrivateFeeds() throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let privateFeed = URL(string: "https://example.com/members.xml")!
        for (url, kind) in [(feed, nil), (privateFeed, PodcastAccessKind.privateURL.rawValue)] {
            let podcast = Podcast(feed: url)
            podcast.title = "Show"
            podcast.metaData?.isSubscribed = true
            podcast.metaData?.accessKindRawValue = kind
            library.mainContext.insert(podcast)
            for index in 0..<2 {
                let episode = Episode(
                    guid: "\(url.lastPathComponent)-\(index)", title: "Episode \(index)",
                    publishDate: .now, url: url.appending(path: "\(index).mp3")
                )
                library.mainContext.insert(episode)
                episode.podcast = podcast
                userState.mainContext.insert(PlaylistEntrySync(
                    playlistID: Playlist.upNextMembershipID, feedURL: url.absoluteString,
                    episodeID: "guid:\(url.lastPathComponent)-\(index)", sortIndex: 1 - index
                ))
            }
        }
        try library.mainContext.save()
        try userState.mainContext.save()

        let snapshot = try LibraryRestoreSnapshot.make(library: library, userState: userState, resetGeneration: 3)
        XCTAssertEqual(snapshot.upNext.map(\.episodeTitle), ["Episode 1", "Episode 0"])
        XCTAssertEqual(snapshot.upNextMembers, 4)
        XCTAssertEqual(snapshot.subscriptions, 2)

        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(LibraryRestoreSnapshotStore.decode(data, appliedGeneration: 3), snapshot)
        XCTAssertNil(LibraryRestoreSnapshotStore.decode(data, appliedGeneration: 4))
        XCTAssertFalse(snapshot.isWorthPublishing(over: snapshot))
    }

    // MARK: Partial import

    @MainActor
    func testArrivingMembershipIsShownAndLaterCorrectedByOlderRecords() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feed)
        userState.mainContext.insert(SubscriptionSync(
            feedURL: feedKey, updatedAt: Date(timeIntervalSince1970: 2_000)
        ))
        userState.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID, feedURL: feedKey, episodeID: "guid:one", sortIndex: 0
        ))
        try userState.mainContext.save()

        var result = await ModelContainerManager.applyArrivingMembership(library: library, userState: userState)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.playlistFeedsToBootstrap.count, 1)
        XCTAssertEqual(try ModelContext(library).fetch(FetchDescriptor<Podcast>()).count, 1)

        // iCloud delivers an older subscription after the newer one.
        userState.mainContext.insert(SubscriptionSync(
            feedURL: "https://example.com/older.xml", updatedAt: Date(timeIntervalSince1970: 1_000)
        ))
        try userState.mainContext.save()
        result = await ModelContainerManager.applyArrivingMembership(library: library, userState: userState)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(try ModelContext(library).fetch(FetchDescriptor<Podcast>()).count, 2)
    }

    @MainActor
    func testUnreadableRecordsDoNotBlockTheRestore() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let playlistID = UUID().uuidString
        userState.mainContext.insert(SubscriptionSync(feedURL: "https://example.com/feed.xml"))
        // The same podcast, saved by another device with a different spelling.
        userState.mainContext.insert(SubscriptionSync(feedURL: "http://example.com/feed.xml/"))
        userState.mainContext.insert(PodcastPreferenceSync(feedURL: ""))
        for (id, title) in [("not-a-uuid", "Broken"), (playlistID, "Good")] {
            userState.mainContext.insert(PlaylistSync(
                id: id, title: title, symbolName: "list.bullet", sortIndex: 1, kindRawValue: "manual"
            ))
        }
        try userState.mainContext.save()

        let result = await StoreSplitUserStateImporter.apply(
            legacyContainer: library, userStateContainer: userState,
            projectListeningHistoryToLegacy: false,
            changedStreams: [.subscriptions, .playlists, .playlistEntries, .preferences],
            cursorSuiteName: nil, preparesPlaylistMembership: false
        )
        XCTAssertEqual(result.failed, 0)
        let context = ModelContext(library)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Podcast>()).count, 1)
        let titles = try context.fetch(FetchDescriptor<Playlist>()).map(\.title)
        XCTAssertTrue(titles.contains("Good"))
        XCTAssertFalse(titles.contains("Broken"))
    }

    func testResettingCursorsMakesOlderRecordsEligibleAgain() throws {
        let suite = "LibraryRestoreProgressTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let newest: [StoreSplitUserStateStream: StoreSplitUserStateChangeSnapshot] = [
            .subscriptions: .init(date: Date(timeIntervalSince1970: 200), recordIDsAtTimestamp: ["newest"])
        ]
        StoreSplitImportCursorStore.commit(newest, streams: [.subscriptions], defaults: defaults)
        // An older record arriving now leaves the newest one unchanged.
        XCTAssertTrue(StoreSplitImportCursorStore.changedStreams(
            current: newest, force: false, defaults: defaults
        ).isEmpty)
        StoreSplitImportCursorStore.reset(defaults: defaults)
        XCTAssertEqual(StoreSplitImportCursorStore.changedStreams(
            current: newest, force: false, defaults: defaults
        ), [.subscriptions])
    }

    func testOnlySubscribedOrKnownUnsubscribedFeedsLoadEarly() {
        let arriving = URL(string: "https://example.com/arriving.xml")!
        let unsubscribed = URL(string: "https://example.com/unsubscribed.xml")!
        let feeds = [feed, arriving, unsubscribed]
        XCTAssertEqual(
            LibraryRestoreFeedSelection.ready(feeds, subscribed: [feed], listed: [feed, arriving]),
            [feed, unsubscribed]
        )
        XCTAssertEqual(LibraryRestoreFeedSelection.ready(feeds, subscribed: [feed], listed: nil), [feed])
    }

    // MARK: Subscription details

    @MainActor
    func testManifestDetailsNeverCreateOrResubscribe() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let unsubscribedFeed = URL(string: "https://example.com/unsubscribed.xml")!
        for (url, isSubscribed) in [(feed, true), (unsubscribedFeed, false)] {
            let podcast = Podcast(feed: url)
            podcast.metaData?.isSubscribed = isSubscribed
            library.mainContext.insert(podcast)
        }
        try library.mainContext.save()
        let manifest = SubscriptionManifest(entries: [
            .init(feedURL: feed.absoluteString, title: "Saved Title", artworkURL: "https://example.com/art.jpg"),
            .init(feedURL: unsubscribedFeed.absoluteString, title: "Removed"),
            .init(feedURL: "https://example.com/unknown.xml", title: "Unknown")
        ])

        let filled = await SubscriptionManifestModelActor(modelContainer: library)
            .fillUnreadSubscriptionDetails(from: manifest)

        XCTAssertEqual(filled, 1)
        let podcasts = try ModelContext(library).fetch(FetchDescriptor<Podcast>())
        XCTAssertEqual(podcasts.count, 2)
        XCTAssertEqual(podcasts.first { $0.feed == feed }?.title, "Saved Title")
        XCTAssertEqual(podcasts.first { $0.feed == feed }?.imageURL?.absoluteString, "https://example.com/art.jpg")
        XCTAssertEqual(podcasts.first { $0.feed == unsubscribedFeed }?.metaData?.isSubscribed, false)
    }

    // MARK: Direct iCloud fetch

    private func record(_ type: String, _ fields: [String: any CKRecordValueProtocol]) -> CKRecord {
        let record = CKRecord(recordType: "CD_\(type)", recordID: .init(
            recordName: UUID().uuidString, zoneID: CloudUserStateFetch.zoneID
        ))
        record["CD_entityName"] = type
        for (name, value) in fields { record["CD_\(name)"] = value }
        return record
    }

    @MainActor
    func testFetchedRecordsRestoreTheLibraryWithoutTouchingUserState() async throws {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let fetched = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feed)
        let old = Date(timeIntervalSince1970: 1_000)
        func entry(_ guid: String) -> CKRecord {
            record("PlaylistEntrySync", [
                "id": StableIdentityKey.make(Playlist.upNextMembershipID, feedKey, "guid:\(guid)"),
                "playlistID": Playlist.upNextMembershipID, "feedURL": feedKey,
                "episodeID": "guid:\(guid)", "sortIndex": 0, "isDeleted": 0, "addedAt": old, "updatedAt": old
            ])
        }
        try CloudUserStateFetch.insert([
            record("SubscriptionSync", ["id": feedKey, "feedURL": feedKey, "isSubscribed": 1,
                                        "subscribedAt": old, "updatedAt": old]),
            record("Episode", ["title": "Record of the former library sync"]),
            entry("kept"), entry("removed")
        ], into: fetched)
        XCTAssertEqual(LibraryRestoreArrival.read(userState: fetched).membership.playlistEntries, 2)

        // Removed on this device while Core Data is still importing.
        userState.mainContext.insert(PlaylistEntrySync(
            playlistID: Playlist.upNextMembershipID, feedURL: feedKey, episodeID: "guid:removed",
            sortIndex: 0, isDeleted: true, deletedAt: .now
        ))
        try userState.mainContext.save()
        try CloudUserStateFetch.addLocalChanges(from: userState, to: fetched)

        let podcast = Podcast(feed: feed)
        library.mainContext.insert(podcast)
        for guid in ["kept", "removed"] {
            let episode = Episode(guid: guid, title: guid, publishDate: .now, url: feed.appending(path: guid))
            library.mainContext.insert(episode)
            episode.podcast = podcast
        }
        try library.mainContext.save()

        let result = await ModelContainerManager.applyArrivingMembership(library: library, userState: fetched)
        XCTAssertEqual(result.failed, 0)
        let context = ModelContext(library)
        XCTAssertEqual(try context.fetch(FetchDescriptor<PlaylistEntry>()).compactMap { $0.episode?.guid }, ["kept"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Podcast>()).map { $0.metaData?.isSubscribed }, [true])
        // Nothing may be written back, or Core Data would export duplicates.
        XCTAssertEqual(try ModelContext(userState).fetchCount(FetchDescriptor<PlaylistEntrySync>()), 1)
        XCTAssertEqual(try ModelContext(userState).fetchCount(FetchDescriptor<SubscriptionSync>()), 0)
    }

    func testRestoreSettlesFromFetchedStateWhileTheImportStillRuns() {
        var inputs = LibraryBootstrapPhase.Inputs()
        inputs.isInitialRestorePending = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .checkingICloud)
        inputs.hasRestoredCloudState = true
        inputs.totalFeeds = 2
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .loadingPodcasts(completed: 0, total: 2))
        inputs.hasFinishedLoadingFeeds = true
        XCTAssertEqual(LibraryBootstrapPhase.derive(inputs), .settled)
    }
}
