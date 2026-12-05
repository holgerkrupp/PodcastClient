import SwiftData
import XCTest
@testable import UpNext

/// Canonical playlist membership (#542, `Documentation/UpNextMembership.md`).
/// Regression cases for the 15/33 stale dev state, seeds, retries, settings,
/// partial devices, two-device edits, tombstones and re-adds. Physical-device
/// validation is tracked under #291.
@MainActor
final class UpNextMembershipTests: XCTestCase {
    private let feedURL = "https://example.com/membership.xml"
    private let t1 = Date(timeIntervalSince1970: 1_000)
    private let t2 = Date(timeIntervalSince1970: 2_000)
    private let t3 = Date(timeIntervalSince1970: 3_000)

    // MARK: Legacy boundary

    func testFifteenCanonicalMembersIgnoreEighteenStaleLegacyRecords() async throws {
        let state = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(state)
        context.insert(MembershipFixture.upNextHeader())
        context.insert(PlaylistSync(
            id: Playlist.defaultQueueSyncID,
            title: Playlist.defaultQueueTitle,
            symbolName: Playlist.defaultQueueSymbolName,
            sortIndex: 0,
            kindRawValue: Playlist.Kind.manual.rawValue,
            updatedAt: t3
        ))
        for index in 0..<33 {
            let episodeID = "guid:e\(index)"
            if index < 15 {
                context.insert(PlaylistEntrySync(
                    playlistID: Playlist.upNextMembershipID, feedURL: feedURL, episodeID: episodeID,
                    sortIndex: index, addedAt: t1, updatedAt: t1
                ))
            }
            // Stale legacy records, newer than the canonical ones.
            context.insert(QueueEntrySync(feedURL: feedURL, episodeID: episodeID, sortIndex: index, updatedAt: t3))
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.defaultQueueSyncID, feedURL: feedURL, episodeID: episodeID,
                sortIndex: index, updatedAt: t3
            ))
        }
        try context.save()

        XCTAssertEqual(try MembershipFixture.effectiveEpisodeIDs(in: state), (0..<15).map { "guid:e\($0)" })
        let upNext = Playlist()
        XCTAssertEqual(PlaylistMembershipResolver.aliasIDs(for: upNext), [Playlist.upNextMembershipID])

        // Already seeded: the legacy records are never imported again.
        let library = try makeLibrary(queued: [])
        await UpNextMembershipSeed.runIfNeeded(
            libraryContainer: library, userStateContainer: state, libraryOrigin: nil
        )
        XCTAssertEqual(try MembershipFixture.effective(in: state).count, 15)
        XCTAssertEqual(try MembershipFixture.records(in: state).count, 15)
    }

    func testUpgradedInstallSeedOutranksAnEarlierLegacyDerivedSeed() async throws {
        let state = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(state)
        // 33 legacy references; the upgraded phone shows only 15 of them.
        for index in 0..<33 {
            context.insert(QueueEntrySync(
                feedURL: feedURL, episodeID: "guid:e\(index)", sortIndex: index, addedAt: t1, updatedAt: t1
            ))
        }
        try context.save()

        // A fresh device ran first and seeded from the legacy records.
        let legacySeed = try UpNextMembershipSeed.seedFromLegacyRecords(userStateContainer: state)
        XCTAssertEqual(legacySeed.seededCount, 33)
        XCTAssertEqual(try MembershipFixture.effective(in: state).count, 33)

        // The upgraded phone replaces it with its visible queue, newest first.
        let visible = (0..<15).reversed().map { "e\($0)" }
        let library = try makeLibrary(queued: visible)
        let report = try await UpNextMembershipSeed.replaceWithLocalQueue(
            libraryContainer: library, userStateContainer: state, date: t3
        )
        XCTAssertEqual(report.seededCount, 15)
        XCTAssertEqual(report.tombstonedCount, 18)
        XCTAssertEqual(try MembershipFixture.effectiveEpisodeIDs(in: state), visible.map { "guid:\($0)" })

        // A later legacy-derived seed attempt is a no-op once canonical exists.
        await UpNextMembershipSeed.runIfNeeded(
            libraryContainer: try makeLibrary(queued: []), userStateContainer: state, libraryOrigin: nil
        )
        XCTAssertEqual(try MembershipFixture.effectiveEpisodeIDs(in: state), visible.map { "guid:\($0)" })
    }

    // MARK: Retries

    func testRetriedRemovalWithLocalRowAlreadyGoneStaysATombstone() async throws {
        let state = try makeCanonical(["a", "b"], at: t1)
        // The local row was deleted before the commit; the retry carries the
        // original intent and an order that no longer contains it.
        let removal = MembershipFixture.change(order: [identity("b")], removals: [identity("a")], date: t2)
        try await MembershipFixture.apply(removal, to: state)
        try await MembershipFixture.apply(removal, to: state)

        XCTAssertEqual(try MembershipFixture.effectiveEpisodeIDs(in: state), ["guid:b"])
        let rows = try MembershipFixture.records(in: state).filter { $0.episodeID == "guid:a" }
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].isDeleted)
        XCTAssertEqual(rows[0].updatedAt, t2, "a replay keeps the original intent date")

        // A removal of a member this store has never seen still records intent.
        try await MembershipFixture.apply(
            MembershipFixture.change(order: [], removals: [identity("never-synced")], date: t2), to: state
        )
        XCTAssertTrue(try XCTUnwrap(
            MembershipFixture.records(in: state).first { $0.episodeID == "guid:never-synced" }
        ).isDeleted)
    }

    func testDelayedRetryOlderThanANewerReAddDoesNotWin() async throws {
        let state = try makeCanonical(["a", "x"], at: t1)
        // Another device re-added x at t3 ...
        try await MembershipFixture.apply(MembershipFixture.change(
            order: [identity("a"), identity("x")], upserts: [(identity("x"), t3)], date: t3
        ), to: state)
        // ... before this device's removal from t2 finally commits.
        try await MembershipFixture.apply(MembershipFixture.change(
            order: [identity("a")], removals: [identity("x")], date: t2
        ), to: state)

        XCTAssertEqual(try MembershipFixture.effectiveEpisodeIDs(in: state), ["guid:a", "guid:x"])
        let x = try XCTUnwrap(MembershipFixture.effective(in: state).first { $0.episodeID == "guid:x" })
        XCTAssertEqual(x.addedAt, t3)
    }

    // MARK: Settings

    func testSettingsOnlyPublishLeavesEntriesUntouched() async throws {
        let state = try makeCanonical(["a", "b", "c"], at: t1)
        let before = try snapshot(state)
        // The local projection is divergent (missing b, reordered).
        let library = try makeLibrary(queued: ["c", "a"])
        let queue = try XCTUnwrap(Playlist.existingDefaultQueue(in: library.mainContext))
        queue.autoDownloadEnabled = true
        try library.mainContext.save()

        try StoreSplitPlaylistSyncCoordinator.publishSettings(queue, userStateContainer: state)

        XCTAssertEqual(try snapshot(state), before)
        XCTAssertEqual(try MembershipFixture.effectiveEpisodeIDs(in: state), ["guid:a", "guid:b", "guid:c"])
        let header = try XCTUnwrap(ModelContext(state).fetch(FetchDescriptor<PlaylistSync>())
            .first { $0.id == Playlist.upNextMembershipID })
        XCTAssertTrue(header.autoDownloadEnabled)
    }

    // MARK: Partial device

    func testPartialDeviceEditsKeepUnresolvedMembersInPlace() async throws {
        let state = try makeCanonical(["a", "b", "c", "d", "e"], at: t1)
        // This device resolved only a, c and e.
        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["a", "c", "x", "e"]), upserts: [(identity("x"), t2)], date: t2
        ), to: state)
        XCTAssertEqual(try names(state), ["a", "b", "c", "x", "d", "e"])

        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["e", "a", "c", "x"]), upserts: [(identity("e"), t1)], date: t3
        ), to: state)
        XCTAssertEqual(try names(state), ["e", "a", "b", "c", "x", "d"])

        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["e", "a", "c", "x", "y"]), upserts: [(identity("y"), t3)], date: t3
        ), to: state)
        XCTAssertEqual(try names(state), ["e", "a", "b", "c", "x", "d", "y"])

        // Unresolved members were never restated.
        for name in ["b", "d"] {
            let row = try XCTUnwrap(MembershipFixture.records(in: state).first { $0.episodeID == "guid:\(name)" })
            XCTAssertEqual(row.updatedAt, t1)
            XCTAssertFalse(row.isDeleted)
        }
    }

    // MARK: Two devices

    func testTwoDeviceAddRemoveReorderConverges() async throws {
        let deviceA = try makeCanonical(["a", "b", "c", "d"], at: t1)
        let deviceB = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        copyRecords(from: deviceA, to: deviceB)

        // A: remove b, append x.
        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["a", "c", "d", "x"]), upserts: [(identity("x"), t2)], removals: [identity("b")], date: t2
        ), to: deviceA)
        // B (offline meanwhile): move d to the front, remove c.
        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["d", "a", "b"]), upserts: [(identity("d"), t1)], removals: [identity("c")], date: t3
        ), to: deviceB)

        // CloudKit delivers each device's records to the other.
        let fromA = try MembershipFixture.records(in: deviceA).map(clone)
        let fromB = try MembershipFixture.records(in: deviceB).map(clone)
        insert(fromA, into: deviceB)
        insert(fromB, into: deviceA)

        XCTAssertEqual(try names(deviceA), ["d", "a", "x"])
        XCTAssertEqual(try names(deviceB), try names(deviceA))
    }

    // MARK: Tombstones

    func testTombstoneThenDeliberateReAdd() async throws {
        let state = try makeCanonical(["a", "x"], at: t1)
        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["a"]), removals: [identity("x")], date: t2
        ), to: state)
        XCTAssertEqual(try names(state), ["a"])

        try await MembershipFixture.apply(MembershipFixture.change(
            order: ids(["a", "x"]), upserts: [(identity("x"), t3)], date: t3
        ), to: state)
        XCTAssertEqual(try names(state), ["a", "x"])
        let rows = try MembershipFixture.records(in: state).filter { $0.episodeID == "guid:x" }
        XCTAssertEqual(rows.count, 1, "a re-add rewrites the identity's record")
        XCTAssertFalse(rows[0].isDeleted)
        XCTAssertNil(rows[0].deletedAt)
        XCTAssertEqual(rows[0].addedAt, t3)
    }

    func testEqualTimestampsPickTheSameWinnerInAnyDeliveryOrder() throws {
        let spellingA = feedURL
        let spellingB = "https://EXAMPLE.com/membership.xml/"
        func records() -> [PlaylistEntrySync] {
            [
                PlaylistEntrySync(playlistID: Playlist.upNextMembershipID, feedURL: spellingA, episodeID: "guid:z",
                                  sortIndex: 0, updatedAt: t2),
                PlaylistEntrySync(playlistID: Playlist.upNextMembershipID, feedURL: spellingB, episodeID: "guid:z",
                                  sortIndex: 0, isDeleted: true, deletedAt: t2, updatedAt: t2)
            ]
        }
        let ids = records().map(\.id)
        XCTAssertNotEqual(ids[0], ids[1])
        let activeWins = ids[0] < ids[1]
        for delivery in [records(), Array(records().reversed())] {
            let state = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
            insert(delivery, into: state)
            XCTAssertEqual(try MembershipFixture.effective(in: state).count, activeWins ? 1 : 0)
        }
    }

    // MARK: Fixtures

    private func identity(_ name: String) -> EpisodeStableIdentity {
        EpisodeStableIdentity(feedURL: feedURL, episodeID: "guid:\(name)")
    }

    private func ids(_ names: [String]) -> [EpisodeStableIdentity] {
        names.map(identity)
    }

    private func names(_ state: ModelContainer) throws -> [String] {
        try MembershipFixture.effectiveEpisodeIDs(in: state).map { String($0.dropFirst("guid:".count)) }
    }

    /// Canonical Up Next written once, in order, by explicit adds.
    private func makeCanonical(_ names: [String], at date: Date) throws -> ModelContainer {
        let state = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(state)
        context.insert(MembershipFixture.upNextHeader())
        try context.save()
        try StoreSplitPlaylistTransaction(modelContext: ModelContext(state)).apply(MembershipFixture.change(
            order: ids(names), upserts: names.map { (identity($0), date) }, date: date
        ))
        XCTAssertEqual(try self.names(state), names)
        return state
    }

    /// A library whose Up Next shows `queued` in this order.
    private func makeLibrary(queued: [String]) throws -> ModelContainer {
        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = library.mainContext
        let podcast = Podcast(feed: URL(string: feedURL)!)
        context.insert(podcast)
        let queue = Playlist.ensureDefaultQueue(in: context)
        for (index, name) in queued.enumerated() {
            let episode = Episode(guid: name, title: name, url: URL(string: "https://example.com/\(name).mp3")!,
                                  podcast: podcast)
            context.insert(episode)
            let entry = PlaylistEntry(episode: episode, order: index)
            entry.dateAdded = t1
            context.insert(entry)
            entry.playlist = queue
        }
        try context.save()
        XCTAssertEqual(
            queue.ordered.compactMap { $0.episode?.stableEpisodeIdentity.episodeID },
            queued.map { "guid:\($0)" },
            "fixture identities must match the canonical ones"
        )
        return library
    }

    private struct Row: Equatable {
        let id: String
        let sortIndex: Int
        let addedAt: Date
        let updatedAt: Date
        let isDeleted: Bool
    }

    private func snapshot(_ state: ModelContainer) throws -> [Row] {
        try MembershipFixture.records(in: state)
            .map { Row(id: $0.id, sortIndex: $0.sortIndex, addedAt: $0.addedAt, updatedAt: $0.updatedAt,
                       isDeleted: $0.isDeleted) }
            .sorted { $0.id < $1.id }
    }

    private func clone(_ record: PlaylistEntrySync) -> PlaylistEntrySync {
        PlaylistEntrySync(
            playlistID: record.playlistID, feedURL: record.feedURL, episodeID: record.episodeID,
            sortIndex: record.sortIndex, addedAt: record.addedAt, isDeleted: record.isDeleted,
            deletedAt: record.deletedAt, updatedAt: record.updatedAt, sourceDeviceID: record.sourceDeviceID
        )
    }

    private func copyRecords(from source: ModelContainer, to destination: ModelContainer) {
        let context = ModelContext(destination)
        for header in (try? ModelContext(source).fetch(FetchDescriptor<PlaylistSync>())) ?? [] {
            context.insert(PlaylistSync(
                id: header.id, title: header.title, symbolName: header.symbolName, sortIndex: header.sortIndex,
                kindRawValue: header.kindRawValue, updatedAt: header.updatedAt
            ))
        }
        try? context.save()
        insert(((try? MembershipFixture.records(in: source)) ?? []).map(clone), into: destination)
    }

    /// Adds records as separate rows, as CloudKit does for rows without a
    /// unique constraint; the resolver picks the newest per identity.
    private func insert(_ records: [PlaylistEntrySync], into container: ModelContainer) {
        let context = ModelContext(container)
        for record in records { context.insert(record) }
        XCTAssertNoThrow(try context.save())
    }
}
