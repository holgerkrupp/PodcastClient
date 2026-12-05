import Foundation
import SwiftData
@testable import UpNext

/// The one place tests build and apply explicit membership changes and read
/// canonical membership (#542; device validation tracked under #291). If the
/// `PlaylistMembershipChange` shape changes, adapt `change(...)` only.
enum MembershipFixture {
    static func change(
        playlistID: String = Playlist.upNextMembershipID,
        order: [EpisodeStableIdentity],
        upserts: [(identity: EpisodeStableIdentity, addedAt: Date)] = [],
        removals: [EpisodeStableIdentity] = [],
        date: Date
    ) -> PlaylistMembershipChange {
        PlaylistMembershipChange(
            playlistID: playlistID,
            order: order,
            upserts: upserts.map {
                PlaylistMembershipChange.Upsert(identity: $0.identity, addedAt: $0.addedAt)
            },
            removals: removals,
            date: date
        )
    }

    static func apply(_ change: PlaylistMembershipChange, to container: ModelContainer) async throws {
        try await StoreSplitPlaylistSyncWriter(modelContainer: container).apply(change)
    }

    /// Effective canonical membership, in effective order.
    static func effective(
        playlistID: String = Playlist.upNextMembershipID,
        in container: ModelContainer
    ) throws -> [PlaylistMembershipResolver.Reference] {
        let aliasIDs: Set<String> = [playlistID]
        let records = try PlaylistMembershipResolver.records(
            aliasIDs: aliasIDs,
            in: ModelContext(container)
        )
        return PlaylistMembershipResolver.ordered(
            PlaylistMembershipResolver.effectiveMembership(playlistEntries: records, aliasIDs: aliasIDs)
        )
    }

    /// Effective canonical episode IDs, in effective order.
    static func effectiveEpisodeIDs(
        playlistID: String = Playlist.upNextMembershipID,
        in container: ModelContainer
    ) throws -> [String] {
        try effective(playlistID: playlistID, in: container).map(\.episodeID)
    }

    static func records(
        playlistID: String = Playlist.upNextMembershipID,
        in container: ModelContainer
    ) throws -> [PlaylistEntrySync] {
        try ModelContext(container).fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate { $0.playlistID == playlistID }
        ))
    }

    /// The canonical Up Next header, as the seed writes it.
    static func upNextHeader(updatedAt: Date = Date(timeIntervalSince1970: 1)) -> PlaylistSync {
        PlaylistSync(
            id: Playlist.upNextMembershipID,
            title: Playlist.defaultQueueTitle,
            symbolName: Playlist.defaultQueueSymbolName,
            sortIndex: 0,
            kindRawValue: Playlist.Kind.manual.rawValue,
            updatedAt: updatedAt
        )
    }
}
