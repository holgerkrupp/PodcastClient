import Foundation
import SwiftData

/// The single rule for which portable playlist references are in effect
/// (#442, #519, #542). Used by `StoreSplitUserStateImporter` to project
/// UserState membership into the library, by `StoreSplitPlaylistTransaction`
/// to apply explicit mutations, and by restore readiness to count, so all of
/// them agree on the same set of episodes.
///
/// Contract: records are offered newest first (`updatedAt` descending, record
/// `id` ascending as the deterministic tie-breaker; see `playlistEntryOrder`).
///
/// - Identities are normalized once (`identityKey`), so feed URL variants of
///   the same episode collapse into one reference.
/// - Per playlist and identity, the newest record wins; older aliases are
///   `superseded`. An explicit tombstone removes only when it is the newest.
/// - Nothing is ever inferred from absence; only tombstones remove.
///
/// Only `PlaylistEntrySync` is authoritative. Up Next uses
/// `Playlist.upNextMembershipID`; `QueueEntrySync` is a legacy seed input.
struct PlaylistMembershipResolver {
    enum Decision: Equatable, Sendable {
        /// A newer record for the same identity already decided membership.
        case superseded
        /// The newest record is an explicit tombstone.
        case removed
        /// The newest record says the episode belongs to the playlist.
        case active
    }

    private var decided = Set<String>()

    init() {}

    /// - Parameter playlistKey: The local logical playlist the record maps to
    ///   (all synced IDs that alias one playlist share it).
    mutating func resolve(
        playlistKey: String,
        identityKey: String,
        isTombstone: Bool
    ) -> Decision {
        guard decided.insert(StableIdentityKey.make(playlistKey, identityKey)).inserted else {
            return .superseded
        }
        return isTombstone ? .removed : .active
    }

    // MARK: Shared policy

    static func identityKey(feedURL: String, episodeID: String) -> String {
        let normalizedFeedURL = URL(string: feedURL).map {
            $0.podcastFeedComparisonKeys.sorted().first
                ?? PodcastFeedIdentity.normalizedFeedURLString($0)
        } ?? feedURL
        return StableIdentityKey.make(normalizedFeedURL, episodeID)
    }

#if !os(tvOS)
    static func identityKey(for episode: Episode) -> String {
        let identity = episode.stableEpisodeIdentity
        return identityKey(feedURL: identity.feedURL, episodeID: identity.episodeID)
    }
#endif

    static func identityKey(for identity: EpisodeStableIdentity) -> String {
        identityKey(feedURL: identity.feedURL, episodeID: identity.episodeID)
    }

    /// The episode component of an identity key (`guid:…`, `enclosure:…`).
    static func episodeID(ofIdentityKey key: String) -> String? {
        guard let components = StableIdentityKey.components(from: key), components.count == 2 else {
            return nil
        }
        return components[1]
    }

#if !os(tvOS)
    /// A reference authored before the episode was finished never brings it
    /// back; a deliberate re-listen (added after completion) still counts.
    /// Gated exactly like the importer and pruner.
    static func isStaleCompletion(isPlayed: Bool, completionDate: Date?, addedAt: Date?) -> Bool {
        PlayedEpisodePlaylistPruner.isEnabled
            && PlayedEpisodeQueuePolicy.isStaleQueueMembership(
                isPlayed: isPlayed,
                completionDate: completionDate,
                addedAt: addedAt
            )
    }
#endif

#if !os(tvOS)
    static func isStaleCompletion(for episode: Episode, addedAt: Date?) -> Bool {
        isStaleCompletion(
            isPlayed: episode.isPlayed,
            completionDate: episode.metaData?.completionDate,
            addedAt: addedAt
        )
    }
#endif

    static func playlistLogicalKey(title: String, kindRawValue: String) -> String {
        StableIdentityKey.make(
            title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            kindRawValue
        )
    }

    static var playlistEntryOrder: [SortDescriptor<PlaylistEntrySync>] {
        [SortDescriptor(\PlaylistEntrySync.updatedAt, order: .reverse), SortDescriptor(\PlaylistEntrySync.id)]
    }

#if !os(tvOS)
    /// The synced playlist IDs whose entries belong to a local playlist. Up
    /// Next has exactly one; legacy Up Next IDs are never aliases.
    static func aliasIDs(for playlist: Playlist) -> Set<String> {
        if playlist.title == Playlist.defaultQueueTitle {
            return [Playlist.upNextMembershipID]
        }
        return [playlist.storeSplitSyncID, playlist.id.uuidString]
    }
#endif

    /// Records of the given synced playlist IDs in contract order.
    static func records(
        aliasIDs: Set<String>,
        in context: ModelContext
    ) throws -> [PlaylistEntrySync] {
        var result: [PlaylistEntrySync] = []
        for id in aliasIDs {
            result += try context.fetch(FetchDescriptor<PlaylistEntrySync>(
                predicate: #Predicate<PlaylistEntrySync> { $0.playlistID == id }
            ))
        }
        return result.sorted(by: isNewer)
    }

    /// `playlistEntryOrder` in memory.
    static func isNewer(_ lhs: PlaylistEntrySync, _ rhs: PlaylistEntrySync) -> Bool {
        lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : lhs.id < rhs.id
    }

    // MARK: Whole-playlist resolution

    /// One winning, active reference.
    struct Reference: Equatable, Sendable {
        let identityKey: String
        let feedURL: String
        let episodeID: String
        let addedAt: Date
        let sortIndex: Int
        let updatedAt: Date
    }

    /// The winning record per identity, active or not.
    struct Winner: Equatable, Sendable {
        let reference: Reference
        let isTombstone: Bool
    }

    /// Newest record per identity from records already in contract order.
    static func winners(
        playlistEntries: [PlaylistEntrySync],
        aliasIDs: Set<String>
    ) -> [String: Winner] {
        var result: [String: Winner] = [:]
        for record in playlistEntries where aliasIDs.contains(record.playlistID) {
            let key = identityKey(feedURL: record.feedURL, episodeID: record.episodeID)
            guard result[key] == nil else { continue }
            result[key] = Winner(
                reference: Reference(
                    identityKey: key, feedURL: record.feedURL, episodeID: record.episodeID,
                    addedAt: record.addedAt, sortIndex: record.sortIndex, updatedAt: record.updatedAt
                ),
                isTombstone: record.isDeleted || record.deletedAt != nil
            )
        }
        return result
    }

    /// Effective active membership of one playlist from records already in
    /// the contract order. `aliasIDs` are every synced playlist ID that maps
    /// to the playlist.
    static func effectiveMembership(
        playlistEntries: [PlaylistEntrySync],
        aliasIDs: Set<String>
    ) -> [String: Reference] {
        winners(playlistEntries: playlistEntries, aliasIDs: aliasIDs)
            .compactMapValues { $0.isTombstone ? nil : $0.reference }
    }

    /// Effective order: `(sortIndex, addedAt, identityKey)` ascending.
    static func ordered(_ membership: [String: Reference]) -> [Reference] {
        membership.values.sorted {
            if $0.sortIndex != $1.sortIndex { return $0.sortIndex < $1.sortIndex }
            if $0.addedAt != $1.addedAt { return $0.addedAt < $1.addedAt }
            return $0.identityKey < $1.identityKey
        }
    }
}
