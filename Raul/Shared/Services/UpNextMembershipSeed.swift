import Foundation
import SwiftData

struct UpNextSeedReport: Sendable, Equatable {
    enum Source: String, Sendable {
        case localQueue
        case legacyRecords
    }

    let source: Source
    let seededCount: Int
    let tombstonedCount: Int
    let backupURL: URL?
}

/// The one-way boundary from the legacy Up Next records (`QueueEntrySync` and
/// `PlaylistEntrySync` under any other Up Next playlist ID) to the single
/// authority under `Playlist.upNextMembershipID` (#542). This is the only code
/// that reads the legacy records. See `Documentation/UpNextMembership.md`.
enum UpNextMembershipSeed {
    /// Canonical Up Next membership exists once either its header or any of
    /// its entries has arrived; entries can be delivered before the header.
    static func isSeeded(in context: ModelContext) throws -> Bool {
        let id = Playlist.upNextMembershipID
        var header = FetchDescriptor<PlaylistSync>(predicate: #Predicate { $0.id == id })
        header.fetchLimit = 1
        if try context.fetchCount(header) > 0 { return true }
        var entries = FetchDescriptor<PlaylistEntrySync>(predicate: #Predicate { $0.playlistID == id })
        entries.fetchLimit = 1
        return try context.fetchCount(entries) > 0
    }

    /// Runs before a playlist import. Seeds once per account: an upgraded
    /// install from its own visible queue, any other install from the legacy
    /// records with their original timestamps (so an upgraded install's seed
    /// always outranks it).
    static func runIfNeeded(
        libraryContainer: ModelContainer,
        userStateContainer: ModelContainer,
        libraryOrigin: StoreLibraryOrigin? = StoreLibraryOrigin.current(libraryFileExists: true)
    ) async {
        do {
            guard try isSeeded(in: ModelContext(userStateContainer)) == false else { return }
            let report: UpNextSeedReport
            if libraryOrigin == .legacy,
               Playlist.existingDefaultQueue(in: ModelContext(libraryContainer)) != nil {
                report = try await replaceWithLocalQueue(
                    libraryContainer: libraryContainer,
                    userStateContainer: userStateContainer
                )
            } else {
                // Nothing from iCloud yet: seeding now would mark an empty
                // queue as authoritative and ignore the records still on the
                // way. Try again at the next import.
                guard try hasLegacyRecords(in: ModelContext(userStateContainer)) else { return }
                report = try seedFromLegacyRecords(userStateContainer: userStateContainer)
            }
            CrashBreadcrumbs.shared.record(
                "up_next_membership_seeded",
                details: "source=\(report.source.rawValue),members=\(report.seededCount),tombstones=\(report.tombstonedCount)"
            )
        } catch {
            // Retried before the next import; the queue keeps its projection.
            CrashBreadcrumbs.shared.record("up_next_membership_seed_deferred")
        }
    }

    /// Makes this device's visible Up Next the authoritative membership: every
    /// local member becomes active in local order and every other active
    /// reference (canonical or legacy) gets a tombstone. A JSON backup of the
    /// previous records is written first. Used by upgraded installs once and
    /// by the DEBUG repair.
    static func replaceWithLocalQueue(
        libraryContainer: ModelContainer,
        userStateContainer: ModelContainer,
        date: Date = .now
    ) async throws -> UpNextSeedReport {
        let libraryContext = ModelContext(libraryContainer)
        guard let queue = Playlist.existingDefaultQueue(in: libraryContext) else {
            throw PlaylistPersistenceError.storageUnavailable
        }
        let queueID = queue.id
        let localEntries = try libraryContext.fetch(FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == queueID },
            sortBy: [SortDescriptor(\.order), SortDescriptor(\.dateAdded)]
        ))
        var localKeys = Set<String>()
        var order: [EpisodeStableIdentity] = []
        var upserts: [PlaylistMembershipChange.Upsert] = []
        for entry in localEntries {
            guard let identity = entry.episode?.stableEpisodeIdentity,
                  localKeys.insert(PlaylistMembershipResolver.identityKey(for: identity)).inserted else { continue }
            order.append(identity)
            upserts.append(.init(identity: identity, addedAt: entry.dateAdded ?? .distantPast))
        }
        let settings = queue.storeSplitSnapshot

        let stateContext = ModelContext(userStateContainer)
        let backupURL = try? writeBackup(in: stateContext, date: date)
        var removals: [EpisodeStableIdentity] = []
        var removedKeys = Set<String>()
        func remove(feedURL: String, episodeID: String) {
            let key = PlaylistMembershipResolver.identityKey(feedURL: feedURL, episodeID: episodeID)
            guard localKeys.contains(key) == false, removedKeys.insert(key).inserted else { return }
            removals.append(EpisodeStableIdentity(feedURL: feedURL, episodeID: episodeID))
        }
        for reference in try legacyEffectiveMembership(in: stateContext) {
            remove(feedURL: reference.feedURL, episodeID: reference.episodeID)
        }
        let canonical = try PlaylistMembershipResolver.records(
            aliasIDs: [Playlist.upNextMembershipID], in: stateContext
        )
        for reference in PlaylistMembershipResolver.effectiveMembership(
            playlistEntries: canonical, aliasIDs: [Playlist.upNextMembershipID]
        ).values {
            remove(feedURL: reference.feedURL, episodeID: reference.episodeID)
        }

        let writer = StoreSplitPlaylistSyncWriter(modelContainer: userStateContainer)
        try await writer.upsertSettings(settings, at: date)
        // Members already in the authority are moved, not re-added: keep
        // their `addedAt` so played-episode rules still see the original add.
        try await writer.apply(PlaylistMembershipChange(
            playlistID: Playlist.upNextMembershipID,
            order: order,
            upserts: upserts,
            removals: removals,
            date: date
        ))
        return UpNextSeedReport(
            source: .localQueue,
            seededCount: upserts.count,
            tombstonedCount: removals.count,
            backupURL: backupURL
        )
    }

    /// Copies the legacy effective membership under the canonical ID, keeping
    /// each record's own `updatedAt` so it never outranks a later decision.
    static func seedFromLegacyRecords(userStateContainer: ModelContainer) throws -> UpNextSeedReport {
        let context = ModelContext(userStateContainer)
        let members = try legacyEffectiveMembership(in: context)
        let deviceID = ListeningDeviceIdentity.current().id
        // The header is dated in the past so a real settings edit always wins.
        context.insert(PlaylistSync(
            id: Playlist.upNextMembershipID,
            title: Playlist.defaultQueueTitle,
            symbolName: Playlist.defaultQueueSymbolName,
            sortIndex: 0,
            kindRawValue: Playlist.Kind.manual.rawValue,
            createdAt: .distantPast,
            updatedAt: .distantPast,
            sourceDeviceID: deviceID
        ))
        for (position, member) in members.enumerated() {
            context.insert(PlaylistEntrySync(
                playlistID: Playlist.upNextMembershipID,
                feedURL: member.feedURL,
                episodeID: member.episodeID,
                sortIndex: position * StoreSplitPlaylistTransaction.sortIndexSpacing,
                addedAt: member.addedAt,
                updatedAt: member.updatedAt,
                sourceDeviceID: deviceID
            ))
        }
        try context.save()
        return UpNextSeedReport(source: .legacyRecords, seededCount: members.count,
                                tombstonedCount: 0, backupURL: nil)
    }

    // MARK: Legacy records (read-only)

    static func hasLegacyRecords(in context: ModelContext) throws -> Bool {
        var queue = FetchDescriptor<QueueEntrySync>()
        queue.fetchLimit = 1
        if try context.fetchCount(queue) > 0 { return true }
        for id in try legacyAliasIDs(in: context) {
            var entries = FetchDescriptor<PlaylistEntrySync>(predicate: #Predicate { $0.playlistID == id })
            entries.fetchLimit = 1
            if try context.fetchCount(entries) > 0 { return true }
        }
        return false
    }

    /// Every Up Next playlist ID other than the canonical one.
    static func legacyAliasIDs(in context: ModelContext) throws -> Set<String> {
        let title = Playlist.defaultQueueTitle
        let headers = try context.fetch(FetchDescriptor<PlaylistSync>(
            predicate: #Predicate<PlaylistSync> { $0.title == title }
        ))
        return Set(headers.map(\.id) + [Playlist.defaultQueueSyncID])
            .subtracting([Playlist.upNextMembershipID])
    }

    /// The pre-#542 rule: per identity the newest record across the legacy
    /// playlist aliases and `QueueEntrySync` wins, the queue record on a tie.
    static func legacyEffectiveMembership(in context: ModelContext) throws -> [PlaylistMembershipResolver.Reference] {
        struct Candidate {
            let reference: PlaylistMembershipResolver.Reference
            let isTombstone: Bool
            let isQueue: Bool
        }
        var winners: [String: Candidate] = [:]
        func offer(_ candidate: Candidate) {
            let key = candidate.reference.identityKey
            if let current = winners[key] {
                let currentDate = current.reference.updatedAt
                let date = candidate.reference.updatedAt
                guard date > currentDate || (date == currentDate && candidate.isQueue && !current.isQueue) else { return }
            }
            winners[key] = candidate
        }
        func reference(feedURL: String, episodeID: String, addedAt: Date, sortIndex: Int, updatedAt: Date) -> PlaylistMembershipResolver.Reference {
            .init(identityKey: PlaylistMembershipResolver.identityKey(feedURL: feedURL, episodeID: episodeID),
                  feedURL: feedURL, episodeID: episodeID, addedAt: addedAt, sortIndex: sortIndex, updatedAt: updatedAt)
        }
        for record in try PlaylistMembershipResolver.records(aliasIDs: legacyAliasIDs(in: context), in: context) {
            offer(Candidate(
                reference: reference(feedURL: record.feedURL, episodeID: record.episodeID, addedAt: record.addedAt,
                                     sortIndex: record.sortIndex, updatedAt: record.updatedAt),
                isTombstone: record.isDeleted || record.deletedAt != nil,
                isQueue: false
            ))
        }
        for record in try context.fetch(FetchDescriptor<QueueEntrySync>()) {
            offer(Candidate(
                reference: reference(feedURL: record.feedURL, episodeID: record.episodeID, addedAt: record.addedAt,
                                     sortIndex: record.sortIndex, updatedAt: record.updatedAt),
                isTombstone: record.isDeleted || record.deletedAt != nil,
                isQueue: true
            ))
        }
        let active = winners.compactMapValues { $0.isTombstone ? nil : $0.reference }
        return PlaylistMembershipResolver.ordered(active)
    }

    // MARK: Backup

    private struct BackupRecord: Codable {
        let stream: String
        let id: String
        let playlistID: String?
        let feedURL: String
        let episodeID: String
        let sortIndex: Int
        let addedAt: Date
        let updatedAt: Date
        let isDeleted: Bool
    }

    /// A private, device-local copy of every Up Next record before a replace.
    private static func writeBackup(in context: ModelContext, date: Date) throws -> URL {
        let ids = try legacyAliasIDs(in: context).union([Playlist.upNextMembershipID])
        var records = try PlaylistMembershipResolver.records(aliasIDs: ids, in: context).map {
            BackupRecord(stream: "playlistEntry", id: $0.id, playlistID: $0.playlistID, feedURL: $0.feedURL,
                         episodeID: $0.episodeID, sortIndex: $0.sortIndex, addedAt: $0.addedAt,
                         updatedAt: $0.updatedAt, isDeleted: $0.isDeleted || $0.deletedAt != nil)
        }
        records += try context.fetch(FetchDescriptor<QueueEntrySync>()).map {
            BackupRecord(stream: "queueEntry", id: $0.id, playlistID: nil, feedURL: $0.feedURL,
                         episodeID: $0.episodeID, sortIndex: $0.sortIndex, addedAt: $0.addedAt,
                         updatedAt: $0.updatedAt, isDeleted: $0.isDeleted || $0.deletedAt != nil)
        }
        let directory = URL.applicationSupportDirectory.appending(path: "UpNextMembershipBackups", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "up-next-\(Int(date.timeIntervalSince1970)).json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(records).write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
}
