import Foundation
import SQLite3
import SwiftData
#if os(iOS)
import BackgroundTasks
#endif

/// Gives back disk space held by the local library, `SharedDatabase.sqlite`.
///
/// Two things accumulate there: SwiftData's persistent history, which nothing in
/// the app reads, and free pages left behind by deleted rows and shrunk images.
/// `UserState.sqlite` is deliberately left alone: CloudKit exports from its history.
///
/// Core Data creates its stores with `auto_vacuum = INCREMENTAL`, so free pages can
/// be released in small transactions. There is no `VACUUM` here: that would hold
/// the write lock for the whole rewrite and need room for a second copy.
enum LibraryStorageMaintenance {
    enum ReclaimOutcome: Equatable {
        case nothingToDo
        case completed
        /// Cancelled or another connection was writing. Finished steps are kept.
        case interrupted
        case unsupported
        case failed
    }

    static let historyRetention: TimeInterval = 7 * 24 * 60 * 60
    static let minimumReclaimableBytes: Int64 = 64 * 1_024 * 1_024
    /// Pages released per transaction, 8 MB at the usual 4 KB page size.
    private static let pagesPerStep = 2_048

    /// Deletes history older than the retention, a week of history at a time so a
    /// cancelled run stops between transactions and the next one continues.
    static func pruneHistory(in container: ModelContainer, now: Date = .now) throws {
        let week: TimeInterval = 7 * 24 * 60 * 60
        let newest = now.addingTimeInterval(-historyRetention)
        let older = stride(from: 104, through: 1, by: -1).map {
            newest.addingTimeInterval(-week * Double($0))
        }
        let context = ModelContext(container)
        for cutoff in older + [newest] {
            try Task.checkCancellation()
            try context.deleteHistory(HistoryDescriptor<DefaultHistoryTransaction>(
                predicate: #Predicate { $0.timestamp < cutoff }
            ))
        }
    }

    static func reclaimFreeSpace(
        storeURL: URL,
        minimumBytes: Int64 = minimumReclaimableBytes,
        shouldContinue: () -> Bool = { Task.isCancelled == false }
    ) -> ReclaimOutcome {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return .failed
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 250)

        guard let mode = integer(handle, "PRAGMA auto_vacuum"),
              let pageSize = integer(handle, "PRAGMA page_size"),
              var free = integer(handle, "PRAGMA freelist_count") else { return .failed }
        // 2 is INCREMENTAL.
        guard mode == 2 else { return .unsupported }
        guard free > 0, free * pageSize >= minimumBytes else { return .nothingToDo }

        var steps = 0
        var outcome = ReclaimOutcome.completed
        while free > 0 {
            guard shouldContinue() else {
                outcome = .interrupted
                break
            }
            let result = sqlite3_exec(handle, "PRAGMA incremental_vacuum(\(pagesPerStep))", nil, nil, nil)
            guard result == SQLITE_OK else {
                outcome = result == SQLITE_BUSY || result == SQLITE_LOCKED ? .interrupted : .failed
                break
            }
            guard let remaining = integer(handle, "PRAGMA freelist_count") else { return .failed }
            // No progress means someone is freeing pages as fast as we release them.
            guard remaining < free else {
                outcome = .interrupted
                break
            }
            free = remaining
            steps += 1
            // Keep the log small; it is what needs spare disk space here.
            if steps.isMultiple(of: 16) {
                sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
            }
        }
        // The database file only shrinks once the log has been merged into it.
        sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        return outcome
    }

    private static func integer(_ handle: OpaquePointer, _ sql: String) -> Int64? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }
}

#if os(iOS)
/// Runs `LibraryStorageMaintenance` about once a week, while the phone charges.
enum LibraryStorageMaintenanceScheduler {
    static let identifier = "libraryStorageMaintenance"
    private static let interval: TimeInterval = 7 * 24 * 60 * 60
    private static let lastRunKey = "LastLibraryStorageMaintenance"

    static func schedule() async {
        let alreadyPending = await BGTaskScheduler.shared.pendingTaskRequests().contains {
            $0.identifier == identifier
        }
        guard alreadyPending == false else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        let lastRun = UserDefaults.standard.double(forKey: lastRunKey)
        request.earliestBeginDate = lastRun > 0
            ? Date(timeIntervalSince1970: lastRun + interval)
            : Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            CrashBreadcrumbs.shared.record("library_storage_maintenance_schedule_failed")
        }
    }

    /// Returns whether the pass ran to the end.
    static func run() async -> Bool {
        let manager = ModelContainerManager.shared
        guard await MainActor.run(body: { Player.hasActivePlaybackInProcess == false }),
              let container = await manager.prepareContainerForExternalEntryPoint(),
              let storeURL = ModelContainerManager.sharedStoreURL,
              await manager.isLegacyUserStateCopyPending == false,
              StoreRuntimeProjection.isLibraryBackfillPending == false,
              Task.isCancelled == false else { return false }

        let work = Task.detached(priority: .utility) { () -> Bool in
            do {
                try LibraryStorageMaintenance.pruneHistory(in: container)
            } catch {
                CrashBreadcrumbs.shared.record("library_history_prune_stopped")
                return false
            }
            let outcome = LibraryStorageMaintenance.reclaimFreeSpace(storeURL: storeURL) {
                Task.isCancelled == false && StoreSplitPlaybackGate.shared.isActive == false
            }
            CrashBreadcrumbs.shared.record(
                "library_storage_maintenance_finished",
                details: "reclaim=\(outcome)"
            )
            return outcome == .completed || outcome == .nothingToDo || outcome == .unsupported
        }
        let finished = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        if finished {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastRunKey)
        }
        return finished
    }
}
#endif
