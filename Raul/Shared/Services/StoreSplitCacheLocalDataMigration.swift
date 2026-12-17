import Foundation
import SwiftData
import Synchronization

/// A local receipt lets a migration keep its source rows and still distinguish
/// an unprocessed field from one the user later cleared.
enum StoreSplitCacheDetailReceipt: String {
    case podcastSettings
    case bookmark

    private static let commitLock = Mutex(())

    /// The deferred cache pass can start while a portable import is already
    /// running. Serialize the receipt lookup and local save in both paths.
    static func withCommit<T: Sendable>(
        when historicalCacheIsOpen: Bool = true,
        _ commit: () throws -> T
    ) rethrows -> T {
        guard historicalCacheIsOpen else { return try commit() }
        return try commitLock.withLock { _ in try commit() }
    }

    func exists(for sourceID: String, in library: ModelContext) throws -> Bool {
        let context = ModelContext(try StoreSplitMigrationScratch.container(for: library.container))
        let id = receiptID(for: sourceID)
        var descriptor = FetchDescriptor<StoreSplitMigrationCheckpoint>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).isEmpty == false
    }

    /// Call only after the values are saved in the library. Receipts live in
    /// another file: dying between the two saves means the row is applied again,
    /// which only fills fields that are still empty.
    func record(_ sourceIDs: [String], in library: ModelContext) throws {
        guard sourceIDs.isEmpty == false else { return }
        let context = ModelContext(try StoreSplitMigrationScratch.container(for: library.container))
        context.autosaveEnabled = false
        for sourceID in Set(sourceIDs) where try exists(for: sourceID, in: library) == false {
            context.insert(StoreSplitMigrationCheckpoint(
                id: receiptID(for: sourceID),
                migrationVersion: 0,
                phase: "cache_detail_\(rawValue)",
                completedAt: .now
            ))
        }
        if context.hasChanges { try context.save() }
    }

    private func receiptID(for sourceID: String) -> String {
        StableIdentityKey.uuid(
            for: StableIdentityKey.make("historical-cache-detail", rawValue, sourceID)
        ).uuidString
    }
}

/// Copies the small cache-only local ledgers into the durable local library.
/// The cache remains intact as a recovery source. Rows are upserted by stable
/// identity and each page is saved independently, so an interrupted pass can
/// safely resume on the next launch.
enum StoreSplitCacheLocalDataMigration {
    private static let completedKey = "storeSplit.cacheLocalDataMigration.v1"
    private static let pageSize = 200

    static var isComplete: Bool {
        let defaults = UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
        return defaults.bool(forKey: completedKey)
    }

    /// Records completion when this install has no PodcastCache.sqlite at all
    /// (a fresh install, or one whose historical file is gone): there is no
    /// source row to copy, and a missing obsolete file must not keep startup
    /// trying to open, and thereby create, an empty cache.
    static func markCompleteBecauseSourceIsAbsent(
        defaults: UserDefaults = UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    ) {
        defaults.set(true, forKey: completedKey)
    }

    /// `mayAbandonUnresolvedRows`: the caller has established that the library
    /// is complete (no first build or feed fill pending), so a row that still
    /// has no target podcast or bookmark cannot be waiting for one. After
    /// `StoreCacheMigrationGiveUp.maximumUnresolvedPasses` such launches
    /// without progress the migration is recorded complete; the unresolved
    /// rows stay in the cache file and only their count is recorded.
    @discardableResult
    static func migrateIfNeeded(
        cache: ModelContainer?,
        library: ModelContainer,
        mayAbandonUnresolvedRows: Bool = false,
        defaults: UserDefaults = UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    ) -> Bool {
        guard let cache else { return false }
        guard defaults.bool(forKey: completedKey) == false else { return true }

        do {
            try migrateMissingEpisodeReferences(from: cache, to: library)
            try migrateTranscriptAlignments(from: cache, to: library)
            try migrateTranscriptJobs(from: cache, to: library)
            try migrateTranscriptionRecords(from: cache, to: library)
            let unresolved = try migrateLocalDetails(from: cache, to: library)
            guard unresolved == 0 else {
                guard StoreCacheMigrationGiveUp.recordUnresolvedPass(
                    .localData,
                    unresolvedRows: unresolved,
                    mayAbandon: mayAbandonUnresolvedRows,
                    defaults: defaults
                ) else { return false }
                defaults.set(true, forKey: completedKey)
                return true
            }
            StoreCacheMigrationGiveUp.clearAttempts(.localData, defaults: defaults)
            defaults.set(true, forKey: completedKey)
            CrashBreadcrumbs.shared.record("cache_local_data_migration_completed")
            return true
        } catch {
            CrashBreadcrumbs.shared.record("cache_local_data_migration_deferred")
            return false
        }
    }

    private static func migrateTranscriptionRecords(
        from cache: ModelContainer,
        to library: ModelContainer
    ) throws {
        let source = ModelContext(cache)
        let destination = ModelContext(library)
        var offset = 0
        while true {
            var page = FetchDescriptor<CachedTranscriptionRecord>(
                sortBy: [SortDescriptor(\.id)]
            )
            page.fetchOffset = offset
            page.fetchLimit = pageSize
            let rows = try source.fetch(page)
            guard rows.isEmpty == false else { break }
            for row in rows {
                guard let id = UUID(uuidString: row.id), let episodeURL = row.episodeURL else {
                    continue
                }
                var descriptor = FetchDescriptor<TranscriptionRecord>(
                    predicate: #Predicate { $0.id == id }
                )
                descriptor.fetchLimit = 1
                if try destination.fetch(descriptor).first != nil { continue }
                let record = TranscriptionRecord(
                    episodeURL: episodeURL,
                    episodeTitle: row.episodeTitle,
                    podcastTitle: row.podcastTitle,
                    localeIdentifier: row.localeIdentifier,
                    startedAt: row.startedAt,
                    finishedAt: row.finishedAt,
                    audioDuration: row.audioDuration
                )
                record.id = id
                record.transcriptionDuration = row.transcriptionDuration
                destination.insert(record)
            }
            try destination.save()
            offset += rows.count
            if rows.count < pageSize { break }
        }
    }

    /// Local settings and bookmark details have canonical fields on the
    /// corresponding SharedDatabase models. A receipt is recorded once its
    /// canonical values are saved, so later retries leave an applied row alone.
    private static func migrateLocalDetails(
        from cache: ModelContainer,
        to library: ModelContainer
    ) throws -> Int {
        let source = ModelContext(cache)
        var unresolved = 0
        let decoder = JSONDecoder()
        var lastSettingsID: String?
        while true {
            var page: FetchDescriptor<CachedPodcastLocalSettings>
            if let lastSettingsID {
                page = FetchDescriptor(
                    predicate: #Predicate { $0.id > lastSettingsID },
                    sortBy: [SortDescriptor(\.id)]
                )
            } else {
                page = FetchDescriptor(sortBy: [SortDescriptor(\.id)])
            }
            page.fetchLimit = pageSize
            let rows = try source.fetch(page)
            guard rows.isEmpty == false else { break }
            try StoreSplitCacheDetailReceipt.withCommit {
                let destination = ModelContext(library)
                destination.autosaveEnabled = false
                var applied: [String] = []
                for row in rows {
                    lastSettingsID = row.id
                    if try StoreSplitCacheDetailReceipt.podcastSettings.exists(for: row.id, in: destination) { continue }
                    guard let payload = try? decoder.decode(PodcastLocalSettingsPayload.self, from: row.payload),
                          try applyLocalSettings(payload, feedKey: row.feedURL, in: destination) else {
                        unresolved += 1
                        continue
                    }
                    applied.append(row.id)
                }
                if destination.hasChanges { try destination.save() }
                try StoreSplitCacheDetailReceipt.podcastSettings.record(applied, in: destination)
            }
            if rows.count < pageSize { break }
        }

        var lastBookmarkID: String?
        while true {
            var page: FetchDescriptor<CachedBookmarkDetail>
            if let lastBookmarkID {
                page = FetchDescriptor(
                    predicate: #Predicate { $0.id > lastBookmarkID },
                    sortBy: [SortDescriptor(\.id)]
                )
            } else {
                page = FetchDescriptor(sortBy: [SortDescriptor(\.id)])
            }
            page.fetchLimit = pageSize
            let rows = try source.fetch(page)
            guard rows.isEmpty == false else { break }
            try StoreSplitCacheDetailReceipt.withCommit {
                let destination = ModelContext(library)
                destination.autosaveEnabled = false
                var applied: [String] = []
                for row in rows {
                    lastBookmarkID = row.id
                    if try StoreSplitCacheDetailReceipt.bookmark.exists(for: row.id, in: destination) { continue }
                    guard try applyBookmarkDetail(row, in: destination) else {
                        unresolved += 1
                        continue
                    }
                    applied.append(row.id)
                }
                if destination.hasChanges { try destination.save() }
                try StoreSplitCacheDetailReceipt.bookmark.record(applied, in: destination)
            }
            if rows.count < pageSize { break }
        }
        return unresolved
    }

    private static func applyLocalSettings(
        _ payload: PodcastLocalSettingsPayload,
        feedKey: String?,
        in context: ModelContext
    ) throws -> Bool {
        if let feedKey {
            let feedURL = URL(string: feedKey).map(PodcastFeedIdentity.normalizedFeedURLString)
                .flatMap(URL.init(string:)) ?? URL(string: feedKey)
            guard let feedURL else { return false }
            var descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.feed == feedURL })
            descriptor.fetchLimit = 1
            guard let podcast = try context.fetch(descriptor).first else { return false }
            if podcast.settings == nil {
                let settings = PodcastSettings(podcast: podcast)
                context.insert(settings)
                podcast.settings = settings
                payload.apply(to: settings)
            }
        } else {
            let globalTitle = PodcastSettings.globalSettingsTitle
            var descriptor = FetchDescriptor<PodcastSettings>(predicate: #Predicate { $0.title == globalTitle })
            descriptor.fetchLimit = 1
            if try context.fetch(descriptor).isEmpty {
                let settings = PodcastSettings(defaultSettings: true)
                context.insert(settings)
                payload.apply(to: settings)
                if settings.title == nil { settings.title = PodcastSettings.globalSettingsTitle }
            }
        }
        return true
    }

    private static func applyBookmarkDetail(
        _ detail: CachedBookmarkDetail,
        in context: ModelContext
    ) throws -> Bool {
        guard let id = UUID(uuidString: detail.id) else { return false }
        // Query the Marker root: a Bookmark predicate on inherited `uuid` traps in SwiftData (#420).
        let optionalID: UUID? = id
        let descriptor = FetchDescriptor<Marker>(predicate: #Predicate { $0.uuid == optionalID })
        guard let bookmark = try context.fetch(descriptor).lazy.compactMap({ $0 as? Bookmark }).first else { return false }
        if bookmark.imageData == nil { bookmark.imageData = detail.imageData }
        if bookmark.duration == nil { bookmark.duration = detail.duration }
        if bookmark.endTime == nil { bookmark.endTime = detail.endTime }
        if bookmark.link == nil { bookmark.link = detail.link }
        if bookmark.progress == nil { bookmark.progress = detail.progress }
        return true
    }

    private static func migrateMissingEpisodeReferences(
        from cache: ModelContainer,
        to library: ModelContainer
    ) throws {
        let source = ModelContext(cache)
        let destination = ModelContext(library)
        var offset = 0
        while true {
            var page = FetchDescriptor<CachedMissingEpisodeReference>(
                sortBy: [SortDescriptor(\.id)]
            )
            page.fetchOffset = offset
            page.fetchLimit = pageSize
            let rows = try source.fetch(page)
            guard rows.isEmpty == false else { break }
            for row in rows {
                let id = row.id
                var existing = FetchDescriptor<CachedMissingEpisodeReference>(
                    predicate: #Predicate { $0.id == id }
                )
                existing.fetchLimit = 1
                if try destination.fetch(existing).first != nil { continue }
                let copied = CachedMissingEpisodeReference(
                    id: row.id,
                    streamRawValue: row.streamRawValue,
                    sourceRecordID: row.sourceRecordID,
                    feedURL: row.feedURL,
                    episodeID: row.episodeID,
                    sourceUpdatedAt: row.sourceUpdatedAt,
                    payloadDigest: row.payloadDigest,
                    generation: row.generation,
                    nextAttemptAt: row.nextAttemptAt
                )
                copied.attemptCount = row.attemptCount
                copied.contentProjectionPending = row.contentProjectionPending
                destination.insert(copied)
            }
            try destination.save()
            offset += rows.count
            if rows.count < pageSize { break }
        }
    }

    private static func migrateTranscriptAlignments(
        from cache: ModelContainer,
        to library: ModelContainer
    ) throws {
        let source = ModelContext(cache)
        let destination = ModelContext(library)
        var offset = 0
        while true {
            var page = FetchDescriptor<CachedTranscriptAlignment>(
                sortBy: [SortDescriptor(\.id)]
            )
            page.fetchOffset = offset
            page.fetchLimit = pageSize
            let rows = try source.fetch(page)
            guard rows.isEmpty == false else { break }
            for row in rows {
                let id = row.id
                var descriptor = FetchDescriptor<CachedTranscriptAlignment>(
                    predicate: #Predicate { $0.id == id }
                )
                descriptor.fetchLimit = 1
                if let existing = try destination.fetch(descriptor).first {
                    guard row.updatedAt > existing.updatedAt else { continue }
                    existing.episodeID = row.episodeID
                    existing.episodeURL = row.episodeURL
                    existing.mediaFingerprint = row.mediaFingerprint
                    existing.transcriptRevision = row.transcriptRevision
                    existing.anchorsJSON = row.anchorsJSON
                    existing.gapsJSON = row.gapsJSON
                    existing.updatedAt = row.updatedAt
                } else {
                    destination.insert(CachedTranscriptAlignment(
                        id: row.id,
                        episodeID: row.episodeID,
                        episodeURL: row.episodeURL,
                        mediaFingerprint: row.mediaFingerprint,
                        transcriptRevision: row.transcriptRevision,
                        anchorsJSON: row.anchorsJSON,
                        gapsJSON: row.gapsJSON,
                        updatedAt: row.updatedAt
                    ))
                }
            }
            try destination.save()
            offset += rows.count
            if rows.count < pageSize { break }
        }
    }

    private static func migrateTranscriptJobs(
        from cache: ModelContainer,
        to library: ModelContainer
    ) throws {
        let source = ModelContext(cache)
        let destination = ModelContext(library)
        var offset = 0
        while true {
            var page = FetchDescriptor<CachedTranscriptSynchronizationJob>(
                sortBy: [SortDescriptor(\.id)]
            )
            page.fetchOffset = offset
            page.fetchLimit = pageSize
            let rows = try source.fetch(page)
            guard rows.isEmpty == false else { break }
            for row in rows {
                let id = row.id
                var descriptor = FetchDescriptor<CachedTranscriptSynchronizationJob>(
                    predicate: #Predicate { $0.id == id }
                )
                descriptor.fetchLimit = 1
                if let existing = try destination.fetch(descriptor).first {
                    if row.enqueuedAt < existing.enqueuedAt {
                        existing.enqueuedAt = row.enqueuedAt
                    }
                    continue
                }
                destination.insert(CachedTranscriptSynchronizationJob(
                    id: row.id,
                    episodeURL: row.episodeURL,
                    enqueuedAt: row.enqueuedAt
                ))
            }
            try destination.save()
            offset += rows.count
            if rows.count < pageSize { break }
        }
    }
}

/// Bounds the cache-only migrations' retries for rows that can never resolve
/// (#394). Their completion flags used to stay unset forever, so the cache was
/// opened and the whole migration repeated on every launch.
///
/// A pass counts only when the caller says the target library is complete; a
/// pass that resolved more rows than the previous one starts the count again.
/// Giving up records the migration complete and keeps the unresolved count.
/// It never deletes the rows: they stay in PodcastCache.sqlite.
enum StoreCacheMigrationGiveUp {
    enum Migration: String, CaseIterable {
        case localData = "cache_local_data"
        case aiContent = "cache_ai_content"
    }

    static let maximumUnresolvedPasses = 3

    private static func attemptsKey(_ migration: Migration) -> String {
        "storeSplit.\(migration.rawValue).unresolvedPasses.v1"
    }
    private static func lastCountKey(_ migration: Migration) -> String {
        "storeSplit.\(migration.rawValue).lastUnresolvedRows.v1"
    }
    static func abandonedKey(_ migration: Migration) -> String {
        "storeSplit.\(migration.rawValue).abandonedRows.v1"
    }

    /// Returns true when the migration should now be recorded complete.
    static func recordUnresolvedPass(
        _ migration: Migration,
        unresolvedRows: Int,
        mayAbandon: Bool,
        defaults: UserDefaults
    ) -> Bool {
        CrashBreadcrumbs.shared.record(
            "\(migration.rawValue)_migration_deferred",
            details: "unresolved=\(unresolvedRows),may_abandon=\(mayAbandon)"
        )
        guard mayAbandon else { return false }
        var passes = defaults.integer(forKey: attemptsKey(migration))
        if let previous = defaults.object(forKey: lastCountKey(migration)) as? Int,
           unresolvedRows < previous {
            passes = 0
        }
        passes += 1
        defaults.set(passes, forKey: attemptsKey(migration))
        defaults.set(unresolvedRows, forKey: lastCountKey(migration))
        guard passes >= maximumUnresolvedPasses else { return false }
        defaults.set(unresolvedRows, forKey: abandonedKey(migration))
        CrashBreadcrumbs.shared.record(
            "\(migration.rawValue)_migration_abandoned_rows",
            details: "rows=\(unresolvedRows),passes=\(passes)"
        )
        return true
    }

    static func clearAttempts(_ migration: Migration, defaults: UserDefaults) {
        defaults.removeObject(forKey: attemptsKey(migration))
        defaults.removeObject(forKey: lastCountKey(migration))
    }

    static func abandonedRows(_ migration: Migration, defaults: UserDefaults) -> Int? {
        defaults.object(forKey: abandonedKey(migration)) as? Int
    }

    /// Counts only, for Support Diagnostics.
    static func diagnosticSummary(
        defaults: UserDefaults = UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    ) -> String {
        let parts = Migration.allCases.compactMap { migration -> String? in
            if let rows = abandonedRows(migration, defaults: defaults) {
                return "\(migration.rawValue)=abandoned_rows:\(rows)"
            }
            let passes = defaults.integer(forKey: attemptsKey(migration))
            return passes > 0 ? "\(migration.rawValue)=unresolved_passes:\(passes)" : nil
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ", ")
    }
}
