import Foundation
import SwiftData
import Darwin
import SQLite3

/// Where the library in `SharedDatabase.sqlite` came from.
///
/// Today a file at that path always means an upgraded device. Once other devices
/// build a library there, this is what must keep them out of the upgrade-only
/// passes: the copy into UserState and `cleanUpStaleSubscriptionsIfNeeded`, which
/// would remove real subscriptions a half-built library doesn't hold yet.
enum StoreLibraryOrigin: String {
    /// An existing library from before the store split.
    case legacy
    /// Built on this device from UserState, the cache and feeds.
    case built

    static let key = "storeSplit.libraryOrigin.v1"

    private static var appGroupDefaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    /// A file with no record is legacy: no build has recorded otherwise.
    static func current(
        libraryFileExists: Bool,
        defaults: UserDefaults = appGroupDefaults
    ) -> StoreLibraryOrigin? {
        guard libraryFileExists else { return nil }
        return defaults.string(forKey: key).flatMap(StoreLibraryOrigin.init(rawValue:)) ?? .legacy
    }

    static func recordExistingLibraryOpened(defaults: UserDefaults = appGroupDefaults) {
        guard defaults.string(forKey: key) == nil else { return }
        defaults.set(StoreLibraryOrigin.legacy.rawValue, forKey: key)
    }

    /// Must run before a built file appears at the final path. A crash in between
    /// leaves a record with no file, which is harmless; the reverse reads as legacy.
    static func recordBuilt(defaults: UserDefaults = appGroupDefaults) {
        defaults.set(StoreLibraryOrigin.built.rawValue, forKey: key)
    }
}

/// Moves a completed split-install runtime into the permanent library path.
/// The caller must release every container that can open either file before
/// invoking this helper (including extension-owned containers).
enum StoreRuntimePromotion {
    enum Outcome: Equatable {
        case promoted
        case alreadyPromoted
    }

    enum PromotionError: Error, Equatable {
        case containersNotReleased
        case differentDirectories
        case runtimeMissing
        case destinationExists
        case checkpointFailed(StoreWriteAheadLog.Outcome)
        case runtimeSidecarRemains
        case renameFailed(Int32)
    }

    private static var appGroupDefaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    /// Checkpoints the source WAL, then uses an exclusive atomic rename. On a
    /// caught failure, the origin marker is restored to its exact prior value;
    /// runtime projection cursors and readiness markers are never touched.
    static func promote(
        runtimeURL: URL,
        sharedURL: URL,
        containersReleased: Bool,
        defaults: UserDefaults = appGroupDefaults
    ) throws -> Outcome {
        guard containersReleased else { throw PromotionError.containersNotReleased }

        let manager = FileManager.default
        let source = runtimeURL.standardizedFileURL
        let destination = sharedURL.standardizedFileURL
        let sourceDirectory = source.deletingLastPathComponent()
        guard sourceDirectory == destination.deletingLastPathComponent() else {
            throw PromotionError.differentDirectories
        }

        let sourceExists = manager.fileExists(atPath: source.path)
        let destinationExists = manager.fileExists(atPath: destination.path)
        if !sourceExists,
           destinationExists,
           StoreLibraryOrigin.current(libraryFileExists: true, defaults: defaults) == .built {
            return .alreadyPromoted
        }
        guard sourceExists else { throw PromotionError.runtimeMissing }
        // Do not let rename replace a library or orphaned SQLite sidecar.
        guard !destinationExists,
              !manager.fileExists(atPath: destination.path + "-wal"),
              !manager.fileExists(atPath: destination.path + "-shm") else {
            throw PromotionError.destinationExists
        }

        let writeAheadLogURL = URL(fileURLWithPath: source.path + "-wal")
        if manager.fileExists(atPath: writeAheadLogURL.path) {
            let checkpoint = StoreWriteAheadLog.trim(storeURL: source, thresholdBytes: 0)
            guard checkpoint == .trimmed else {
                throw PromotionError.checkpointFailed(checkpoint)
            }
        }
        var connection: OpaquePointer?
        guard sqlite3_open_v2(source.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let connection else {
            if let connection { sqlite3_close(connection) }
            throw PromotionError.checkpointFailed(.failed)
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 100)
        try closeWriteAheadLog(connection)
        let lockResult = sqlite3_exec(connection, "BEGIN EXCLUSIVE", nil, nil, nil)
        guard lockResult == SQLITE_OK else { throw checkpointError(lockResult) }
        defer { sqlite3_exec(connection, "ROLLBACK", nil, nil, nil) }

        // SwiftData can leave a source-named shared-memory file after its WAL
        // is gone. Keep it intact. Only the main database carries data now.
        guard !manager.fileExists(atPath: writeAheadLogURL.path) else {
            throw PromotionError.runtimeSidecarRemains
        }

        let hadOrigin = defaults.object(forKey: StoreLibraryOrigin.key) != nil
        let previousOrigin = defaults.object(forKey: StoreLibraryOrigin.key)
        StoreLibraryOrigin.recordBuilt(defaults: defaults)
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                renameatx_np(AT_FDCWD, sourcePath, AT_FDCWD, destinationPath, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else {
            if hadOrigin, let previousOrigin {
                defaults.set(previousOrigin, forKey: StoreLibraryOrigin.key)
            } else {
                defaults.removeObject(forKey: StoreLibraryOrigin.key)
            }
            throw PromotionError.renameFailed(errno)
        }
        return .promoted
    }

    /// SQLite can leave WAL only if it can obtain exclusive access. An idle
    /// connection can permit a checkpoint but still prevent the mode change.
    private static func closeWriteAheadLog(_ connection: OpaquePointer) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(connection, "PRAGMA journal_mode=DELETE", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK else { throw checkpointError(prepared) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else { throw checkpointError(result) }
        guard let mode = sqlite3_column_text(statement, 0), String(cString: mode) == "delete" else {
            throw PromotionError.checkpointFailed(.busy)
        }
    }

    private static func checkpointError(_ result: Int32) -> PromotionError {
        .checkpointFailed(result == SQLITE_BUSY || result == SQLITE_LOCKED ? .busy : .failed)
    }
}

/// Tracks the one-time copy of an upgraded device's user data into UserState.
/// The app runs from its existing local library throughout, so this never holds
/// up startup; it only decides what may be imported back.
enum StoreCutoverState {
    private static let copyPhaseKey = "storeSplit.localLibraryCopyPhase"
    private static let startedKey = "storeSplit.localLibraryMigrationStarted.v1"
    private static let startedAtKey = "storeSplit.localLibraryStartedAt.v1"
    // v3: corrects baselines counted from duplicate summary rows and removes
    // finished episodes from playlists on devices that already ran earlier builds.
    static let deferredCompleteKey = "storeSplit.deferredMigrationComplete.v3"

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    nonisolated static var isDeferredMigrationPending: Bool {
        defaults.bool(forKey: startedKey) && defaults.bool(forKey: deferredCompleteKey) == false
    }

    /// Called when an upgraded device opens its library with CloudKit off.
    static func beginLocalLibrary() {
        StoreDevelopmentConfiguration.markLegacyCloudCutoverCompleted()
        defaults.set(true, forKey: startedKey)
        if defaults.object(forKey: startedAtKey) == nil {
            defaults.set(Date(), forKey: startedAtKey)
        }
        var expected = UserDefaults.standard.stringArray(forKey: StoreLineage.key) ?? []
        if expected.contains("SharedDatabase.sqlite") == false {
            expected.append("SharedDatabase.sqlite")
            UserDefaults.standard.set(expected, forKey: StoreLineage.key)
        }
    }

    /// Until this moment, legacy CloudKit kept this device's library complete. A
    /// synced subscription older than it, for a feed the library doesn't have, was
    /// not subscribed here: older backfills left such rows active with no tombstone.
    nonisolated static var localLibraryStartedAt: Date? {
        defaults.object(forKey: startedAtKey) as? Date
    }

    static let staleSubscriptionCleanupKey = "storeSplit.staleSubscriptionCleanup.v1"

    private static let temporaryCheckpointAttemptsKey = "storeSplit.localLibraryCopyTemporaryCheckpointAttempts.v1"
    static let completedWithTemporaryCheckpointsKey = "storeSplit.localLibraryCopyCompletedWithTemporaryCheckpoints.v1"

    /// Processes that ran the copy against in-memory checkpoints because the
    /// cache file could not be opened (#394). Bounded by
    /// `ModelContainerManager.maximumTemporaryCheckpointAttempts`.
    nonisolated static var temporaryCheckpointAttempts: Int {
        get { defaults.integer(forKey: temporaryCheckpointAttemptsKey) }
        set { defaults.set(newValue, forKey: temporaryCheckpointAttemptsKey) }
    }

    nonisolated static var copyCompletedWithTemporaryCheckpoints: Bool {
        defaults.bool(forKey: completedWithTemporaryCheckpointsKey)
    }

    nonisolated static func recordCopyCompletedWithTemporaryCheckpoints() {
        defaults.set(true, forKey: completedWithTemporaryCheckpointsKey)
        CrashBreadcrumbs.shared.record(
            "store_cutover_completed_with_temporary_checkpoints",
            details: "attempts=\(temporaryCheckpointAttempts)"
        )
    }

    /// Counts only, for Support Diagnostics.
    nonisolated static var temporaryCheckpointSummary: String {
        let attempts = temporaryCheckpointAttempts
        guard attempts > 0 else { return "not used" }
        return "attempts=\(attempts) completed=\(copyCompletedWithTemporaryCheckpoints)"
    }

    /// Once, on upgraded devices, after this device's own subscriptions are in UserState.
    static func cleanUpStaleSubscriptionsIfNeeded(library: ModelContainer, userState: ModelContainer) {
        guard let cutoff = localLibraryStartedAt,
              isDeferredMigrationPending == false,
              defaults.bool(forKey: staleSubscriptionCleanupKey) == false else { return }
        // A copy that ran without the cache's checkpoints is complete, but this
        // pass publishes tombstones, so it stays limited to a copy whose whole
        // history is known. Leaving stale rows is the earlier, harmless state:
        // the importer creates no podcast from a row older than the cutoff.
        guard copyCompletedWithTemporaryCheckpoints == false else { return }
        do {
            let changed = try StoreSplitMigrationService.tombstoneSubscriptionsMissingFromLibrary(
                libraryContainer: library,
                userStateContainer: userState,
                olderThan: cutoff
            )
            defaults.set(true, forKey: staleSubscriptionCleanupKey)
            CrashBreadcrumbs.shared.record("stale_subscriptions_tombstoned", details: "count=\(changed)")
        } catch {
            CrashBreadcrumbs.shared.record("stale_subscription_cleanup_failed")
        }
    }

    private static let baselineRepairKey = "storeSplit.inflatedBaselineRepair.v2"

    /// Once, on upgraded devices. Doesn't wait for the copy: it reads only summaries.
    static func repairInflatedBaselineIfNeeded(library: ModelContainer, userState: ModelContainer) {
        guard localLibraryStartedAt != nil,
              defaults.bool(forKey: baselineRepairKey) == false else { return }
        do {
            let changed = try StoreSplitMigrationService.repairInflatedBaseline(
                libraryContainer: library,
                userStateContainer: userState
            )
            defaults.set(true, forKey: baselineRepairKey)
            CrashBreadcrumbs.shared.record("inflated_baseline_repaired", details: "rows=\(changed)")
        } catch {
            CrashBreadcrumbs.shared.record("inflated_baseline_repair_failed")
        }
    }

    /// The copy's current phase, for the support report.
    nonisolated static var currentCopyPhase: String {
        get { defaults.string(forKey: copyPhaseKey) ?? "not started" }
        set { defaults.set(newValue, forKey: copyPhaseKey) }
    }

    static func markDeferredComplete() {
        defaults.set(true, forKey: deferredCompleteKey)
        CrashBreadcrumbs.shared.record("store_cutover_deferred_complete")
    }
}

/// Categories and hours only, no feeds or titles: what the listening total is
/// made of, so a wrong figure can be explained from a support report.
enum ListeningTotalsDiagnostics {
    private static let key = "storeSplit.listeningTotalsDiagnostics.v1"

    nonisolated static var latest: String {
        (UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard)
            .string(forKey: key) ?? "not captured"
    }

    nonisolated static func capture(
        userState: ModelContainer,
        library: ModelContainer?,
        appState: String = "unknown"
    ) {
        let startedAt = Date()
        let cpuStartedAt = SystemProcessCPUTimeSource().sample().cpuTime
        var fetchedRows = 0
        func hours(_ seconds: Double) -> String { "\(Int(seconds / 3_600))h" }
        var parts: [String] = []
        let account = ModelContext(userState)
        if let baselines = try? account.fetch(FetchDescriptor<ListeningBaselineSync>()) {
            fetchedRows += baselines.count
            let perFeed = baselines.filter { $0.feedURL != ListeningBaselineSync.allPodcastsFeedURL }
            let counted = ListeningBaselineSync.oncePerFeed(perFeed)
            parts.append("baseline rows=\(baselines.count) sum=\(hours(counted.reduce(0) { $0 + $1.totalSeconds })) rawSum=\(hours(perFeed.reduce(0) { $0 + $1.totalSeconds }))")
            // Who wrote what, without device IDs: explains a total that moved after sync.
            let deviceID = ListeningDeviceIdentity.current().id
            func owner(_ row: ListeningBaselineSync) -> String {
                guard let id = row.capturedByDeviceID else { return "unknown" }
                return id == deviceID ? "own" : "other"
            }
            let owners = Dictionary(grouping: perFeed, by: owner).sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.count)/\(hours($0.value.reduce(0) { $0 + $1.totalSeconds }))" }
                .joined(separator: ",")
            let otherDevices = Set(perFeed.compactMap(\.capturedByDeviceID)).subtracting([deviceID]).count
            let duplicateFeeds = Dictionary(grouping: perFeed, by: \.feedURL).values.filter { $0.count > 1 }.count
            let latest = perFeed.map(\.capturedAt).max().map { $0.formatted(.iso8601) } ?? "n/a"
            parts.append("baseline owners \(owners) otherDevices=\(otherDevices) duplicateFeeds=\(duplicateFeeds) latestCapture=\(latest)")
        }
        if let library,
           let podcasts = try? ModelContext(library).fetch(FetchDescriptor<Podcast>()),
           let subscriptions = try? account.fetch(FetchDescriptor<SubscriptionSync>(
               predicate: #Predicate { $0.isSubscribed }
           )) {
            fetchedRows += podcasts.count + subscriptions.count
            let known = Set(podcasts.compactMap(\.feed).flatMap(\.podcastFeedComparisonKeys))
            let unknown = subscriptions.filter { row in
                guard let url = URL(string: row.feedURL) else { return true }
                return url.podcastFeedComparisonKeys.isDisjoint(with: known)
            }
            let years = Dictionary(grouping: unknown) {
                Calendar(identifier: .gregorian).component(.year, from: $0.updatedAt)
            }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.count)" }.joined(separator: ",")
            parts.append("subscriptions library=\(podcasts.count) librarySubscribed=\(podcasts.filter(\.isSubscribed).count) active=\(subscriptions.count) notInLibrary=\(unknown.count) byYear=\(years)")
        }
        if let history = try? account.fetch(FetchDescriptor<ListeningHistorySync>()) {
            fetchedRows += history.count
            let migrated = history.filter(\.isLegacyMigrated)
            func total(_ rows: [ListeningHistorySync]) -> Double {
                rows.reduce(0) { $0 + max(0, $1.listenedSeconds) }
            }
            parts.append("history migrated=\(migrated.count)/\(hours(total(migrated))) live=\(history.count - migrated.count)/\(hours(total(history) - total(migrated)))")
        }
        if let library,
           let summaries = try? ModelContext(library).fetch(FetchDescriptor<PlaySessionSummary>()) {
            fetchedRows += summaries.count
            for (kind, rows) in Dictionary(grouping: summaries, by: { $0.periodKind ?? "?" }).sorted(by: { $0.key < $1.key }) {
                var best: [String: Double] = [:]
                for row in rows {
                    guard let start = row.periodStart else { continue }
                    let id = "\(row.podcastFeed?.absoluteString ?? "-")|"
                        + StoreSplitMigrationService.baselinePeriodIdentity(start, kind: kind)
                    best[id] = max(best[id] ?? 0, row.totalSeconds ?? 0)
                }
                parts.append("legacy \(kind) rows=\(rows.count) unique=\(best.count) all=\(hours(rows.reduce(0) { $0 + ($1.totalSeconds ?? 0) })) deduped=\(hours(best.values.reduce(0, +)))")
            }
        }
        (UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard)
            .set(parts.joined(separator: "; "), forKey: key)
        let cpuDelta = max(0, SystemProcessCPUTimeSource().sample().cpuTime - cpuStartedAt)
        let stores = library == nil ? "user_state" : "user_state,shared_database"
        let completedAt = Date()
        AppDiagnostics.log(
            "database_work operation=listening_totals_diagnostics source=support_diagnostics stores=\(stores) started_at=\(startedAt.formatted(.iso8601)) completed_at=\(completedAt.formatted(.iso8601)) duration_ms=\(Int(completedAt.timeIntervalSince(startedAt) * 1_000)) records=\(fetchedRows) process_cpu_seconds_delta=\(String(format: "%.2f", cpuDelta)) app_state=\(appState) cancelled=false"
        )
    }
}

/// Tracks the resumable build and backfill state for split-install libraries.
/// New installs build the local library at SharedDatabase.sqlite; old
/// LibraryRuntime.sqlite files remain promotable compatibility inputs.
enum StoreRuntimeProjection {
    /// Bump when the projection's contents must be rebuilt.
    static let version = 1
    private static let readyVersionKey = "storeSplit.runtimeProjectionReadyVersion"
    private static let fileVersionKey = "storeSplit.runtimeProjectionFileVersion"
    private static let cursorKey = "storeSplit.runtimeProjectionCursor"
    private static let feedFillDoneKey = "storeSplit.runtimeFeedFillDone"
    private static let feedFillPassesKey = "storeSplit.runtimeFeedFillPasses"
    private static let transcriptBackfillPendingKey = "storeSplit.runtimeTranscriptBackfillPending"
    private static let libraryBackfillCursorKey = "storeSplit.runtimeTranscriptBackfillCursor"
    private static let directBuiltLibraryPendingKey = "storeSplit.directBuiltLibraryProjectionPending.v1"

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    nonisolated static var url: URL? {
        ModelContainerManager.sharedContainerURL?.appendingPathComponent("LibraryRuntime.sqlite")
    }

    nonisolated static var isReady: Bool {
        defaults.integer(forKey: readyVersionKey) == version
    }

    nonisolated static var isDirectBuiltLibraryProjectionPending: Bool {
        defaults.bool(forKey: directBuiltLibraryPendingKey)
    }

    nonisolated static func markDirectBuiltLibraryProjectionPending() {
        defaults.set(true, forKey: directBuiltLibraryPendingKey)
    }

    nonisolated static func clearDirectBuiltLibraryProjectionPending() {
        defaults.removeObject(forKey: directBuiltLibraryPendingKey)
    }

    /// False only when the file was built for another version. An unfinished
    /// build of this version is kept, so it can resume.
    nonisolated static var isFileCurrent: Bool {
        defaults.integer(forKey: fileVersionKey) == version
    }

    /// A promoted SharedDatabase may still rely on these cursors to resume its
    /// feed/transcript fill. Forget the build only when neither the source nor
    /// its promoted destination is present.
    static func shouldForgetBuild(files: Set<String>) -> Bool {
        files.contains("LibraryRuntime.sqlite") == false
            && files.contains("SharedDatabase.sqlite") == false
    }

    /// The last feed the build finished.
    nonisolated static var cursor: String? {
        get { defaults.string(forKey: cursorKey) }
        set { defaults.set(newValue, forKey: cursorKey) }
    }

    /// True while the first build's graph is still incomplete. A missing episode
    /// or transcript then says nothing about the library: nothing may
    /// re-transcribe, prune, or treat a feed's episode as newly published.
    nonisolated static var isLibraryBackfillPending: Bool {
        get { defaults.bool(forKey: transcriptBackfillPendingKey) }
        set { defaults.set(newValue, forKey: transcriptBackfillPendingKey) }
    }

    nonisolated static var libraryBackfillCursor: String? {
        get { defaults.string(forKey: libraryBackfillCursorKey) }
        set { defaults.set(newValue, forKey: libraryBackfillCursorKey) }
    }

    /// For episodes a feed fill creates: their synced state has to be on them
    /// from the start, or their next write would publish "unplayed" as the truth.
    nonisolated(unsafe) static var fillUserStateContainer: ModelContainer?

    /// Feeds the resume target and queue reference are filled first (#562).
    nonisolated static func fillOrder(
        _ feeds: [URL],
        priorities: SubscriptionHydrationScheduler.ReferencePriorities
    ) -> [(feed: URL, priority: SubscriptionHydrationScheduler.Priority)] {
        SubscriptionHydrationScheduler.orderedRequests(
            feeds.map { (key: $0.absoluteString, feed: $0) },
            priorities: priorities
        ).map { (feed: $0.feed, priority: $0.priority) }
    }

    /// Fetches each subscribed feed once in full, which writes its episodes to the
    /// runtime graph and PodcastCache. A feed that fails, for example offline, is
    /// tried again next launch, three passes at most; after that ordinary refresh
    /// takes over.
    /// Returns false while another pass is still due.
    static func fillFromFeeds(
        runtime: ModelContainer,
        maxConcurrent: Int = 1,
        feedFinished: @escaping @Sendable (URL, SubscriptionHydrationScheduler.Priority, Bool) async -> Void = { _, _, _ in }
    ) async -> Bool {
        let feeds = ((try? ModelContext(runtime).fetch(FetchDescriptor<Podcast>())) ?? [])
            .filter { $0.metaData?.isSubscribed == true }
            .compactMap(\.feed)
        var done = Set(defaults.stringArray(forKey: feedFillDoneKey) ?? [])
        let priorities = fillUserStateContainer.map {
            SubscriptionHydrationScheduler.referencePriorities(userState: $0)
        } ?? SubscriptionHydrationScheduler.ReferencePriorities()
        var remaining = fillOrder(
            feeds.filter { done.contains($0.absoluteString) == false },
            priorities: priorities
        )[...]
        var anyFailed = false
        await withTaskGroup(of: (URL, SubscriptionHydrationScheduler.Priority, Bool).self) { group in
            var inFlight = 0
            while true {
                while inFlight < max(1, maxConcurrent), Task.isCancelled == false,
                      let item = remaining.popFirst() {
                    group.addTask {
                        do {
                            _ = try await PodcastModelActor(modelContainer: runtime).updatePodcast(
                                item.feed,
                                policy: .forceFullFetch,
                                silent: true,
                                resolveExistingMissingDurations: false
                            )
                            return (item.feed, item.priority, true)
                        } catch {
                            return (item.feed, item.priority, false)
                        }
                    }
                    inFlight += 1
                }
                guard let (feed, priority, succeeded) = await group.next() else { break }
                inFlight -= 1
                if succeeded {
                    done.insert(feed.absoluteString)
                    defaults.set(Array(done), forKey: feedFillDoneKey)
                } else {
                    anyFailed = true
                }
                await feedFinished(feed, priority, succeeded)
            }
        }
        guard Task.isCancelled == false else { return false }
        guard anyFailed else { return true }
        let passes = defaults.integer(forKey: feedFillPassesKey) + 1
        defaults.set(passes, forKey: feedFillPassesKey)
        return passes >= 3
    }

    /// Back to the state of a device that never built one.
    nonisolated static func forgetBuild() {
        for key in [readyVersionKey, fileVersionKey, cursorKey, feedFillDoneKey, feedFillPassesKey,
                    transcriptBackfillPendingKey, libraryBackfillCursorKey,
                    directBuiltLibraryPendingKey] {
            defaults.removeObject(forKey: key)
        }
    }

    /// An upgraded device reads its own library. Clear its unused projection
    /// bookkeeping while preserving any historical runtime file and sidecars.
    nonisolated static func discardUnused() {
        isLibraryBackfillPending = false
        libraryBackfillCursor = nil
        defaults.removeObject(forKey: directBuiltLibraryPendingKey)
    }

    static func markReady() {
        defaults.set(version, forKey: readyVersionKey)
        cursor = nil
        defaults.removeObject(forKey: directBuiltLibraryPendingKey)
    }

    /// An older runtime and an interrupted direct build can both hold local
    /// user data. Let SwiftData open or migrate the file in place, and surface
    /// an open failure without replacing it with an empty library.
    nonisolated static func open(at url: URL, isCurrent _: Bool) throws -> ModelContainer {
        let container = try ModelContainerManager.makeLegacyContainer(storageURL: url)
        defaults.set(version, forKey: fileVersionKey)
        return container
    }
}

struct StoreCutoverProgress: Sendable, Equatable {
    /// Real progress of the one-time library build on a fresh-install device.
    var fraction: Double
    /// Something that visibly moves during a long step.
    var detail: String?
}

enum StoreCutoverOutcome: Equatable, Sendable {
    case committed
    case interrupted
    case failed(phase: String)

    var diagnosticSummary: String {
        switch self {
        case .committed: "completed"
        case .interrupted: "interrupted"
        case .failed(let phase): "failed phase=\(phase)"
        }
    }
}

/// Copies an upgraded device's user data into UserState while the app is in use.
/// Every phase merges by stable identity and date, is checkpointed, and reads a
/// library that may change between slices. Failing here never affects the running
/// app: it stops, and the next launch continues.
enum StoreCutoverCoordinator {
    private static let maximumConsecutiveFailures = 3
    /// Local AI content stays in the library store, so one bad row must not hold
    /// the rest of the copy hostage.
    private static let skippablePhases: Set<String> = [
        StoreSplitMigrationService.Phase.aiTranscripts,
        StoreSplitMigrationService.Phase.aiChapters
    ]

    static func runDeferred(
        legacyContainer: ModelContainer,
        userStateContainer: ModelContainer,
        cacheContainer: ModelContainer,
        shouldContinue: @escaping @Sendable () -> Bool = { Task.isCancelled == false },
        idle: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(250)) }
    ) async -> StoreCutoverOutcome {
        var failures = 0
        var failingPhase: String?
        while true {
            guard shouldContinue() else { return .interrupted }
            let report = await StoreSplitMigrationService.runSlice(
                legacyContainer: legacyContainer,
                userStateContainer: userStateContainer,
                cacheContainer: cacheContainer,
                shouldContinue: shouldContinue
            )
            StoreCutoverState.currentCopyPhase = report.phase ?? "finishing"
            switch report.status {
            case .completed:
                do {
                    try StoreSplitMigrationService.tombstonePlayedMemberships(
                        userStateContainer: userStateContainer
                    )
                } catch {
                    return .failed(phase: "played_memberships")
                }
                StoreCutoverState.markDeferredComplete()
                return .committed
            case .cancelled:
                return .interrupted
            case .failed:
                let phase = report.phase ?? "unknown"
                failures = failingPhase == phase ? failures + 1 : 1
                failingPhase = phase
                guard failures >= maximumConsecutiveFailures else { break }
                guard skippablePhases.contains(phase),
                      StoreSplitMigrationService.completePhaseAfterFailure(
                          phase,
                          cacheContainer: cacheContainer
                      ) else {
                    return .failed(phase: phase)
                }
                failures = 0
                failingPhase = nil
            default:
                failures = 0
                failingPhase = nil
            }
            await idle()
        }
    }
}
