//
//  PlayedEpisodePlaylistPruner.swift
//  Raul
//

import Foundation
import SwiftData

/// The single rule for deciding whether a playlist entry belongs to an episode
/// that has already been listened to.
///
/// Membership and completion are stored independently — and, since the store
/// split, they can arrive from CloudKit at different times and from different
/// devices. Comparing the two dates is what separates the two cases that
/// otherwise look identical:
///
/// * an entry queued *before* the episode was finished is leftover queue state
///   that a stale projection revived, and must go, and
/// * an entry queued *after* the episode was finished is a deliberate re-listen,
///   which must be left alone.
enum PlayedEpisodeQueuePolicy {
    static func isStaleQueueMembership(
        isPlayed: Bool,
        completionDate: Date?,
        addedAt: Date?
    ) -> Bool {
        guard isPlayed else { return false }
        // Played without a completion stamp means the progress threshold decided
        // it; there is no "finished at" instant to compare against, so the entry
        // cannot be a deliberate re-listen.
        guard let completionDate else { return true }
        guard let addedAt else { return true }
        return addedAt <= completionDate
    }

    static func isStaleQueueMembership(for episode: Episode, addedAt: Date?) -> Bool {
        isStaleQueueMembership(
            isPlayed: episode.isPlayed,
            completionDate: episode.metaData?.completionDate,
            addedAt: addedAt
        )
    }
}

struct PlayedEpisodePruneResult: Sendable, Equatable {
    var removedEntryCount: Int = 0
    var affectedPlaylistCount: Int = 0
}

/// Enforces "a played episode is not a playlist member" across every manual
/// playlist, and tombstones what it removes so the removal survives the next
/// CloudKit round trip instead of being re-imported.
///
/// Runs after every user-state import: an import is the one moment when entries
/// authored on another device (or by an older build that predates the tombstone
/// rules) can land in the local queue.
actor PlayedEpisodePlaylistPruner {
    static let isEnabledKey = "playlist.playedEpisodePrunerEnabled"

    /// Whether the pruner may actually delete and tombstone.
    ///
    /// Off by default. The removals are hard deletes in the legacy store *and*
    /// tombstones in UserState, so a single over-broad pass propagates to every
    /// device and cannot be undone by republishing. Until the membership rule is
    /// backed by evidence from a real library, the pruner only reports what it
    /// would have removed.
    ///
    /// Backed by a default rather than a constant so it can be switched on
    /// deliberately — by a test exercising the removal path, or once the rule is
    /// trusted again — without another edit here.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: isEnabledKey)
    }

    /// Whether to do the full scan purely to log what *would* be removed.
    ///
    /// That report is the evidence the membership rule still needs, but it is
    /// only worth collecting where someone can read it. Release builds skip the
    /// scan entirely while the pruner is disabled.
    static var isDryRunLoggingEnabled: Bool {
#if DEBUG
        true
#else
        false
#endif
    }

    private let legacyContainer: ModelContainer

    init(legacyContainer: ModelContainer) {
        self.legacyContainer = legacyContainer
    }

    @discardableResult
    func prune() async -> PlayedEpisodePruneResult {
        // Disabled is the shipping state, and it runs at every launch and after
        // every import. Leave before touching the store: the dry run below fetches
        // every playlist entry and hops to the main actor for the now-playing URL,
        // which is real launch-time work to produce a log line nobody reads on a
        // device that is not being debugged.
        guard Self.isEnabled || Self.isDryRunLoggingEnabled else {
            return PlayedEpisodePruneResult()
        }

        let context = ModelContext(legacyContainer)
        let entries = (try? context.fetch(FetchDescriptor<PlaylistEntry>())) ?? []
        guard entries.isEmpty == false else { return PlayedEpisodePruneResult() }

        // Never dequeue what is on air. The finish handler removes it in the same
        // turn it hands playback to the successor; racing that here would drop the
        // queue position the player is about to advance from.
        let nowPlayingURL = await MainActor.run { Player.shared.currentEpisodeURL }

        var reports: [String] = []
        // Per playlist: syncID and the removed identities keyed by their
        // completion date, so each removal carries its own user-intent time.
        var removals: [UUID: (syncID: String, byDate: [Date: [EpisodeStableIdentity]])] = [:]
        var affectedPlaylistIDs = Set<UUID>()
        var removedEntryIDs = Set<UUID>()
        var result = PlayedEpisodePruneResult()

        for entry in entries {
            guard let playlist = entry.playlist,
                  playlist.isSmartPlaylist == false,
                  let episode = entry.episode else { continue }
            // A playlist that opted out of cross-playlist removal keeps its copy
            // of an episode that was finished somewhere else.
            guard playlist.removesEpisodesPlayedElsewhere else { continue }
            guard episode.url != nowPlayingURL else { continue }
            guard PlayedEpisodeQueuePolicy.isStaleQueueMembership(
                for: episode,
                addedAt: entry.dateAdded
            ) else { continue }

            reports.append(
                "playlist=\(playlist.displayTitle) "
                    + "episode=\(episode.title) "
                    + "completionDate=\(String(describing: episode.metaData?.completionDate)) "
                    + "isHistory=\(String(describing: episode.metaData?.isHistory)) "
                    + "status=\(String(describing: episode.metaData?.status)) "
                    + "maxPlayProgress=\(episode.maxPlayProgress) "
                    + "dateAdded=\(String(describing: entry.dateAdded))"
            )

            guard Self.isEnabled else { continue }

            let removalDate = episode.metaData?.completionDate ?? .now
            removals[playlist.id, default: (syncID: playlist.storeSplitSyncID, byDate: [:])]
                .byDate[removalDate, default: []]
                .append(episode.stableEpisodeIdentity)
            affectedPlaylistIDs.insert(playlist.id)
            removedEntryIDs.insert(entry.id)
            context.delete(entry)
            episode.refresh.toggle()
            result.removedEntryCount += 1
        }

        if Self.isEnabled == false {
            await MainActor.run {
                AppDiagnostics.log(
                    "[Playlist] pruner disabled — would have removed \(reports.count) of \(entries.count) entries"
                )
                for report in reports {
                    AppDiagnostics.log("[Playlist] would-prune \(report)")
                }
            }
            return result
        }

        guard result.removedEntryCount > 0 else { return result }
        result.affectedPlaylistCount = affectedPlaylistIDs.count

        var changes: [PlaylistMembershipChange] = []
        for playlistID in affectedPlaylistIDs {
            let descriptor = FetchDescriptor<PlaylistEntry>(
                predicate: #Predicate<PlaylistEntry> { entry in
                    entry.playlist?.id == playlistID
                },
                sortBy: [
                    SortDescriptor(\PlaylistEntry.order, order: .forward),
                    SortDescriptor(\PlaylistEntry.dateAdded, order: .forward)
                ]
            )
            // Filter explicitly rather than trusting the fetch to exclude rows
            // deleted but not yet committed in this context.
            let remaining = ((try? context.fetch(descriptor)) ?? [])
                .filter { removedEntryIDs.contains($0.id) == false }
            for (index, entry) in remaining.enumerated() where entry.order != index {
                entry.order = index
            }
            guard let removal = removals[playlistID] else { continue }
            var seen = Set<String>()
            let order = remaining.compactMap { entry -> EpisodeStableIdentity? in
                guard let identity = entry.episode?.stableEpisodeIdentity,
                      seen.insert(identity.key).inserted else { return nil }
                return identity
            }
            for (date, identities) in removal.byDate {
                changes.append(PlaylistMembershipChange(
                    playlistID: removal.syncID,
                    order: order,
                    removals: identities,
                    date: date
                ))
            }
        }

        // Commit the authoritative removals (or queue them durably) before the
        // local projection is saved.
        await commit(changes, in: context)
        await MainActor.run {
            AppDiagnostics.log(
                "[Playlist] pruned \(result.removedEntryCount) played episode(s) from \(result.affectedPlaylistCount) playlist(s)"
            )
        }

        Task { await ModelContainerManager.shared.reconcileSplitRuntimePlaylists() }
        await PlayNextWidgetSync.refresh(
            using: legacyContainer,
            playlistIDs: affectedPlaylistIDs
        )
        WatchSyncCoordinator.refreshSoon(force: true)

        return result
    }

    private func commit(_ changes: [PlaylistMembershipChange], in context: ModelContext) async {
        let userStateContainer: ModelContainer?
        if changes.isEmpty {
            userStateContainer = nil
        } else {
            await ModelContainerManager.shared.prepareSplitStores()
            userStateContainer = await ModelContainerManager.shared.preparedUserStateContainer
        }
        let fence = PlaylistProjectionWriteFence.shared
        fence.beginLocalEdit()
        defer { fence.endLocalEdit() }
        for change in changes {
            await PlaylistMembershipCommitter.commit(change, userStateContainer: userStateContainer)
        }
        context.saveIfNeeded()
    }
}
