import Foundation
import SwiftData

struct StoreSplitPlaylistRemoval: Sendable {
    let playlistID: String
    let isDefaultQueue: Bool
    let identity: EpisodeStableIdentity
}

struct StoreSplitPlaylistEntrySnapshot: Sendable {
    let identity: EpisodeStableIdentity
    let sortIndex: Int
    let addedAt: Date
}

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
    let entries: [StoreSplitPlaylistEntrySnapshot]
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
        entries: [StoreSplitPlaylistEntrySnapshot],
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
        self.entries = entries
        self.capturedAt = capturedAt
    }
}

extension Playlist {
    var storeSplitSyncID: String {
        if title == Self.defaultQueueTitle {
            return Self.defaultQueueSyncID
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
        var seenEpisodeIdentities = Set<String>()
        let entries = ordered.compactMap { entry -> StoreSplitPlaylistEntrySnapshot? in
            guard let episode = entry.episode else { return nil }
            let identity = episode.stableEpisodeIdentity
            guard seenEpisodeIdentities.insert(identity.key).inserted else {
                return nil
            }
            // A missing date must never look newer than a removal (#542).
            return StoreSplitPlaylistEntrySnapshot(
                identity: identity,
                sortIndex: seenEpisodeIdentities.count - 1,
                addedAt: entry.dateAdded ?? .distantPast
            )
        }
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
            removesEpisodesPlayedElsewhere: removesEpisodesPlayedElsewhere,
            entries: entries
        )
    }
}

/// Creates a value-only snapshot from a fresh, context-owned playlist fetch.
/// Entry order comes from SQLite; no `Playlist.items` relationship sorting or
/// model access occurs after this function returns.
enum StoreSplitPlaylistSnapshotBuilder {
    static func syncID(for playlistID: UUID?, in context: ModelContext) -> String? {
        guard let playlistID else { return nil }
        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == playlistID }
        )
        return (try? context.fetch(descriptor).first)?.storeSplitSyncID ?? playlistID.uuidString
    }

    static func build(playlistID: UUID, in context: ModelContext) throws -> StoreSplitPlaylistSnapshot? {
        let playlistDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == playlistID }
        )
        guard let playlist = try context.fetch(playlistDescriptor).first else { return nil }
        let smartFilterRawValue = playlist.smartFilter
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
        let entryDescriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == playlistID },
            sortBy: [
                SortDescriptor(\.order, order: .forward),
                SortDescriptor(\.dateAdded, order: .forward)
            ]
        )
        var seen = Set<String>()
        let entries = try context.fetch(entryDescriptor).compactMap { entry -> StoreSplitPlaylistEntrySnapshot? in
            guard let episode = entry.episode else { return nil }
            let identity = episode.stableEpisodeIdentity
            guard seen.insert(identity.key).inserted else { return nil }
            return StoreSplitPlaylistEntrySnapshot(
                identity: identity,
                sortIndex: seen.count - 1,
                addedAt: entry.dateAdded ?? .distantPast
            )
        }
        let configuredSyncID = playlist.syncID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let syncID = playlist.title == Playlist.defaultQueueTitle
            ? Playlist.defaultQueueSyncID
            : ((configuredSyncID?.isEmpty == false ? configuredSyncID : nil) ?? playlist.id.uuidString)
        CrashBreadcrumbs.shared.record(
            "store_split_playlist_snapshot_built",
            details: "entries=\(entries.count)"
        )
        return StoreSplitPlaylistSnapshot(
            id: syncID,
            title: playlist.title,
            symbolName: playlist.symbolName,
            sortIndex: playlist.sortIndex,
            kindRawValue: playlist.kindRawValue,
            smartFilterRawValue: smartFilterRawValue,
            isHidden: playlist.hidden,
            autoDownloadEnabled: playlist.autoDownloadEnabled,
            autoDownloadEpisodeLimit: playlist.resolvedAutoDownloadEpisodeLimit,
            removesEpisodesPlayedElsewhere: playlist.removesEpisodesPlayedElsewhere,
            entries: entries
        )
    }
}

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

@MainActor
enum StoreSplitPlaylistSyncCoordinator {
    static func publish(_ playlist: Playlist, userStateContainer: ModelContainer? = nil) throws {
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
            .upsert(playlist.storeSplitSnapshot)
        if playlist.isSmartPlaylist {
            SmartPlaylistMembershipCache.invalidate(playlistIDs: [playlist.id])
        }
        Task { await ModelContainerManager.shared.reconcileSplitRuntimePlaylists() }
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

@ModelActor
actor StoreSplitPlaylistSyncWriter {
    func upsert(_ snapshot: StoreSplitPlaylistSnapshot, at date: Date? = nil, authoritative: Bool = false) {
        do { try upsertDurably(snapshot, at: date, authoritative: authoritative) }
        catch { CrashBreadcrumbs.shared.record("playlist_sync_save_failed") }
    }

    func upsertDurably(_ snapshot: StoreSplitPlaylistSnapshot, at date: Date? = nil, authoritative: Bool = false) throws {
        try StoreSplitPlaylistTransaction(modelContext: modelContext).upsert(snapshot, at: date, authoritative: authoritative)
    }

    func tombstonePlaylist(id: String, at date: Date = .now) {
        do { try StoreSplitPlaylistTransaction(modelContext: modelContext).tombstonePlaylist(id: id, at: date) }
        catch { CrashBreadcrumbs.shared.record("playlist_sync_save_failed") }
    }

    func tombstone(_ removals: [StoreSplitPlaylistRemoval], at date: Date = .now) {
        do { try tombstoneDurably(removals, at: date) }
        catch { CrashBreadcrumbs.shared.record("playlist_sync_save_failed") }
    }

    func tombstoneDurably(_ removals: [StoreSplitPlaylistRemoval], at date: Date = .now) throws {
        try StoreSplitPlaylistTransaction(modelContext: modelContext).tombstoneDurably(removals, at: date)
    }
}

/// One context and one throwing commit for each acknowledged playlist mutation.
struct StoreSplitPlaylistTransaction {
    let modelContext: ModelContext
    var commit: (ModelContext) throws -> Void = { try $0.save() }

    private func save() throws {
        do { try commit(modelContext) }
        catch {
            modelContext.rollback()
            throw error
        }
    }

    func upsert(
        _ snapshot: StoreSplitPlaylistSnapshot,
        at requestedDate: Date? = nil,
        authoritative: Bool = false
    ) throws {
        var committed = false
        defer { if !committed { modelContext.rollback() } }
        try validateSmartFilterPayload(snapshot.smartFilterRawValue)
        let date = requestedDate ?? snapshot.capturedAt
        let deviceID = ListeningDeviceIdentity.current().id
        let playlistID = snapshot.id
        let playlistDescriptor = FetchDescriptor<PlaylistSync>(
            predicate: #Predicate<PlaylistSync> { $0.id == playlistID }
        )
        let existingPlaylist = try modelContext.fetch(playlistDescriptor).first
        if shouldPreserveAdvancedRules(
            existing: existingPlaylist,
            incoming: snapshot
        ) {
            // Older clients do not know rootGroup and would otherwise replace
            // a nested definition with their flat compatibility fields.
            // Keep the authoritative advanced definition until a compatible
            // client publishes it again.
            return
        }
        if let playlist = existingPlaylist {
            // A suspended older publisher must never replace a newer committed
            // local playlist snapshot when its task resumes later.
            if authoritative == false, playlist.updatedAt > date { return }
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
            playlist.removesEpisodesPlayedElsewhere =
                snapshot.removesEpisodesPlayedElsewhere
            playlist.isDeleted = false
            playlist.deletedAt = nil
            playlist.updatedAt = date
            playlist.sourceDeviceID = deviceID
        } else {
            modelContext.insert(
                PlaylistSync(
                    id: snapshot.id,
                    title: snapshot.title,
                    symbolName: snapshot.symbolName,
                    sortIndex: snapshot.sortIndex,
                    kindRawValue: snapshot.kindRawValue,
                    smartFilterRawValue: snapshot.smartFilterRawValue,
                    isHidden: snapshot.isHidden,
                    autoDownloadEnabled: snapshot.autoDownloadEnabled,
                    autoDownloadEpisodeLimit: snapshot.autoDownloadEpisodeLimit,
                    removesEpisodesPlayedElsewhere:
                        snapshot.removesEpisodesPlayedElsewhere,
                    updatedAt: date,
                    sourceDeviceID: deviceID
                )
            )
        }

        let fetchedEntries = try modelContext.fetch(
            FetchDescriptor<PlaylistEntrySync>(
                predicate: #Predicate<PlaylistEntrySync> {
                    $0.playlistID == playlistID
                }
            )
        )
        var existingEntries = consolidateEntries(
            fetchedEntries,
            id: \.id
        )
        let fetchedQueueEntries = snapshot.title == Playlist.defaultQueueTitle
            ? try modelContext.fetch(FetchDescriptor<QueueEntrySync>())
            : []
        var existingQueueEntries = consolidateEntries(
            fetchedQueueEntries,
            id: \.id
        )
        let includesQueue = snapshot.title == Playlist.defaultQueueTitle
        guard authoritative else {
            // Ordinary publishes come from one device's local projection,
            // which may be missing members it has not restored yet. Merge the
            // local sequence into the stored membership and touch only the
            // entries this device actually changed (#542).
            mergeEntries(
                snapshot,
                playlistEntries: &existingEntries,
                queueEntries: &existingQueueEntries,
                includesQueue: includesQueue,
                date: date,
                deviceID: deviceID
            )
            try save()
            committed = true
            return
        }

        var activeEntryIDs = Set<String>()
        var activeQueueIDs = Set<String>()
        for entrySnapshot in snapshot.entries {
            let entryID = StableIdentityKey.make(
                snapshot.id,
                entrySnapshot.identity.feedURL,
                entrySnapshot.identity.episodeID
            )
            activeEntryIDs.insert(entryID)
            if let entry = existingEntries[entryID] {
                if shouldPreserveTombstone(
                    isDeleted: entry.isDeleted,
                    deletedAt: entry.deletedAt,
                    snapshotAddedAt: entrySnapshot.addedAt
                ) {
                    continue
                }
                entry.sortIndex = entrySnapshot.sortIndex
                entry.addedAt = entrySnapshot.addedAt
                entry.isDeleted = false
                entry.deletedAt = nil
                entry.updatedAt = date
                entry.sourceDeviceID = deviceID
            } else {
                let entry = PlaylistEntrySync(
                        playlistID: snapshot.id,
                        feedURL: entrySnapshot.identity.feedURL,
                        episodeID: entrySnapshot.identity.episodeID,
                        sortIndex: entrySnapshot.sortIndex,
                        addedAt: entrySnapshot.addedAt,
                        updatedAt: date,
                        sourceDeviceID: deviceID
                    )
                modelContext.insert(entry)
                existingEntries[entryID] = entry
            }

            if snapshot.title == Playlist.defaultQueueTitle {
                let queueID = entrySnapshot.identity.key
                activeQueueIDs.insert(queueID)
                if let queueEntry = existingQueueEntries[queueID] {
                    if shouldPreserveTombstone(
                        isDeleted: queueEntry.isDeleted,
                        deletedAt: queueEntry.deletedAt,
                        snapshotAddedAt: entrySnapshot.addedAt
                    ) {
                        continue
                    }
                    queueEntry.sortIndex = entrySnapshot.sortIndex
                    queueEntry.addedAt = entrySnapshot.addedAt
                    queueEntry.isDeleted = false
                    queueEntry.deletedAt = nil
                    queueEntry.updatedAt = date
                    queueEntry.sourceDeviceID = deviceID
                } else {
                    let queueEntry = QueueEntrySync(
                            feedURL: entrySnapshot.identity.feedURL,
                            episodeID: entrySnapshot.identity.episodeID,
                            sortIndex: entrySnapshot.sortIndex,
                            addedAt: entrySnapshot.addedAt,
                            updatedAt: date,
                            sourceDeviceID: deviceID
                        )
                    modelContext.insert(queueEntry)
                    existingQueueEntries[queueID] = queueEntry
                }
            }
        }

        if authoritative {
            for (id, entry) in existingEntries where activeEntryIDs.contains(id) == false {
                entry.isDeleted = true
                entry.deletedAt = date
                entry.updatedAt = date
                entry.sourceDeviceID = deviceID
            }
            for (id, entry) in existingQueueEntries where activeQueueIDs.contains(id) == false {
                entry.isDeleted = true
                entry.deletedAt = date
                entry.updatedAt = date
                entry.sourceDeviceID = deviceID
            }
        }

        try save()
        committed = true
    }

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

    /// A snapshot is a projection of one device's local playlist, so it can be
    /// older than a removal that already reached this store — from another device
    /// via CloudKit, or from a dequeue whose tombstone landed while this publish
    /// was in flight. Clearing the tombstone in that case is what put finished
    /// episodes back at the top of Up Next, so an entry may only revive a
    /// tombstone when it was demonstrably added *after* the removal.
    private func shouldPreserveTombstone(
        isDeleted: Bool,
        deletedAt: Date?,
        snapshotAddedAt: Date
    ) -> Bool {
        guard isDeleted || deletedAt != nil else { return false }
        guard let deletedAt else { return false }
        return snapshotAddedAt <= deletedAt
    }

    /// The winning stored record for one episode across both streams.
    private struct StoredMember {
        let feedURL: String
        let episodeID: String
        let sortIndex: Int
        let addedAt: Date
        let updatedAt: Date
        let isDeleted: Bool
        let deletedAt: Date?

        var isActive: Bool { isDeleted == false && deletedAt == nil }
    }

    /// Merges a device's local playlist sequence into the stored membership
    /// (#542). The stored records stay the authority:
    ///
    /// - Members the snapshot does not show are kept where they are; a local
    ///   projection can lag behind (episodes not restored yet), so absence is
    ///   never a removal. Removals arrive only as explicit tombstones.
    /// - Local entries that already sit in stored order are left untouched:
    ///   no new timestamp, so they cannot beat newer remote records.
    /// - Only new, revived or moved entries are written. They take free
    ///   sort indices between their stored neighbours; the playlist is
    ///   renumbered (rows whose index changes) only when there is no room.
    /// - Removals and remote writes newer than this snapshot win.
    private func mergeEntries(
        _ snapshot: StoreSplitPlaylistSnapshot,
        playlistEntries: inout [String: PlaylistEntrySync],
        queueEntries: inout [String: QueueEntrySync],
        includesQueue: Bool,
        date: Date,
        deviceID: String
    ) {
        // 1. Effective stored record per episode, as PlaylistMembershipResolver
        //    picks it: newest wins, the queue stream wins ties.
        var stored: [String: StoredMember] = [:]
        func consider(_ member: StoredMember, isQueue: Bool) {
            let key = PlaylistMembershipResolver.identityKey(
                feedURL: member.feedURL, episodeID: member.episodeID
            )
            if let current = stored[key],
               member.updatedAt < current.updatedAt
                || (member.updatedAt == current.updatedAt && isQueue == false) {
                return
            }
            stored[key] = member
        }
        for entry in playlistEntries.values {
            consider(StoredMember(
                feedURL: entry.feedURL, episodeID: entry.episodeID,
                sortIndex: entry.sortIndex, addedAt: entry.addedAt,
                updatedAt: entry.updatedAt, isDeleted: entry.isDeleted,
                deletedAt: entry.deletedAt
            ), isQueue: false)
        }
        if includesQueue {
            for entry in queueEntries.values {
                consider(StoredMember(
                    feedURL: entry.feedURL, episodeID: entry.episodeID,
                    sortIndex: entry.sortIndex, addedAt: entry.addedAt,
                    updatedAt: entry.updatedAt, isDeleted: entry.isDeleted,
                    deletedAt: entry.deletedAt
                ), isQueue: true)
            }
        }

        // 2. Stored order of the active members, including ones this device
        //    cannot show yet.
        let storedOrder = stored.filter { $0.value.isActive }
            .sorted { lhs, rhs in
                if lhs.value.sortIndex != rhs.value.sortIndex {
                    return lhs.value.sortIndex < rhs.value.sortIndex
                }
                if lhs.value.addedAt != rhs.value.addedAt {
                    return lhs.value.addedAt < rhs.value.addedAt
                }
                return lhs.key < rhs.key
            }
            .map(\.key)
        let rank = Dictionary(uniqueKeysWithValues: storedOrder.enumerated().map { ($1, $0) })

        // 3. The local sequence, minus entries a removal or a newer write owns.
        var local: [(key: String, entry: StoreSplitPlaylistEntrySnapshot)] = []
        var fixed = Set<String>()
        var seen = Set<String>()
        for entry in snapshot.entries {
            let key = PlaylistMembershipResolver.identityKey(
                feedURL: entry.identity.feedURL, episodeID: entry.identity.episodeID
            )
            guard seen.insert(key).inserted else { continue }
            if let member = stored[key] {
                if member.isActive == false {
                    if member.updatedAt > date { continue }
                    if shouldPreserveTombstone(
                        isDeleted: member.isDeleted,
                        deletedAt: member.deletedAt,
                        snapshotAddedAt: entry.addedAt
                    ) { continue }
                } else if member.updatedAt > date {
                    // Another device moved it after this snapshot was taken.
                    fixed.insert(key)
                }
            }
            local.append((key, entry))
        }

        // 4. Local entries already in stored relative order stay untouched.
        let ranked = local.compactMap { item in rank[item.key].map { (item.key, $0) } }
        for index in Self.longestIncreasingRun(ranked.map(\.1)) {
            fixed.insert(ranked[index].0)
        }

        // 5. Merged order: stored members that stay put, then each changed
        //    local entry right after its local predecessor.
        let localKeys = Set(local.map(\.key))
        var merged = storedOrder.filter { fixed.contains($0) || localKeys.contains($0) == false }
        var previous: String?
        for (key, _) in local {
            if fixed.contains(key) {
                previous = key
                continue
            }
            let position = previous.flatMap { merged.firstIndex(of: $0).map { $0 + 1 } } ?? 0
            merged.insert(key, at: position)
            previous = key
        }
        let fixedKeys = fixed
        let isFixed: (String) -> Bool = { fixedKeys.contains($0) || localKeys.contains($0) == false }

        // 6. Sort indices.
        let targets = Self.sortIndices(
            for: merged,
            storedIndex: { stored[$0]?.sortIndex },
            isFixed: isFixed
        )

        // 7. Write only what changed.
        let localEntries = Dictionary(local.map { ($0.key, $0.entry) }, uniquingKeysWith: { first, _ in first })
        for (key, target) in zip(merged, targets) {
            let member = stored[key]
            let changed = isFixed(key) == false
            guard changed || member?.sortIndex != target else { continue }
            let feedURL: String
            let episodeID: String
            let addedAt: Date
            if changed, let entry = localEntries[key] {
                feedURL = entry.identity.feedURL
                episodeID = entry.identity.episodeID
                if let member, member.isActive {
                    addedAt = max(member.addedAt, entry.addedAt)
                } else {
                    addedAt = entry.addedAt
                }
            } else if let member {
                feedURL = member.feedURL
                episodeID = member.episodeID
                addedAt = member.addedAt
            } else {
                continue
            }

            let entryID = StableIdentityKey.make(snapshot.id, feedURL, episodeID)
            if let entry = playlistEntries[entryID] {
                entry.sortIndex = target
                entry.addedAt = addedAt
                entry.isDeleted = false
                entry.deletedAt = nil
                entry.updatedAt = date
                entry.sourceDeviceID = deviceID
            } else {
                let entry = PlaylistEntrySync(
                    playlistID: snapshot.id,
                    feedURL: feedURL,
                    episodeID: episodeID,
                    sortIndex: target,
                    addedAt: addedAt,
                    updatedAt: date,
                    sourceDeviceID: deviceID
                )
                modelContext.insert(entry)
                playlistEntries[entryID] = entry
            }

            guard includesQueue else { continue }
            let queueID = StableIdentityKey.make(feedURL, episodeID)
            if let queueEntry = queueEntries[queueID] {
                queueEntry.sortIndex = target
                queueEntry.addedAt = addedAt
                queueEntry.isDeleted = false
                queueEntry.deletedAt = nil
                queueEntry.updatedAt = date
                queueEntry.sourceDeviceID = deviceID
            } else {
                let queueEntry = QueueEntrySync(
                    feedURL: feedURL,
                    episodeID: episodeID,
                    sortIndex: target,
                    addedAt: addedAt,
                    updatedAt: date,
                    sourceDeviceID: deviceID
                )
                modelContext.insert(queueEntry)
                queueEntries[queueID] = queueEntry
            }
        }
    }

    /// Sort indices for `merged`: fixed members keep their stored index and
    /// runs of changed members take free slots between them. Falls back to
    /// 0...n-1 when the fixed indices leave no room.
    static func sortIndices(
        for merged: [String],
        storedIndex: (String) -> Int?,
        isFixed: (String) -> Bool
    ) -> [Int] {
        var result = [Int](repeating: 0, count: merged.count)
        var lastFixed: Int?
        var index = 0
        var fits = true
        while index < merged.count, fits {
            if isFixed(merged[index]), let value = storedIndex(merged[index]) {
                if let lastFixed, value <= lastFixed { fits = false; break }
                result[index] = value
                lastFixed = value
                index += 1
                continue
            }
            var end = index
            while end < merged.count,
                  isFixed(merged[end]) == false || storedIndex(merged[end]) == nil {
                end += 1
            }
            let count = end - index
            let upper = end < merged.count ? storedIndex(merged[end]) : nil
            let start: Int
            switch (lastFixed, upper) {
            case (nil, nil):
                start = 0
            case (let lower?, nil):
                start = lower + 1
            case (nil, let upper?):
                start = upper - count
            case (let lower?, let upper?):
                guard upper - lower - 1 >= count else { fits = false; continue }
                start = lower + 1
            }
            for offset in 0..<count { result[index + offset] = start + offset }
            lastFixed = start + count - 1
            index = end
        }
        return fits ? result : Array(merged.indices)
    }

    /// Indices into `values` of one longest strictly increasing subsequence.
    static func longestIncreasingRun(_ values: [Int]) -> [Int] {
        guard values.isEmpty == false else { return [] }
        var tails: [Int] = []          // indices into values
        var previous = [Int](repeating: -1, count: values.count)
        for (index, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if values[tails[mid]] < value { low = mid + 1 } else { high = mid }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var result: [Int] = []
        var cursor = tails.last ?? -1
        while cursor >= 0 {
            result.append(cursor)
            cursor = previous[cursor]
        }
        return result.reversed()
    }

    private func consolidateEntries<Model: PersistentModel>(
        _ records: [Model],
        id: KeyPath<Model, String>
    ) -> [String: Model] {
        var result: [String: Model] = [:]
        for record in records {
            let recordID = record[keyPath: id]
            if result[recordID] == nil {
                result[recordID] = record
            } else {
                modelContext.delete(record)
            }
        }
        return result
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
        let entries = (try modelContext.fetch(
            FetchDescriptor<PlaylistEntrySync>()
        )).filter { $0.playlistID == id }
        for entry in entries {
            entry.isDeleted = true
            entry.deletedAt = date
            entry.updatedAt = date
            entry.sourceDeviceID = deviceID
        }
        try save()
        committed = true
    }

    func tombstone(_ removals: [StoreSplitPlaylistRemoval], at date: Date = .now) {
        try? tombstoneDurably(removals, at: date)
    }

    func tombstoneDurably(_ removals: [StoreSplitPlaylistRemoval], at date: Date = .now) throws {
        guard removals.isEmpty == false else { return }
        var committed = false
        defer { if !committed { modelContext.rollback() } }
        let deviceID = ListeningDeviceIdentity.current().id

        for removal in removals {
            try tombstonePlaylistEntry(removal, at: date, deviceID: deviceID)
            if removal.isDefaultQueue {
                try tombstoneQueueEntry(removal, at: date, deviceID: deviceID)
            }
        }

        try save()
        committed = true
    }

    private func tombstonePlaylistEntry(
        _ removal: StoreSplitPlaylistRemoval,
        at date: Date,
        deviceID: String
    ) throws {
        let id = StableIdentityKey.make(
            removal.playlistID,
            removal.identity.feedURL,
            removal.identity.episodeID
        )
        let descriptor = FetchDescriptor<PlaylistEntrySync>(
            predicate: #Predicate<PlaylistEntrySync> { $0.id == id }
        )

        if let entry = try modelContext.fetch(descriptor).first {
            guard entry.addedAt <= date else { return }
            entry.isDeleted = true
            entry.deletedAt = date
            entry.updatedAt = date
            entry.sourceDeviceID = deviceID
        } else {
            let entry = PlaylistEntrySync(
                playlistID: removal.playlistID,
                feedURL: removal.identity.feedURL,
                episodeID: removal.identity.episodeID,
                sortIndex: 0,
                isDeleted: true,
                deletedAt: date,
                updatedAt: date,
                sourceDeviceID: deviceID
            )
            entry.isDeleted = true
            modelContext.insert(entry)
        }
    }

    private func tombstoneQueueEntry(
        _ removal: StoreSplitPlaylistRemoval,
        at date: Date,
        deviceID: String
    ) throws {
        let id = removal.identity.key
        let descriptor = FetchDescriptor<QueueEntrySync>(
            predicate: #Predicate<QueueEntrySync> { $0.id == id }
        )

        if let entry = try modelContext.fetch(descriptor).first {
            guard entry.addedAt <= date else { return }
            entry.isDeleted = true
            entry.deletedAt = date
            entry.updatedAt = date
            entry.sourceDeviceID = deviceID
        } else {
            let entry = QueueEntrySync(
                feedURL: removal.identity.feedURL,
                episodeID: removal.identity.episodeID,
                sortIndex: 0,
                isDeleted: true,
                deletedAt: date,
                updatedAt: date,
                sourceDeviceID: deviceID
            )
            entry.isDeleted = true
            modelContext.insert(entry)
        }
    }
}

struct StoreSplitPlaylistRepairResult: Sendable, Equatable {
    let playlistCount: Int
    let playlistEntryCount: Int
    let queueEntryCount: Int
    let missingRecordCount: Int

    var isComplete: Bool { missingRecordCount == 0 }
}

/// Repairs installs that were promoted to split-store reads before all of their
/// legacy playlists had been copied to UserState.sqlite. The rollout state is
/// intentionally not consulted: once an install is marked `newStoreReads`, the
/// normal migration no longer runs, which is exactly when this repair is needed.
///
/// Writes are additive/non-authoritative so a stale or empty legacy projection
/// on one device can never delete newer playlist records received from another.
actor StoreSplitPlaylistRepairService {
    private let legacyContainer: ModelContainer
    private let userStateContainer: ModelContainer

    private init(
        legacyContainer: ModelContainer,
        userStateContainer: ModelContainer
    ) {
        self.legacyContainer = legacyContainer
        self.userStateContainer = userStateContainer
    }

    nonisolated static func repair(
        legacyContainer: ModelContainer,
        userStateContainer: ModelContainer
    ) async -> StoreSplitPlaylistRepairResult {
        let service = StoreSplitPlaylistRepairService(
            legacyContainer: legacyContainer,
            userStateContainer: userStateContainer
        )
        return await service.run()
    }

    private func run() async -> StoreSplitPlaylistRepairResult {
        let legacyContext = ModelContext(legacyContainer)
        let playlists = (try? legacyContext.fetch(FetchDescriptor<Playlist>())) ?? []
        var snapshots: [StoreSplitPlaylistSnapshot] = []
        for playlist in playlists where playlist.isSmartPlaylist == false {
            if let snapshot = try? StoreSplitPlaylistSnapshotBuilder.build(
                playlistID: playlist.id,
                in: legacyContext
            ) {
                snapshots.append(snapshot)
            }
        }

        let expectedPlaylistIDs = Set(snapshots.map(\.id))
        let expectedPlaylistEntryIDs = Set(snapshots.flatMap { snapshot in
            snapshot.entries.map { entry in
                StableIdentityKey.make(
                    snapshot.id,
                    entry.identity.feedURL,
                    entry.identity.episodeID
                )
            }
        })
        let expectedQueueEntryIDs = Set(snapshots
            .filter { $0.title == Playlist.defaultQueueTitle }
            .flatMap { $0.entries.map(\.identity.key) })

        let writer = StoreSplitPlaylistSyncWriter(modelContainer: userStateContainer)
        for snapshot in snapshots {
            await writer.upsert(snapshot, authoritative: false)
        }

        // Verify the persisted result rather than trusting `saveIfNeeded`, which
        // deliberately swallows SwiftData save errors in older call sites.
        let verificationContext = ModelContext(userStateContainer)
        let storedPlaylistIDs = Set(
            ((try? verificationContext.fetch(FetchDescriptor<PlaylistSync>())) ?? [])
                .filter { $0.isDeleted == false }
                .map(\.id)
        )
        let storedPlaylistEntryIDs = Set(
            ((try? verificationContext.fetch(FetchDescriptor<PlaylistEntrySync>())) ?? [])
                .filter { $0.isDeleted == false }
                .map(\.id)
        )
        let storedQueueEntryIDs = Set(
            ((try? verificationContext.fetch(FetchDescriptor<QueueEntrySync>())) ?? [])
                .filter { $0.isDeleted == false }
                .map(\.id)
        )
        let missingRecordCount = expectedPlaylistIDs.subtracting(storedPlaylistIDs).count
            + expectedPlaylistEntryIDs.subtracting(storedPlaylistEntryIDs).count
            + expectedQueueEntryIDs.subtracting(storedQueueEntryIDs).count

        return StoreSplitPlaylistRepairResult(
            playlistCount: expectedPlaylistIDs.count,
            playlistEntryCount: expectedPlaylistEntryIDs.count,
            queueEntryCount: expectedQueueEntryIDs.count,
            missingRecordCount: missingRecordCount
        )
    }
}
