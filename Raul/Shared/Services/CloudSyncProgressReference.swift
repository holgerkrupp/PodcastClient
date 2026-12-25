import Foundation
import SwiftData
import CloudDataPresence

typealias CloudSyncProgressReference = CloudDataPresenceReference

enum CloudSyncProgressReferenceStore {
    private static let key = "cloudSyncProgressReference.v1"

    static func load() -> CloudSyncProgressReference? {
        CloudDataPresenceStore.loadReference(forKey: key)
    }

    static func publish(modelContainer: ModelContainer) async {
        // A restoring device's partial count must not replace the full one.
        guard await LibraryBootstrapMonitor.shared.isInitialRestorePending == false else { return }
        let recordCount = await CloudSyncRecordCounter(modelContainer: modelContainer)
            .recordCount()
        CloudDataPresenceStore.publish(recordCount: recordCount, forKey: key)
    }

    static func localRecordCount(modelContainer: ModelContainer) async -> Int {
        await CloudSyncRecordCounter(modelContainer: modelContainer).recordCount()
    }
}

struct StoreSplitPlaylistRecordCounts: Sendable, Equatable {
    /// Effective canonical Up Next members (`Playlist.upNextMembershipID`).
    var upNextMembers: Int
    var playlistEntries: Int
}

enum StoreSplitPlaylistPresenceStore {
    /// v2 counts canonical Up Next membership (#542). The v1 key counted
    /// legacy `QueueEntrySync` rows, which released builds still publish, so it
    /// is no longer read.
    private static let upNextMembersKey = "cloudPresence.userState.upNextMembers.v2"
    private static let playlistEntriesKey = "cloudPresence.userState.playlistEntries.v1"

    static func publish(modelContainer: ModelContainer) async {
        // The restoring device reads this total to show what is still missing.
        guard await LibraryBootstrapMonitor.shared.isInitialRestorePending == false else { return }
        let counts = await localRecordCounts(modelContainer: modelContainer)
        CloudDataPresenceStore.publish(
            recordCountsByKey: [
                upNextMembersKey: counts.upNextMembers,
                playlistEntriesKey: counts.playlistEntries
            ]
        )
    }

    static func cloudReferenceCount(forDefaultQueue: Bool) -> Int? {
        guard forDefaultQueue else { return nil }
        return CloudDataPresenceStore.loadReference(forKey: upNextMembersKey)?.recordCount
    }

    static func localRecordCounts(
        modelContainer: ModelContainer
    ) async -> StoreSplitPlaylistRecordCounts {
        await StoreSplitPlaylistRecordCounter(modelContainer: modelContainer).counts()
    }

    static func localPlaylistEntryCount(
        playlistID: UUID,
        modelContainer: ModelContainer
    ) async -> Int {
        await StoreSplitPlaylistRecordCounter(modelContainer: modelContainer)
            .playlistEntryCount(playlistID: playlistID.uuidString)
    }
}

@ModelActor
private actor StoreSplitPlaylistRecordCounter {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "StoreSplitPlaylistRecordCounter")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func counts() -> StoreSplitPlaylistRecordCounts {
        let upNextID = Playlist.upNextMembershipID
        let upNextMembers = ((try? modelContext.fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate<PlaylistEntrySync> { $0.playlistID == upNextID },
            sortBy: PlaylistMembershipResolver.playlistEntryOrder
        ))).map {
            PlaylistMembershipResolver.effectiveMembership(playlistEntries: $0, aliasIDs: [upNextID]).count
        }) ?? 0
        let playlistEntries = (try? modelContext.fetchCount(
            FetchDescriptor<PlaylistEntrySync>(
                predicate: #Predicate<PlaylistEntrySync> { $0.deletedAt == nil }
            )
        )) ?? 0
        return StoreSplitPlaylistRecordCounts(
            upNextMembers: upNextMembers,
            playlistEntries: playlistEntries
        )
    }

    func playlistEntryCount(playlistID: String) -> Int {
        (try? modelContext.fetchCount(
            FetchDescriptor<PlaylistEntrySync>(
                predicate: #Predicate<PlaylistEntrySync> {
                    $0.playlistID == playlistID && $0.deletedAt == nil
                }
            )
        )) ?? 0
    }
}

@ModelActor
private actor CloudSyncRecordCounter {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "CloudSyncRecordCounter")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func recordCount() -> Int {
        count(Podcast.self)
            + count(PodcastMetaData.self)
            + count(Episode.self)
            + count(EpisodeMetaData.self)
            + count(Playlist.self)
            + count(PlaylistEntry.self)
            + count(Marker.self)
            + count(Bookmark.self)
            + count(RateSegment.self)
            + count(PlaySession.self)
            + count(ListeningStat.self)
            + count(PlaySessionSummary.self)
            + count(TranscriptionRecord.self)
    }

    private func count<Model: PersistentModel>(_ model: Model.Type) -> Int {
        (try? modelContext.fetchCount(FetchDescriptor<Model>())) ?? 0
    }
}
