import Foundation
import SwiftData
import Synchronization

/// Playlist settings only. Membership is never part of a settings publish
/// (#542); it changes only through `PlaylistMembershipChange`.
struct StoreSplitPlaylistSnapshot: Sendable {
    let id: String
    let title: String
    let symbolName: String
    let sortIndex: Int
    let kindRawValue: String
    let smartFilterRawValue: String?
    let isHidden: Bool
    let autoDownloadEnabled: Bool
    let autoDownloadEpisodeLimit: Int?
    let removesEpisodesPlayedElsewhere: Bool
    let capturedAt: Date

    init(
        id: String,
        title: String,
        symbolName: String,
        sortIndex: Int,
        kindRawValue: String,
        smartFilterRawValue: String?,
        isHidden: Bool,
        autoDownloadEnabled: Bool,
        autoDownloadEpisodeLimit: Int?,
        removesEpisodesPlayedElsewhere: Bool,
        capturedAt: Date = .now
    ) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
        self.sortIndex = sortIndex
        self.kindRawValue = kindRawValue
        self.smartFilterRawValue = smartFilterRawValue
        self.isHidden = isHidden
        self.autoDownloadEnabled = autoDownloadEnabled
        self.autoDownloadEpisodeLimit = autoDownloadEpisodeLimit
        self.removesEpisodesPlayedElsewhere = removesEpisodesPlayedElsewhere
        self.capturedAt = capturedAt
    }
}

/// One explicit, user-intended membership mutation of one playlist (#542).
/// See `Documentation/UpNextMembership.md`.
struct PlaylistMembershipChange: Codable, Sendable, Equatable {
    struct Upsert: Codable, Sendable, Equatable {
        var identity: EpisodeStableIdentity
        var addedAt: Date
    }

    let id: UUID
    /// The synced playlist ID (`Playlist.storeSplitSyncID`).
    var playlistID: String
    /// This device's projected order after the mutation. Members that are not
    /// resolved on this device may be missing; they keep their positions.
    var order: [EpisodeStableIdentity]
    /// Explicit add, re-add (`addedAt` = now) or move (existing `addedAt`).
    var upserts: [Upsert]
    var removals: [EpisodeStableIdentity]
    /// The user-intent time. Never replaced on replay.
    var date: Date

    init(
        playlistID: String,
        order: [EpisodeStableIdentity] = [],
        upserts: [Upsert] = [],
        removals: [EpisodeStableIdentity] = [],
        date: Date = .now
    ) {
        self.id = UUID()
        self.playlistID = playlistID
        self.order = order
        self.upserts = upserts
        self.removals = removals
        self.date = date
    }

    var isEmpty: Bool { upserts.isEmpty && removals.isEmpty }
}

#if !os(tvOS)
extension Playlist {
    var storeSplitSyncID: String {
        if title == Self.defaultQueueTitle {
            return Self.upNextMembershipID
        }
        if let syncID = syncID?.trimmingCharacters(in: .whitespacesAndNewlines),
           syncID.isEmpty == false {
            return syncID
        }
        return id.uuidString
    }

    var storeSplitSnapshot: StoreSplitPlaylistSnapshot {
        let smartFilterRawValue = smartFilter
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
        return StoreSplitPlaylistSnapshot(
            id: storeSplitSyncID,
            title: title,
            symbolName: symbolName,
            sortIndex: sortIndex,
            kindRawValue: kindRawValue,
            smartFilterRawValue: smartFilterRawValue,
            isHidden: hidden,
            autoDownloadEnabled: autoDownloadEnabled,
            autoDownloadEpisodeLimit: resolvedAutoDownloadEpisodeLimit,
            removesEpisodesPlayedElsewhere: removesEpisodesPlayedElsewhere
        )
    }
}

/// Value-only reads of a playlist's local projection.
enum StoreSplitPlaylistSnapshotBuilder {
    static func syncID(for playlistID: UUID?, in context: ModelContext) -> String? {
        guard let playlistID else { return nil }
        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == playlistID }
        )
        return (try? context.fetch(descriptor).first)?.storeSplitSyncID ?? playlistID.uuidString
    }

    /// Deduplicated stable identities of the playlist's local entries in
    /// projected order. Entry order comes from SQLite.
    static func orderedIdentities(playlistID: UUID, in context: ModelContext) throws -> [EpisodeStableIdentity] {
        let entryDescriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == playlistID },
            sortBy: [
                SortDescriptor(\.order, order: .forward),
                SortDescriptor(\.dateAdded, order: .forward)
            ]
        )
        var seen = Set<String>()
        return try context.fetch(entryDescriptor).compactMap { entry in
            guard let identity = entry.episode?.stableEpisodeIdentity,
                  seen.insert(PlaylistMembershipResolver.identityKey(for: identity)).inserted else { return nil }
            return identity
        }
    }
}
#endif

enum PlaylistPersistenceError: LocalizedError {
    case storageUnavailable
    case invalidSmartPlaylistRules
    var errorDescription: String? {
        switch self {
        case .storageUnavailable:
            return String(localized: "Playlist changes could not be saved. Please try again when storage is available.")
        case .invalidSmartPlaylistRules:
            return String(localized: "Playlist changes could not be saved. Please try again when storage is available.")
        }
    }
}

#if !os(tvOS)
@MainActor
enum StoreSplitPlaylistSyncCoordinator {
    /// Publishes the playlist header (name, symbol, settings). Never writes
    /// membership.
    static func publishSettings(_ playlist: Playlist, userStateContainer: ModelContainer? = nil) throws {
        do {
            try playlist.smartFilter?.validateRuleTree()
        } catch {
            throw PlaylistPersistenceError.invalidSmartPlaylistRules
        }
        guard let context = playlist.modelContext else { throw PlaylistPersistenceError.storageUnavailable }
        guard let container = userStateContainer ?? ModelContainerManager.shared.preparedUserStateContainer else {
            // A disk-backed legacy graph remains durable without the secondary mirror.
            guard context.container.configurations.allSatisfy({ !$0.isStoredInMemoryOnly }) else {
                throw PlaylistPersistenceError.storageUnavailable
            }
            if playlist.isSmartPlaylist {
                SmartPlaylistMembershipCache.invalidate(playlistIDs: [playlist.id])
            }
            return
        }
        try StoreSplitPlaylistTransaction(modelContext: ModelContext(container))
            .upsertSettings(playlist.storeSplitSnapshot)
        Task { await ModelContainerManager.shared.reconcileSplitRuntimePlaylists() }
        if playlist.isSmartPlaylist {
            SmartPlaylistMembershipCache.invalidate(playlistIDs: [playlist.id])
        }
    }

    static func tombstone(playlistID: String, in context: ModelContext, userStateContainer: ModelContainer? = nil) throws {
        guard let container = userStateContainer ?? ModelContainerManager.shared.preparedUserStateContainer else {
            guard context.container.configurations.allSatisfy({ !$0.isStoredInMemoryOnly }) else {
                throw PlaylistPersistenceError.storageUnavailable
            }
            return
        }
        try StoreSplitPlaylistTransaction(modelContext: ModelContext(container))
            .tombstonePlaylist(id: playlistID)
        Task { await ModelContainerManager.shared.reconcileSplitRuntimePlaylists() }
    }
}
#endif

@ModelActor
actor StoreSplitPlaylistSyncWriter {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "StoreSplitPlaylistSyncWriter")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

#if !os(tvOS)
    func upsertSettings(_ snapshot: StoreSplitPlaylistSnapshot, at date: Date? = nil) throws {
        try StoreSplitPlaylistTransaction(modelContext: modelContext).upsertSettings(snapshot, at: date)
    }
#endif

    func apply(_ change: PlaylistMembershipChange) throws {
        try StoreSplitPlaylistTransaction(modelContext: modelContext).apply(change)
    }

#if !os(tvOS)
    func tombstonePlaylist(id: String, at date: Date = .now) throws {
        try StoreSplitPlaylistTransaction(modelContext: modelContext).tombstonePlaylist(id: id, at: date)
    }
#endif
}

/// Changes that could not reach UserState yet. Device-local and durable; each
/// keeps its original intent date, so replaying is idempotent and never beats
/// a newer decision from another device.
actor PlaylistMembershipPendingChanges {
    static let shared = PlaylistMembershipPendingChanges()
    static let key = "playlist-membership.pending.v1"
    /// Bounded: a device that never reaches UserState again must not grow
    /// defaults without limit. Oldest changes go first.
    static let limit = 500

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func enqueue(_ change: PlaylistMembershipChange) {
        var changes = all()
        changes.append(change)
        if changes.count > Self.limit {
            CrashBreadcrumbs.shared.record("playlist_membership_pending_dropped",
                                           details: "count=\(changes.count - Self.limit)")
            changes.removeFirst(changes.count - Self.limit)
        }
        store(changes)
    }

    func all() -> [PlaylistMembershipChange] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([PlaylistMembershipChange].self, from: data)) ?? []
    }

    func remove(id: UUID) {
        store(all().filter { $0.id != id })
    }

    private func store(_ changes: [PlaylistMembershipChange]) {
        if changes.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(changes) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

#if !os(tvOS)
/// Commits a membership change to the authority first. When UserState is not
/// available the change is queued and replayed before the next import; the
/// caller still saves its local projection, so the user never loses the edit.
enum PlaylistMembershipCommitter {
    @discardableResult
    static func commit(
        _ change: PlaylistMembershipChange,
        userStateContainer: ModelContainer?,
        pending: PlaylistMembershipPendingChanges = .shared
    ) async -> Bool {
        guard change.isEmpty == false else { return true }
        guard let userStateContainer else {
            await pending.enqueue(change)
            CrashBreadcrumbs.shared.record("playlist_membership_queued", details: "reason=unavailable")
            return false
        }
        // Older queued intent must land first.
        guard await replayPending(userStateContainer: userStateContainer, pending: pending) else {
            await pending.enqueue(change)
            return false
        }
        do {
            try await StoreSplitPlaylistSyncWriter(modelContainer: userStateContainer).apply(change)
            return true
        } catch {
            await pending.enqueue(change)
            CrashBreadcrumbs.shared.record("playlist_membership_queued", details: "reason=commit_failed")
            return false
        }
    }

    /// Returns whether the queue is empty afterwards.
    @discardableResult
    static func replayPending(
        userStateContainer: ModelContainer,
        pending: PlaylistMembershipPendingChanges = .shared
    ) async -> Bool {
        let changes = await pending.all()
        guard changes.isEmpty == false else { return true }
        let writer = StoreSplitPlaylistSyncWriter(modelContainer: userStateContainer)
        for change in changes {
            do {
                try await writer.apply(change)
                await pending.remove(id: change.id)
            } catch {
                CrashBreadcrumbs.shared.record("playlist_membership_replay_deferred",
                                               details: "pending=\(changes.count)")
                return false
            }
        }
        CrashBreadcrumbs.shared.record("playlist_membership_replayed", details: "count=\(changes.count)")
        return true
    }
}
#endif

/// Protects the local projection from a UserState snapshot that preceded a
/// newer edit in this process. The mutex only covers synchronous store saves;
/// async membership edits mark themselves active across both store commits.
nonisolated final class PlaylistProjectionWriteFence: Sendable {
    private struct State {
        var revision: UInt64 = 0
        var localEdits = 0
    }

    static let shared = PlaylistProjectionWriteFence()
    private let state = Mutex(State())

    func beginLocalEdit() {
        state.withLock {
            $0.localEdits += 1
            $0.revision &+= 1
        }
    }

    func endLocalEdit() {
        state.withLock { $0.localEdits -= 1 }
    }

    func snapshot() -> UInt64? {
        state.withLock { $0.localEdits == 0 ? $0.revision : nil }
    }

    func commitAuthority(_ save: () throws -> Void) rethrows {
        try state.withLock {
            try save()
            $0.revision &+= 1
        }
    }

    func commitProjection(ifCurrent revision: UInt64, _ save: () throws -> Void) rethrows -> Bool {
        try state.withLock {
            guard $0.localEdits == 0, $0.revision == revision else { return false }
            try save()
            return true
        }
    }
}

/// One context and one throwing commit for each acknowledged playlist mutation.
struct StoreSplitPlaylistTransaction {
    let modelContext: ModelContext
    var commit: (ModelContext) throws -> Void = { try $0.save() }

    /// New positions are spread this far apart, so an insert between two
    /// neighbours almost never has to move anything else.
    static let sortIndexSpacing = 1 << 32

    private func save() throws {
        do {
            try PlaylistProjectionWriteFence.shared.commitAuthority {
                try commit(modelContext)
            }
        }
        catch {
            modelContext.rollback()
            throw error
        }
    }

#if !os(tvOS)
    func upsertSettings(
        _ snapshot: StoreSplitPlaylistSnapshot,
        at requestedDate: Date? = nil
    ) throws {
        var committed = false
        defer { if !committed { modelContext.rollback() } }
        try validateSmartFilterPayload(snapshot.smartFilterRawValue)
        let date = requestedDate ?? snapshot.capturedAt
        let deviceID = ListeningDeviceIdentity.current().id
        let playlistID = snapshot.id
        let existing = try modelContext.fetch(FetchDescriptor<PlaylistSync>(
            predicate: #Predicate<PlaylistSync> { $0.id == playlistID }
        )).first
        // Older clients do not know rootGroup and would otherwise replace a
        // nested definition with their flat compatibility fields.
        if shouldPreserveAdvancedRules(existing: existing, incoming: snapshot) { return }
        if let playlist = existing {
            // A suspended older publisher must never replace newer settings.
            if playlist.updatedAt > date { return }
            // Editing a stale projection is not an explicit recreation. A new
            // playlist receives a new identity; deleted IDs never revive.
            if playlist.isDeleted || playlist.deletedAt != nil { return }
            playlist.title = snapshot.title
            playlist.symbolName = snapshot.symbolName
            playlist.sortIndex = snapshot.sortIndex
            playlist.kindRawValue = snapshot.kindRawValue
            playlist.smartFilterRawValue = snapshot.smartFilterRawValue
            playlist.isHidden = snapshot.isHidden
            playlist.autoDownloadEnabled = snapshot.autoDownloadEnabled
            playlist.autoDownloadEpisodeLimit = snapshot.autoDownloadEpisodeLimit
            playlist.removesEpisodesPlayedElsewhere = snapshot.removesEpisodesPlayedElsewhere
            playlist.updatedAt = date
            playlist.sourceDeviceID = deviceID
        } else {
            modelContext.insert(PlaylistSync(
                id: snapshot.id,
                title: snapshot.title,
                symbolName: snapshot.symbolName,
                sortIndex: snapshot.sortIndex,
                kindRawValue: snapshot.kindRawValue,
                smartFilterRawValue: snapshot.smartFilterRawValue,
                isHidden: snapshot.isHidden,
                autoDownloadEnabled: snapshot.autoDownloadEnabled,
                autoDownloadEpisodeLimit: snapshot.autoDownloadEpisodeLimit,
                removesEpisodesPlayedElsewhere: snapshot.removesEpisodesPlayedElsewhere,
                updatedAt: date,
                sourceDeviceID: deviceID
            ))
        }
        try save()
        committed = true
    }
#endif

    /// Applies one explicit membership change. Idempotent: replaying the same
    /// change yields the same records, and a change older than the current
    /// decision for an identity leaves that identity alone.
    func apply(_ change: PlaylistMembershipChange) throws {
        guard change.isEmpty == false else { return }
        var committed = false
        defer { if !committed { modelContext.rollback() } }
        let deviceID = ListeningDeviceIdentity.current().id
        let playlistID = change.playlistID
        let date = change.date
        let records = try modelContext.fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate<PlaylistEntrySync> { $0.playlistID == playlistID }
        )).sorted(by: PlaylistMembershipResolver.isNewer)

        // Newest record per identity; it is the one rewritten, so feed URL
        // spelling variants never compete with a fresh record.
        var winners: [String: PlaylistEntrySync] = [:]
        var seenRecordIDs = Set<String>()
        for record in records {
            guard seenRecordIDs.insert(record.id).inserted else {
                // A duplicate delivery of the same record ID.
                modelContext.delete(record)
                continue
            }
            let key = PlaylistMembershipResolver.identityKey(feedURL: record.feedURL, episodeID: record.episodeID)
            if winners[key] == nil { winners[key] = record }
        }
        func isTombstone(_ record: PlaylistEntrySync) -> Bool {
            record.isDeleted || record.deletedAt != nil
        }
        func record(for identity: EpisodeStableIdentity, key: String) -> PlaylistEntrySync {
            if let winner = winners[key] { return winner }
            let record = PlaylistEntrySync(
                playlistID: playlistID,
                feedURL: identity.feedURL,
                episodeID: identity.episodeID,
                sortIndex: 0,
                addedAt: date,
                updatedAt: date,
                sourceDeviceID: deviceID
            )
            modelContext.insert(record)
            winners[key] = record
            return record
        }

        // Removals.
        var removedKeys = Set<String>()
        for identity in change.removals {
            let key = PlaylistMembershipResolver.identityKey(for: identity)
            removedKeys.insert(key)
            if let winner = winners[key] {
                // A newer decision (re-add or move elsewhere) stands.
                guard winner.updatedAt <= date else { continue }
                if isTombstone(winner) { continue }
            }
            let target = record(for: identity, key: key)
            target.isDeleted = true
            target.deletedAt = date
            target.updatedAt = date
            target.sourceDeviceID = deviceID
        }

        // Upserts that are not older than the current decision.
        var upserts: [String: PlaylistMembershipChange.Upsert] = [:]
        for upsert in change.upserts {
            let key = PlaylistMembershipResolver.identityKey(for: upsert.identity)
            guard removedKeys.contains(key) == false else { continue }
            if let winner = winners[key], winner.updatedAt > date { continue }
            upserts[key] = upsert
        }
        guard upserts.isEmpty == false else {
            try save()
            committed = true
            return
        }

        // Current authoritative order without the moved members.
        var merged = winners
            .filter { isTombstone($0.value) == false && upserts[$0.key] == nil }
            .sorted {
                let lhs = $0.value, rhs = $1.value
                if lhs.sortIndex != rhs.sortIndex { return lhs.sortIndex < rhs.sortIndex }
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
                return $0.key < $1.key
            }
            .map(\.key)

        // Place each changed member after its nearest local predecessor that
        // is already a member; a trailing run goes to the very end (after
        // members this device has not resolved), a leading one to the front.
        let localKeys = change.order.map(PlaylistMembershipResolver.identityKey(for:))
        var trailingStart = localKeys.count
        while trailingStart > 0, upserts[localKeys[trailingStart - 1]] != nil { trailingStart -= 1 }
        var placed = Set(merged)
        for (index, key) in localKeys.enumerated() where upserts[key] != nil && placed.contains(key) == false {
            if index >= trailingStart {
                merged.append(key)
            } else if let predecessor = localKeys[..<index].last(where: { placed.contains($0) }),
                      let position = merged.firstIndex(of: predecessor) {
                merged.insert(key, at: position + 1)
            } else {
                merged.insert(key, at: 0)
            }
            placed.insert(key)
        }
        // A caller that did not include an upsert in `order` appends it.
        for upsert in change.upserts {
            let key = PlaylistMembershipResolver.identityKey(for: upsert.identity)
            if upserts[key] != nil, placed.insert(key).inserted { merged.append(key) }
        }

        let indices = Self.sortIndices(
            for: merged,
            storedIndex: { winners[$0]?.sortIndex },
            isFixed: { upserts[$0] == nil }
        )
        for (position, key) in merged.enumerated() {
            if let upsert = upserts[key] {
                let target = record(for: upsert.identity, key: key)
                target.sortIndex = indices[position]
                target.addedAt = upsert.addedAt
                target.isDeleted = false
                target.deletedAt = nil
                target.updatedAt = date
                target.sourceDeviceID = deviceID
            } else if let winner = winners[key], winner.sortIndex != indices[position] {
                // Renumbering moves an untouched member without restating
                // its membership, so it can never outrank a newer removal.
                winner.sortIndex = indices[position]
            }
        }
        try save()
        committed = true
    }

    /// Sort indices for `merged`: fixed members keep their stored index and
    /// runs of changed members are spread inside the gap around them.
    /// Renumbers everything with `sortIndexSpacing` only when there is no room.
    static func sortIndices(
        for merged: [String],
        storedIndex: (String) -> Int?,
        isFixed: (String) -> Bool
    ) -> [Int] {
        let spacing = sortIndexSpacing
        func anchor(_ key: String) -> Int? { isFixed(key) ? storedIndex(key) : nil }
        var result = [Int](repeating: 0, count: merged.count)
        var lower: Int?
        var index = 0
        while index < merged.count {
            if let value = anchor(merged[index]) {
                if let lower, value <= lower { return merged.indices.map { $0 * spacing } }
                result[index] = value
                lower = value
                index += 1
                continue
            }
            var end = index
            while end < merged.count, anchor(merged[end]) == nil { end += 1 }
            let count = end - index
            let upper = end < merged.count ? anchor(merged[end]) : nil
            for offset in 0..<count {
                let value: Int
                switch (lower, upper) {
                case (nil, nil):
                    value = offset * spacing
                case (let lower?, nil):
                    value = lower + (offset + 1) * spacing
                case (nil, let upper?):
                    value = upper - (count - offset) * spacing
                case (let lower?, let upper?):
                    let step = (upper - lower) / (count + 1)
                    guard step >= 1 else { return merged.indices.map { $0 * spacing } }
                    value = lower + (offset + 1) * step
                }
                result[index + offset] = value
            }
            lower = result[end - 1]
            index = end
        }
        return result
    }

#if !os(tvOS)
    private func validateSmartFilterPayload(_ rawValue: String?) throws {
        guard let rawValue else { return }
        guard let data = rawValue.data(using: .utf8),
              let filter = try? JSONDecoder().decode(SmartPlaylistFilter.self, from: data) else {
            throw PlaylistPersistenceError.invalidSmartPlaylistRules
        }
        do {
            try filter.validateRuleTree()
        } catch {
            throw PlaylistPersistenceError.invalidSmartPlaylistRules
        }
    }

    private func shouldPreserveAdvancedRules(
        existing: PlaylistSync?,
        incoming: StoreSplitPlaylistSnapshot
    ) -> Bool {
        guard let existing,
              existing.kindRawValue == Playlist.Kind.smart.rawValue,
              incoming.kindRawValue == Playlist.Kind.smart.rawValue,
              isAdvancedSmartFilter(existing.smartFilterRawValue) else {
            return false
        }
        return isLegacyOnlySmartFilter(incoming.smartFilterRawValue)
    }

    private func isAdvancedSmartFilter(_ rawValue: String?) -> Bool {
        guard let filter = decodeSmartFilter(rawValue) else { return false }
        return filter.rootGroup != nil || filter.rootGroupVersion != nil
    }

    private func isLegacyOnlySmartFilter(_ rawValue: String?) -> Bool {
        guard let filter = decodeSmartFilter(rawValue) else { return true }
        return filter.rootGroup == nil && filter.rootGroupVersion == nil
    }

    private func decodeSmartFilter(_ rawValue: String?) -> SmartPlaylistFilter? {
        guard let rawValue,
              let data = rawValue.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SmartPlaylistFilter.self, from: data)
    }

    func tombstonePlaylist(id: String, at date: Date = .now) throws {
        var committed = false
        defer { if !committed { modelContext.rollback() } }
        let deviceID = ListeningDeviceIdentity.current().id
        let descriptor = FetchDescriptor<PlaylistSync>(
            predicate: #Predicate<PlaylistSync> { $0.id == id }
        )
        if let playlist = try modelContext.fetch(descriptor).first {
            playlist.isDeleted = true
            playlist.deletedAt = date
            playlist.updatedAt = date
            playlist.sourceDeviceID = deviceID
        } else {
            modelContext.insert(PlaylistSync(
                id: id, title: "", symbolName: Playlist.defaultManualSymbolName,
                sortIndex: 0, kindRawValue: Playlist.Kind.manual.rawValue,
                isDeleted: true, deletedAt: date,
                updatedAt: date, sourceDeviceID: deviceID
            ))
        }
        let entries = try modelContext.fetch(FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate<PlaylistEntrySync> { $0.playlistID == id }
        ))
        for entry in entries {
            entry.isDeleted = true
            entry.deletedAt = date
            entry.updatedAt = date
            entry.sourceDeviceID = deviceID
        }
        try save()
        committed = true
    }
#endif
}
