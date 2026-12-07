//
//  EpisodePlaylistMembershipIndex.swift
//  Raul
//

import Foundation
import Observation
import SwiftData

/// What an episode row may show about one manual playlist.
///
/// `.unknown` covers a playlist that has not been read yet or whose read
/// failed. It is never a confirmed "not a member".
enum EpisodePlaylistMembership: Sendable, Equatable {
    case unknown
    case member
    case nonMember
}

/// Shared, value-only view of manual playlist membership for episode rows (#552).
///
/// Rows never traverse `Episode.playlist` / `PlaylistEntry.playlist` during
/// rendering: a projected entry can be deleted or repointed by another
/// context (import, pruner, dequeue) and faulting it traps inside SwiftData.
/// Instead each requested playlist's member episode URLs are read in a fresh
/// `PlaylistModelActor` context and published here on the main actor.
///
/// This is a presentation cache over the local projection, not a membership
/// authority. It refreshes, coalesced, whenever a save touches `Playlist` or
/// `PlaylistEntry` (local add/remove/move, completion dequeue, pruning,
/// remote import/reprojection) and after playlist hydration.
@MainActor
@Observable
final class EpisodePlaylistMembershipIndex {
    static let shared = EpisodePlaylistMembershipIndex(observesSaves: true)

    /// Member episode URLs per loaded playlist. A missing key is `.unknown`.
    private(set) var membersByPlaylistID: [UUID: Set<URL>] = [:]

    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var requestedPlaylistIDs: Set<UUID> = []
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Reads are numbered when they start; an older read that finishes late
    /// never overwrites a newer one.
    @ObservationIgnored private var readSequence = 0
    @ObservationIgnored private var appliedReadSequence = 0
    @ObservationIgnored private let coalescingDelay: Duration

    init(observesSaves: Bool = false, coalescingDelay: Duration = .milliseconds(250)) {
        self.coalescingDelay = coalescingDelay
        guard observesSaves else { return }
        // The observer lives as long as the shared instance (the process).
        NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: nil,
            queue: nil
        ) { @Sendable notification in
            guard EpisodePlaylistMembershipIndex.saveTouchesMembership(notification.userInfo) else { return }
            Task { @MainActor in EpisodePlaylistMembershipIndex.shared.invalidate() }
        }
        NotificationCenter.default.addObserver(
            forName: .splitRuntimeDidHydrate,
            object: nil,
            queue: nil
        ) { @Sendable _ in
            Task { @MainActor in EpisodePlaylistMembershipIndex.shared.invalidate() }
        }
    }

    /// Pure read for rendering; never touches SwiftData.
    func membership(playlistID: UUID?, episodeURL: URL?) -> EpisodePlaylistMembership {
        guard let playlistID, let episodeURL,
              let members = membersByPlaylistID[playlistID] else { return .unknown }
        return members.contains(episodeURL) ? .member : .nonMember
    }

    /// Registers interest in a playlist. Cheap to call from every row's `.task`.
    func ensureLoaded(_ playlistID: UUID, in container: ModelContainer) {
        if self.container !== container {
            self.container = container
            requestedPlaylistIDs = []
            membersByPlaylistID = [:]
        }
        guard requestedPlaylistIDs.insert(playlistID).inserted else { return }
        invalidate()
    }

    /// Marks loaded membership as outdated and schedules one coalesced re-read.
    func invalidate() {
        generation &+= 1
        guard refreshTask == nil, requestedPlaylistIDs.isEmpty == false else { return }
        refreshTask = Task { [coalescingDelay] in
            try? await Task.sleep(for: coalescingDelay)
            await self.refreshNow()
        }
    }

    /// Re-reads every requested playlist once. Callers outside tests should
    /// use `invalidate()`.
    func refreshNow() async {
        guard let container else { refreshTask = nil; return }
        let startedGeneration = generation
        readSequence &+= 1
        let sequence = readSequence
        let playlistIDs = requestedPlaylistIDs
        let loaded = await Self.loadMembers(playlistIDs: playlistIDs, in: container)
        refreshTask = nil
        // A store swap while reading makes this result meaningless, and a
        // newer read has already published fresher values.
        guard self.container === container, sequence > appliedReadSequence else { return }
        appliedReadSequence = sequence

        var next = membersByPlaylistID
        for playlistID in playlistIDs {
            // A failed or missing read becomes unknown, never "not a member".
            next[playlistID] = loaded[playlistID]
        }
        if next != membersByPlaylistID {
            membersByPlaylistID = next
            CrashBreadcrumbs.shared.record(
                "playlist_membership_index_refreshed",
                details: "playlists=\(playlistIDs.count) known=\(loaded.count) generation=\(startedGeneration)"
            )
        }
        // Results are applied even if a save arrived meanwhile (they are at
        // least as new as the invalidation that scheduled them); one more
        // read picks up the newer change.
        if generation != startedGeneration {
            invalidate()
        }
    }

    /// Reads members in actor-owned contexts. Only values cross back.
    nonisolated static func loadMembers(
        playlistIDs: Set<UUID>,
        in container: ModelContainer
    ) async -> [UUID: Set<URL>] {
        var result: [UUID: Set<URL>] = [:]
        for playlistID in playlistIDs {
            guard let actor = try? PlaylistModelActor(modelContainer: container, playlistID: playlistID),
                  let members = try? await actor.memberEpisodeURLs() else { continue }
            result[playlistID] = members
        }
        return result
    }

    /// Whether a `ModelContext.didSave` notification could change membership.
    /// Playback-position and metadata saves are ignored so the index never
    /// re-reads on playback ticks.
    nonisolated static func saveTouchesMembership(_ userInfo: [AnyHashable: Any]?) -> Bool {
        guard let userInfo else { return true }
        if userInfo[ModelContext.NotificationKey.invalidatedAllIdentifiers.rawValue] != nil {
            return true
        }
        let keys: [ModelContext.NotificationKey] = [.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers]
        var sawIdentifiers = false
        for key in keys {
            guard let identifiers = userInfo[key.rawValue] as? [PersistentIdentifier] else { continue }
            sawIdentifiers = true
            if identifiers.contains(where: { $0.entityName == "PlaylistEntry" || $0.entityName == "Playlist" }) {
                return true
            }
        }
        // A save without identifier lists cannot be classified; refresh.
        return sawIdentifiers == false
    }
}
