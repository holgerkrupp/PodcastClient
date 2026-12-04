import SwiftData
import XCTest
@testable import UpNext

/// Non-authoritative playlist publishes merge one device's local sequence into
/// the stored membership instead of rewriting it (#542).
final class StoreSplitPlaylistMergeTests: XCTestCase {
    private let feedURL = "https://example.com/merge-feed.xml"
    private let addedAt = Date(timeIntervalSince1970: 500)
    private let storedAt = Date(timeIntervalSince1970: 1_000)
    private let publishedAt = Date(timeIntervalSince1970: 3_000)

    // MARK: Partial device

    @MainActor
    func testPartialDeviceSnapshotKeepsMissingMembersAndWritesNothing() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])

        try publish(["a", "c", "e"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["a", "b", "c", "d", "e"])
        try assertUntouched(["a", "b", "c", "d", "e"], in: container)
    }

    @MainActor
    func testRepublishingIdenticalSnapshotWritesNothing() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])

        try publish(["a", "b", "c", "d", "e"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["a", "b", "c", "d", "e"])
        try assertUntouched(["a", "b", "c", "d", "e"], in: container)
    }

    @MainActor
    func testPartialDeviceAddingToTheFrontWritesOnlyTheNewEntry() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])

        try publish(["x", "a", "c", "e"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["x", "a", "b", "c", "d", "e"])
        try assertUntouched(["a", "b", "c", "d", "e"], in: container)
        try assertWritten("x", in: container)
    }

    @MainActor
    func testPartialDeviceMovingAnEntryWritesOnlyTheMovedEntry() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])

        try publish(["e", "a", "c"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["e", "a", "b", "c", "d"])
        try assertUntouched(["a", "b", "c", "d"], in: container)
        try assertWritten("e", in: container)
    }

    @MainActor
    func testInsertWithoutRoomRenumbersOnlyRowsWhoseIndexChanged() throws {
        let container = try makeStoredQueue(["a", "b", "c"])

        try publish(["a", "x", "b", "c"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["a", "x", "b", "c"])
        try assertUntouched(["a"], in: container)
        for episode in ["x", "b", "c"] {
            try assertWritten(episode, in: container)
        }
        let indices = try queueRows(in: container).mapValues(\.sortIndex)
        XCTAssertEqual(indices, ["a": 0, "x": 1, "b": 2, "c": 3])
    }

    @MainActor
    func testNewerRemoteActiveEntryKeepsItsPosition() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])
        // Another device moved e to the front after this snapshot was taken.
        let context = ModelContext(container)
        let later = publishedAt.addingTimeInterval(1_000)
        for row in try context.fetch(FetchDescriptor<QueueEntrySync>()) where row.episodeID == "guid:e" {
            row.sortIndex = -1
            row.updatedAt = later
        }
        for row in try context.fetch(FetchDescriptor<PlaylistEntrySync>()) where row.episodeID == "guid:e" {
            row.sortIndex = -1
            row.updatedAt = later
        }
        try context.save()

        try publish(["a", "b", "c", "d", "e"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["e", "a", "b", "c", "d"])
        try assertUntouched(["a", "b", "c", "d"], in: container)
        XCTAssertEqual(try queueRows(in: container)["e"]?.updatedAt, later)
    }

    // MARK: Tombstones

    @MainActor
    func testNewerRemoteTombstoneIsNotRevived() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])
        let removedAt = publishedAt.addingTimeInterval(1_000)
        try tombstone("c", at: removedAt, in: container)

        try publish(["a", "b", "c", "d", "e"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["a", "b", "d", "e"])
        let row = try XCTUnwrap(try queueRows(in: container)["c"])
        XCTAssertTrue(row.isDeleted)
        XCTAssertEqual(row.deletedAt, removedAt)
        try assertUntouched(["a", "b", "d", "e"], in: container)
    }

    @MainActor
    func testOlderTombstoneStaysWhenSnapshotEntryWasAddedBeforeTheRemoval() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])
        let removedAt = Date(timeIntervalSince1970: 2_000)
        try tombstone("c", at: removedAt, in: container)

        // addedAt (500) <= deletedAt (2000): the device simply has not seen the removal.
        try publish(["a", "b", "c", "d", "e"], to: container)

        XCTAssertEqual(try effectiveOrder(in: container), ["a", "b", "d", "e"])
        let row = try XCTUnwrap(try queueRows(in: container)["c"])
        XCTAssertTrue(row.isDeleted)
        XCTAssertEqual(row.updatedAt, removedAt)
    }

    @MainActor
    func testOlderTombstoneIsRevivedByAReAddAfterTheRemoval() throws {
        let container = try makeStoredQueue(["a", "b", "c", "d", "e"])
        let removedAt = Date(timeIntervalSince1970: 2_000)
        try tombstone("c", at: removedAt, in: container)

        let readdedAt = Date(timeIntervalSince1970: 2_500)
        try publish(
            ["a", "b", "c", "d", "e"],
            addedAt: ["c": readdedAt],
            to: container
        )

        XCTAssertEqual(try effectiveOrder(in: container), ["a", "b", "c", "d", "e"])
        try assertUntouched(["a", "b", "d", "e"], in: container)
        try assertWritten("c", in: container)
        let row = try XCTUnwrap(try queueRows(in: container)["c"])
        XCTAssertFalse(row.isDeleted)
        XCTAssertNil(row.deletedAt)
        XCTAssertEqual(row.addedAt, readdedAt)
    }

    // MARK: Helpers

    func testLongestIncreasingRun() {
        XCTAssertEqual(StoreSplitPlaylistTransaction.longestIncreasingRun([]), [])
        XCTAssertEqual(StoreSplitPlaylistTransaction.longestIncreasingRun([7]), [0])
        XCTAssertEqual(StoreSplitPlaylistTransaction.longestIncreasingRun([0, 1, 2, 3]), [0, 1, 2, 3])
        XCTAssertEqual(StoreSplitPlaylistTransaction.longestIncreasingRun([4, 0, 2]), [1, 2])
        XCTAssertEqual(StoreSplitPlaylistTransaction.longestIncreasingRun([3, 2, 1]).count, 1)
        // Strictly increasing: duplicates do not extend the run.
        XCTAssertEqual(StoreSplitPlaylistTransaction.longestIncreasingRun([1, 1, 1]).count, 1)

        let values = [2, 0, 3, 1, 4, 5]
        let run = StoreSplitPlaylistTransaction.longestIncreasingRun(values)
        XCTAssertEqual(run.count, 4)
        XCTAssertEqual(run, run.sorted())
        let picked = run.map { values[$0] }
        XCTAssertEqual(picked, picked.sorted())
        XCTAssertEqual(Set(picked).count, picked.count)
    }

    func testSortIndices() {
        func indices(_ merged: [String], stored: [String: Int], changed: Set<String> = []) -> [Int] {
            StoreSplitPlaylistTransaction.sortIndices(
                for: merged,
                storedIndex: { stored[$0] },
                isFixed: { changed.contains($0) == false }
            )
        }

        // Everything fixed keeps its stored index, gaps included.
        XCTAssertEqual(indices(["a", "b", "c"], stored: ["a": 0, "b": 5, "c": 9]), [0, 5, 9])
        // Front insert goes below the first fixed index.
        XCTAssertEqual(indices(["x", "a", "b"], stored: ["a": 0, "b": 1], changed: ["x"]), [-1, 0, 1])
        XCTAssertEqual(indices(["x", "y", "a"], stored: ["a": 5], changed: ["x", "y"]), [3, 4, 5])
        // Insert into a gap takes the first free slots.
        XCTAssertEqual(indices(["a", "x", "y", "b"], stored: ["a": 0, "b": 4], changed: ["x", "y"]), [0, 1, 2, 4])
        // Trailing insert follows the last fixed index.
        XCTAssertEqual(indices(["a", "x"], stored: ["a": 3], changed: ["x"]), [3, 4])
        // Only new entries.
        XCTAssertEqual(indices(["x", "y"], stored: [:], changed: ["x", "y"]), [0, 1])
        // A changed entry with a stored index does not pin its own slot.
        XCTAssertEqual(indices(["e", "a", "b"], stored: ["a": 0, "b": 1, "e": 4], changed: ["e"]), [-1, 0, 1])
        // No room between fixed neighbours: fall back to 0..<n.
        XCTAssertEqual(indices(["a", "x", "b"], stored: ["a": 0, "b": 1], changed: ["x"]), [0, 1, 2])
        XCTAssertEqual(indices(["a", "x", "y", "b"], stored: ["a": 0, "b": 2], changed: ["x", "y"]), [0, 1, 2, 3])
        // Fixed members out of order: fall back to 0..<n.
        XCTAssertEqual(indices(["a", "b"], stored: ["a": 3, "b": 1]), [0, 1])
        XCTAssertEqual(indices([], stored: [:]), [])
    }

    // MARK: Fixtures

    private func identity(_ name: String) -> EpisodeStableIdentity {
        EpisodeStableIdentity(feedURL: feedURL, episodeID: "guid:\(name)")
    }

    private func name(ofEpisodeID episodeID: String) -> String {
        String(episodeID.dropFirst("guid:".count))
    }

    /// A default queue whose members were all written long ago, in order.
    @MainActor
    private func makeStoredQueue(_ names: [String]) throws -> ModelContainer {
        let container = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        context.insert(PlaylistSync(
            id: Playlist.defaultQueueSyncID,
            title: Playlist.defaultQueueTitle,
            symbolName: Playlist.defaultQueueSymbolName,
            sortIndex: 0,
            kindRawValue: Playlist.Kind.manual.rawValue,
            updatedAt: storedAt
        ))
        for (index, name) in names.enumerated() {
            let identity = identity(name)
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.defaultQueueSyncID,
                feedURL: identity.feedURL,
                episodeID: identity.episodeID,
                sortIndex: index,
                addedAt: addedAt,
                updatedAt: storedAt,
                sourceDeviceID: "other-device"
            ))
            context.insert(QueueEntrySync(
                feedURL: identity.feedURL,
                episodeID: identity.episodeID,
                sortIndex: index,
                addedAt: addedAt,
                updatedAt: storedAt,
                sourceDeviceID: "other-device"
            ))
        }
        try context.save()
        return container
    }

    @MainActor
    private func tombstone(_ name: String, at date: Date, in container: ModelContainer) throws {
        let context = ModelContext(container)
        let episodeID = identity(name).episodeID
        for row in try context.fetch(FetchDescriptor<PlaylistEntrySync>()) where row.episodeID == episodeID {
            row.isDeleted = true
            row.deletedAt = date
            row.updatedAt = date
        }
        for row in try context.fetch(FetchDescriptor<QueueEntrySync>()) where row.episodeID == episodeID {
            row.isDeleted = true
            row.deletedAt = date
            row.updatedAt = date
        }
        try context.save()
    }

    /// Publishes a compacted local sequence the way a device does.
    @MainActor
    private func publish(
        _ names: [String],
        addedAt overrides: [String: Date] = [:],
        to container: ModelContainer
    ) throws {
        let snapshot = StoreSplitPlaylistSnapshot(
            id: Playlist.defaultQueueSyncID,
            title: Playlist.defaultQueueTitle,
            symbolName: Playlist.defaultQueueSymbolName,
            sortIndex: 0,
            kindRawValue: Playlist.Kind.manual.rawValue,
            smartFilterRawValue: nil,
            isHidden: false,
            autoDownloadEnabled: false,
            autoDownloadEpisodeLimit: nil,
            removesEpisodesPlayedElsewhere: true,
            entries: names.enumerated().map { index, name in
                StoreSplitPlaylistEntrySnapshot(
                    identity: identity(name),
                    sortIndex: index,
                    addedAt: overrides[name] ?? addedAt
                )
            },
            capturedAt: publishedAt
        )
        try StoreSplitPlaylistTransaction(modelContext: ModelContext(container))
            .upsert(snapshot, at: publishedAt)
    }

    @MainActor
    private func effectiveOrder(in container: ModelContainer) throws -> [String] {
        let context = ModelContext(container)
        let playlistEntries = try context.fetch(FetchDescriptor<PlaylistEntrySync>(
            sortBy: PlaylistMembershipResolver.playlistEntryOrder
        ))
        let queueEntries = try context.fetch(FetchDescriptor<QueueEntrySync>(
            sortBy: PlaylistMembershipResolver.queueEntryOrder
        ))
        return PlaylistMembershipResolver.effectiveMembership(
            playlistEntries: playlistEntries,
            aliasIDs: [Playlist.defaultQueueSyncID],
            queueEntries: queueEntries
        )
        .values
        .sorted { $0.sortIndex < $1.sortIndex }
        .compactMap { PlaylistMembershipResolver.episodeID(ofIdentityKey: $0.identityKey) }
        .map(name(ofEpisodeID:))
    }

    private struct Row {
        let sortIndex: Int
        let addedAt: Date
        let updatedAt: Date
        let isDeleted: Bool
        let deletedAt: Date?
    }

    @MainActor
    private func queueRows(in container: ModelContainer) throws -> [String: Row] {
        let rows = try ModelContext(container).fetch(FetchDescriptor<QueueEntrySync>())
        XCTAssertEqual(Set(rows.map(\.episodeID)).count, rows.count, "one queue row per episode")
        return Dictionary(uniqueKeysWithValues: rows.map {
            (name(ofEpisodeID: $0.episodeID),
             Row(sortIndex: $0.sortIndex, addedAt: $0.addedAt, updatedAt: $0.updatedAt,
                 isDeleted: $0.isDeleted, deletedAt: $0.deletedAt))
        })
    }

    @MainActor
    private func playlistRows(in container: ModelContainer) throws -> [String: Row] {
        let rows = try ModelContext(container).fetch(FetchDescriptor<PlaylistEntrySync>())
        XCTAssertEqual(Set(rows.map(\.episodeID)).count, rows.count, "one playlist row per episode")
        return Dictionary(uniqueKeysWithValues: rows.map {
            (name(ofEpisodeID: $0.episodeID),
             Row(sortIndex: $0.sortIndex, addedAt: $0.addedAt, updatedAt: $0.updatedAt,
                 isDeleted: $0.isDeleted, deletedAt: $0.deletedAt))
        })
    }

    @MainActor
    private func assertUntouched(
        _ names: [String],
        in container: ModelContainer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let queue = try queueRows(in: container)
        let playlist = try playlistRows(in: container)
        for name in names {
            for (stream, rows) in [("queue", queue), ("playlist", playlist)] {
                let row = try XCTUnwrap(rows[name], "\(stream) row \(name) missing", file: file, line: line)
                XCTAssertNotEqual(row.updatedAt, publishedAt, "\(stream) row \(name) was rewritten", file: file, line: line)
            }
        }
    }

    @MainActor
    private func assertWritten(
        _ name: String,
        in container: ModelContainer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        for (stream, rows) in [("queue", try queueRows(in: container)), ("playlist", try playlistRows(in: container))] {
            let row = try XCTUnwrap(rows[name], "\(stream) row \(name) missing", file: file, line: line)
            XCTAssertEqual(row.updatedAt, publishedAt, "\(stream) row \(name) not written", file: file, line: line)
            XCTAssertFalse(row.isDeleted, file: file, line: line)
        }
    }
}
