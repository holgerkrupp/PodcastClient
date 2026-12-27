import SwiftData
import SQLite3
import SwiftUI
import Synchronization
import CloudKitSyncMonitor
import CoreData
import CloudKit
#if canImport(UIKit)
import UIKit
#endif

enum StoreBootstrapMode: String, Sendable, Equatable {
    case freshSplitInstall
    case legacyUpgrade
    /// A local library created by this app. It is durable and usable, but must
    /// never be treated as the source of the legacy UserState copy or cleanup.
    case builtLibrary
    case existingLibraryUnavailable

    static func resolve(
        legacyStoreExists: Bool,
        libraryOrigin: StoreLibraryOrigin? = nil,
        installationWasPreviouslyInitialized: Bool = false
    ) -> StoreBootstrapMode {
        if legacyStoreExists {
            return libraryOrigin == .built ? .builtLibrary : .legacyUpgrade
        }
        return installationWasPreviouslyInitialized
            ? .existingLibraryUnavailable
            : .freshSplitInstall
    }

}

enum StoreBootstrapEvidence {
    static let persistentLibraryOpenedKey = "storeSplit.persistentLibraryOpened.v1"
    static let freshSplitInstallReadyKey = "storeSplit.freshSplitInstallReady.v1"

    static func hasFreshSplitInstallRecord(defaults: UserDefaults) -> Bool {
        guard defaults.bool(forKey: freshSplitInstallReadyKey) else { return false }
        // The explicit Continue with iCloud Data choice authorizes rebuilding a
        // library whose absence was already recorded as known loss.
        if StoreLineage.acceptedMissingStores(defaults: defaults)
            .contains("SharedDatabase.sqlite") {
            return true
        }
        return defaults.bool(forKey: persistentLibraryOpenedKey) == false
            && !(defaults.stringArray(forKey: StoreLineage.key) ?? [])
                .contains("SharedDatabase.sqlite")
    }

    /// Builds up to 2026.36 ran a device with no legacy store from UserState and
    /// PodcastCache without leaving the fresh-install record. Their subscriptions
    /// and playlists are in UserState, and feed data comes back from the feeds.
    /// Any sign that a legacy store was ever opened on disk rules this out: the
    /// in-memory graph of those builds recorded neither of these.
    static func hasSplitOnlyLibrary(
        standardDefaults: UserDefaults,
        appGroupDefaults: UserDefaults?,
        files: Set<String>,
        cacheURL: URL? = nil
    ) -> Bool {
        guard files.contains("UserState.sqlite") || files.contains("PodcastCache.sqlite"),
              files.contains(where: { $0.hasPrefix("SharedDatabase.sqlite") }) == false,
              standardDefaults.bool(forKey: persistentLibraryOpenedKey) == false,
              appGroupDefaults?.object(
                  forKey: StoreDevelopmentConfiguration.legacyCloudSyncLastStateKey
              ) == nil else { return false }
        let lineage = standardDefaults.stringArray(forKey: StoreLineage.key) ?? []
        guard lineage.contains("SharedDatabase.sqlite") == false else { return false }
        if let cacheURL, files.contains(cacheURL.lastPathComponent) {
            return cacheRecordsLegacyCopy(at: cacheURL) == false
        }
        return true
    }

    /// Copy checkpoints that scanned rows prove a legacy library was on this device,
    /// and unlike UserState they don't sync in from another one. Read before any
    /// container opens; a cache that can't be read counts as proof.
    static func cacheRecordsLegacyCopy(at url: URL) -> Bool {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return true
        }
        func hasRow(_ sql: String) -> Bool? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: return nil
            }
        }
        guard let hasTable = hasRow(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'ZSTORESPLITMIGRATIONCHECKPOINT'"
        ) else { return true }
        guard hasTable else { return false }
        return hasRow("SELECT 1 FROM ZSTORESPLITMIGRATIONCHECKPOINT WHERE ZSCANNEDCOUNT > 0 LIMIT 1") ?? true
    }

    /// The owner's choice on the launch error when the legacy library is gone. This
    /// deletes nothing, and a legacy store that comes back is used again.
    static func continueWithoutLegacyLibrary(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: freshSplitInstallReadyKey)
        StoreLineage.acceptLastMissingStores(defaults: defaults)
    }

    static func mayHaveExistingLibrary(
        standardDefaults: UserDefaults,
        appGroupDefaults: UserDefaults?,
        files: Set<String>
    ) -> Bool {
        if standardDefaults.bool(forKey: persistentLibraryOpenedKey)
            || standardDefaults.bool(forKey: "didCompleteOnboarding") {
            return true
        }
        if appGroupDefaults?.object(
            forKey: StoreDevelopmentConfiguration.legacyCloudSyncLastStateKey
        ) != nil {
            return true
        }
        return files.contains {
            $0 == "SharedDatabase.sqlite" || $0 == "SharedDatabase.sqlite-wal"
                || $0 == "SharedDatabase.sqlite-shm" || $0 == "UserState.sqlite"
                || $0 == "PodcastCache.sqlite"
        }
    }
}

/// Whether launch opens the historical PodcastCache.sqlite. It is only a
/// migration input now: it is never created for a new install, and a missing
/// or unreadable file never blocks a usable library.
enum StoreCacheOpenDecision: Equatable {
    case inMemoryAfterReset
    case skipMigrationsComplete
    case skipFileAbsent
    /// The file exists but failed to open on several launches in a row and
    /// has not changed since (`StoreCacheOpenBackoff`).
    case skipAfterRepeatedOpenFailures
    case open

    /// True once a direct library has nothing left to take from the cache, so
    /// an established install's ordinary launch never opens it.
    static func cacheWorkIsComplete(
        bootstrapMode: StoreBootstrapMode,
        hasEverReset: Bool,
        localDataMigrationComplete: Bool,
        aiContentMigrationComplete: Bool,
        cacheRecoveryComplete: Bool,
        libraryBackfillPending: Bool,
        firstBuildPending: Bool
    ) -> Bool {
        pendingCacheWork(
            bootstrapMode: bootstrapMode,
            hasEverReset: hasEverReset,
            localDataMigrationComplete: localDataMigrationComplete,
            aiContentMigrationComplete: aiContentMigrationComplete,
            cacheRecoveryComplete: cacheRecoveryComplete,
            libraryBackfillPending: libraryBackfillPending,
            firstBuildPending: firstBuildPending
        ).isEmpty
    }

    /// Names of the flags that still keep the historical cache in use, for
    /// privacy-safe diagnostics (#550). Empty exactly when
    /// `cacheWorkIsComplete` is true.
    static func pendingCacheWork(
        bootstrapMode: StoreBootstrapMode,
        hasEverReset: Bool,
        localDataMigrationComplete: Bool,
        aiContentMigrationComplete: Bool,
        cacheRecoveryComplete: Bool,
        libraryBackfillPending: Bool,
        firstBuildPending: Bool
    ) -> [String] {
        if hasEverReset { return [] }
        var pending: [String] = []
        if bootstrapMode != .legacyUpgrade && bootstrapMode != .builtLibrary {
            pending.append("bootstrap_mode_\(bootstrapMode.rawValue)")
        }
        if localDataMigrationComplete == false { pending.append("cache_local_data_migration") }
        if aiContentMigrationComplete == false { pending.append("cache_ai_content_migration") }
        if cacheRecoveryComplete == false { pending.append("cache_recovery") }
        if libraryBackfillPending { pending.append("library_backfill") }
        if firstBuildPending { pending.append("first_build_projection") }
        return pending
    }

    /// Stable, privacy-safe name for logs and Support Diagnostics.
    func diagnosticLabel(deferredUntilAfterLaunch: Bool) -> String {
        switch self {
        case .inMemoryAfterReset: "in_memory_after_reset"
        case .skipMigrationsComplete: "skipped_all_cache_work_complete"
        case .skipFileAbsent: "skipped_historical_file_absent"
        case .skipAfterRepeatedOpenFailures: "skipped_after_repeated_open_failures"
        case .open: deferredUntilAfterLaunch ? "deferred_until_after_launch" : "opened_at_launch"
        }
    }

    static func resolve(
        hasEverReset: Bool,
        migrationsComplete: Bool,
        cacheFileExists: Bool,
        openIsBackedOff: Bool = false
    ) -> StoreCacheOpenDecision {
        if hasEverReset { return .inMemoryAfterReset }
        if migrationsComplete { return .skipMigrationsComplete }
        if cacheFileExists == false { return .skipFileAbsent }
        if openIsBackedOff { return .skipAfterRepeatedOpenFailures }
        return .open
    }
}

/// Bounds how often launch retries a PodcastCache.sqlite that exists but will
/// not open (#394). Without it a corrupt historical file was reopened, and
/// its migrations retried, on every launch forever.
///
/// Only failures where the file's bytes could be read count: a file that is
/// merely protected (device locked) or unavailable is retried normally. After
/// `maximumConsecutiveFailures` failed launches the file is left alone until
/// its size or modification date, or the app build, changes. Nothing here
/// deletes, moves or rewrites the file; its pending migrations stay pending.
enum StoreCacheOpenBackoff {
    static let maximumConsecutiveFailures = 3
    static let failuresKey = "storeSplit.cacheOpenFailures.v1"
    static let signatureKey = "storeSplit.cacheOpenFailureSignature.v1"

    nonisolated static var defaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    /// Size and modification date of the main SQLite file plus the app build.
    /// Nil when the attributes cannot be read.
    nonisolated static func signature(
        of url: URL,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    ) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size):\(Int64(modified * 1_000)):\(build)"
    }

    /// Whether the file's first bytes can be read. A protected or unavailable
    /// file fails here; a corrupt one does not.
    nonisolated static func fileDataIsReadable(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return ((try? handle.read(upToCount: 16))?.count ?? 0) > 0
    }

    nonisolated static func shouldAttemptOpen(
        currentSignature: String?,
        defaults: UserDefaults = defaults
    ) -> Bool {
        guard defaults.integer(forKey: failuresKey) >= maximumConsecutiveFailures else { return true }
        // A restored, replaced or repaired file, or a new app build, gets a new try.
        guard let currentSignature,
              currentSignature == defaults.string(forKey: signatureKey) else { return true }
        return false
    }

    nonisolated static func recordOpenSucceeded(defaults: UserDefaults = defaults) {
        guard defaults.object(forKey: failuresKey) != nil else { return }
        defaults.removeObject(forKey: failuresKey)
        defaults.removeObject(forKey: signatureKey)
    }

    nonisolated static func recordOpenFailed(
        signature: String?,
        dataIsReadable: Bool,
        defaults: UserDefaults = defaults
    ) {
        guard dataIsReadable, let signature else {
            CrashBreadcrumbs.shared.record("store_cache_open_failed", details: "counted=false")
            return
        }
        let failures = defaults.string(forKey: signatureKey) == signature
            ? defaults.integer(forKey: failuresKey) + 1
            : 1
        defaults.set(failures, forKey: failuresKey)
        defaults.set(signature, forKey: signatureKey)
        CrashBreadcrumbs.shared.record(
            "store_cache_open_failed",
            details: "counted=true,consecutive=\(failures),gave_up=\(failures >= maximumConsecutiveFailures)"
        )
    }

    /// Records one launch's attempt. Called only where the open was tried.
    nonisolated static func recordOpenOutcome(opened: Bool, url: URL?) {
        if opened {
            recordOpenSucceeded()
        } else if let url {
            recordOpenFailed(signature: signature(of: url), dataIsReadable: fileDataIsReadable(url))
        }
    }

    /// True once the current file has been given up on.
    nonisolated static var hasGivenUpOnCurrentFile: Bool {
        guard let url = ModelContainerManager.cacheStoreURL,
              FileManager.default.fileExists(atPath: url.path) else { return false }
        return shouldAttemptOpen(currentSignature: signature(of: url)) == false
    }

    /// Counts only, for Support Diagnostics.
    nonisolated static var diagnosticSummary: String {
        let failures = defaults.integer(forKey: failuresKey)
        guard failures > 0 else { return "no open failures" }
        return "consecutive_failures=\(failures) gave_up=\(failures >= maximumConsecutiveFailures)"
    }
}

enum LaunchDuration {
    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

enum StoreBootstrapError: LocalizedError {
    case existingLibraryUnavailable
    case persistentStoreUnavailable

    var errorDescription: String? {
        switch self {
        case .existingLibraryUnavailable:
            return String(localized: "Up Next could not access this installation’s existing library. Startup did not delete or replace it. Keep Up Next installed and try again when storage is available.")
        case .persistentStoreUnavailable:
            return String(localized: "Up Next could not access persistent storage. Startup did not reset or replace a store. Keep Up Next installed and try again when storage is available.")
        }
    }
}

/// Bridges cancellation from a background operation to an unstructured worker
/// that owns bounded store work.
enum StoreSplitTaskCancellation {
    /// Admission check for the next store operation after an asynchronous
    /// boundary. BGProcessing expiration can cancel the caller while a remote
    /// configuration request is suspended; callers must re-check before
    /// opening stores or starting a new database operation.
    static func shouldBeginStoreWork(isCancelled: Bool) -> Bool {
        isCancelled == false
    }

    static func awaitValue<Value: Sendable>(
        of task: Task<Value, Never>
    ) async -> Value {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Keeps an import request made while a previous pass is running from being
/// cleared by that pass: a pass acknowledges only the generation it started
/// with.
enum StoreSplitPendingImportLedger {
    private static let lock = NSLock()
    private static let pendingKey = "storeSplit.userStateImportPending.v1"
    private static let generationKey = "storeSplit.userStateImportGeneration.v1"

    static func request(in defaults: UserDefaults, newGeneration: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        if newGeneration || defaults.string(forKey: generationKey) == nil {
            defaults.set(UUID().uuidString, forKey: generationKey)
        }
        defaults.set(true, forKey: pendingKey)
    }

    static func snapshot(in defaults: UserDefaults) -> (pending: Bool, generation: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (defaults.bool(forKey: pendingKey), defaults.string(forKey: generationKey))
    }

    @discardableResult
    static func acknowledge(_ generation: String?, in defaults: UserDefaults) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard defaults.string(forKey: generationKey) == generation else { return false }
        defaults.set(false, forKey: pendingKey)
        return true
    }
}

/// Absence must be established by a successful directory read, not fileExists
/// (which also returns false for protected/unavailable storage).
/// The directory was read, and stores this installation opened before are not in
/// it. Unlike an unreadable directory, retrying won't bring them back.
struct StoreLineageMissingStores: Error, Equatable {
    let names: [String]
}

enum StoreLineage {
    static let key = "storeSplit.openedPersistentStores.v1"
    private static let lastMissingKey = "storeSplit.lastMissingStores.v1"
    private static let acceptedMissingKey = "storeSplit.acceptedMissingStores.v1"

    /// Stores the owner chose to continue without. A name is dropped once its
    /// file exists again, so a later loss stops startup again.
    static func acceptedMissingStores(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: acceptedMissingKey) ?? [])
    }

    static func recordMissingStores(_ names: [String], defaults: UserDefaults = .standard) {
        defaults.set(names, forKey: lastMissingKey)
    }

    static func acceptLastMissingStores(defaults: UserDefaults = .standard) {
        let missing = defaults.stringArray(forKey: lastMissingKey) ?? []
        defaults.set(Array(acceptedMissingStores(defaults: defaults).union(missing)), forKey: acceptedMissingKey)
    }

    static func forgetAcceptedStores(present files: Set<String>, defaults: UserDefaults = .standard) {
        let stillMissing = acceptedMissingStores(defaults: defaults).subtracting(files)
        defaults.set(Array(stillMissing), forKey: acceptedMissingKey)
    }

    static func recordOpened(_ names: [String], defaults: UserDefaults = .standard) {
        var expected = defaults.stringArray(forKey: key) ?? []
        for name in names where expected.contains(name) == false {
            expected.append(name)
        }
        defaults.set(expected, forKey: key)
    }

    /// PodcastCache holds only what the feeds can restore, so losing it must not
    /// stop the app from opening.
    static func requiredStores(_ opened: [String]) -> [String] {
        opened.filter { $0 != "PodcastCache.sqlite" }
    }

    static func directoryContentsWithRetry(
        directory: () -> URL?,
        expected: [String],
        attempts: Int = 3
    ) throws -> Set<String> {
        var lastError: Error = PlaylistPersistenceError.storageUnavailable
        for attempt in 0..<max(1, attempts) {
            do {
                guard let directory = directory() else { throw PlaylistPersistenceError.storageUnavailable }
                let files = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
                try validate(files: files, expected: expected)
                return files
            } catch {
                lastError = error
                guard attempt + 1 < max(1, attempts) else { break }
                // Startup already runs off the main actor. Keep this short and
                // bounded to absorb transient App Group/filesystem availability.
                Thread.sleep(forTimeInterval: attempt == 0 ? 0.12 : 0.28)
            }
        }
        throw lastError
    }

    static func validate(directory: URL?, expected: [String]) throws {
        guard let directory else { throw PlaylistPersistenceError.storageUnavailable }
        try validate(
            files: Set(FileManager.default.contentsOfDirectory(atPath: directory.path)),
            expected: expected
        )
    }

    private static func validate(files: Set<String>, expected: [String]) throws {
        let missing = expected.filter { files.contains($0) == false }
        if missing.isEmpty == false {
            throw StoreLineageMissingStores(names: missing)
        }
        if !files.contains("SharedDatabase.sqlite"),
           files.contains("SharedDatabase.sqlite-wal") || files.contains("SharedDatabase.sqlite-shm") {
            throw PlaylistPersistenceError.storageUnavailable
        }
    }
}

@MainActor
final class StoreCloudKitActivityMonitor: ObservableObject {
    enum StoreKind: String, Codable, CaseIterable, Sendable {
        case legacy
        case userState
        case other

        var title: String {
            switch self {
            case .legacy: return "Local Library"
            case .userState: return "User State"
            case .other: return "Other Store"
            }
        }
    }

    enum EventKind: String, Codable, Sendable {
        case setup
        case importEvent = "import"
        case export
    }

    enum ImportStatus: String, Codable, Sendable {
        case notObserved
        case syncing
        case complete
        case failed
    }

    struct StoreCounts: Codable, Hashable, Sendable {
        let legacyPlaylistEntryCount: Int?
        let userStateQueueEntryCount: Int?
    }

    struct ActiveEvent: Identifiable, Hashable, Sendable {
        let id: UUID
        let storeIdentifier: String
        let storeKind: StoreKind
        let type: EventKind
        let startedAt: Date
    }

    struct CompletedEvent: Identifiable, Hashable, Codable, Sendable {
        let id: UUID
        let storeIdentifier: String
        let storeKind: StoreKind
        let type: EventKind
        let startedAt: Date
        let endedAt: Date
        let succeeded: Bool
        let errorCode: Int?
        let failureReport: CloudKitFailureAnalyzer.Report?
        let countsBefore: StoreCounts?
        let countsAfter: StoreCounts?
    }

    struct Reconciliation: Codable, Hashable, Sendable {
        let at: Date
        let succeeded: Bool
        let summary: String
    }

    struct StoreDiagnostics: Identifiable, Hashable, Codable, Sendable {
        let storeKind: StoreKind
        let storeIdentifier: String?
        let isAttached: Bool
        let activeSetupCount: Int
        let activeImportCount: Int
        let activeExportCount: Int
        let lastImportStartedAt: Date?
        let lastImportEndedAt: Date?
        let lastImportSucceeded: Bool?
        let lastSuccessfulImportAt: Date?
        let lastImportErrorCode: Int?
        let lastImportCountsBefore: StoreCounts?
        let lastImportCountsAfter: StoreCounts?
        let lastExportEndedAt: Date?
        let lastExportStartedAt: Date?
        let lastExportEventID: UUID?
        let lastExportSucceeded: Bool?
        let lastSuccessfulExportAt: Date?
        let lastExportErrorCode: Int?
        let lastExportFailureReport: CloudKitFailureAnalyzer.Report?
        let failedExportCount: Int
        let lastReconciliation: Reconciliation?

        var id: String { storeKind.rawValue }

        var importStatus: ImportStatus {
            if activeImportCount > 0 { return .syncing }
            guard let lastImportSucceeded else { return .notObserved }
            return lastImportSucceeded ? .complete : .failed
        }

        var hasUnresolvedExportFailure: Bool {
            lastExportSucceeded == false
        }
    }

    private struct EventPayload: Sendable {
        let id: UUID
        let storeIdentifier: String
        let type: EventKind
        let startDate: Date
        let endDate: Date?
        let succeeded: Bool
        let errorCode: Int?
        let failureReport: CloudKitFailureAnalyzer.Report?
    }

    static let shared = StoreCloudKitActivityMonitor()

    private static let historyKey = "storeSplit.cloudKitEventHistory.v1"
    private static let reconciliationKey = "storeSplit.cloudKitReconciliations.v2"

    @Published private(set) var activeEvents: [ActiveEvent] = []
    @Published private(set) var lastCompletedEvents: [CompletedEvent] = []
    @Published private(set) var storeDiagnostics: [StoreDiagnostics] = []
    @Published private(set) var latestCompletedImport: CompletedEvent?

    private var activeByID: [UUID: ActiveEvent] = [:]
    private var importCountsByID: [UUID: StoreCounts?] = [:]
    private var processCPUAtEventStart: [UUID: ProcessCPUSample] = [:]
    private var reconciliations: [StoreKind: Reconciliation] = [:]
    private var observer: NSObjectProtocol?
    private var legacyStoreUUID: String?
    private var userStateStoreUUID: String?
    private var exportFollowUpTask: Task<Void, Never>?
    private var historyPersistTask: Task<Void, Never>?
    private var coalescedExportFollowUps = 0
    private static let exportFollowUpDelay: Duration = .seconds(2)
    private static let historyPersistDelay: Duration = .seconds(15)

    private init() {
        let defaults = UserDefaults(
            suiteName: ModelContainerManager.appGroupID
        ) ?? .standard
        lastCompletedEvents = defaults.data(forKey: Self.historyKey)
            .flatMap { try? JSONDecoder().decode([CompletedEvent].self, from: $0) }
            ?? []
        reconciliations = defaults.data(forKey: Self.reconciliationKey)
            .flatMap { try? JSONDecoder().decode([StoreKind: Reconciliation].self, from: $0) }
            ?? [:]
        latestCompletedImport = lastCompletedEvents.first { event in
            event.type == .importEvent
        }
        rebuildDiagnostics()
        observer = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let payload = Self.payload(from: notification) else { return }
            Task { @MainActor [weak self] in
                self?.handle(payload)
            }
        }
        refreshStoreIdentifiers()
    }

    func refreshStoreIdentifiers() {
        Task.detached(priority: .utility) { [weak self] in
            let legacy = CloudKitStoreIdentity.identifier(at: ModelContainerManager.sharedStoreURL)
            let userState = CloudKitStoreIdentity.identifier(at: ModelContainerManager.userStateStoreURL)
            await MainActor.run { [weak self] in
                self?.registerStoreIdentifiers(legacy: legacy, userState: userState)
            }
        }
    }

    var isAnyStoreExporting: Bool {
        activeEvents.contains { $0.type == .export }
    }

    var activeExportEvents: [ActiveEvent] {
        activeEvents.filter { $0.type == .export }
    }

    /// A BGProcessingTask's own SwiftData work can finish before Core Data's
    /// asynchronous export does. Keep the granted task alive through a short
    /// quiet interval, but never wait without a bound for a stalled exporter.
    func waitForExportQuiescence(
        maximumDuration: TimeInterval = 15,
        quietDuration: TimeInterval = 1
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(maximumDuration)
        var idleSince: Date?
        while Date() < deadline && Task.isCancelled == false {
            if isAnyStoreExporting {
                idleSince = nil
            } else {
                if idleSince == nil { idleSince = .now }
                if let idleSince,
                   Date().timeIntervalSince(idleSince) >= quietDuration {
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        CrashBreadcrumbs.shared.record(
            "cloudkit_export_background_drain_unsettled",
            details: "active=\(activeExportEvents.map { $0.id.uuidString }.joined(separator: ","))"
        )
        return false
    }

    func activeExportStatus(for storeKind: StoreKind) -> String {
        let events = activeExportEvents.filter { $0.storeKind == storeKind }
        guard events.isEmpty == false else { return "Idle" }
        let oldest = events.map(\.startedAt).min() ?? .now
        return "Active since "
            + oldest.formatted(date: .omitted, time: .shortened)
            + " (" + String(events.count) + ")"
    }

    func activeExportIdentifiers(for storeKind: StoreKind) -> [String] {
        activeExportEvents
            .filter { $0.storeKind == storeKind }
            .map { String($0.id.uuidString.prefix(8)) }
    }

    func diagnostics(for storeKind: StoreKind) -> StoreDiagnostics? {
        storeDiagnostics.first { $0.storeKind == storeKind }
    }

    func recordReconciliation(
        for storeKind: StoreKind,
        succeeded: Bool,
        summary: String
    ) {
        reconciliations[storeKind] = Reconciliation(
            at: .now,
            succeeded: succeeded,
            summary: summary
        )
        persistReconciliations()
        rebuildDiagnostics()
    }

    nonisolated private static func payload(from notification: Notification) -> EventPayload? {
        guard let event = notification.userInfo?[
            NSPersistentCloudKitContainer.eventNotificationUserInfoKey
        ] as? NSPersistentCloudKitContainer.Event else {
            return nil
        }
        return EventPayload(
            id: event.identifier,
            storeIdentifier: event.storeIdentifier,
            type: EventKind(event.type),
            startDate: event.startDate,
            endDate: event.endDate,
            succeeded: event.succeeded,
            errorCode: event.error.map { ($0 as NSError).code },
            failureReport: event.error.map(CloudKitFailureAnalyzer.analyze)
        )
    }

    private func handle(_ event: EventPayload) {

        let eventKind = event.type
        if eventKind == .export {
            StoreMaintenanceResourceBudget.shared.setCloudKitExport(
                eventID: event.id,
                active: event.endDate == nil
            )
        }
        let storeKind = storeKind(for: event.storeIdentifier)
        let id = event.id
        if let endedAt = event.endDate {
            let cpuAtEnd = SystemProcessCPUTimeSource().sample()
            let cpuDelta = processCPUAtEventStart.removeValue(forKey: id).map {
                max(0, cpuAtEnd.cpuTime - $0.cpuTime)
            }
            activeByID.removeValue(forKey: id)
            let countsBefore = importCountsByID.removeValue(forKey: id) ?? nil
            let countsAfter = eventKind == .importEvent
                ? ModelContainerManager.shared.cloudKitStoreCounts(for: storeKind)
                : nil
            let completed = CompletedEvent(
                id: id,
                storeIdentifier: event.storeIdentifier,
                storeKind: storeKind,
                type: eventKind,
                startedAt: event.startDate,
                endedAt: endedAt,
                succeeded: event.succeeded,
                errorCode: event.errorCode,
                failureReport: event.failureReport,
                countsBefore: countsBefore,
                countsAfter: countsAfter
            )
            SupportDiagnosticsRecorder.shared.record(
                "CloudKit \(storeKind.title) \(eventKind.rawValue)",
                detail: event.succeeded
                    ? "completed"
                    : "failed" + (event.failureReport.map { ": \($0.summary)" } ?? "")
            )
            if let retryAfter = event.failureReport?.groups
                .compactMap(\.retryAfterSeconds)
                .min() {
                SupportDiagnosticsRecorder.shared.record(
                    "CloudKit retry hint observed",
                    detail: "\(storeKind.title) after \(Int(ceil(retryAfter))) seconds"
                )
            }
            lastCompletedEvents = ([completed] + lastCompletedEvents).prefix(20).map { $0 }
            if eventKind == .importEvent {
                latestCompletedImport = completed
            }
            // UserState is the only mirrored store.
            if eventKind != .export, storeKind != .legacy {
                ModelContainerManager.shared.noteBootstrapCloudKitEvent(
                    isImport: eventKind == .importEvent,
                    succeeded: event.succeeded
                )
            }
            // Failures are error evidence and persist at once; routine
            // successes are coalesced instead of re-encoding 20 events into
            // App Group defaults on every completion (#549).
            persistCompletedEventHistory(immediately: event.succeeded == false)
            let errorCode = event.errorCode.map(String.init) ?? "none"
            let details = "store=" + storeKind.rawValue
                + ",store_id=" + event.storeIdentifier
                + ",event_id=" + id.uuidString
                + ",type=" + eventKind.rawValue
                + ",duration_ms=" + String(
                    Int(endedAt.timeIntervalSince(event.startDate) * 1_000)
                )
                + ",succeeded=" + String(event.succeeded)
                + ",error_code=" + errorCode
            CrashBreadcrumbs.shared.record(
                "cloudkit_store_event_finished",
                details: details
            )
            AppDiagnostics.log(
                "cloudkit_store_event_finished store=\(storeKind.rawValue) type=\(eventKind.rawValue) duration_ms=\(Int(endedAt.timeIntervalSince(event.startDate) * 1_000)) process_cpu_seconds_delta=\(cpuDelta.map { String(format: "%.2f", $0) } ?? "unavailable") memory_footprint_bytes=\(MemoryFootprint.current()) audio_active=\(Player.hasActivePlaybackInProcess || Player.shared.isPlaying) background_processing_active=\(ModelContainerManager.shared.isRunningBackgroundProcessingTask)"
            )
            if eventKind == .export {
                scheduleExportFollowUp()
            }
        } else {
            processCPUAtEventStart[id] = SystemProcessCPUTimeSource().sample()
            let active = ActiveEvent(
                id: id,
                storeIdentifier: event.storeIdentifier,
                storeKind: storeKind,
                type: eventKind,
                startedAt: event.startDate
            )
            activeByID[id] = active
            SupportDiagnosticsRecorder.shared.record(
                "CloudKit \(storeKind.title) \(eventKind.rawValue)",
                detail: "started"
            )
            if eventKind == .importEvent {
                importCountsByID[id] = ModelContainerManager.shared
                    .cloudKitStoreCounts(for: storeKind)
            }
            CrashBreadcrumbs.shared.record(
                "cloudkit_store_event_started",
                details: "store=" + storeKind.rawValue
                    + ",store_id=" + event.storeIdentifier
                    + ",event_id=" + id.uuidString
                    + ",type=" + eventKind.rawValue
            )
            AppDiagnostics.log(
                "cloudkit_store_event_started store=\(storeKind.rawValue) type=\(eventKind.rawValue) memory_footprint_bytes=\(MemoryFootprint.current()) audio_active=\(Player.hasActivePlaybackInProcess || Player.shared.isPlaying) background_processing_active=\(ModelContainerManager.shared.isRunningBackgroundProcessingTask)"
            )
        }
        activeEvents = activeByID.values.sorted { $0.startedAt < $1.startedAt }
        StoreSplitCloudKitExportGate.shared.setActive(
            activeEvents.contains { $0.type == .export }
        )
        rebuildDiagnostics()
    }

    private func storeKind(for identifier: String) -> StoreKind {
        if CloudKitStoreIdentity.isLegacy(identifier, legacyUUID: legacyStoreUUID) {
            return .legacy
        }
        if let userStateStoreUUID,
           identifier.caseInsensitiveCompare(userStateStoreUUID) == .orderedSame {
            return .userState
        }
        return StoreKind(storeIdentifier: identifier)
    }

    private func registerStoreIdentifiers(legacy: String?, userState: String?) {
        legacyStoreUUID = legacy ?? legacyStoreUUID
        userStateStoreUUID = userState ?? userStateStoreUUID
        activeByID = activeByID.mapValues { event in
            ActiveEvent(
                id: event.id, storeIdentifier: event.storeIdentifier,
                storeKind: storeKind(for: event.storeIdentifier),
                type: event.type, startedAt: event.startedAt
            )
        }
        lastCompletedEvents = lastCompletedEvents.map { event in
            CompletedEvent(
                id: event.id, storeIdentifier: event.storeIdentifier,
                storeKind: storeKind(for: event.storeIdentifier),
                type: event.type, startedAt: event.startedAt,
                endedAt: event.endedAt, succeeded: event.succeeded,
                errorCode: event.errorCode, failureReport: event.failureReport,
                countsBefore: event.countsBefore,
                countsAfter: event.countsAfter
            )
        }
        activeEvents = activeByID.values.sorted { $0.startedAt < $1.startedAt }
        latestCompletedImport = lastCompletedEvents.first { $0.type == .importEvent }
        rebuildDiagnostics()
    }

    /// One follow-up per burst of exports: resuming split-store work and
    /// checking the background request on every export completion repeated
    /// the same scheduler query (and cancel) many times in a row (#549).
    private func scheduleExportFollowUp() {
        guard exportFollowUpTask == nil else {
            coalescedExportFollowUps += 1
            return
        }
        exportFollowUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.exportFollowUpDelay)
            self?.exportFollowUpTask = nil
            await StoreSplitWorkCoordinator.shared.resumeAfterCloudKitExport()
#if canImport(UIKit)
            AppDelegate.scheduleStoreSplitBackgroundProcessingIfNeeded()
#endif
        }
    }

    private func persistCompletedEventHistory(immediately: Bool) {
        if immediately {
            historyPersistTask?.cancel()
            historyPersistTask = nil
            writeCompletedEventHistory()
            return
        }
        guard historyPersistTask == nil else { return }
        historyPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.historyPersistDelay)
            guard Task.isCancelled == false, let self else { return }
            self.historyPersistTask = nil
            self.writeCompletedEventHistory()
        }
    }

    private func writeCompletedEventHistory() {
        guard let data = try? JSONEncoder().encode(lastCompletedEvents) else { return }
        (UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard)
            .set(data, forKey: Self.historyKey)
    }

    /// Writes coalesced history now, e.g. when the app moves to the background.
    func flushPendingDiagnostics() {
        guard historyPersistTask != nil else { return }
        historyPersistTask?.cancel()
        historyPersistTask = nil
        writeCompletedEventHistory()
    }

    /// Export completions folded into an already scheduled follow-up this session.
    var coalescedExportFollowUpCount: Int { coalescedExportFollowUps }

    private func persistReconciliations() {
        guard let data = try? JSONEncoder().encode(reconciliations) else { return }
        (UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard)
            .set(data, forKey: Self.reconciliationKey)
    }

    private func rebuildDiagnostics() {
        storeDiagnostics = [StoreKind.legacy, StoreKind.userState].map { kind in
            let active = activeEvents.filter { $0.storeKind == kind }
            let lastImport = lastCompletedEvents.first {
                $0.storeKind == kind && $0.type == .importEvent
            }
            let activeImport = active.first { $0.type == .importEvent }
            let successfulImport = lastCompletedEvents.first {
                $0.storeKind == kind
                    && $0.type == .importEvent
                    && $0.succeeded
            }
            let lastExport = lastCompletedEvents.first {
                $0.storeKind == kind && $0.type == .export
            }
            let successfulExport = lastCompletedEvents.first {
                $0.storeKind == kind
                    && $0.type == .export
                    && $0.succeeded
            }
            let failedExports = lastCompletedEvents.filter {
                $0.storeKind == kind && $0.type == .export && !$0.succeeded
            }
            return StoreDiagnostics(
                storeKind: kind,
                storeIdentifier: lastImport?.storeIdentifier
                    ?? active.first?.storeIdentifier,
                isAttached: isAttached(kind),
                activeSetupCount: active.filter { $0.type == .setup }.count,
                activeImportCount: active.filter { $0.type == .importEvent }.count,
                activeExportCount: active.filter { $0.type == .export }.count,
                lastImportStartedAt: activeImport?.startedAt ?? lastImport?.startedAt,
                lastImportEndedAt: lastImport?.endedAt,
                lastImportSucceeded: lastImport?.succeeded,
                lastSuccessfulImportAt: successfulImport?.endedAt,
                lastImportErrorCode: lastImport?.succeeded == false
                    ? lastImport?.errorCode
                    : nil,
                lastImportCountsBefore: lastImport?.countsBefore,
                lastImportCountsAfter: lastImport?.countsAfter,
                lastExportEndedAt: lastExport?.endedAt,
                lastExportStartedAt: lastExport?.startedAt,
                lastExportEventID: lastExport?.id,
                lastExportSucceeded: lastExport?.succeeded,
                lastSuccessfulExportAt: successfulExport?.endedAt,
                lastExportErrorCode: lastExport?.succeeded == false
                    ? lastExport?.errorCode
                    : nil,
                lastExportFailureReport: lastExport?.succeeded == false
                    ? lastExport?.failureReport
                    : nil,
                failedExportCount: failedExports.count,
                lastReconciliation: reconciliations[kind]
            )
        }
    }

    private func isAttached(_ storeKind: StoreKind) -> Bool {
        switch storeKind {
        // The legacy library store is local-only and never attaches CloudKit.
        case .legacy: return false
        case .userState: return StoreDevelopmentConfiguration.userStateCloudSyncEnabled
        case .other: return false
        }
    }
}

private extension StoreCloudKitActivityMonitor.EventKind {
    init(_ type: NSPersistentCloudKitContainer.EventType) {
        switch type {
        case .setup: self = .setup
        case .import: self = .importEvent
        case .export: self = .export
        @unknown default: self = .setup
        }
    }
}

private extension StoreCloudKitActivityMonitor.StoreKind {
    init(storeIdentifier: String) {
        let value = storeIdentifier.lowercased()
        if value.contains("shared") || value.contains("legacy") {
            self = .legacy
        } else if value.contains("userstate") || value.contains("user-state") {
            self = .userState
        } else {
            self = .other
        }
    }
}

@MainActor
class ModelContainerManager: ObservableObject {
    nonisolated static let appGroupID = "group.de.holgerkrupp.PodcastClient"

    @Published private(set) var preparedContainer: ModelContainer?
    @Published private(set) var preparedUserStateContainer: ModelContainer?
    @Published private(set) var preparedCacheContainer: ModelContainer?
    @Published private(set) var initializationError: String?
    @Published var playlistSaveFailed = false
    @Published private(set) var bootstrapMode: StoreBootstrapMode = .freshSplitInstall
    var isLegacyUserStateCopyPending: Bool {
        bootstrapMode == .legacyUpgrade
            && DeleteAllDataService.hasEverReset == false
            && StoreCutoverState.isDeferredMigrationPending
    }
    @Published private(set) var userStateInitializationError: String?
    @Published private(set) var cacheInitializationError: String?
    @Published private(set) var isInitializing = false
    @Published private(set) var isPreparingSplitStores = false
    enum RuntimeStoreReadiness: Equatable {
        case unopened
        case settling
        case ready
        case failed
    }
    private enum RuntimeGraphPreparationResult: Sendable, Equatable {
        case ready
        case interrupted
        case failed
    }
    @Published private(set) var runtimeStoreReadiness: RuntimeStoreReadiness = .unopened
    @Published private(set) var requiresInitialCloudImport = false
    /// True on a new install until this process has seen UserState arrive, so
    /// empty screens don't claim there is nothing to restore.
    var isAwaitingInitialCloudImport: Bool {
        requiresInitialCloudImport
            && StoreCloudKitActivityMonitor.shared
                .diagnostics(for: .userState)?.lastSuccessfulImportAt == nil
    }
    @Published private(set) var currentSplitStoreJobDescription: String?
    @Published private(set) var pendingSplitStoreWorkReason: String?
    @Published private(set) var lastSplitStoreReconcileSummary: String?
    @Published private(set) var lastSplitStoreReconcileAt: Date?
    @Published private(set) var migrationReadiness: StoreSplitMigrationReadiness = .unavailable
    @Published private(set) var migrationBlocker: String?
#if DEBUG
    @Published private(set) var developmentResetRequiresRelaunch = false
#endif
    private var preparationTask: Task<RuntimeContainerPreparation, Error>?
    /// Non-nil while the one-time migration is the thing blocking startup.
    @Published private(set) var cutoverProgress: StoreCutoverProgress?
    private var pendingRuntimeContainer: ModelContainer?
    private var analyticsRebuildTask: Task<Void, Never>?
    private var analyticsRebuildPending = false
    private var launchStoreCleanupTask: Task<Void, Never>?
    private var libraryFillTask: Task<Bool, Never>?
    private static let maximumForegroundDrainPasses = 160
    private static let maximumQueueForPlaybackWriteRebuild = 256
    private var playbackWriteRebuildTask: Task<Bool, Never>?
    private var openedExistingProjection = false
    private var didAttemptCacheOpen = false
    private var didRecordFirstUsableShell = false
    /// The post-launch cache-local/AI migration pass (#518). Single-flight;
    /// portable reconciliation and the library backfill await it.
    private var deferredCacheMigrationTask: Task<Void, Never>?
    private var didRunDeferredCacheMigrations = false
    /// Launch preparation left the historical cache closed because only the
    /// deferred migrations need it; their task opens it (#518).
    private var cacheOpenDeferredUntilAfterLaunch = false
    @Published private(set) var isDeferredMigrationRunning = false
    /// Categories and counts only, for the launch diagnostics report.
    private(set) var lastHydrationSummary: String?
    private var deferredMigrationTask: Task<StoreCutoverOutcome, Never>?
    private var splitStorePreparationTask: Task<SplitStoreContainers, Never>?
    /// Set while a `BGProcessingTask` is driving store maintenance. iOS has
    /// granted a time budget in that window, so the "app is backgrounded" stop
    /// condition must not apply.
    private(set) var isRunningBackgroundProcessingTask = false
    private var didBuildCompatibilityProjection = false
    private var compatibilityProjectionTask: Task<RuntimeGraphPreparationResult, Never>?
#if DEBUG
    private var isRuntimeGraphFixture = false
#else
    private let isRuntimeGraphFixture = false
#endif
    private var userStateImportTask: Task<StoreSplitUserStateImportResult, Never>?
    /// Per-process backoff for explicitly requested feeds only. Never-fetched
    /// subscription stubs are selected from durable library rows instead.
    private var requestedFeedBackoff: [String: SubscriptionHydrationScheduler.RequestBackoff] = [:]
    private var subscriptionHydrationTask: Task<Bool, Never>?
    private var subscriptionHydrationRunID: UUID?
    private var subscriptionHydrationUsesBackgroundGrant = false
    /// A subscription change or new trigger arrived mid-run: select stubs again.
    private var subscriptionHydrationRerunRequested = false
    /// Requests are pulled live by the running worker pool, so a request that
    /// arrives mid-run is fetched in priority order rather than waiting.
    private var pendingHydrationRequests: [String: (feed: URL, priority: SubscriptionHydrationScheduler.Priority)] = [:]
    private var hydrationIgnoresFailureBackoff = false
    /// Referenced feeds committed since the last incremental publication.
    private var hydrationPublishPendingFeeds: Set<String> = []
    private var hydrationPublishTask: Task<Void, Never>?
    private var hydrationPublishRunID: UUID?
    private var hydrationPublishApplyTask: Task<StoreSplitUserStateImportResult, Never>?
    /// A successful playlist import tells us which already-saved members
    /// would become visible after a later feed commit.
    private var unresolvedPlaylistFeeds: [URL] = []
    private var playlistFeedKeysCommittedDuringImport: Set<String> = []

    /// The import task's importer pass has finished and it is waiting for
    /// hydration before re-running; an incremental publish may use the gap.
    private var userStateImportAwaitingHydration = false
    private var lastConnectivityHydrationAt: Date?
    // First-device bootstrap (#562). The two keys record what has happened on
    // this installation; they only matter while the restore is pending.
    nonisolated private static let bootstrapImportedKey = "LibraryBootstrap.userStateImported"
    nonisolated private static let bootstrapReconciledKey = "LibraryBootstrap.subscriptionsReconciled"
    private var bootstrapImportFailed = false
    private var bootstrapICloudAvailable: Bool?
    private var bootstrapRefreshRequested = false
    private var bootstrapRefreshTask: Task<Void, Never>?
    private var bootstrapKickTask: Task<Void, Never>?
    /// Feeds still due when the last follow-up fetch was started. No progress
    /// since means the rest can't be loaded now.
    private var bootstrapKickedDueCount: Int?
    /// Watches UserState while the first import is still running.
    private var bootstrapWatchTask: Task<Void, Never>?
    private var bootstrapReference = LibraryRestoreReference()
    private var bootstrapReferenceNeedsReload = true
    private var bootstrapArrival = LibraryRestoreArrival()
    private var bootstrapProjectedMembership = LibraryRestoreArrival.Membership()
    private var bootstrapLastArrivalAt = Date.now
    private var bootstrapDidLoadFeedsAfterStall = false
    /// What iCloud holds, read directly instead of waiting for Core Data's
    /// first import. In memory only; see `CloudUserStateFetch`.
    private var bootstrapCloudState: ModelContainer?
    private var bootstrapCloudArrival = LibraryRestoreArrival()
    private var bootstrapCloudActiveUpNext = 0
    private var bootstrapCloudActiveSubscriptions = 0
    private var bootstrapHasCloudEpisodeStates = false
    private var bootstrapCloudTask: Task<Void, Never>?
    private var bootstrapCloudAttempts = 0
    private var bootstrapCloudRetryAt = Date.distantPast
    /// Podcasts with episodes when the fetched state was last projected.
    private var bootstrapCloudProjectedPodcasts: Int?
    private var bootstrapCloudProjectedAt = Date.distantPast
    /// Every subscription iCloud holds has been applied to the library.
    private var bootstrapHasAppliedSubscriptions = false
    /// The pass that applies the finished import, retried until it succeeds.
    private var bootstrapApplyAttempts = 0
    /// Launch starts the first pass itself.
    private var bootstrapApplyRetryAt = Date.now.addingTimeInterval(LibraryRestoreRetry.delay(afterAttempts: 0))
    private static let bootstrapCloudMaximumAttempts = 5
    private static let bootstrapWatchInterval: Duration = .seconds(3)
    /// Without new rows for this long, the import counts as stalled.
    private static let bootstrapStallInterval: TimeInterval = 60
    private var restoreSnapshotTask: Task<Void, Never>?
    private static let subscriptionHydrationStubBatch = 5
    private static let maximumSubscriptionHydrationStubsPerRun = 60
    private static let maximumRequestedHydrationFeedsPerRun = 60
    private static let hydrationPublishDebounce: Duration = .milliseconds(750)
    private var lastUserStateImportAt: Date?
    private var exportWasInProgress = false
    private var exporterPressureEvents = 0
    private var optionalSplitStoreWritesSuspended = false
    private var optionalSplitStoreWritesSuspendedAt: Date?
    private var playlistReconciliationDeferredForPlayback = false
    private var pendingSplitRuntimePlaylistReconciliation = false
    private let minimumForegroundUserStateImportInterval: TimeInterval = 60 * 10
    private let splitStoreCoordinator = StoreSplitWorkCoordinator.shared
    nonisolated private static let cacheRecoveryVersion = 1
    nonisolated private static let cacheRecoveryVersionKey =
        "storeSplit.cacheOnlyLibraryRecoveryVersion"
    nonisolated private static let usedInMemoryProjectionKey =
        "storeSplit.usedInMemoryLibraryProjection"

    enum StoreSplitMigrationExecutionResult: Equatable {
        case completed
        case progressed
        case deferred(String)
        case blocked(String)
        case failed(String)
    }

    var container: ModelContainer {
        guard let preparedContainer else {
            preconditionFailure("ModelContainer accessed before preparation completed")
        }
        return preparedContainer
    }

    func deleteAllUpNextData() async throws -> DeleteAllDataResult {
        await prepareContainer()
        await prepareSplitStores()
        guard let library = preparedContainer,
              let userState = preparedUserStateContainer else {
            throw DeleteAllDataServiceError.storesUnavailable
        }

        let resetIntent = DeleteAllDataService.prepareResetIntent()
        let priorExportEventID = StoreCloudKitActivityMonitor.shared
            .diagnostics(for: .userState)?.lastExportEventID
        DeleteAllDataService.setExportBaselineEventID(priorExportEventID)
        await FeedRefreshCoordinator.shared.pauseForFullReset()
        await stopSubscriptionHydrationForReset()
        Player.shared.pause()
        Player.shared.currentEpisode = nil
        Player.shared.currentEpisodeURL = nil
        Player.shared.playPosition = 0
        await TranscriptSynchronizationService.shared.cancelAll()
        try? await SideloadingCoordinator.shared.syncEnabledState(false)
        await DownloadManager.shared.cancelAllAndClear()
        let cloudResult = await DeleteAllDataService.beginReset(resetIntent)
        await splitStoreCoordinator.pauseForFullReset()
        let importLedger = StoreSplitPendingImportLedger.snapshot(
            in: UserDefaults(suiteName: Self.appGroupID) ?? .standard
        )
        Self.clearPendingBackgroundUserStateImport(generation: importLedger.generation)
        userStateImportTask?.cancel()
        libraryFillTask?.cancel()
        deferredMigrationTask?.cancel()
        launchStoreCleanupTask?.cancel()
        analyticsRebuildTask?.cancel()
        _ = await userStateImportTask?.value
        _ = await libraryFillTask?.value
        _ = await deferredMigrationTask?.value
        _ = await launchStoreCleanupTask?.value
        _ = await analyticsRebuildTask?.value
        let cleanupStartedAt = Date()
        try await DeleteAllDataService.clearLocalData(
            library: library,
            userState: userState,
            appGroupContainerURL: Self.sharedContainerURL
        )
        LibraryRestoreMonitor.shared.membershipPublished()
        await DownloadManager.shared.finishFullReset()
        await FeedRefreshCoordinator.shared.resumeAfterFullReset()
        await PlayNextWidgetSync.refresh(using: library)
        WatchSyncCoordinator.refreshSoon(force: true)

        if case .saved = cloudResult {
            DeleteAllDataService.acknowledgeFenceSaved()
        }
        let iCloudCompleted: Bool
        if StoreDevelopmentConfiguration.userStateCloudSyncEnabled,
           case .saved = cloudResult {
            _ = await StoreCloudKitActivityMonitor.shared.waitForExportQuiescence(
                maximumDuration: 12,
                quietDuration: 1
            )
            let diagnostics = StoreCloudKitActivityMonitor.shared.diagnostics(for: .userState)
            iCloudCompleted = diagnostics?.lastExportSucceeded == true
                && (diagnostics?.lastExportEndedAt ?? .distantPast) >= cleanupStartedAt
                && diagnostics?.lastExportEventID != priorExportEventID
            if iCloudCompleted { DeleteAllDataService.acknowledgeCloudResetExported() }
        } else {
            iCloudCompleted = false
            if StoreDevelopmentConfiguration.userStateCloudSyncEnabled == false {
                DeleteAllDataService.acknowledgeNoCloudResetRequired()
            }
        }
        let fenceWasSaved: Bool
        if case .saved = cloudResult { fenceWasSaved = true } else { fenceWasSaved = false }
        let pending = StoreDevelopmentConfiguration.userStateCloudSyncEnabled
            && (iCloudCompleted == false || fenceWasSaved == false)
        let message: String
        if pending {
            if DeleteAllDataService.canRetryPendingCloudReset {
                message = "This device is empty. iCloud reset work is pending for the original iCloud account and will retry automatically when it is available. Check Settings → Data & Storage for status."
            } else {
                message = "This device is empty, but Up Next could not identify an iCloud account for the reset. Sign into the original account and run Delete All Up Next Data again to clear its synced data."
            }
        } else {
            message = StoreDevelopmentConfiguration.userStateCloudSyncEnabled
                ? "Up Next data was deleted on this device and the iCloud reset was exported. Other devices will apply the reset when they reconnect."
                : "Up Next data was deleted on this device. iCloud sync is disabled, so no iCloud data was changed."
        }
        return DeleteAllDataResult(
            localDataCleared: true,
            iCloudDeletionPending: pending,
            message: message
        )
    }

    func retryPendingDeleteAllDataSync() async -> Bool {
        let fenceSaved = await DeleteAllDataService.retryPendingFence()
        let hasSavedFence = fenceSaved || DeleteAllDataService.hasSavedCloudFence
        guard hasSavedFence else { return false }
        guard await DeleteAllDataService.isOriginalCloudAccountAvailable() else { return false }
        _ = await StoreCloudKitActivityMonitor.shared.waitForExportQuiescence(
            maximumDuration: 12,
            quietDuration: 1
        )
        let diagnostics = StoreCloudKitActivityMonitor.shared.diagnostics(for: .userState)
        let exported = diagnostics?.lastExportSucceeded == true
            && (diagnostics?.lastExportEndedAt ?? .distantPast) >= (DeleteAllDataService.resetStartedAt ?? .distantFuture)
            && diagnostics?.lastExportEventID != DeleteAllDataService.exportBaselineEventID
        if exported { DeleteAllDataService.acknowledgeCloudResetExported() }
        return exported
    }
    
    nonisolated static let shared = ModelContainerManager()

#if DEBUG
    /// In-memory fixture entrypoint for startup hydration regression tests.
    /// Does not reset or replace any shared on-disk stores.
    init(
        runtimeContainer: ModelContainer,
        userStateContainer: ModelContainer,
        cacheContainer: ModelContainer?,
        bootstrapMode: StoreBootstrapMode = .freshSplitInstall,
        readiness: RuntimeStoreReadiness = .settling
    ) {
        preparedContainer = runtimeContainer
        preparedUserStateContainer = userStateContainer
        preparedCacheContainer = cacheContainer
        self.bootstrapMode = bootstrapMode
        runtimeStoreReadiness = readiness
        isRuntimeGraphFixture = true
        // A fixture's stores are given; never open the shared on-disk cache.
        didAttemptCacheOpen = true
    }
#endif

#if SCREENSHOT_MODE
    /// Replaces the runtime graph with the screenshot fixture's in-memory stores. Nothing on
    /// disk is opened.
    func installScreenshotStores(runtime: ModelContainer, userState: ModelContainer) {
        preparedContainer = runtime
        preparedUserStateContainer = userState
        bootstrapMode = .builtLibrary
        isRuntimeGraphFixture = true
        didAttemptCacheOpen = true
        runtimeStoreReadiness = .ready
    }
#endif

    nonisolated private init() {
#if DEBUG
        Self.resetLocalStoreFilesIfRequested()
#endif
    }

    nonisolated static var sharedContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    nonisolated static var sharedStoreURL: URL? {
        sharedContainerURL?.appendingPathComponent("SharedDatabase.sqlite")
    }

    nonisolated static var userStateStoreURL: URL? {
        sharedContainerURL?.appendingPathComponent("UserState.sqlite")
    }

    nonisolated private static func storeOpenDiagnosticDetail(for url: URL) -> String {
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
            .map(\.int64Value) ?? 0
        let walBytes = StoreWriteAheadLog.sizeInBytes(storeURL: url)
        return "file=\(url.lastPathComponent) file_bytes=\(fileBytes) wal_bytes=\(walBytes)"
    }

    nonisolated static var cacheStoreURL: URL? {
        sharedContainerURL?.appendingPathComponent("PodcastCache.sqlite")
    }

    /// Whether the historical cache file is on disk. Opening a missing cache
    /// would create an empty one, so callers check this first.
    nonisolated static var cacheStoreFileExists: Bool {
        cacheStoreURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// True while this install is on the split-install library path: a fresh
    /// or older split-only install whose durable library (SharedDatabase.sqlite,
    /// or a not-yet-promoted LibraryRuntime.sqlite) is built on this device
    /// from UserState and feeds, until its first build is marked ready.
    ///
    /// Every install now reads and writes a durable on-disk library; this flag
    /// only gates the one-time first-build hydration and the checks that must
    /// not trust a library that is still incomplete. It does not depend on
    /// PodcastCache.sqlite: when the historical cache is present its rows seed
    /// the build, and without it the build comes from UserState and RSS alone.
    var isFirstLibraryBuildRuntime: Bool {
        bootstrapMode == .freshSplitInstall
            || (bootstrapMode == .builtLibrary
                && StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending)
    }

#if DEBUG
    func scheduleLocalSplitStoreReset() {
        UserDefaults.standard.set(
            true,
            forKey: StoreDevelopmentConfiguration.resetLocalSplitStoresOnNextLaunchKey
        )
        developmentResetRequiresRelaunch = true
        CrashBreadcrumbs.shared.record("store_split_local_reset_scheduled")
    }

    #if os(macOS) || targetEnvironment(macCatalyst)
    func scheduleAllLocalStoreReset() {
        let defaults = UserDefaults.standard
        defaults.set(
            true,
            forKey: StoreDevelopmentConfiguration.resetAllLocalStoresOnNextLaunchKey
        )
        defaults.removeObject(
            forKey: StoreDevelopmentConfiguration.resetLocalSplitStoresOnNextLaunchKey
        )
        developmentResetRequiresRelaunch = true
        CrashBreadcrumbs.shared.record("all_local_stores_reset_scheduled")
    }
    #endif

    nonisolated private static func resetLocalStoreFilesIfRequested() {
        let defaults = UserDefaults.standard
        let resetAllStores = defaults.bool(
            forKey: StoreDevelopmentConfiguration.resetAllLocalStoresOnNextLaunchKey
        )
        let resetSplitStores = defaults.bool(
            forKey: StoreDevelopmentConfiguration.resetLocalSplitStoresOnNextLaunchKey
        )
        guard resetAllStores || resetSplitStores else {
            return
        }

        let storeURLs = resetAllStores
            ? [sharedStoreURL, userStateStoreURL, cacheStoreURL]
            : [userStateStoreURL, cacheStoreURL]
        var failedPaths: [String] = []
        for storeURL in storeURLs.compactMap({ $0 }) {
            do {
                try removeSQLiteArtifacts(for: storeURL)
            } catch {
                failedPaths.append(storeURL.lastPathComponent)
            }
        }

        if failedPaths.isEmpty {
            defaults.removeObject(
                forKey: StoreDevelopmentConfiguration.resetLocalSplitStoresOnNextLaunchKey
            )
            defaults.removeObject(
                forKey: StoreDevelopmentConfiguration.resetAllLocalStoresOnNextLaunchKey
            )
            CrashBreadcrumbs.shared.record(
                resetAllStores
                    ? "all_local_stores_reset_completed"
                    : "store_split_local_reset_completed"
            )
        } else {
            CrashBreadcrumbs.shared.record(
                resetAllStores
                    ? "all_local_stores_reset_failed"
                    : "store_split_local_reset_failed",
                details: failedPaths.joined(separator: ",")
            )
        }
    }

    nonisolated private static func sqliteArtifactURLs(for storeURL: URL) -> [URL] {
        [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-wal"),
            URL(fileURLWithPath: storeURL.path + "-shm")
        ]
    }

    nonisolated static func removeSQLiteArtifacts(for storeURL: URL) throws {
        for url in sqliteArtifactURLs(for: storeURL) {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }
#endif

    /// What opening the runtime store produces. `requiresInitialCloudImport` is
    /// decided from the same off-main pass, because it has to be read *before*
    /// the open creates the store file.
    struct RuntimeContainerPreparation: Sendable {
        let container: ModelContainer
        let requiresInitialCloudImport: Bool
        let bootstrapMode: StoreBootstrapMode
        var projectionReady = false
        var userStateContainer: ModelContainer? = nil
        var cacheContainer: ModelContainer? = nil
        /// The historical cache is needed only by the cache-local and
        /// AI-content migrations, so its open moved to their deferred owner.
        var cacheOpenDeferred = false
    }

    /// Holds the open started by `startEagerContainerPreparation` until
    /// `prepareContainer` adopts it. Deliberately not main-actor state: the
    /// point is to start the open while the main thread is still busy.
    nonisolated private static let eagerPreparationTask =
        Mutex<Task<RuntimeContainerPreparation, Error>?>(nil)
    nonisolated private static let didRecordLaunchHealth = Mutex(false)

    /// Starts opening the runtime store as soon as the process is up, rather
    /// than waiting for SwiftUI to render the launch view and run its `.task`.
    /// Opening the store is the long pole of launch and needs nothing from the
    /// UI, so it should overlap the first render instead of following it.
    ///
    /// The work must not be hopped through the main actor to get here: during
    /// launch the main thread is building the first frame, so a
    /// `Task { @MainActor }` would not run until after the render this is meant
    /// to overlap - measured as no improvement at all.
    ///
    /// Idempotent. `prepareContainer` adopts this task rather than opening the
    /// store a second time.
    nonisolated static func startEagerContainerPreparation() {
        eagerPreparationTask.withLock { slot in
            guard slot == nil else { return }
            slot = makeRuntimeContainerPreparationTask()
        }
    }

    nonisolated private static func takeEagerPreparationTask()
    -> Task<RuntimeContainerPreparation, Error>? {
        eagerPreparationTask.withLock { slot in
            defer { slot = nil }
            return slot
        }
    }

    /// The order inside this task is load-bearing: the "is this a fresh
    /// install" check is only meaningful while the store file does not exist
    /// yet, so it comes before the open itself.
    nonisolated private static func makeRuntimeContainerPreparationTask(
    ) -> Task<RuntimeContainerPreparation, Error> {
        Task.detached(priority: .userInitiated) {
            var timer = StoreLaunchTimer()
            // A tiny CloudKit control record is fetched before the mirrored
            // UserState store opens. It tells a reconnecting device to clear
            // stale local state before normal reconciliation can publish it.
            // It overlaps the local file checks below and is awaited, bounded
            // by `launchFenceDeadline`, right before UserState opens (#518):
            // a slow network must not hold a usable local library behind the
            // launch screen. A check that misses the deadline keeps running
            // and persists any fence it finds; until it resolves, portable
            // exports and reconciliation wait for it
            // (`awaitPortableStatePublicationAllowed`), and a locally known
            // pending reset is always cleared below before the library is
            // returned.
            let fenceCheck = Task {
                await DeleteAllDataService.checkRemoteFenceForLaunch()
            }
            do {
                _ = try RestorableLibraryBackupArchive.applyPendingRestoreBeforeStoresOpen(
                    sharedDatabaseURL: Self.sharedStoreURL,
                    userStateDatabaseURL: Self.userStateStoreURL,
                    appGroupURL: Self.sharedContainerURL
                )
            } catch {
                CrashBreadcrumbs.shared.record("backup_restore_retry_pending")
                throw StoreBootstrapError.persistentStoreUnavailable
            }
            timer.mark("backup_restore")
            // This runs before the stores open, which is the earliest
            // point at which Core Data can resume a persisted CloudKit export.
            // A repeated unhealthy-launch sequence can therefore quarantine the
            // legacy mirror before the exporter is reopened.
            let firstPreparationThisProcess = didRecordLaunchHealth.withLock { recorded in
                defer { recorded = true }
                return recorded == false
            }
            if firstPreparationThisProcess {
                _ = StoreSplitLaunchHealth.beginLaunch()
            }
            CrashBreadcrumbs.shared.record("model_container_initialization_started")
            var expectedStores = UserDefaults.standard.stringArray(forKey: StoreLineage.key) ?? []
            let lineageDefaults = UserDefaults(suiteName: Self.appGroupID) ?? .standard
            // Older builds already recorded this only after a successful disk
            // open. Preserve that lineage on the first launch of this fix.
            if lineageDefaults.object(forKey: StoreDevelopmentConfiguration.legacyCloudSyncLastStateKey) != nil,
               !expectedStores.contains("SharedDatabase.sqlite") {
                expectedStores.append("SharedDatabase.sqlite")
            }
            // Read the App Group directory successfully before making any
            // store-selection decision. `fileExists` returns false for several
            // inaccessible-storage cases, so it cannot establish a fresh install.
            let acceptedMissing = StoreLineage.acceptedMissingStores()
            var files: Set<String>
            do {
                files = try StoreLineage.directoryContentsWithRetry(
                    directory: { Self.sharedContainerURL },
                    expected: StoreLineage.requiredStores(expectedStores).filter { acceptedMissing.contains($0) == false }
                )
            } catch let missing as StoreLineageMissingStores {
                // Gone, not unreadable: retrying can't help. Offer the owner the
                // choice to continue from iCloud instead of stopping on every launch.
                StoreLineage.recordMissingStores(missing.names)
                CrashBreadcrumbs.shared.record("store_lineage_missing", details: missing.names.joined(separator: ","))
                throw StoreBootstrapError.existingLibraryUnavailable
            } catch {
                throw StoreBootstrapError.persistentStoreUnavailable
            }
            StoreLineage.forgetAcceptedStores(present: files)
            timer.mark("lineage")
            // A split-only library is already a durable SwiftData store. Once
            // its first projection is complete, promote the file at the next
            // launch before opening any containers. Keeping the origin marker
            // and projection cursors makes an interrupted later backfill resume
            // against SharedDatabase without confusing it with an upgrade.
            if !files.contains("SharedDatabase.sqlite"),
               files.contains("LibraryRuntime.sqlite"),
               StoreRuntimeProjection.isReady,
               StoreSplitCacheLocalDataMigration.isComplete,
               StoreSplitCacheAIContentMigration.isComplete,
               StoreRuntimeProjection.isLibraryBackfillPending == false,
               StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending == false,
               let runtimeURL = StoreRuntimeProjection.url,
               let sharedURL = Self.sharedStoreURL {
                do {
                    let outcome = try StoreRuntimePromotion.promote(
                        runtimeURL: runtimeURL,
                        sharedURL: sharedURL,
                        containersReleased: true,
                        defaults: lineageDefaults
                    )
                    CrashBreadcrumbs.shared.record(
                        "store_runtime_promotion_completed",
                        details: "outcome=\(outcome)"
                    )
                    files.insert("SharedDatabase.sqlite")
                    files.remove("LibraryRuntime.sqlite")
                } catch {
                    // The runtime remains usable. A busy checkpoint, active
                    // reader, or filesystem refusal retries on a later launch.
                    CrashBreadcrumbs.shared.record(
                        "store_runtime_promotion_deferred",
                        details: "reason=\(error.localizedDescription)"
                    )
                }
            }
            timer.mark("promotion")
            // A build record without its file would open an empty library as finished.
            if StoreRuntimeProjection.shouldForgetBuild(files: files) {
                StoreRuntimeProjection.forgetBuild()
            }
            let appGroupDefaults = UserDefaults(suiteName: Self.appGroupID)
            let hasFreshSplitInstallRecord = StoreBootstrapEvidence.hasFreshSplitInstallRecord(
                defaults: .standard
            ) || StoreBootstrapEvidence.hasSplitOnlyLibrary(
                standardDefaults: .standard,
                appGroupDefaults: appGroupDefaults,
                files: files,
                cacheURL: Self.sharedContainerURL?.appendingPathComponent("PodcastCache.sqlite")
            )
            let hasExistingLibraryEvidence = StoreBootstrapEvidence.mayHaveExistingLibrary(
                standardDefaults: .standard,
                appGroupDefaults: appGroupDefaults,
                files: files
            )
            let legacyStoreExists = files.contains("SharedDatabase.sqlite")
            let libraryOrigin = StoreLibraryOrigin.current(
                libraryFileExists: legacyStoreExists,
                defaults: appGroupDefaults ?? .standard
            )
            let bootstrapMode = StoreBootstrapMode.resolve(
                legacyStoreExists: legacyStoreExists,
                libraryOrigin: libraryOrigin,
                installationWasPreviouslyInitialized: hasExistingLibraryEvidence
                    && !hasFreshSplitInstallRecord
            )
            CrashBreadcrumbs.shared.record("store_bootstrap_classified", details: "mode=\(bootstrapMode.rawValue),legacy_present=\(legacyStoreExists),existing_evidence=\(hasExistingLibraryEvidence),fresh_split_record=\(hasFreshSplitInstallRecord),known_stores=\(expectedStores.count)")
            guard bootstrapMode != .existingLibraryUnavailable else {
                throw StoreBootstrapError.existingLibraryUnavailable
            }
            // A projection is usable only after its durable backing stores
            // opened. Never expose a writable empty runtime on opening failure.
            await MainActor.run {
                SupportDiagnosticsRecorder.shared.record("Opening User State store")
            }
            let libraryLogBytes = Self.sharedStoreURL.map(StoreWriteAheadLog.sizeInBytes(storeURL:)) ?? 0
            // An established library is the device's own local store. Opening
            // it does not depend on the reset fence or on UserState, so it
            // overlaps the fence check instead of following it (#518). Nothing
            // is returned, published or written portably until the fence has
            // resolved and any locally known pending reset was cleaned up below.
            let opensEstablishedLibrary = bootstrapMode == .legacyUpgrade
                || (bootstrapMode == .builtLibrary
                    && StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending == false)
            var establishedLibrary: ModelContainer?
            if opensEstablishedLibrary {
                guard let storeURL = Self.sharedStoreURL else {
                    throw StoreBootstrapError.persistentStoreUnavailable
                }
                await MainActor.run {
                    SupportDiagnosticsRecorder.shared.record("Checking library indexes")
                }
                LegacyStoreIndexBackfill.run(storeURL: storeURL)
                timer.mark("index_check")
                let storeDetail = Self.storeOpenDiagnosticDetail(for: storeURL)
                await MainActor.run {
                    SupportDiagnosticsRecorder.shared.record(
                        "Opening runtime library store",
                        detail: storeDetail
                    )
                }
                establishedLibrary = try Self.makeContainerWithRetry(store: "local_library", attempts: 3) {
                    try Self.makeLegacyContainer(storageURL: storeURL)
                }
                timer.mark("library_open")
                await MainActor.run {
                    SupportDiagnosticsRecorder.shared.record(
                        "Runtime library store opened",
                        detail: storeDetail
                    )
                }
            }
            let fenceOutcome = await fenceCheck.value
            timer.mark("remote_fence_wait")
            timer.note("remote_fence=\(fenceOutcome == .completed ? "checked" : "deferred")")
            if fenceOutcome == .deferred {
                CrashBreadcrumbs.shared.record("delete_all_data_launch_fence_deferred")
            }
            // An established local library is already usable once the reset
            // fence has been checked. Publish it before the CloudKit-backed
            // UserState store opens so a slow iCloud setup cannot put the app
            // back behind the launch curtain. A pending local reset is the
            // exception: it must finish with UserState before local data is
            // shown again.
            if let establishedLibrary = establishedLibrary,
               DeleteAllDataService.hasPendingLocalReset == false {
                await MainActor.run {
                    ModelContainerManager.shared.publishEstablishedLibraryForLaunch(
                        establishedLibrary,
                        bootstrapMode: bootstrapMode
                    )
                }
            }

            let userState: ModelContainer?
            do {
                userState = try Self.makeUserStateContainerWithRetry()
            } catch {
                guard establishedLibrary != nil,
                      DeleteAllDataService.hasPendingLocalReset == false else {
                    throw error
                }
                // UserState is portable sync, not the authority for an
                // established local library. Retry it after the local shell
                // is visible instead of turning a temporary iCloud/store
                // opening problem into a startup blocker.
                CrashBreadcrumbs.shared.record(
                    "user_state_open_deferred",
                    details: "local_library_available"
                )
                userState = nil
            }
            timer.mark("user_state")
            let pendingCacheWork = StoreCacheOpenDecision.pendingCacheWork(
                bootstrapMode: bootstrapMode,
                hasEverReset: DeleteAllDataService.hasEverReset,
                localDataMigrationComplete: StoreSplitCacheLocalDataMigration.isComplete,
                aiContentMigrationComplete: StoreSplitCacheAIContentMigration.isComplete,
                cacheRecoveryComplete: Self.deviceUsedInMemoryProjection == false
                    || UserDefaults.standard.integer(forKey: Self.cacheRecoveryVersionKey)
                        >= Self.cacheRecoveryVersion,
                libraryBackfillPending: StoreRuntimeProjection.isLibraryBackfillPending,
                firstBuildPending: StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending
            )
            let mayRetireCache = pendingCacheWork.isEmpty
            let cacheDecision = StoreCacheOpenDecision.resolve(
                hasEverReset: DeleteAllDataService.hasEverReset,
                migrationsComplete: mayRetireCache,
                cacheFileExists: files.contains("PodcastCache.sqlite"),
                openIsBackedOff: files.contains("PodcastCache.sqlite")
                    && StoreCacheOpenBackoff.hasGivenUpOnCurrentFile
            )
            let cache: ModelContainer?
            var cacheOpenDeferred = false
            switch cacheDecision {
            case .inMemoryAfterReset:
                // Keep production APIs that still accept a cache container
                // available, but never reopen historical rows after a wipe.
                cache = try Self.makeCacheContainer(isStoredInMemoryOnly: true)
                CrashBreadcrumbs.shared.record("store_cache_open_skipped", details: "full_reset")
            case .skipMigrationsComplete:
                cache = nil
                CrashBreadcrumbs.shared.record("store_cache_open_skipped", details: "migrations_complete")
            case .skipFileAbsent:
                // Nothing to migrate, and opening would create an empty file.
                // The first build and reconciliation work from UserState and
                // RSS alone.
                cache = nil
                StoreSplitCacheLocalDataMigration.markCompleteBecauseSourceIsAbsent()
                StoreSplitCacheAIContentMigration.markCompleteBecauseSourceIsAbsent()
                UserDefaults.standard.set(Self.cacheRecoveryVersion, forKey: Self.cacheRecoveryVersionKey)
                CrashBreadcrumbs.shared.record("store_cache_open_skipped", details: "file_absent")
            case .skipAfterRepeatedOpenFailures:
                // The file is kept and its migrations stay pending; a changed
                // file or a new build tries again.
                cache = nil
                CrashBreadcrumbs.shared.record("store_cache_open_skipped", details: "repeated_open_failures")
            case .open where opensEstablishedLibrary
                && Self.cacheOpenMayWaitForDeferredMigrations(
                    libraryBackfillPending: StoreRuntimeProjection.isLibraryBackfillPending,
                    cacheRecoveryPending: Self.deviceUsedInMemoryProjection
                        && UserDefaults.standard.integer(forKey: Self.cacheRecoveryVersionKey)
                            < Self.cacheRecoveryVersion
                ):
                // Only the cache-local and AI-content migrations still read the
                // historical file. They run after the library is on screen, so
                // their owner opens it then instead of the launch path (#518).
                cache = nil
                cacheOpenDeferred = true
                CrashBreadcrumbs.shared.record("store_cache_open_deferred", details: "migrations_only")
            case .open:
                await MainActor.run {
                    SupportDiagnosticsRecorder.shared.record("Opening Podcast cache store")
                }
                // Cache opening is a resumable migration/recovery path only.
                // A durable library remains available if the historical file
                // cannot be opened.
                cache = try? Self.makeCacheContainerWithRetry()
                StoreCacheOpenBackoff.recordOpenOutcome(opened: cache != nil, url: Self.cacheStoreURL)
            }
            timer.mark("cache")
            StoreCacheOpenDiagnostics.record(
                decision: cacheDecision.diagnosticLabel(deferredUntilAfterLaunch: cacheOpenDeferred),
                pendingWork: pendingCacheWork,
                historicalFileExists: files.contains("PodcastCache.sqlite"),
                bootstrapMode: bootstrapMode.rawValue,
                openBackedOff: cacheDecision == .skipAfterRepeatedOpenFailures
            )
            if cacheOpenDeferred {
                timer.note("cache=deferred")
            } else if cache == nil {
                CrashBreadcrumbs.shared.record("store_cache_open_skipped_or_failed")
            }
            if let library = establishedLibrary {
                // The device's own library stays what the UI reads, local-only.
                // The cache-local and AI-content migrations copy optional,
                // device-local extras (transcripts, AI chapters, local
                // settings) and scan the whole library. They are idempotent
                // and checkpointed by their completion flags, so they run
                // right after the library is usable instead of before it
                // (`startDeferredCacheMigrationsIfNeeded`, #518). Portable
                // reconciliation waits for them, so nothing reads the library
                // as if those rows were absent.
                if DeleteAllDataService.hasPendingLocalReset {
                    do {
                        let baselineEventID = await MainActor.run {
                            StoreCloudKitActivityMonitor.shared
                                .diagnostics(for: .userState)?.lastExportEventID
                        }
                        DeleteAllDataService.setExportBaselineEventID(baselineEventID)
                        guard let userState else {
                            throw StoreBootstrapError.persistentStoreUnavailable
                        }
                        try await DeleteAllDataService.clearLocalData(
                            library: library,
                            userState: userState,
                            appGroupContainerURL: Self.sharedContainerURL
                        )
                        await DownloadManager.shared.finishFullReset()
                        await FeedRefreshCoordinator.shared.resumeAfterFullReset()
                    } catch {
                        CrashBreadcrumbs.shared.record("delete_all_data_local_retry_pending")
                    }
                    timer.mark("pending_reset_cleanup")
                }
                timer.mark("library")
                timer.finish(libraryLogBytes: libraryLogBytes)
                Self.retryPendingResetFenceInBackground()
                if bootstrapMode == .legacyUpgrade {
                    StoreLibraryOrigin.recordExistingLibraryOpened()
                    StoreCutoverState.beginLocalLibrary()
                    StoreRuntimeProjection.discardUnused()
                } else {
                    StoreLineage.recordOpened(["SharedDatabase.sqlite", "UserState.sqlite"])
                }
                StoreSplitLaunchHealth.markRuntimeReady()
                return RuntimeContainerPreparation(
                    container: library,
                    requiresInitialCloudImport: false,
                    bootstrapMode: bootstrapMode,
                    projectionReady: true,
                    userStateContainer: userState,
                    cacheContainer: cache,
                    cacheOpenDeferred: cacheOpenDeferred
                )
            }
            let libraryURL: URL
            let libraryIsCurrent: Bool
            if files.contains("LibraryRuntime.sqlite"),
               let runtimeURL = StoreRuntimeProjection.url {
                // A split-only file from an earlier build remains recoverable
                // at its original path until its ready marker permits atomic
                // promotion at the beginning of a later launch.
                libraryURL = runtimeURL
                libraryIsCurrent = StoreRuntimeProjection.isFileCurrent
            } else {
                // New split installs build their durable library at the final
                // path. Record the origin before SwiftData can create the file,
                // so a crash cannot make an incomplete library look legacy.
                guard bootstrapMode == .freshSplitInstall
                        || (bootstrapMode == .builtLibrary
                            && StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending),
                      let sharedURL = Self.sharedStoreURL else {
                    throw StoreBootstrapError.persistentStoreUnavailable
                }
                if bootstrapMode == .freshSplitInstall {
                    // Persist the fresh-build decision before the durable file
                    // can appear. If creation is interrupted, startup resumes
                    // this build; once the library opens, lineage makes a later
                    // missing file fail closed instead of looking fresh.
                    UserDefaults.standard.set(
                        true,
                        forKey: StoreBootstrapEvidence.freshSplitInstallReadyKey
                    )
                    StoreLibraryOrigin.recordBuilt(defaults: lineageDefaults)
                    StoreRuntimeProjection.markDirectBuiltLibraryProjectionPending()
                }
                libraryURL = sharedURL
                libraryIsCurrent = StoreRuntimeProjection.isFileCurrent
            }
            let projectionReady = StoreRuntimeProjection.isReady
                && StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending == false
            let storeDetail = Self.storeOpenDiagnosticDetail(for: libraryURL)
            await MainActor.run {
                SupportDiagnosticsRecorder.shared.record(
                    "Opening runtime library store",
                    detail: storeDetail
                )
            }
            let runtimeContainer = try StoreRuntimeProjection.open(
                at: libraryURL,
                isCurrent: libraryIsCurrent
            )
            if DeleteAllDataService.hasPendingLocalReset {
                do {
                    let baselineEventID = await MainActor.run {
                        StoreCloudKitActivityMonitor.shared
                            .diagnostics(for: .userState)?.lastExportEventID
                    }
                    DeleteAllDataService.setExportBaselineEventID(baselineEventID)
                    guard let userState else {
                        throw StoreBootstrapError.persistentStoreUnavailable
                    }
                    try await DeleteAllDataService.clearLocalData(
                        library: runtimeContainer,
                        userState: userState,
                        appGroupContainerURL: Self.sharedContainerURL
                    )
                    await DownloadManager.shared.finishFullReset()
                    await FeedRefreshCoordinator.shared.resumeAfterFullReset()
                } catch {
                    CrashBreadcrumbs.shared.record("delete_all_data_local_retry_pending")
                }
            }
            await MainActor.run {
                SupportDiagnosticsRecorder.shared.record(
                    "Runtime library store opened",
                    detail: storeDetail
                )
            }
            if libraryURL.standardizedFileURL == Self.sharedStoreURL?.standardizedFileURL {
                UserDefaults.standard.set(
                    true,
                    forKey: StoreBootstrapEvidence.persistentLibraryOpenedKey
                )
                StoreLineage.recordOpened(["SharedDatabase.sqlite", "UserState.sqlite"])
            }
            timer.mark("library")
            timer.finish(libraryLogBytes: libraryLogBytes)
            Self.retryPendingResetFenceInBackground()
            StoreSplitLaunchHealth.markRuntimeReady()
            return RuntimeContainerPreparation(
                container: runtimeContainer,
                // Read before opening created the file would be too late; the
                // directory listing above predates the open.
                requiresInitialCloudImport: StoreDevelopmentConfiguration.userStateCloudSyncEnabled
                    && bootstrapMode == .freshSplitInstall
                    && !files.contains("UserState.sqlite"),
                bootstrapMode: bootstrapMode,
                projectionReady: projectionReady && StoreRuntimeProjection.isReady,
                userStateContainer: userState,
                cacheContainer: cache
            )
        }
    }

    private func recordFirstUsableShellIfNeeded() {
        guard didRecordFirstUsableShell == false, isRuntimeGraphFixture == false else { return }
        didRecordFirstUsableShell = true
        StoreLaunchTimer.recordFirstUsableShell()
    }

    /// Whether an established library may open the historical cache after
    /// launch instead of during it: true only when nothing but the deferred
    /// cache-local and AI-content migrations still read it. The library
    /// backfill and cache recovery keep opening it at launch.
    nonisolated static func cacheOpenMayWaitForDeferredMigrations(
        libraryBackfillPending: Bool,
        cacheRecoveryPending: Bool
    ) -> Bool {
        libraryBackfillPending == false && cacheRecoveryPending == false
    }

    /// Whether an opened direct library still has cache-local or AI-content
    /// migration work. Pure, so the launch classification can be tested.
    nonisolated static func deferredCacheMigrationsArePending(
        bootstrapMode: StoreBootstrapMode,
        isFirstLibraryBuild: Bool,
        hasEverReset: Bool,
        cacheIsOpen: Bool,
        localDataMigrationComplete: Bool,
        aiContentMigrationComplete: Bool
    ) -> Bool {
        guard bootstrapMode == .legacyUpgrade || bootstrapMode == .builtLibrary,
              isFirstLibraryBuild == false,
              hasEverReset == false,
              cacheIsOpen else { return false }
        return localDataMigrationComplete == false || aiContentMigrationComplete == false
    }

    /// Whether a cache-only row that still has no target can be given up on:
    /// the library has finished its first build and feed fill, so no podcast,
    /// episode or bookmark that could match it is still on its way.
    nonisolated static func cacheMigrationTargetLibraryIsComplete(
        isFirstLibraryBuild: Bool,
        firstBuildPending: Bool,
        libraryBackfillPending: Bool
    ) -> Bool {
        isFirstLibraryBuild == false && firstBuildPending == false && libraryBackfillPending == false
    }

    /// Runs the cache-local and AI-content migrations once per process after
    /// the library is already on screen. They used to run inside launch
    /// preparation, where an unresolved row (they retry until every row
    /// resolves) repeated a whole-library scan in front of the UI on every
    /// cold launch. Completion stays persisted by each migration's own flag.
    private func startDeferredCacheMigrationsIfNeeded() {
        guard deferredCacheMigrationTask == nil,
              didRunDeferredCacheMigrations == false,
              isRuntimeGraphFixture == false,
              let library = preparedContainer,
              Self.deferredCacheMigrationsArePending(
                  bootstrapMode: bootstrapMode,
                  isFirstLibraryBuild: isFirstLibraryBuildRuntime,
                  hasEverReset: DeleteAllDataService.hasEverReset,
                  cacheIsOpen: preparedCacheContainer != nil || cacheOpenDeferredUntilAfterLaunch,
                  localDataMigrationComplete: StoreSplitCacheLocalDataMigration.isComplete,
                  aiContentMigrationComplete: StoreSplitCacheAIContentMigration.isComplete
              ) else { return }
        let openedCache = preparedCacheContainer
        // A background launch must not run whole-library scans; the launch
        // maintenance pass starts this again in the foreground.
        guard heavyStoreWorkMayRunInCurrentAppState else { return }
        didRunDeferredCacheMigrations = true
        // Rows still unresolved once the library is complete can't be waiting
        // for a podcast or episode to arrive, so their retries are bounded.
        let mayAbandonUnresolvedRows = Self.cacheMigrationTargetLibraryIsComplete(
            isFirstLibraryBuild: isFirstLibraryBuildRuntime,
            firstBuildPending: StoreRuntimeProjection.isDirectBuiltLibraryProjectionPending,
            libraryBackfillPending: StoreRuntimeProjection.isLibraryBackfillPending
        )
        SupportDiagnosticsRecorder.shared.record("Deferred cache migrations started")
        deferredCacheMigrationTask = Task.detached(priority: .utility) { [weak self] in
            let cache: ModelContainer
            if let openedCache {
                cache = openedCache
            } else {
                // Let launch, the first queue/player work and the user's first
                // taps go first; the gate also waits out heat and memory pressure.
                await SystemPressureGate.shared.waitUntilIdle()
                guard Task.isCancelled == false,
                      StoreCacheOpenBackoff.hasGivenUpOnCurrentFile == false else { return }
                let openStart = ContinuousClock.now
                let opened = try? Self.makeCacheContainerWithRetry()
                StoreCacheOpenBackoff.recordOpenOutcome(opened: opened != nil, url: Self.cacheStoreURL)
                StoreLaunchTimer.recordDeferredMaintenance(
                    "cache_open",
                    milliseconds: LaunchDuration.milliseconds(openStart.duration(to: .now)),
                    outcome: opened != nil ? "opened" : "failed"
                )
                guard let opened else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.cacheOpenDeferredUntilAfterLaunch = false
                    if self.preparedCacheContainer == nil { self.preparedCacheContainer = opened }
                }
                cache = opened
            }
            let localStart = ContinuousClock.now
            let local = StoreSplitCacheLocalDataMigration.migrateIfNeeded(
                cache: cache,
                library: library,
                mayAbandonUnresolvedRows: mayAbandonUnresolvedRows
            )
            StoreLaunchTimer.recordDeferredMaintenance(
                "cache_local_migration",
                milliseconds: LaunchDuration.milliseconds(localStart.duration(to: .now)),
                outcome: local ? "complete" : "pending"
            )
            let aiStart = ContinuousClock.now
            let ai = StoreSplitCacheAIContentMigration.migrate(
                cache: cache,
                library: library,
                dropUnmatchedRows: true,
                mayAbandonUnresolvedRows: mayAbandonUnresolvedRows
            )
            StoreLaunchTimer.recordDeferredMaintenance(
                "ai_content_migration",
                milliseconds: LaunchDuration.milliseconds(aiStart.duration(to: .now)),
                outcome: ai ? "complete" : "pending"
            )
            await MainActor.run {
                SupportDiagnosticsRecorder.shared.record(
                    "Deferred cache migrations ended",
                    detail: local && ai ? "completed" : "will retry next launch"
                )
            }
        }
    }

    /// Portable reconciliation and the library backfill wait here so they
    /// never run against a library whose cache-only rows are mid-copy, and
    /// so two AI-content passes never overlap.
    private func awaitDeferredCacheMigrations() async {
        if let deferredCacheMigrationTask {
            await deferredCacheMigrationTask.value
        }
    }

    /// Re-saves this device's own pending reset fence after the local stores
    /// are open. It only does network work when a reset of ours is pending,
    /// and it runs after any pending local cleanup, so its acknowledgement can
    /// never skip that cleanup. Activation retries it again
    /// (`synchronizeRemoteDeleteAllFenceIfNeeded`).
    nonisolated private static func retryPendingResetFenceInBackground() {
        guard DeleteAllDataService.canRetryPendingCloudReset else { return }
        Task.detached(priority: .utility) {
            _ = await DeleteAllDataService.retryPendingFence()
        }
    }

    func prepareContainer() async {
        if preparedContainer != nil || pendingRuntimeContainer != nil {
            if runtimeStoreReadiness == .settling || runtimeStoreReadiness == .failed {
                await prepareSplitStores()
            }
            return
        }
        let task: Task<RuntimeContainerPreparation, Error>
        if let preparationTask {
            task = preparationTask
        } else {
            isInitializing = true
            initializationError = nil
            runtimeStoreReadiness = .settling
            let newTask = Self.takeEagerPreparationTask()
                ?? Self.makeRuntimeContainerPreparationTask()
            preparationTask = newTask
            task = newTask
        }

        do {
            let preparation = try await task.value
            let preparedContainer = preparation.container
            requiresInitialCloudImport = preparation.requiresInitialCloudImport
            if requiresInitialCloudImport, isRuntimeGraphFixture == false {
                LibraryBootstrapMonitor.shared.beginInitialRestore()
            }
            if LibraryBootstrapMonitor.shared.isInitialRestorePending {
                LibraryRestoreTimings.noteLaunch()
                startConnectivityMonitoring()
            }
            bootstrapMode = preparation.bootstrapMode
            if let userState = preparation.userStateContainer { preparedUserStateContainer = userState }
            if let cache = preparation.cacheContainer { preparedCacheContainer = cache }
            cacheOpenDeferredUntilAfterLaunch = preparation.cacheOpenDeferred
            // Launch preparation already decided whether the historical cache
            // was needed and tried it once; don't reopen it per caller.
            didAttemptCacheOpen = true
            if self.preparedContainer == nil, pendingRuntimeContainer == nil {
                if preparation.projectionReady {
                    // Already built on an earlier launch: open straight away.
                    didBuildCompatibilityProjection = true
                    openedExistingProjection = true
                    self.preparedContainer = preparedContainer
                    recordFirstUsableShellIfNeeded()
                } else {
                    // Never show a library that is still being built. This is
                    // the one-time step, on the same screen as the migration.
                    pendingRuntimeContainer = preparedContainer
                    cutoverProgress = StoreCutoverProgress(fraction: 0)
                }
                StoreCloudKitActivityMonitor.shared.refreshStoreIdentifiers()
                self.runtimeStoreReadiness = .settling
                SupportDiagnosticsRecorder.shared.record("Runtime library store opened")
                CrashBreadcrumbs.shared.record("model_container_initialization_completed")
            }
            if preparation.projectionReady {
                // This is also needed when the established library was
                // published before UserState finished opening.
                startDeferredCacheMigrationsIfNeeded()
            }
            // The in-memory graph is empty until it has been rebuilt.
            await prepareSplitStores()
            refreshLibraryBootstrap()
            watchInitialRestoreIfNeeded()
        } catch {
            if preparedContainer != nil {
                // The local library was already mounted. Keep it usable while
                // split-store preparation retries UserState in the background.
                initializationError = nil
                userStateInitializationError = error.localizedDescription
                runtimeStoreReadiness = .settling
                await prepareSplitStores()
                preparationTask = nil
                isInitializing = false
                return
            }
            if initializationError == nil {
                initializationError = error.localizedDescription
                CrashBreadcrumbs.shared.record(
                    "model_container_initialization_failed",
                    details: error.localizedDescription
                )
            }
            runtimeStoreReadiness = .failed
        }

        preparationTask = nil
        isInitializing = false
    }

    /// Mounts an established local library as soon as it is safe to expose,
    /// before optional CloudKit-backed startup work finishes.
    private func publishEstablishedLibraryForLaunch(
        _ container: ModelContainer,
        bootstrapMode: StoreBootstrapMode
    ) {
        guard preparedContainer == nil,
              pendingRuntimeContainer == nil,
              DeleteAllDataService.hasPendingLocalReset == false else { return }
        self.bootstrapMode = bootstrapMode
        preparedContainer = container
        didBuildCompatibilityProjection = true
        openedExistingProjection = true
        runtimeStoreReadiness = .settling
        recordFirstUsableShellIfNeeded()
        SupportDiagnosticsRecorder.shared.record("Runtime library store opened")
        CrashBreadcrumbs.shared.record("runtime_library_published_before_user_state")
    }

    /// Recalculates every listening figure the stored data allows, owned here so it
    /// keeps running after the screen that started it closes. Raw sessions are
    /// pruned after 30 days, so older periods come from their stored summaries.
    func rebuildAllAnalytics() async {
        if let analyticsRebuildTask {
            await analyticsRebuildTask.value
            return
        }
        guard let runtime = preparedContainer else { return }
        let userState = preparedUserStateContainer
        let isLocalLibrary = isFirstLibraryBuildRuntime == false
        let task = Task.detached(priority: .utility) {
            let tracker = PlaySessionTrackerActor(modelContainer: runtime)
            if isLocalLibrary, let userState {
                let recovered = try? StoreSplitMigrationService.recoverListeningHistory(
                    libraryContainer: runtime,
                    userStateContainer: userState,
                    shouldContinue: { Task.isCancelled == false }
                )
                if let recovered, recovered.changedCount > 0 {
                    CrashBreadcrumbs.shared.record(
                        "listening_history_recovered",
                        details: "scanned=\(recovered.scanned),inserted=\(recovered.inserted),updated=\(recovered.updated)"
                    )
                }
            }
            await tracker.rebuildListeningStats()
            await tracker.rebuildYearSummariesFromMonths()
            if isLocalLibrary, let userState {
                _ = try? StoreSplitMigrationService.repairInflatedBaseline(
                    libraryContainer: runtime,
                    userStateContainer: userState,
                    includingOtherDevices: true
                )
            }
        }
        analyticsRebuildTask = task
        await task.value
        if task.isCancelled {
            // Rebuilding is idempotent: the next foreground pass starts by
            // replacing the derived rows again, so a checkpointed partial pass
            // can safely resume without changing authoritative listening data.
            analyticsRebuildPending = true
        } else {
            analyticsRebuildPending = false
        }
        analyticsRebuildTask = nil
    }

    /// Adds the remaining episodes and saved transcripts while the app is in use.
    /// Backgrounding stops it; the next launch or activation continues.
    func runLibraryBackfillIfNeeded() async {
        // The AI-content copy must never run twice at once.
        await awaitDeferredCacheMigrations()
        guard DeleteAllDataService.hasEverReset == false,
              StoreRuntimeProjection.isLibraryBackfillPending,
              libraryFillTask == nil,
              runtimeStoreReadiness == .ready,
              heavyStoreWorkMayRunInCurrentAppState,
              let runtime = preparedContainer,
              let userState = preparedUserStateContainer else { return }
        // The feed fill needs only the library and UserState. Transcripts and
        // local analytics are copied from the historical cache only when this
        // device still has one open; without it there is nothing to copy.
        let cache = preparedCacheContainer
        // A cache file that exists but did not open this launch may still hold
        // local transcripts; keep the backfill pending so a later launch copies
        // them. A file given up on after repeated open failures
        // (`StoreCacheOpenBackoff`) no longer holds the fill open forever: its
        // rows stay in the file, and the AI-content and cache-local migrations
        // stay pending, so a changed, readable file is still migrated.
        let cacheSourceUnavailable = cache == nil && Self.cacheStoreFileExists
            && StoreCacheOpenBackoff.hasGivenUpOnCurrentFile == false
        StoreRuntimeProjection.fillUserStateContainer = userState
        let fillStartedAt = ContinuousClock.now
        let concurrency = isRunningBackgroundProcessingTask
            ? 1
            : SubscriptionHydrationScheduler.foregroundConcurrency()
        let task = Task.detached(priority: .utility) { () -> Bool in
            guard await StoreRuntimeProjection.fillFromFeeds(
                runtime: runtime,
                maxConcurrent: concurrency,
                feedFinished: { feed, priority, succeeded in
                    await self.libraryFillFinished(
                        feed: feed, priority: priority, succeeded: succeeded, startedAt: fillStartedAt
                    )
                }
            ) else { return false }
            guard cacheSourceUnavailable == false else { return false }
            var finished = true
            if let cache {
                finished = await StoreSplitCompatibilityProjectionService.backfillTranscripts(
                    cacheContainer: cache,
                    runtimeContainer: runtime,
                    resumeAfter: StoreRuntimeProjection.libraryBackfillCursor,
                    shouldContinue: { Task.isCancelled == false },
                    checkpoint: { StoreRuntimeProjection.libraryBackfillCursor = $0 }
                )
                if finished {
                    StoreSplitCompatibilityProjectionService.rebuildLocalAnalytics(
                        cacheContainer: cache,
                        runtimeContainer: runtime
                    )
                }
            }
            if finished {
                await PlaySessionTrackerActor(modelContainer: runtime).rebuildListeningStats()
            }
            return finished
        }
        libraryFillTask = task
        let finished = await task.value
        libraryFillTask = nil
        refreshLibraryBootstrap()
        if finished {
            StoreRuntimeProjection.isLibraryBackfillPending = false
            StoreRuntimeProjection.libraryBackfillCursor = nil
            if let cache {
                _ = await Task.detached(priority: .utility) {
                    StoreSplitCacheAIContentMigration.migrate(
                        cache: cache,
                        library: runtime,
                        dropUnmatchedRows: true
                    )
                }.value
            }
            SupportDiagnosticsRecorder.shared.record("Library fill finished")
            _ = await performSplitStoreReconcile(
                force: true,
                refreshMissingFeeds: false,
                reason: "library_backfill"
            )
        }
    }

    /// Copies portable state while the app is in use, with checkpoints in
    /// `StoreSplitMigrationScratch`. A pending old-cache copy replays idempotently once.
    func runDeferredMigrationIfNeeded() async {
        guard isLegacyUserStateCopyPending,
              deferredMigrationTask == nil,
              runtimeStoreReadiness == .ready,
              heavyStoreWorkMayRunInCurrentAppState,
              let library = preparedContainer,
              let userState = preparedUserStateContainer else { return }
        isDeferredMigrationRunning = true
        let task = Task.detached(priority: .utility) { () -> StoreCutoverOutcome in
            guard await DeleteAllDataService.awaitPortableStatePublicationAllowed(),
                  Task.isCancelled == false,
                  DeleteAllDataService.hasEverReset == false else { return .interrupted }
            // Hide local duplicates before the copy without unsubscribing the
            // surviving podcast. The task is registered before either step.
            await StoreSplitUserStateImporter.hideDuplicateLibraryPodcasts(
                legacyContainer: library,
                userStateContainer: userState
            )
            return await StoreCutoverCoordinator.runDeferred(
                legacyContainer: library,
                userStateContainer: userState
            )
        }
        deferredMigrationTask = task
        let outcome = await task.value
        deferredMigrationTask = nil
        isDeferredMigrationRunning = false
        SupportDiagnosticsRecorder.shared.record(
            "Deferred library migration ended",
            detail: outcome.diagnosticSummary
        )
        if case .committed = outcome {
            // Only now is UserState complete enough to import back.
            _ = await performSplitStoreReconcile(
                force: true,
                refreshMissingFeeds: false,
                reason: "local_library_migration"
            )
            resumePendingPlaylistProjection()
        }
    }

    func prepareSplitStores() async {
        guard preparedContainer != nil || pendingRuntimeContainer != nil else {
            migrationReadiness = .unavailable
            migrationBlocker = "Runtime library store is not ready"
            return
        }
        if runtimeStoreReadiness == .failed {
            runtimeStoreReadiness = .settling
            initializationError = nil
            userStateInitializationError = nil
            cacheInitializationError = nil
        }
#if DEBUG
        guard developmentResetRequiresRelaunch == false else {
            recordMigrationBlocker("Development reset requires a relaunch")
            return
        }
#endif
        guard StoreDevelopmentConfiguration.splitStoresEnabled else {
            migrationReadiness = .blocked
            migrationBlocker = "Split-store work is disabled by the active configuration"
            CrashBreadcrumbs.shared.record(
                "store_split_container_initialization_skipped",
                details: "development_mode=legacy_only"
            )
            runtimeStoreReadiness = .ready
            return
        }
        if runtimeStoreReadiness != .ready {
            migrationReadiness = .preparing
            migrationBlocker = nil
        }
        guard preparedUserStateContainer == nil
                || (preparedCacheContainer == nil && cacheStoreIsStillNeeded) else {
            recordOpenedSplitStoreEvidenceIfNeeded()
            await finishRuntimeGraphPreparation(await buildRuntimeGraphIfNeeded())
            return
        }

        let task: Task<SplitStoreContainers, Never>
        if let splitStorePreparationTask {
            task = splitStorePreparationTask
        } else {
            isPreparingSplitStores = true
            userStateInitializationError = nil
            cacheInitializationError = nil
            CrashBreadcrumbs.shared.record("store_split_container_initialization_started")

            let needsUserStateContainer = preparedUserStateContainer == nil
            let needsCacheContainer = preparedCacheContainer == nil && cacheStoreIsStillNeeded
            if needsCacheContainer { didAttemptCacheOpen = true }
            let newTask = Task.detached(priority: .utility) {
                SplitStoreContainers(
                    userState: needsUserStateContainer
                        ? Result { try Self.makeUserStateContainerWithRetry() }
                        : nil,
                    cache: needsCacheContainer
                        ? Result { try Self.makeCacheContainerWithRetry() }
                        : nil
                )
            }
            splitStorePreparationTask = newTask
            task = newTask
        }

        let result = await task.value
        if let userState = result.userState {
            apply(
                userState,
                to: \.preparedUserStateContainer,
                error: \.userStateInitializationError,
                storeName: "user_state"
            )
            StoreCloudKitActivityMonitor.shared.refreshStoreIdentifiers()
            SupportDiagnosticsRecorder.shared.record(
                "User State store preparation",
                detail: preparedUserStateContainer == nil ? "open failed" : "opened"
            )
        }
        if let cache = result.cache {
            apply(
                cache,
                to: \.preparedCacheContainer,
                error: \.cacheInitializationError,
                storeName: "cache"
            )
            SupportDiagnosticsRecorder.shared.record(
                "Podcast cache store preparation",
                detail: preparedCacheContainer == nil ? "open failed" : "opened"
            )
        }

        splitStorePreparationTask = nil
        isPreparingSplitStores = false

        if isFirstLibraryBuildRuntime {
            // The first build needs UserState only; a historical cache is an
            // optional seed and its absence must not block a usable library.
            guard preparedUserStateContainer != nil else {
                markRuntimeStoreInitializationFailed(
                    "Persistent storage is unavailable. Please try again."
                )
                return
            }
            recordOpenedSplitStoreEvidenceIfNeeded()
        }
        await finishRuntimeGraphPreparation(await buildRuntimeGraphIfNeeded())

        CrashBreadcrumbs.shared.record(
            "store_split_container_initialization_completed",
            details: "user_state=\(preparedUserStateContainer != nil),cache=\(preparedCacheContainer != nil)"
        )
    }

    /// Whether `prepareSplitStores` should (re)try opening PodcastCache.sqlite.
    /// It is a historical migration input: launch preparation already made one
    /// attempt when it was needed, a missing file is never created here, and a
    /// file that failed to open is retried on the next launch rather than on
    /// every caller of `prepareSplitStores`.
    private var cacheStoreIsStillNeeded: Bool {
        guard didAttemptCacheOpen == false, Self.cacheStoreFileExists,
              StoreCacheOpenBackoff.hasGivenUpOnCurrentFile == false else { return false }
        if isFirstLibraryBuildRuntime { return true }
        if Self.deviceUsedInMemoryProjection,
           UserDefaults.standard.integer(forKey: Self.cacheRecoveryVersionKey)
            < Self.cacheRecoveryVersion {
            return true
        }
        return StoreSplitCacheLocalDataMigration.isComplete == false
            || StoreSplitCacheAIContentMigration.isComplete == false
            || StoreRuntimeProjection.isLibraryBackfillPending
    }

    private func recordOpenedSplitStoreEvidenceIfNeeded() {
        guard isFirstLibraryBuildRuntime, isRuntimeGraphFixture == false else { return }
        if bootstrapMode == .freshSplitInstall {
            // Write only after both durable split stores opened. A process
            // interrupted before then must repeat fresh-install validation.
            UserDefaults.standard.set(
                true,
                forKey: StoreBootstrapEvidence.freshSplitInstallReadyKey
            )
        }
        var expected = UserDefaults.standard.stringArray(forKey: StoreLineage.key) ?? []
        // PodcastCache is recorded only when it actually opened. Lineage never
        // requires it (`StoreLineage.requiredStores`), so its later absence is
        // not a lost library.
        var opened = ["UserState.sqlite"]
        if preparedCacheContainer != nil { opened.append("PodcastCache.sqlite") }
        for name in opened where !expected.contains(name) {
            expected.append(name)
        }
        if StoreLibraryOrigin.current(libraryFileExists: true) == .built,
           !expected.contains("SharedDatabase.sqlite") {
            expected.append("SharedDatabase.sqlite")
        }
        UserDefaults.standard.set(expected, forKey: StoreLineage.key)
    }

    private func markRuntimeStoreReady() {
        guard runtimeStoreReadiness != .ready else { return }
        if let pendingRuntimeContainer {
            // Reached only after `.ready`: the first build finished, with or
            // without a historical cache seed.
            if isFirstLibraryBuildRuntime {
                StoreRuntimeProjection.markReady()
            }
            preparedContainer = pendingRuntimeContainer
            self.pendingRuntimeContainer = nil
            cutoverProgress = nil
            recordFirstUsableShellIfNeeded()
        }
        if openedExistingProjection {
            // Pick up what arrived while the app wasn't running.
            openedExistingProjection = false
            Self.requestBackgroundUserStateImport(newGeneration: false)
        }
        runtimeStoreReadiness = .ready
        migrationReadiness = .complete
        migrationBlocker = nil
        if isRuntimeGraphFixture == false { StoreLaunchTimer.recordMilestone("store_ready") }
        SupportDiagnosticsRecorder.shared.record("Runtime store ready")
        NotificationCenter.default.post(name: .splitRuntimeDidHydrate, object: nil)
        CrashBreadcrumbs.shared.record("runtime_store_ready")
        refreshLibraryBootstrap()
        if pendingSplitRuntimePlaylistReconciliation {
            pendingSplitRuntimePlaylistReconciliation = false
            Task { [weak self] in
                await self?.reconcileSplitRuntimePlaylists()
            }
        }
        // This bounded repair is detached from launch readiness and yields to
        // playback, CloudKit export, cancellation, and resource pressure.
        guard isRuntimeGraphFixture == false else { return }
        Task { [weak self] in await self?.retryPortableWritesIfSafe() }
    }

    private func markRuntimeStoreInitializationFailed(_ message: String) {
        initializationError = message
        runtimeStoreReadiness = .failed
        migrationReadiness = .blocked
        migrationBlocker = message
        CrashBreadcrumbs.shared.record("runtime_store_initialization_failed")
    }

    private func finishRuntimeGraphPreparation(
        _ result: RuntimeGraphPreparationResult
    ) async {
        switch result {
        case .ready:
            // Only a first build copies cache rows before the library counts
            // as ready. An established library already shows its data; its
            // migrations run in `startDeferredCacheMigrationsIfNeeded`, and
            // awaiting a second pass here kept the "Opening your library…"
            // banner up for a whole-library scan while both copies overlapped.
            if isFirstLibraryBuildRuntime,
               let library = preparedContainer, let cache = preparedCacheContainer {
                _ = await Task.detached(priority: .utility) {
                    StoreSplitCacheLocalDataMigration.migrateIfNeeded(
                        cache: cache,
                        library: library
                    )
                }.value
                _ = await Task.detached(priority: .utility) {
                    StoreSplitCacheAIContentMigration.migrate(
                        cache: cache,
                        library: library,
                        // `.ready` means the authoritative library graph is
                        // complete for this build. Cache-only AI rows without
                        // a matching episode are stale staging data; retaining
                        // them must not hold a safe promotion open forever.
                        dropUnmatchedRows: true
                    )
                }.value
            }
            if isFirstLibraryBuildRuntime {
                StoreRuntimeProjection.markReady()
            }
            markRuntimeStoreReady()
        case .failed:
            markRuntimeStoreInitializationFailed(
                "Stored library data could not be restored. Please try again."
            )
        case .interrupted:
            // A background transition cancels the owned worker. Leave readiness
            // settling so foreground entry can resume it without showing the
            // initialization failure UI for a recoverable pause.
            guard Task.isCancelled == false, heavyStoreWorkMayRunInCurrentAppState else {
                return
            }
            await prepareSplitStores()
        }
    }

    private func retryPortableWritesIfSafe() async {
        guard DeleteAllDataService.hasPendingLocalReset == false else { return }
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed() else { return }
        await drainPortableWritesIfSafe()
        await rebuildUnqueuedPlaybackWritesIfNeeded()
    }

    /// Once the queue has room again, restores from the library what it had no room
    /// for. Entries still queued are newer writes that merge by date either way.
    /// Devices without a legacy library have no complete source, so they stay flagged.
    private func rebuildUnqueuedPlaybackWritesIfNeeded() async {
        let monitor = PortableWriteFailureMonitor.shared
        guard monitor.canRebuildFromLibrary,
              playbackWriteRebuildTask == nil,
              bootstrapMode == .legacyUpgrade,
              let since = StoreCutoverState.localLibraryStartedAt,
              runtimeStoreReadiness == .ready,
              isFirstLibraryBuildRuntime == false,
              heavyStoreWorkMayRunInCurrentAppState,
              StoreSplitPlaybackGate.shared.isActive == false,
              let library = preparedContainer,
              let userState = preparedUserStateContainer,
              let queued = try? await StoreSplitPortableWriteOutbox.shared.queueCount(),
              queued < Self.maximumQueueForPlaybackWriteRebuild,
              let permit = acquireMaintenancePermit(operation: "portable_write_rebuild") else { return }
        defer { permit.release() }
        let task = Task.detached(priority: .utility) { () -> Bool in
            let finished = try? StoreSplitMigrationService.rebuildUnqueuedPlaybackWrites(
                libraryContainer: library,
                userStateContainer: userState,
                since: since,
                shouldContinue: {
                    Task.isCancelled == false
                        && permit.yieldReason(
                            playbackActive: StoreSplitPlaybackGate.shared.isActive,
                            cloudKitExportActive: false
                        ) == nil
                }
            )
            return finished == true
        }
        playbackWriteRebuildTask = task
        let finished = await task.value
        playbackWriteRebuildTask = nil
        SupportDiagnosticsRecorder.shared.record(
            "Playback data rebuild ended",
            detail: finished ? "completed" : "will retry"
        )
        if finished { monitor.recordRebuildFromLibrary() }
    }

    private func drainPortableWritesIfSafe() async {
        // Never export queued state while a launch reset-fence check is still
        // unresolved or a known reset is pending (#518).
        guard DeleteAllDataService.mayPublishPortableState(
            hasPendingLocalReset: DeleteAllDataService.hasPendingLocalReset,
            launchFenceUnresolved: DeleteAllDataService.isLaunchFenceCheckUnresolved
        ) else { return }
        guard StoreDevelopmentConfiguration.splitStoresEnabled,
              StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false,
              let userStateContainer = preparedUserStateContainer,
              StoreSplitPlaybackGate.shared.isActive == false else { return }
#if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return }
#endif
        let monitor = PortableWriteFailureMonitor.shared
        let fallbackWrites = monitor.pendingOperations()
        let due = StoreSplitPortableWriteOutbox.earliestDueOnDisk()
        guard !fallbackWrites.isEmpty || (due.map { $0 <= .now } ?? false),
              let permit = acquireMaintenancePermit(operation: "portable_write_retry_foreground") else { return }
        defer { permit.release() }

        do {
            // Drain first. A full queue can't accept the fallback writes, so moving
            // them first would fail and leave the queue stuck full for good.
            for _ in 0..<Self.maximumForegroundDrainPasses {
                let before = try await StoreSplitPortableWriteOutbox.shared.queueDiagnostics()
                monitor.recordDrainAttempt(queueCount: before.count, oldestAge: before.oldestAge)
                let result = try await StoreSplitPortableWriteOutbox.shared.drain(
                    userStateContainer: userStateContainer,
                    legacyContainer: preparedContainer,
                    limit: 8,
                    // Each drained write starts an export, so yielding to exports
                    // here would stop the queue after every batch.
                    shouldContinue: {
                        Task.isCancelled == false
                            && permit.yieldReason(
                                playbackActive: StoreSplitPlaybackGate.shared.isActive,
                                cloudKitExportActive: false
                            ) == nil
                    }
                )
                if result.failed > 0 {
                    monitor.recordDrainFailures(
                        operationKinds: result.failureOperationKinds,
                        categories: result.failureCategories
                    )
                }
                let after = try await StoreSplitPortableWriteOutbox.shared.queueDiagnostics()
                monitor.recordDrainSuccess(
                    succeeded: result.succeeded, failed: result.failed,
                    hasPending: result.hasPending, queueCount: after.count
                )
                #if canImport(UIKit)
                if result.hasPending { AppDelegate.scheduleStoreSplitBackgroundProcessingIfNeeded() }
                #endif
                // Room just opened up, so move in what was waiting for it.
                var moved = 0
                for item in monitor.pendingOperations().prefix(max(1, result.succeeded)) {
                    do {
                        try await StoreSplitPortableWriteOutbox.shared.enqueue(item.operation)
                        monitor.acknowledgeFallbackOperation(item.id)
                        moved += 1
                    } catch {
                        break
                    }
                }
                // Nothing attempted means the rest is waiting for its retry time.
                guard result.attempted > 0 || moved > 0, Task.isCancelled == false else { break }
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            monitor.recordDrainFailure(error)
        }
    }

    /// Application queries wait here instead of racing CloudKit metadata setup
    /// immediately after the runtime container object is returned.
    func waitUntilApplicationQueriesReady() async -> Bool {
        while runtimeStoreReadiness != .ready && runtimeStoreReadiness != .failed {
            guard Task.isCancelled == false else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return runtimeStoreReadiness == .ready
    }

    /// Opens the runtime graph for callers that can arrive without the normal
    /// SwiftUI launch sequence, such as App Intents and notification actions.
    /// Those callers must not assume that `RaulApp` has already prepared the
    /// container or that the split stores have finished settling.
    func prepareContainerForExternalEntryPoint() async -> ModelContainer? {
        await prepareContainer()
        guard let container = preparedContainer else { return nil }

        if runtimeStoreReadiness != .ready {
            await prepareSplitStores()
        }

        guard runtimeStoreReadiness == .ready else { return nil }
        return container
    }

    /// Brings the runtime library graph up to date once the split stores are
    /// open. On disk that means a bounded, additive recovery of anything the
    /// cache holds but the durable store does not; in the experimental
    /// projection mode it means rebuilding the whole in-memory graph.
    private func buildRuntimeGraphIfNeeded() async -> RuntimeGraphPreparationResult {
        if isFirstLibraryBuildRuntime {
            return await buildCompatibilityProjectionIfNeeded()
        } else {
            // The durable library is already the queryable runtime source.
            // Cache recovery is an additive optimization and runs after opening.
            Task(priority: .utility) { [weak self] in
                await self?.recoverCacheOnlyLibraryDataIfNeeded()
            }
            return .ready
        }
    }

    /// A device that ran an earlier build in cache-projection mode wrote feed
    /// refreshes to `PodcastCache.sqlite` while its runtime graph lived in
    /// memory. Those podcasts and episodes are missing from the durable store,
    /// so copy back anything the on-disk graph does not already have.
    ///
    /// Only runs where it is needed. On a device that never ran the projection
    /// build the cache is a mirror of the durable store, so the pass could only
    /// ever insert rows the durable store deliberately no longer has — deleting
    /// a podcast or an episode leaves its cache rows behind. Feed data is
    /// rebuildable from RSS anyway, so skipping is cheap and resurrecting is not.
    @discardableResult
    private func recoverCacheOnlyLibraryDataIfNeeded(
        force: Bool = false
    ) async -> StoreSplitCompatibilityProjectionResult {
        let empty = StoreSplitCompatibilityProjectionResult()
        // Recovery walks the cache and can write a large legacy graph. It is
        // optional at launch and must never hitchhike on a BGProcessing grant
        // intended for bounded migration slices or feed updates.
        if force == false {
            guard isRunningBackgroundProcessingTask == false else { return empty }
#if canImport(UIKit)
            guard UIApplication.shared.applicationState != .background else { return empty }
#endif
        }
        let defaults = UserDefaults.standard
        guard force || Self.deviceUsedInMemoryProjection,
              force || defaults.integer(forKey: Self.cacheRecoveryVersionKey)
                < Self.cacheRecoveryVersion,
              let runtimeContainer = preparedContainer,
              let cacheContainer = preparedCacheContainer,
              let userStateContainer = preparedUserStateContainer else {
            return empty
        }

        // Only feeds the user still actively subscribes to may be restored. An
        // unsubscribe or a deleted podcast writes a `SubscriptionSync` tombstone,
        // which is what keeps this pass from bringing them back.
        let recoverableFeedKeys = activeSubscriptionFeedKeys(userStateContainer)
        guard recoverableFeedKeys.isEmpty == false else {
            defaults.set(Self.cacheRecoveryVersion, forKey: Self.cacheRecoveryVersionKey)
            return empty
        }

        CrashBreadcrumbs.shared.record(
            "store_split_cache_recovery_started",
            details: "feeds=\(recoverableFeedKeys.count),forced=\(force)"
        )
        let result = await Task.detached(priority: .utility) {
            StoreSplitCompatibilityProjectionService.recoverMissingLibraryData(
                cacheContainer: cacheContainer,
                runtimeContainer: runtimeContainer,
                recoverableFeedKeys: recoverableFeedKeys
            )
        }.value

        if result.failed == 0 {
            defaults.set(Self.cacheRecoveryVersion, forKey: Self.cacheRecoveryVersionKey)
        }
        CrashBreadcrumbs.shared.record(
            "store_split_cache_recovery_completed",
            details: "podcasts=\(result.podcasts),episodes=\(result.episodes),failed=\(result.failed)"
        )

        // Anything recovered here has no user state attached yet, and a device
        // returning from projection mode may also be missing playlist rows.
        // One reconcile right after recovery restores both.
        if result.podcasts > 0 || result.episodes > 0 {
            _ = await performSplitStoreReconcile(
                authoritativePlaylists: false,
                force: true,
                refreshMissingFeeds: false,
                reason: "cache_recovery"
            )
        }
        return result
    }

    /// Normalized feed keys whose newest `SubscriptionSync` record is an active
    /// subscription. Tombstoned and unsubscribed feeds are excluded.
    private func activeSubscriptionFeedKeys(
        _ userStateContainer: ModelContainer
    ) -> Set<String> {
        let context = ModelContext(userStateContainer)
        let records = ((try? context.fetch(
            FetchDescriptor<SubscriptionSync>(
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
            )
        )) ?? [])
        var newestByFeed: [String: Bool] = [:]
        for record in records {
            let key = URL(string: record.feedURL)
                .map(PodcastFeedIdentity.normalizedFeedURLString)
                ?? record.feedURL
            guard newestByFeed[key] == nil else { continue }
            newestByFeed[key] = record.isSubscribed && record.unsubscribedAt == nil
        }
        return Set(newestByFeed.filter { $0.value }.keys)
    }

    /// Background work left on this device: undelivered portable writes, their
    /// repair journal, or a CloudKit import that has not reached the runtime.
    nonisolated static var hasPendingStoreSplitBackgroundWork: Bool {
        hasPendingBackgroundUserStateImport
            || StoreSplitPortableWriteOutbox.earliestDueOnDisk() != nil
            || PortableWriteFailureMonitor.hasPendingRepairOnDisk
    }

    /// A retry-only background request should not repeatedly launch before the
    /// oldest postponed item is due. Unknown or inaccessible markers remain
    /// immediately eligible so the background pass can report the failure.
    nonisolated static var nextStoreSplitBackgroundOpportunity: Date {
        guard hasPendingBackgroundUserStateImport == false else { return .now }
        var dates: [Date] = []
        if let outbox = StoreSplitPortableWriteOutbox.earliestDueOnDisk() { dates.append(outbox) }
        return max(.now, dates.min() ?? .now)
    }

    /// Persists cloud-import work and arms the metered maintenance executor.
    /// Callers may run during launch or a foreground CloudKit callback, but
    /// they must not start the whole-library projection themselves.
    nonisolated static func requestBackgroundUserStateImport(newGeneration: Bool = true) {
        StoreSplitPendingImportLedger.request(
            in: UserDefaults(suiteName: appGroupID) ?? .standard,
            newGeneration: newGeneration
        )
#if canImport(UIKit)
        Task { @MainActor in
            shared.updateSplitStoreCoordinatorState(
                currentJob: nil,
                pendingReason: "UserState reconcile scheduled for background processing"
            )
            AppDelegate.scheduleStoreSplitBackgroundProcessingIfNeeded()
        }
#endif
    }

    private nonisolated static var hasPendingBackgroundUserStateImport: Bool {
        StoreSplitPendingImportLedger.snapshot(
            in: UserDefaults(suiteName: appGroupID) ?? .standard
        ).pending
    }

    nonisolated static func clearPendingBackgroundUserStateImport(
        generation: String?
    ) {
        StoreSplitPendingImportLedger.acknowledge(
            generation, in: UserDefaults(suiteName: appGroupID) ?? .standard
        )
    }

    /// Whether this install has ever rendered from the in-memory cache
    /// projection. Set by the projection itself, so a device that only ever used
    /// the durable store never runs the recovery pass.
    nonisolated static var deviceUsedInMemoryProjection: Bool {
        UserDefaults.standard.bool(forKey: usedInMemoryProjectionKey)
    }

    /// Cache writes are allowed only while an older split-install recovery is
    /// still being reconciled. The durable SharedDatabase is authoritative for
    /// normal installs; opening or mutating PodcastCache during an ordinary
    /// delete would keep the historical store on the runtime dependency path.
    var shouldWriteHistoricalCacheForMigration: Bool {
        guard StoreDevelopmentConfiguration.splitStoresEnabled,
              Self.cacheStoreFileExists else { return false }
        if Self.deviceUsedInMemoryProjection,
           UserDefaults.standard.integer(forKey: Self.cacheRecoveryVersionKey)
                < Self.cacheRecoveryVersion {
            return true
        }
        return StoreSplitCacheLocalDataMigration.isComplete == false
            || StoreSplitCacheAIContentMigration.isComplete == false
    }

    private func buildCompatibilityProjectionIfNeeded() async -> RuntimeGraphPreparationResult {
        guard isFirstLibraryBuildRuntime else { return .ready }
        if didBuildCompatibilityProjection { return .ready }
        if let compatibilityProjectionTask {
            return await compatibilityProjectionTask.value
        }
        guard let runtimeContainer = preparedContainer ?? pendingRuntimeContainer,
              let userStateContainer = preparedUserStateContainer else {
            return .failed
        }
        // Optional seed: an older split-only install's cache holds its feed
        // data; a fresh install has none and builds from UserState and RSS.
        let cacheContainer = preparedCacheContainer

        SupportDiagnosticsRecorder.shared.record("Runtime compatibility hydration started")
        CrashBreadcrumbs.shared.record("runtime_compatibility_hydration_started")
        // This task is manager-owned rather than a child of the launch view's
        // task, so dismissing/rebuilding that view cannot cancel local restore.
        let task = Task { [weak self] in
            guard let self else { return RuntimeGraphPreparationResult.interrupted }
            let result = await self.performCompatibilityProjection(
                runtimeContainer: runtimeContainer,
                userStateContainer: userStateContainer,
                cacheContainer: cacheContainer
            )
            switch result {
            case .ready:
                SupportDiagnosticsRecorder.shared.record("Runtime compatibility hydration finished")
                CrashBreadcrumbs.shared.record("runtime_compatibility_hydration_finished")
            case .interrupted:
                SupportDiagnosticsRecorder.shared.record("Runtime compatibility hydration interrupted")
                CrashBreadcrumbs.shared.record("runtime_compatibility_hydration_interrupted")
            case .failed:
                SupportDiagnosticsRecorder.shared.record("Runtime compatibility hydration failed")
                CrashBreadcrumbs.shared.record("runtime_compatibility_hydration_failed")
            }
            self.compatibilityProjectionTask = nil
            return result
        }
        compatibilityProjectionTask = task
        return await task.value
    }

    fileprivate func setRuntimeBuildProgress(_ fraction: Double, detail: String) {
        guard pendingRuntimeContainer != nil else { return }
        cutoverProgress = StoreCutoverProgress(fraction: fraction, detail: detail)
    }

    private func performCompatibilityProjection(
        runtimeContainer: ModelContainer,
        userStateContainer: ModelContainer,
        cacheContainer: ModelContainer?
    ) async -> RuntimeGraphPreparationResult {
        // Record that this install has rendered from the in-memory projection, so
        // a later durable-store launch knows the cache may hold feed data the
        // durable store never saw.
        if isRuntimeGraphFixture == false,
           cacheContainer != nil,
           StoreLibraryOrigin.current(libraryFileExists: true) == nil {
            UserDefaults.standard.set(true, forKey: Self.usedInMemoryProjectionKey)
        }

        guard Task.isCancelled == false else { return .interrupted }
        let hydrationStartedAt = Date()
        let isFixture = isRuntimeGraphFixture
        let priority = isFixture || cacheContainer == nil
            ? []
            : StoreSplitCompatibilityProjectionService.priorityEpisodeKeys(
                userState: userStateContainer,
                cache: cacheContainer!
            )
        let resumeAfter = isFixture ? nil : StoreRuntimeProjection.cursor
        let showsProgress = pendingRuntimeContainer != nil
        let cancellation = StoreRuntimeBuildCancellation()
        if isFixture == false {
            StoreRuntimeProjection.isLibraryBackfillPending = true
            StoreRuntimeProjection.libraryBackfillCursor = nil
        }
        let worker = Task.detached(priority: .userInitiated) { () -> StoreSplitCompatibilityProjectionResult in
            // Without a cache there are no cached rows to copy; the feed fill
            // (`runLibraryBackfillIfNeeded`) fetches every subscription instead.
            guard let cacheContainer else { return StoreSplitCompatibilityProjectionResult() }
            return StoreSplitCompatibilityProjectionService.rebuild(
                cacheContainer: cacheContainer,
                runtimeContainer: runtimeContainer,
                resumeAfter: resumeAfter,
                // Transcripts can be most of a library's rows. They fill in after
                // the app opens; only tests build them inline.
                includesTranscripts: isFixture,
                priorityEpisodes: isFixture ? nil : priority,
                shouldContinue: { cancellation.isCancelled == false },
                checkpoint: { feed in
                    if isFixture == false { StoreRuntimeProjection.cursor = feed }
                },
                progress: { done, total in
                    guard showsProgress else { return }
                    let detail = String(
                        localized: "\(done.formatted()) of \(total.formatted()) episodes"
                    )
                    let fraction = 0.9 * Double(done) / Double(max(1, total))
                    Task { @MainActor in
                        ModelContainerManager.shared.setRuntimeBuildProgress(fraction, detail: detail)
                    }
                }
            )
        }
        let projection = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            cancellation.cancel()
        }
        lastHydrationSummary = "rebuild \(Int(Date().timeIntervalSince(hydrationStartedAt))) s, podcasts=\(projection.podcasts), episodes=\(projection.episodes), chapters=\(projection.chapters), transcriptLines=\(projection.transcriptLines), sessions=\(projection.playSessions), failed=\(projection.failed), footprint=\(MemoryFootprint.current() / (1024 * 1024)) MB"
        CrashBreadcrumbs.shared.record(
            "store_split_compatibility_projection_completed",
            details: "podcasts=\(projection.podcasts),episodes=\(projection.episodes),failed=\(projection.failed)"
        )
        guard Task.isCancelled == false, projection.interrupted == false else { return .interrupted }
        guard projection.failed == 0 else { return .failed }
        if showsProgress {
            setRuntimeBuildProgress(0.92, detail: String(localized: "Restoring your playback progress and playlists"))
        }

        let result = await StoreSplitUserStateImporter.apply(
            legacyContainer: runtimeContainer,
            userStateContainer: userStateContainer,
            cacheContainer: cacheContainer,
            authoritativePlaylists: false,
            projectListeningHistoryToLegacy: true,
            episodeStateProjectionRecencyCutoff: StoreDevelopmentConfiguration
                .episodeStateProjectionRecencyCutoff,
            isInitialRuntimeHydration: true
        )
        guard Task.isCancelled == false else { return .interrupted }
        guard result.failed == 0, result.interruptedByPlayback == false else {
            return result.interruptedByPlayback ? .interrupted : .failed
        }

        if showsProgress {
            setRuntimeBuildProgress(0.97, detail: String(localized: "Updating your statistics"))
        }
        await PlaySessionTrackerActor(
            modelContainer: runtimeContainer
        ).rebuildListeningStats()
        guard Task.isCancelled == false else { return .interrupted }
        didBuildCompatibilityProjection = true
        return .ready
    }

    /// Reads only compact UserState rows and returns the feeds whose episodes
    /// must be present before the first playlist frame is projected. Playlist
    /// and Up Next feeds come from canonical effective membership (#542), so a
    /// winning tombstone suppresses older records and legacy queue records are
    /// never read.
    func priorityRecoveryFeedURLs(
        _ userStateContainer: ModelContainer,
        after cursor: String?,
        limit: Int
    ) -> (feeds: [URL], lastKey: String?, reachedEnd: Bool) {
        let context = ModelContext(userStateContainer)
        var bookmarkDescriptor = FetchDescriptor<BookmarkSync>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        bookmarkDescriptor.fetchLimit = 500
        var recentPlaybackDescriptor = FetchDescriptor<EpisodeStateSync>(
            sortBy: [SortDescriptor(\.lastPlayedAt, order: .reverse)]
        )
        recentPlaybackDescriptor.fetchLimit = 500

        let memberships = (try? CanonicalPlaylistMembership.read(in: context, limit: 1_500)) ?? [:]
        let membershipFeeds = memberships.values.joined().map(\.feedURL)
        let bookmarkFeeds = ((try? context.fetch(bookmarkDescriptor)) ?? [])
            .filter { $0.isDeleted == false && $0.deletedAt == nil }
            .map(\.feedURL)
        let recentPlaybackFeeds = ((try? context.fetch(recentPlaybackDescriptor)) ?? []).map(\.feedURL)

        var seenFeedKeys = Set<String>()
        var result: [URL] = []
        for feedURL in membershipFeeds + bookmarkFeeds + recentPlaybackFeeds {
            guard let feed = URL(string: feedURL) else { continue }
            let key = PodcastFeedIdentity.normalizedFeedURLString(feed)
            guard seenFeedKeys.insert(key).inserted else { continue }
            result.append(feed)
        }
        let ordered = result.sorted {
            PodcastFeedIdentity.normalizedFeedURLString($0)
                < PodcastFeedIdentity.normalizedFeedURLString($1)
        }
        let pending = ordered.filter {
            guard let cursor else { return true }
            return PodcastFeedIdentity.normalizedFeedURLString($0) > cursor
        }
        let selected = Array(pending.prefix(max(0, limit)))
        let lastKey = selected.last.map(PodcastFeedIdentity.normalizedFeedURLString)
        return (selected, lastKey, pending.count <= selected.count)
    }

    func runLaunchStoreMaintenance() async {
        guard heavyStoreWorkMayRunInCurrentAppState else {
            AppDiagnostics.log("database_work operation=launch_store_maintenance source=launch app_state=background_without_grant skipped=true")
            return
        }
#if DEBUG
        // The unsigned simulator XCTest host has no usable CloudKit container.
        // Test cases create their own in-memory stores and must not start the
        // app's delayed iCloud maintenance in parallel with those stores.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            return
        }
        guard developmentResetRequiresRelaunch == false else {
            recordMigrationBlocker("Development reset requires a relaunch")
            return
        }
#endif
        await prepareSplitStores()
        // Store preparation may suspend while the user backgrounds the app.
        // Recheck before any optional library scans or reconciliation work.
        guard heavyStoreWorkMayRunInCurrentAppState else {
            AppDiagnostics.log("database_work operation=launch_store_maintenance source=launch app_state=background_without_grant skipped=true phase=after_store_preparation")
            return
        }
        // Maintenance below can publish portable state. A remote reset found
        // after launch (#518) is applied first and ends this pass.
        if DeleteAllDataService.isLaunchFenceCheckUnresolved
            || DeleteAllDataService.hasPendingLocalReset {
            if await synchronizeRemoteDeleteAllFenceIfNeeded() { return }
        }
        // A background launch skipped these; the foreground runs them now.
        startDeferredCacheMigrationsIfNeeded()
        await awaitDeferredCacheMigrations()
        if let userStateContainer = preparedUserStateContainer {
            await StoreSplitPlaylistPresenceStore.publish(
                modelContainer: userStateContainer
            )
            scheduleRestoreSnapshotPublish()
        }
        await prunePlayedPlaylistEntries()
        await splitStoreCoordinator.scheduleLaunchWork()
        if let userState = preparedUserStateContainer {
            let library = bootstrapMode == .legacyUpgrade ? preparedContainer : nil
            // ListeningTotalsDiagnostics walks the full history and belongs to
            // the explicit Support Diagnostics capture action.
            launchStoreCleanupTask?.cancel()
            let cleanupTask = Task.detached(priority: .utility) {
                guard Task.isCancelled == false else { return }
                if let library, DeleteAllDataService.hasEverReset == false {
                    StoreCutoverState.repairInflatedBaselineIfNeeded(library: library, userState: userState)
                }
            }
            launchStoreCleanupTask = cleanupTask
        }
        Task(priority: .utility) { [weak self] in
            async let transcripts: Void? = self?.runLibraryBackfillIfNeeded()
            async let writes: Void? = self?.retryPortableWritesIfSafe()
            await self?.runDeferredMigrationIfNeeded()
            _ = await transcripts
            _ = await writes
            self?.startConnectivityMonitoring()
            await self?.hydratePendingSubscriptionsWhenReady(reason: "launch")
            await self?.reconcileInitialRestoreIfNeeded()
        }
#if canImport(UIKit)
        // Arm the background pass now rather than waiting for a clean
        // background transition, which a force-quit never delivers.
        AppDelegate.scheduleStoreSplitBackgroundProcessingIfNeeded()
#endif
    }

#if DEBUG
    func splitStoreCacheDevelopmentStatus() async throws -> StoreSplitCacheDevelopmentStatus {
        await prepareSplitStores()
        guard let legacyContainer = preparedContainer,
              let cacheContainer = preparedCacheContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        return await Task.detached(priority: .utility) {
            StoreSplitCacheDevelopmentStatus.read(
                legacyContainer: legacyContainer,
                cacheContainer: cacheContainer
            )
        }.value
    }
#endif

    /// Entry point for the `BGProcessingTask` (the identifier is unchanged from
    /// the migration era). The one-time library migration now runs in the
    /// foreground; this pass only drains the portable-write outbox and repair
    /// journal and applies a pending CloudKit user-state import.
    func runStoreSplitBackgroundPass() async {
        await withBackgroundProcessingWindow {
            guard self.isRunningBackgroundProcessingTask,
                  Self.hasPendingStoreSplitBackgroundWork,
                  Player.hasActivePlaybackInProcess == false,
                  StoreSplitTaskCancellation.shouldBeginStoreWork(
                      isCancelled: Task.isCancelled
                  ) else {
                CrashBreadcrumbs.shared.record(
                    "store_split_background_pass_skipped",
                    details: "pending=\(Self.hasPendingStoreSplitBackgroundWork),playing=\(Player.hasActivePlaybackInProcess),background=\(self.isRunningBackgroundProcessingTask)"
                )
                return
            }
            await prepareContainer()
            guard preparedContainer != nil, Task.isCancelled == false else { return }
            // Let a CloudKit export that opening the stores resumed settle
            // before adding writes to the same SQLite/CloudKit backlog.
            guard await StoreCloudKitActivityMonitor.shared
                .waitForExportQuiescence(maximumDuration: 3) else {
                pendingSplitStoreWorkReason = "waiting for CloudKit export to settle"
                return
            }
            guard Task.isCancelled == false else { return }
            await prepareSplitStores()
            guard Task.isCancelled == false else { return }
            let recoveryMonitor = PortableWriteFailureMonitor.shared
            let fallbackWrites = recoveryMonitor.pendingOperations()
            let outboxDue = StoreSplitPortableWriteOutbox.earliestDueOnDisk()
            if (!fallbackWrites.isEmpty || (outboxDue.map { $0 <= .now } ?? false)),
               let userStateContainer = preparedUserStateContainer,
               let permit = acquireMaintenancePermit(operation: "portable_write_retry") {
                do {
                    // Move fallback payloads into the file-backed outbox before
                    // acknowledging them in the compact recovery journal.
                    for item in fallbackWrites {
                        do {
                            try await StoreSplitPortableWriteOutbox.shared.enqueue(item.operation)
                            recoveryMonitor.acknowledgeFallbackOperation(item.id)
                        } catch {
                            recoveryMonitor.recordDrainFailure(error)
                            break
                        }
                    }
                    let queueBeforeDrain = try await StoreSplitPortableWriteOutbox.shared.queueDiagnostics()
                    recoveryMonitor.recordDrainAttempt(
                        queueCount: queueBeforeDrain.count,
                        oldestAge: queueBeforeDrain.oldestAge
                    )
                    let result = try await StoreSplitPortableWriteOutbox.shared.drain(
                        userStateContainer: userStateContainer,
                        // Bookmark deletion intents confirm against the live
                        // runtime graph, which already applied the local delete.
                        legacyContainer: preparedContainer,
                        shouldContinue: {
                            Task.isCancelled == false
                                && permit.yieldReason(
                                    playbackActive: StoreSplitPlaybackGate.shared.isActive,
                                    cloudKitExportActive: StoreSplitCloudKitExportGate.shared.isActive
                                ) == nil
                        }
                    )
                    if result.failed > 0 {
                        recoveryMonitor.recordDrainFailures(
                            operationKinds: result.failureOperationKinds,
                            categories: result.failureCategories
                        )
                    }
                    CrashBreadcrumbs.shared.record(
                        "store_split_portable_write_retry",
                        details: "attempted=\(result.attempted),succeeded=\(result.succeeded),failed=\(result.failed),pending=\(result.hasPending),queue=\(queueBeforeDrain.count)/\(queueBeforeDrain.capacity)"
                    )
                    let queueAfterDrain = try await StoreSplitPortableWriteOutbox.shared.queueDiagnostics()
                    recoveryMonitor.recordDrainSuccess(
                        succeeded: result.succeeded,
                        failed: result.failed,
                        hasPending: result.hasPending,
                        queueCount: queueAfterDrain.count
                    )
                    if result.failed > 0 { pendingSplitStoreWorkReason = "Portable writes need retry" }
                } catch {
                    recoveryMonitor.recordDrainFailure(error)
                    pendingSplitStoreWorkReason = "Portable write retry is unavailable"
                    CrashBreadcrumbs.shared.record("store_split_portable_write_retry_failed")
                }
                permit.release()
            }
            guard Task.isCancelled == false else { return }
            let importRequest = StoreSplitPendingImportLedger.snapshot(
                in: UserDefaults(suiteName: Self.appGroupID) ?? .standard
            )
            if importRequest.pending,
               Player.hasActivePlaybackInProcess == false,
               Task.isCancelled == false {
                if let permit = acquireMaintenancePermit(operation: "user_state_reconciliation") {
                    let result = await performSplitStoreReconcile(
                        authoritativePlaylists: false,
                        force: true,
                        refreshMissingFeeds: true,
                        reason: "cloud_import_background"
                    )
                    permit.release()
                    if result == .completed {
                        Self.clearPendingBackgroundUserStateImport(
                            generation: importRequest.generation
                        )
                    }
                }
            }
        }
    }

    func pauseSplitStoreWorkForBackground() {
        // Everything stops on backgrounding. Letting the backfill continue on the
        // audio session's process time looked attractive, but the loop it kept
        // alive ran at ~98% CPU for hours and the process was killed by the CPU
        // limit. Background progress belongs to the metered `BGProcessingTask`,
        // which has a budget and an expiration handler.
        StoreCloudKitActivityMonitor.shared.flushPendingDiagnostics()
        deferredMigrationTask?.cancel()
        libraryFillTask?.cancel()
        analyticsRebuildTask?.cancel()
        launchStoreCleanupTask?.cancel()
        userStateImportTask?.cancel()
        compatibilityProjectionTask?.cancel()
        subscriptionHydrationTask?.cancel()
        Task {
            await splitStoreCoordinator.pauseForBackground()
        }
        pendingSplitStoreWorkReason = "paused while app is in background"
        CrashBreadcrumbs.shared.record("store_split_work_background_cancel_requested")
    }

    /// Whether heavy split-store work may run given where the app currently is.
    /// Backgrounded without playback means the process can be suspended at any
    /// moment — and is metered against the 80%-of-60s background CPU limit — so
    /// queued work waits for the foreground instead of spending the process's
    /// budget where nobody is watching.
    ///
    /// A `BGProcessingTask` is the exception: the app is backgrounded but iOS has
    /// granted an explicit time budget and will call the expiration handler
    /// before reclaiming it. Without this the overnight pass would break out of
    /// the loop on its very first check and do nothing at all.
    var heavyStoreWorkMayRunInCurrentAppState: Bool {
        if isRunningBackgroundProcessingTask { return true }
#if canImport(UIKit)
        return UIApplication.shared.applicationState != .background
#else
        return true
#endif
    }

    var databaseWorkAppState: String {
        if isRunningBackgroundProcessingTask { return "background_processing_grant" }
#if canImport(UIKit)
        if UIApplication.shared.applicationState == .background { return "background" }
#endif
        return "foreground"
    }

    /// Ordinary model writes are not allowed to begin after the app has entered
    /// the background. A granted BGProcessingTask is the only background escape
    /// hatch; recovery snapshots remain available through Player's defaults
    /// cache and do not use this gate.
    var mayStartOrdinaryStoreWrite: Bool {
        heavyStoreWorkMayRunInCurrentAppState
    }

    /// Admission control for writes that create CloudKit persistent-history
    /// work. Recovery snapshots deliberately do not use this gate.
    var mayStartCloudKitBackedStoreWrite: Bool {
        reopenOptionalSplitStoreWritesIfCalm()
        guard mayStartOrdinaryStoreWrite,
              optionalSplitStoreWritesSuspended == false else { return false }
        return cloudKitExportInProgress() == false
    }

    /// The exporter safety valve must not stay shut for the rest of a long
    /// session: a Mac may never leave the foreground to reset it, and position
    /// writes wait behind it.
    private func reopenOptionalSplitStoreWritesIfCalm() {
        guard optionalSplitStoreWritesSuspended,
              let suspendedAt = optionalSplitStoreWritesSuspendedAt,
              Date().timeIntervalSince(suspendedAt) >= 60,
              StoreCloudKitActivityMonitor.shared.isAnyStoreExporting == false else { return }
        optionalSplitStoreWritesSuspended = false
        optionalSplitStoreWritesSuspendedAt = nil
        exporterPressureEvents = 0
    }

    /// Writes held back during an export are due as soon as it ends.
    func retryPortableWritesAfterExport() {
        Task(priority: .utility) { [weak self] in
            await self?.retryPortableWritesIfSafe()
        }
    }

    /// Fast path for "pick up on another device": imports only recently changed
    /// episode state, ignoring the full reconcile's 10-minute throttle and its
    /// playback pause. A paused player can resolve the small newest-session
    /// read independently of cache migration and the projection writer.
    func importRemotePlaybackState() async {
        if await synchronizeRemoteDeleteAllFenceIfNeeded() { return }
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed(), !Task.isCancelled else { return }
        Task(priority: .userInitiated) { await Player.shared.followRemotePlaybackSessionIfNeeded() }
        await awaitDeferredCacheMigrations()
        guard StoreDevelopmentConfiguration.userStateImportEnabled,
              StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false,
              isLegacyUserStateCopyPending == false,
              runtimeStoreReadiness == .ready,
              heavyStoreWorkMayRunInCurrentAppState,
              let runtime = preparedContainer,
              let userState = preparedUserStateContainer else { return }
        // The historical cache is an optional migration source, never a
        // prerequisite for portable reconciliation.
        let cache = preparedCacheContainer
        if let userStateImportTask {
            _ = await userStateImportTask.value
        }
        guard userStateImportTask == nil else { return }
        let task = Task {
            await StoreSplitUserStateImporter.apply(
                legacyContainer: runtime,
                userStateContainer: userState,
                cacheContainer: cache,
                authoritativePlaylists: false,
                projectListeningHistoryToLegacy: false,
                continuesDuringPlayback: true,
                episodeStatesUpdatedSince: Date().addingTimeInterval(-24 * 60 * 60),
                changedStreams: [.episodeState]
            )
        }
        userStateImportTask = task
        _ = await task.value
        userStateImportTask = nil
        resumePendingPlaylistProjection()
    }

    func playbackDidStop() async {
        guard playlistReconciliationDeferredForPlayback else { return }
        playlistReconciliationDeferredForPlayback = false
        await reconcileSplitRuntimePlaylists()
    }

    var isCloudKitExportInProgress: Bool {
        cloudKitExportInProgress()
    }

    /// Small, store-specific counters captured around Core Data CloudKit import
    /// events. They intentionally describe the rows that matter for diagnosing
    /// a stale queue rather than pretending to be exact CloudKit transfer
    /// progress.
    func cloudKitStoreCounts(
        for storeKind: StoreCloudKitActivityMonitor.StoreKind
    ) -> StoreCloudKitActivityMonitor.StoreCounts? {
        switch storeKind {
        case .legacy:
            guard let preparedContainer else { return nil }
            return StoreCloudKitActivityMonitor.StoreCounts(
                legacyPlaylistEntryCount: try? preparedContainer.mainContext
                    .fetchCount(FetchDescriptor<PlaylistEntry>()),
                userStateQueueEntryCount: nil
            )
        case .userState:
            guard let preparedUserStateContainer else { return nil }
            return StoreCloudKitActivityMonitor.StoreCounts(
                legacyPlaylistEntryCount: nil,
                userStateQueueEntryCount: try? preparedUserStateContainer.mainContext
                    .fetchCount(FetchDescriptor<QueueEntrySync>())
            )
        case .other:
            return nil
        }
    }

    func resumeSplitStoreWorkForForeground() {
        optionalSplitStoreWritesSuspended = false
        optionalSplitStoreWritesSuspendedAt = nil
        exporterPressureEvents = 0
        exportWasInProgress = false
        bootstrapICloudAvailable = nil
        bootstrapKickedDueCount = nil
        refreshLibraryBootstrap()
        watchInitialRestoreIfNeeded()
        if analyticsRebuildPending {
            Task(priority: .utility) { [weak self] in
                await self?.rebuildAllAnalytics()
            }
        }
        Task(priority: .utility) { [weak self] in
            async let transcripts: Void? = self?.runLibraryBackfillIfNeeded()
            async let writes: Void? = self?.retryPortableWritesIfSafe()
            await self?.runDeferredMigrationIfNeeded()
            _ = await transcripts
            _ = await writes
            await self?.hydratePendingSubscriptionsWhenReady(reason: "foreground")
            await self?.reconcileInitialRestoreIfNeeded()
        }
    }

    /// Runs `body` inside a declared background-processing window, so store
    /// maintenance knows it may keep working while the app is not in the
    /// foreground.
    func withBackgroundProcessingWindow(_ body: () async -> Void) async {
        isRunningBackgroundProcessingTask = true
        defer { isRunningBackgroundProcessingTask = false }
        await body()
    }

    func storeSplitMigrationStatus() -> StoreSplitMigrationStatus? {
        guard let cacheContainer = preparedCacheContainer,
              let userStateContainer = preparedUserStateContainer else {
            return StoreSplitMigrationDiagnostics.unavailableStatus(
                readiness: migrationReadiness,
                blocker: migrationBlocker ?? pendingSplitStoreWorkReason,
                isRunning: false,
                lastSliceStatus: nil,
                lastSliceProcessed: 0,
                lastSliceError: nil,
                currentJob: currentSplitStoreJobDescription,
                pendingReason: pendingSplitStoreWorkReason
            )
        }
        return StoreSplitMigrationDiagnostics.migrationStatus(
            cacheContext: cacheContainer.mainContext,
            userStateContext: userStateContainer.mainContext,
            legacyContext: preparedContainer.map { ModelContext($0) },
            isRunning: false,
            readiness: migrationReadiness,
            blocker: migrationBlocker,
            currentJob: currentSplitStoreJobDescription,
            pendingReason: pendingSplitStoreWorkReason
        )
    }

#if DEBUG
    /// Runs the additive cache→durable-store recovery on demand, bypassing both
    /// the projection-mode marker and the one-shot version key. Still limited to
    /// actively subscribed feeds, so it cannot resurrect deleted podcasts.
    func recoverCacheOnlyLibraryDataForDevelopment() async
        -> StoreSplitCompatibilityProjectionResult {
        await prepareSplitStores()
        return await recoverCacheOnlyLibraryDataIfNeeded(force: true)
    }

    /// One-off recovery of listening history that exists only in the split
    /// stores. Rebuilds the hourly statistics afterwards so the Statistics screen
    /// reflects the restored sessions immediately.
    func recoverListeningHistoryForDevelopment() async throws
        -> StoreSplitUserStateImportResult {
        await prepareSplitStores()
        guard let legacyContainer = preparedContainer,
              let userStateContainer = preparedUserStateContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        guard userStateImportTask == nil else {
            throw StoreSplitDevelopmentResetError.workInProgress
        }

        StoreSplitMigrationDebugLog.record("listening history recovery started")
        let result = await StoreSplitUserStateImporter.applyListeningHistoryOnly(
            legacyContainer: legacyContainer,
            userStateContainer: userStateContainer
        )
        if result.listeningHistoryApplied > 0 {
            await PlaySessionTrackerActor(
                modelContainer: legacyContainer
            ).rebuildListeningStats()
            await MainActor.run {
                NotificationCenter.default.post(name: .listeningHistoryDidChange, object: nil)
            }
        }
        StoreSplitMigrationDebugLog.record(
            "listening history recovery finished",
            details: "history=\(result.listeningHistoryApplied), failed=\(result.failed)"
        )
        return result
    }

    func importAvailableSplitStoreStateNow() async throws {
        await splitStoreCoordinator.runManualReconcile(authoritativePlaylists: true)
    }

#endif

    func reconcileAvailableSplitStoreState(
        authoritativePlaylists: Bool = false,
        force: Bool = false,
        reason: String = "manual"
    ) async {
        _ = await performSplitStoreReconcile(
            authoritativePlaylists: authoritativePlaylists,
            force: force,
            refreshMissingFeeds: true,
            reason: reason
        )
    }

    enum SplitStoreReconcileOutcome: Equatable {
        case completed
        case deferredForPlayback
        case skipped
        /// A pass ran too recently. The pending import is still due and must be
        /// retried after `retryAfter` seconds.
        case throttled(retryAfter: TimeInterval)
    }

    func performSplitStoreReconcile(
        authoritativePlaylists: Bool = false,
        force: Bool = false,
        refreshMissingFeeds: Bool = false,
        reason: String = "manual"
    ) async -> SplitStoreReconcileOutcome {
        // The runtime graph has no other route for changes imported from other
        // devices, so this can't wait for a charging night. Heavy-work and
        // playback guards below still apply, and foreground callers are
        // throttled by `shouldRunUserStateImport`.
        guard DeleteAllDataService.hasPendingLocalReset == false else { return .skipped }
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed() else { return .skipped }
        await awaitDeferredCacheMigrations()
        guard isLegacyUserStateCopyPending == false else { return .skipped }
        guard StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false else {
            lastSplitStoreReconcileSummary = "Paused for stability"
            pendingSplitStoreWorkReason = "paused for stability"
            currentSplitStoreJobDescription = nil
            return .skipped
        }
        guard StoreSplitMaintenancePolicy.shouldYieldForCloudKitExport(
            exportInProgress: cloudKitExportInProgress()
        ) == false else {
            pendingSplitStoreWorkReason = "waiting for CloudKit export to drain"
            return .skipped
        }
        // The importer walks the whole library. Running it while the app is
        // backgrounded without a granted budget is what the background CPU limit
        // kills the process for, so it waits for the foreground — every caller
        // re-arms on the next `.active` transition.
        guard heavyStoreWorkMayRunInCurrentAppState else {
            lastSplitStoreReconcileSummary = "Deferred until the app is in the foreground"
            pendingSplitStoreWorkReason = "waiting for the foreground"
            CrashBreadcrumbs.shared.record(
                "store_split_reconcile_deferred_for_background",
                details: "reason=\(reason)"
            )
            return .skipped
        }
        await prepareSplitStores()
        guard Task.isCancelled == false,
              StoreDevelopmentConfiguration.userStateImportEnabled else { return .skipped }
        guard let legacyContainer = preparedContainer,
              let userStateContainer = preparedUserStateContainer else {
            return .skipped
        }
        // The first pass after a new device's import is never throttled.
        let isFirstRestorePass = LibraryBootstrapMonitor.shared.isInitialRestorePending
            && UserDefaults.standard.bool(forKey: Self.bootstrapImportedKey)
            && UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey) == false
        guard shouldRunUserStateImport(
            force: force || authoritativePlaylists || isFirstRestorePass,
            reason: reason
        ) else {
            if Player.shared.isPlaying {
                lastSplitStoreReconcileSummary = "Deferred while playback was active"
                return .deferredForPlayback
            }
            lastSplitStoreReconcileSummary = "Skipped reconcile: \(reason)"
            guard let remaining = Self.userStateImportThrottleRemaining(
                lastImportAt: lastUserStateImportAt,
                minimumInterval: minimumForegroundUserStateImportInterval
            ) else { return .skipped }
            return .throttled(retryAfter: remaining)
        }
        let result = await applySyncedUserStateIfPossible(
            authoritativePlaylists: authoritativePlaylists,
            refreshMissingFeeds: refreshMissingFeeds
        )
        lastSplitStoreReconcileAt = .now
        lastSplitStoreReconcileSummary =
            "Reconciled subscriptions \(result.subscriptionsApplied), states \(result.episodeStatesApplied), playlists \(result.playlistsApplied), bookmarks \(result.bookmarksApplied), history \(result.listeningHistoryApplied)"
        if Task.isCancelled || result.failed > 0 || result.interruptedByPlayback {
            lastSplitStoreReconcileSummary = "User State import was interrupted or failed"
            pendingSplitStoreWorkReason = "User State import needs retry"
            // A newer import or playback stopping this pass is routine and retried.
            if result.failed > 0, reason.contains("cloud_import") || authoritativePlaylists {
                StoreCloudKitActivityMonitor.shared.recordReconciliation(
                    for: .userState,
                    succeeded: false,
                    summary: "User State import failed"
                )
            }
            return result.interruptedByPlayback ? .deferredForPlayback : .skipped
        }
        // An import is the one moment when playlist entries authored elsewhere —
        // including records that predate the tombstone rules — land in the local
        // queue. Re-assert "a played episode is not a queue member" right after.
        await prunePlayedPlaylistEntries()
        guard Task.isCancelled == false else { return .skipped }
        if reason.contains("cloud_import") || authoritativePlaylists {
            let summary = lastSplitStoreReconcileSummary
                ?? "User State import completed"
            StoreCloudKitActivityMonitor.shared.recordReconciliation(
                for: .userState,
                succeeded: result.failed == 0 && result.interruptedByPlayback == false,
                summary: summary
            )
        }
        _ = legacyContainer
        _ = userStateContainer
        return result.interruptedByPlayback ? .deferredForPlayback : .completed
    }

    /// Applies a reset fence that arrived while this process was already open.
    /// It runs before the next UserState import can project data into the local
    /// library. A cleanup failure remains durable and is retried on activation.
    func synchronizeRemoteDeleteAllFenceIfNeeded() async -> Bool {
        if DeleteAllDataService.hasPendingCloudReset {
            _ = await retryPendingDeleteAllDataSync()
        }
        // A launch check that missed its deadline is still fetching; wait for
        // it (bounded) instead of racing a second slow request. Whatever it
        // found is already persisted as a pending local reset.
        let launchCheckWasRunning = DeleteAllDataService.isLaunchFenceCheckUnresolved
        if launchCheckWasRunning {
            await DeleteAllDataService.launchFenceGate.waitIfUnresolved(
                limit: DeleteAllDataService.deferredFenceWaitLimit
            )
        }
        let newFence = launchCheckWasRunning ? nil : await DeleteAllDataService.fetchNewRemoteFence()
        guard newFence != nil || DeleteAllDataService.hasPendingLocalReset else { return false }
        guard let library = preparedContainer,
              let userState = preparedUserStateContainer else { return true }
        do {
            Player.shared.pause()
            Player.shared.currentEpisode = nil
            Player.shared.currentEpisodeURL = nil
            Player.shared.playPosition = 0
            await TranscriptSynchronizationService.shared.cancelAll()
            try? await SideloadingCoordinator.shared.syncEnabledState(false)
            await DownloadManager.shared.cancelAllAndClear()
            await FeedRefreshCoordinator.shared.pauseForFullReset()
            await stopSubscriptionHydrationForReset()
            deferredMigrationTask?.cancel()
            _ = await deferredMigrationTask?.value
            let baselineEventID = StoreCloudKitActivityMonitor.shared
                .diagnostics(for: .userState)?.lastExportEventID
            DeleteAllDataService.setExportBaselineEventID(baselineEventID)
            try await DeleteAllDataService.clearLocalData(
                library: library,
                userState: userState,
                appGroupContainerURL: Self.sharedContainerURL
            )
            LibraryRestoreMonitor.shared.membershipPublished()
            await DownloadManager.shared.finishFullReset()
            await FeedRefreshCoordinator.shared.resumeAfterFullReset()
            await PlayNextWidgetSync.refresh(using: library)
            WatchSyncCoordinator.refreshSoon(force: true)
            if newFence != nil { DeleteAllDataService.acknowledgeFenceSaved() }
            _ = await StoreCloudKitActivityMonitor.shared.waitForExportQuiescence(
                maximumDuration: 12,
                quietDuration: 1
            )
            let diagnostics = StoreCloudKitActivityMonitor.shared.diagnostics(for: .userState)
            if diagnostics?.lastExportSucceeded == true,
               (diagnostics?.lastExportEndedAt ?? .distantPast) >= (DeleteAllDataService.resetStartedAt ?? .distantPast),
               diagnostics?.lastExportEventID != DeleteAllDataService.exportBaselineEventID {
                DeleteAllDataService.acknowledgeCloudResetExported()
            }
        } catch {
            CrashBreadcrumbs.shared.record("delete_all_data_local_retry_pending")
        }
        return true
    }

    /// Removes finished episodes that are still queued, and tombstones them so the
    /// removal survives the next CloudKit round trip.
    func prunePlayedPlaylistEntries() async {
        guard let legacyContainer = preparedContainer else { return }
        await PlayedEpisodePlaylistPruner(legacyContainer: legacyContainer).prune()
    }

#if DEBUG
    // MARK: - Incident recovery (development builds only)
    //
    // Deduplication, tombstone recovery and listening-statistics rebuilds
    // operate on the runtime library graph and the UserState store.

    /// Recomputes the hourly buckets and every `PlaySessionSummary` from the raw
    /// `PlaySession` rows.
    ///
    /// This is the analytics rebuild to reach for after a bad merge, and since
    /// the synced store stopped carrying aggregates it is the only thing that
    /// recomputes them: summaries are now a purely local derivation.
    func rebuildAnalyticsFromRawSessions() async throws {
        guard let legacyContainer = preparedContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        await PlaySessionTrackerActor(modelContainer: legacyContainer)
            .rebuildListeningStats()
    }

    /// Collapses duplicate podcasts/episodes and repairs playlist membership.
    /// `dryRun` reports what would change without writing.
    func deduplicateLibrary(dryRun: Bool) async throws -> LibraryDeduplicationReport {
        guard let legacyContainer = preparedContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        return await LibraryDeduplicationService(legacyContainer: legacyContainer)
            .run(dryRun: dryRun)
    }

#endif

#if DEBUG

    func rebuildListeningSummariesForDevelopment() async throws
        -> StoreSplitMigrationPhaseResult {
        await prepareSplitStores()
        guard let legacyContainer = preparedContainer,
              let userStateContainer = preparedUserStateContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        return await Task.detached(priority: .utility) {
            StoreSplitMigrationService.rebuildListeningSummaries(
                legacyContainer: legacyContainer,
                userStateContainer: userStateContainer
            )
        }.value
    }

    func splitStoreDevelopmentCounts() async throws
        -> StoreSplitDevelopmentStoreCounts {
        await prepareSplitStores()
        guard let userStateContainer = preparedUserStateContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        return await Task.detached(priority: .utility) {
            StoreSplitDevelopmentStoreCounts.read(from: userStateContainer)
        }.value
    }

    func splitStoreDevelopmentObjectCounts() async throws
        -> [StoreSplitDevelopmentDatabaseCounts] {
        await prepareSplitStores()
        guard let legacyContainer = preparedContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }
        let userStateContainer = preparedUserStateContainer
        let cacheContainer = preparedCacheContainer
        return await Task.detached(priority: .utility) {
            StoreSplitDevelopmentDatabaseCounts.read(
                legacyContainer: legacyContainer,
                userStateContainer: userStateContainer,
                cacheContainer: cacheContainer
            )
        }.value
    }

    func resetSplitStoreDevelopmentData() async throws -> StoreSplitDevelopmentResetResult {
        guard userStateImportTask == nil else {
            throw StoreSplitDevelopmentResetError.workInProgress
        }

        await prepareSplitStores()
        guard let userStateContainer = preparedUserStateContainer,
              let cacheContainer = preparedCacheContainer else {
            throw StoreSplitDevelopmentResetError.storesUnavailable
        }

        developmentResetRequiresRelaunch = true
        do {
            let result = try await StoreSplitDevelopmentResetService.reset(
                userStateContainer: userStateContainer,
                cacheContainer: cacheContainer
            )
            CrashBreadcrumbs.shared.record(
                "store_split_development_reset_completed",
                details: "user_state=\(result.userStateRecordsDeleted),cache=\(result.cacheRecordsDeleted)"
            )
            return result
        } catch {
            developmentResetRequiresRelaunch = false
            CrashBreadcrumbs.shared.record(
                "store_split_development_reset_failed",
                details: error.localizedDescription
            )
            throw error
        }
    }
#endif

    private func recordMigrationBlocker(_ reason: String) {
        migrationReadiness = .blocked
        migrationBlocker = reason
        pendingSplitStoreWorkReason = reason
        CrashBreadcrumbs.shared.record(
            "store_split_migration_blocked",
            details: reason
        )
    }

    private func cloudKitExportInProgress() -> Bool {
        guard StoreDevelopmentConfiguration.userStateCloudSyncEnabled else {
            return false
        }
        // SyncMonitor.default.exportState is an aggregate UI summary. Scheduling
        // decisions must use the store-aware Core Data event monitor.
        let inProgress = StoreCloudKitActivityMonitor.shared.isAnyStoreExporting
        if inProgress, exportWasInProgress == false {
            exporterPressureEvents += 1
            if exporterPressureEvents >= 3 {
                optionalSplitStoreWritesSuspended = true
                optionalSplitStoreWritesSuspendedAt = .now
                CrashBreadcrumbs.shared.record(
                    "cloudkit_export_pressure_safety_valve_closed",
                    details: "observations=\(exporterPressureEvents)"
                )
            }
        }
        exportWasInProgress = inProgress
        return inProgress
    }

    private func acquireMaintenancePermit(operation: String) -> StoreMaintenancePermit? {
        StoreMaintenanceResourceBudget.shared.acquire(
            operation: operation,
            playbackActive: Player.hasActivePlaybackInProcess
                || StoreSplitPlaybackGate.shared.isActive,
            cloudKitExportActive: cloudKitExportInProgress()
        )
    }

    /// Reconcile after local membership commits and successful CloudKit
    /// imports. An overlapping importer or unfinished migration keeps the
    /// request pending until the writer or gate releases it.
    func reconcileSplitRuntimePlaylists() async {
        pendingSplitRuntimePlaylistReconciliation = true
        guard heavyStoreWorkMayRunInCurrentAppState,
              await DeleteAllDataService.awaitPortableStatePublicationAllowed() else { return }
        await awaitDeferredCacheMigrations()
        guard runtimeStoreReadiness == .ready,
              let runtime = preparedContainer,
              let userState = preparedUserStateContainer else { return }
        // Until this device's own data has reached UserState, the library is
        // the more complete record. An empty local queue can show saved items
        // while a legacy copy is still pending.
        guard isLegacyUserStateCopyPending == false
                || localDefaultQueueIsEmpty(in: runtime) else { return }
        guard await buildCompatibilityProjectionIfNeeded() == .ready,
              !Task.isCancelled,
              DeleteAllDataService.hasPendingLocalReset == false,
              userStateImportTask == nil,
              hydrationPublishApplyTask == nil,
              pendingSplitRuntimePlaylistReconciliation else { return }

        pendingSplitRuntimePlaylistReconciliation = false
        SupportDiagnosticsRecorder.shared.record("Playlist hydration started")
        let cache = preparedCacheContainer
        let task = Task {
            await StoreSplitUserStateImporter.apply(
                legacyContainer: runtime,
                userStateContainer: userState,
                cacheContainer: cache,
                authoritativePlaylists: false,
                projectListeningHistoryToLegacy: false,
                continuesDuringPlayback: true,
                changedStreams: [.playlists]
            )
        }
        userStateImportTask = task
        let result = await task.value
        userStateImportTask = nil
        guard result.failed == 0, result.interruptedByPlayback == false else {
            pendingSplitRuntimePlaylistReconciliation = true
            playlistReconciliationDeferredForPlayback = result.interruptedByPlayback
            SupportDiagnosticsRecorder.shared.record("Playlist hydration deferred")
            if result.playlistProjectionSuperseded, PlaylistProjectionWriteFence.shared.snapshot() != nil {
                resumePendingPlaylistProjection()
            }
            return
        }
        recordUnresolvedPlaylistFeeds(result.playlistFeedsToBootstrap)
        LibraryRestoreMonitor.shared.membershipPublished()
        if result.didChangePlaylistProjection {
            NotificationCenter.default.post(name: .splitRuntimeDidHydrate, object: nil)
        }
        SupportDiagnosticsRecorder.shared.record(
            "Playlist hydration finished",
            detail: "applied=\(result.playlistEntriesApplied), pending feeds=\(result.playlistFeedsToBootstrap.count)"
        )
        resumePendingPlaylistProjection()
        if await refreshFeedsForMissingPlaylistEpisodes(result.playlistFeedsToBootstrap, in: runtime) {
            // The pool can hand off before its debounce fires. Keep only the
            // actual committed feeds pending and finish locally after it exits.
            resumePendingPlaylistProjection()
        }
    }

    private func resumePendingPlaylistProjection() {
        guard heavyStoreWorkMayRunInCurrentAppState,
              userStateImportTask == nil,
              hydrationPublishApplyTask == nil else { return }
        if pendingSplitRuntimePlaylistReconciliation {
            Task { [weak self] in await self?.reconcileSplitRuntimePlaylists() }
        }
        if let key = hydrationPublishPendingFeeds.first {
            scheduleHydrationPublish(feedKey: key, runStartedAt: .now)
        }
    }

    /// Ordinary refresh, subscription, and resumed imports also write the
    /// local episode graph. Reproject only when that commit can unblock
    /// known unresolved membership, including a commit overlapping a read.
    func playlistFeedDidCommit(_ feed: URL, in container: ModelContainer) {
        guard preparedContainer === container else { return }
        let keys = feed.podcastFeedComparisonKeys
        if userStateImportTask != nil || hydrationPublishApplyTask != nil {
            playlistFeedKeysCommittedDuringImport.formUnion(keys)
        }
        scheduleCommittedPlaylistFeeds(matching: keys)
    }

    private func recordUnresolvedPlaylistFeeds(_ feeds: [URL]) {
        unresolvedPlaylistFeeds = feeds
        let committed = playlistFeedKeysCommittedDuringImport
        playlistFeedKeysCommittedDuringImport.removeAll()
        scheduleCommittedPlaylistFeeds(matching: committed)
    }

    private func scheduleCommittedPlaylistFeeds(matching keys: Set<String>) {
        guard keys.isEmpty == false else { return }
        for feed in unresolvedPlaylistFeeds where !feed.podcastFeedComparisonKeys.isDisjoint(with: keys) {
            scheduleHydrationPublish(
                feedKey: PodcastFeedIdentity.normalizedFeedURLString(feed),
                runStartedAt: .now
            )
        }
    }

    private func localDefaultQueueIsEmpty(in container: ModelContainer) -> Bool {
        let playlists = (try? ModelContext(container).fetch(FetchDescriptor<Playlist>())) ?? []
        guard let queue = playlists.first(where: { $0.title == Playlist.defaultQueueTitle }) else {
            return true
        }
        return queue.items?.isEmpty != false
    }

    /// A stale library may not know a queued episode until its feed refreshes.
    /// Returns whether a refresh ran, so the caller can import again.
    private func refreshFeedsForMissingPlaylistEpisodes(
        _ feeds: [URL],
        in container: ModelContainer
    ) async -> Bool {
        // Playlist hydration is not a subscription change: fetch only the
        // feeds it is missing.
        guard feeds.isEmpty == false else { return false }
        return await hydratePendingSubscriptions(
            requestedFeeds: feeds,
            in: container,
            reason: "playlist_episode_miss"
        )
    }

    /// Fetches subscribed podcasts that have never been fetched on this device,
    /// plus any feeds a caller explicitly requests (a queued episode the library
    /// does not know yet, a newly usable credential).
    ///
    /// - Order (#483): the resume target and head of Up Next first, then the
    ///   rest of Up Next, manual playlists, other references, then general
    ///   subscription fill. See `SubscriptionHydrationScheduler.Priority`.
    /// - Up to `SubscriptionHydrationScheduler.foregroundConcurrency()` fetches
    ///   overlap (one inside a background-processing grant). SwiftData writes
    ///   stay serialized by `PodcastFeedCommitCoordinator`; same-feed work is
    ///   single-flight through `FeedRefreshCoordinator`.
    /// - Never-fetched stubs are chosen by `SubscriptionHydrationScheduler.dueFeeds`
    ///   from the durable library rows, so they stay eligible across
    ///   cancellation, offline and relaunch; backoff uses the failure fields the
    ///   fetch itself records on `PodcastMetaData`.
    /// - Explicit requests use an in-process exponential backoff that also
    ///   grows when a fetch succeeds but the referenced episode is still missing.
    /// - Concurrent triggers join the one in-flight run; their requests are
    ///   pulled by the running pool. Drains in fair stub batches until nothing
    ///   is due or the per-run cap is reached; no new trigger is needed.
    /// - Each commit of a feed the queue or a playlist references publishes
    ///   membership incrementally (coalesced), instead of waiting for the run.
    ///
    /// Returns whether any feed was fetched, so a caller can re-run the import
    /// that projects queue/state onto the new episodes.
    @discardableResult
    func hydratePendingSubscriptions(
        requestedFeeds: [URL] = [],
        requestedPriority: SubscriptionHydrationScheduler.Priority? = nil,
        in container: ModelContainer? = nil,
        reason: String,
        ignoresFailureBackoff: Bool = false
    ) async -> Bool {
        guard Task.isCancelled == false,
              DeleteAllDataService.hasPendingLocalReset == false,
              heavyStoreWorkMayRunInCurrentAppState,
              let container = container ?? preparedContainer else { return false }
        for feed in requestedFeeds {
            let key = PodcastFeedIdentity.normalizedFeedURLString(feed)
            let priority = requestedPriority ?? .otherReference
            if let pending = pendingHydrationRequests[key], pending.priority <= priority { continue }
            pendingHydrationRequests[key] = (feed, priority)
        }
        if ignoresFailureBackoff { hydrationIgnoresFailureBackoff = true }
        if let subscriptionHydrationTask {
            subscriptionHydrationRerunRequested = true
            return await Self.awaitHydration(
                subscriptionHydrationTask,
                cancellingOnExit: subscriptionHydrationUsesBackgroundGrant && isRunningBackgroundProcessingTask
            )
        }
        let runID = UUID()
        let usesGrant = isRunningBackgroundProcessingTask
        subscriptionHydrationRunID = runID
        subscriptionHydrationUsesBackgroundGrant = usesGrant
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            var refreshed = false
            var rounds = 0
            // A request that arrived while the finished run handed the importer
            // back is served by one more round instead of being stranded.
            repeat {
                rounds += 1
                self.subscriptionHydrationRerunRequested = false
                if await self.runSubscriptionHydration(in: container, reason: reason) {
                    refreshed = true
                }
            } while (self.pendingHydrationRequests.isEmpty == false || self.subscriptionHydrationRerunRequested)
                && rounds < 4
                && Task.isCancelled == false
                && self.heavyStoreWorkMayRunInCurrentAppState
            // Cleared in the same main-actor job as the pool's last check, so a
            // request arriving afterwards starts a fresh run instead of joining
            // a finished one.
            if self.subscriptionHydrationRunID == runID {
                self.subscriptionHydrationTask = nil
                self.subscriptionHydrationRunID = nil
                self.subscriptionHydrationUsesBackgroundGrant = false
            }
            self.refreshLibraryBootstrap()
            return refreshed
        }
        subscriptionHydrationTask = task
        return await Self.awaitHydration(task, cancellingOnExit: usesGrant)
    }

    /// Scene lifecycle owns foreground work. A short-lived requester must
    /// not cancel the shared pool, while expiration of a processing grant
    /// still stops that grant's network work.
    private static func awaitHydration(_ task: Task<Bool, Never>, cancellingOnExit: Bool) async -> Bool {
        guard cancellingOnExit else { return await task.value }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Referenced feeds can write local episode metadata outside the normal
    /// refresh coordinator. Wait for those writes before clearing either store.
    private func stopSubscriptionHydrationForReset() async {
        subscriptionHydrationTask?.cancel()
        _ = await subscriptionHydrationTask?.value
        pendingHydrationRequests.removeAll()
        requestedFeedBackoff.removeAll()
        hydrationIgnoresFailureBackoff = false
    }

    // MARK: First-device bootstrap (#562)

    private func startConnectivityMonitoring() {
        LibraryConnectivityMonitor.shared.startIfNeeded { [weak self] in
            self?.resumeHydrationAfterConnectivityRecovery()
        }
    }

    /// A UserState CloudKit setup or import event finished.
    func noteBootstrapCloudKitEvent(isImport: Bool, succeeded: Bool) {
        if succeeded == false {
            bootstrapImportFailed = true
        } else if isImport {
            bootstrapImportFailed = false
            if isAwaitingFirstCloudImport { StoreSplitImportCursorStore.reset() }
            UserDefaults.standard.set(true, forKey: Self.bootstrapImportedKey)
            LibraryRestoreTimings.reached(.fullImportFinished)
            // From here on UserState itself is complete.
            bootstrapCloudState = nil
            // The import event starts the applying pass itself; the watch only
            // repeats it when that one could not run or finish.
            bootstrapApplyAttempts = 0
            bootstrapApplyRetryAt = .now.addingTimeInterval(LibraryRestoreRetry.delay(afterAttempts: 0))
            watchInitialRestoreIfNeeded()
        }
        bootstrapICloudAvailable = nil
        refreshLibraryBootstrap()
    }

    private func noteBootstrapSubscriptionsReconciled() {
        UserDefaults.standard.set(true, forKey: Self.bootstrapReconciledKey)
        LibraryRestoreTimings.reached(.fullImportApplied)
        refreshLibraryBootstrap()
    }

    /// An import that arrived just before the app quit still needs its first
    /// pass; don't wait for another CloudKit event.
    func reconcileInitialRestoreIfNeeded() async {
        guard LibraryBootstrapMonitor.shared.isInitialRestorePending,
              UserDefaults.standard.bool(forKey: Self.bootstrapImportedKey),
              UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey) == false else { return }
        _ = await performSplitStoreReconcile(
            force: true,
            refreshMissingFeeds: true,
            reason: "initial_restore"
        )
    }

    /// Recomputes the bootstrap phase. Does nothing once the first restore is
    /// over; bursts of triggers coalesce into one more pass.
    func refreshLibraryBootstrap() {
        guard isRuntimeGraphFixture == false,
              LibraryBootstrapMonitor.shared.isInitialRestorePending else { return }
        bootstrapRefreshRequested = true
        guard bootstrapRefreshTask == nil else { return }
        bootstrapRefreshTask = Task { [weak self] in
            while let self, self.bootstrapRefreshRequested {
                self.bootstrapRefreshRequested = false
                await self.updateLibraryBootstrap()
            }
            self?.bootstrapRefreshTask = nil
        }
    }

    private var isFetchingBootstrapFeeds: Bool {
        libraryFillTask != nil || subscriptionHydrationTask != nil || bootstrapKickTask != nil
    }

    private func updateLibraryBootstrap() async {
        if bootstrapICloudAvailable == nil {
            let status = try? await CKContainer(identifier: DeleteAllDataService.cloudContainerID)
                .accountStatus()
            bootstrapICloudAvailable = status != .noAccount && status != .restricted
        }
        var inputs = LibraryBootstrapPhase.Inputs()
        var progress = LibraryRestoreProgress.Inputs()
        progress.expectation = bootstrapReference.expectation
        progress.episodeStates = bootstrapArrival.episodeStates
        progress.historyEntries = bootstrapArrival.historyEntries
        let isRestoredFromCloudState = hasRestoredCloudState
        progress.hasFinishedImport = UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey)
        progress.hasAllSubscriptions = bootstrapHasAppliedSubscriptions
        if bootstrapCloudState != nil || isRestoredFromCloudState {
            // iCloud's own totals beat what another device last reported.
            progress.expectation.upNext = bootstrapCloudActiveUpNext
            progress.expectation.subscriptions = bootstrapCloudActiveSubscriptions
            if bootstrapHasCloudEpisodeStates {
                progress.expectation.episodeStates = bootstrapCloudArrival.episodeStates
                progress.episodeStates = bootstrapCloudArrival.episodeStates
            }
        }
        inputs.isICloudAvailable = bootstrapICloudAvailable ?? true
        // Restored from the direct read: the import still has to be applied, so
        // the restore stays pending, but the user has nothing to wait for.
        inputs.hasImportedUserState = UserDefaults.standard.bool(forKey: Self.bootstrapImportedKey)
            && isRestoredFromCloudState == false
        inputs.hasRestoredCloudState = isRestoredFromCloudState
        inputs.didImportFail = bootstrapImportFailed
        inputs.isOffline = LibraryRestoreMonitor.shared.isOffline

        if runtimeStoreReadiness == .ready, let runtime = preparedContainer {
            let userState = restoreStateContainer
            let wasFetching = isFetchingBootstrapFeeds
            let counts = await Task.detached(priority: .utility) {
                () -> (total: Int, due: Int, upNext: PlaylistRestoreFacts) in
                let total = ((try? ModelContext(runtime).fetch(FetchDescriptor<Podcast>())) ?? [])
                    .filter { $0.metaData?.isSubscribed == true }
                    .count
                // Failed and login-required feeds are not due: they are done here.
                let due = SubscriptionHydrationScheduler.dueFeeds(in: runtime, limit: .max).count
                let upNext = PlaylistRestoreFacts.read(
                    playlistSyncID: Playlist.upNextMembershipID, library: runtime, userState: userState
                )
                return (total, due, upNext)
            }.value
            progress.podcasts = counts.total
            progress.loadedPodcasts = max(0, counts.total - counts.due)
            progress.savedUpNext = counts.upNext.referenceCount
            progress.playableUpNext = counts.upNext.resolvedCount
            if counts.upNext.referenceCount > 0 { LibraryRestoreTimings.reached(.upNextRestored) }
            if counts.upNext.resolvedCount > 0 { LibraryRestoreTimings.reached(.firstEpisodePlayable) }
            if progress.loadedPodcasts > 0 { LibraryRestoreTimings.reached(.firstPodcastLoaded) }
            if bootstrapCloudState != nil || progress.hasFinishedImport,
               counts.upNext.referenceCount > 0,
               counts.upNext.resolvedCount >= counts.upNext.referenceCount {
                LibraryRestoreTimings.reached(.upNextPlayable)
            }
            inputs.totalFeeds = counts.total
            inputs.completedFeeds = max(0, counts.total - counts.due)
            if isRestoredFromCloudState
                || (inputs.hasImportedUserState && UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey)),
               wasFetching == false, isFetchingBootstrapFeeds == false {
                if isRestoredFromCloudState, bootstrapCloudProjectedPodcasts != counts.total - counts.due {
                    // The last podcasts still need their played state; the
                    // watch projects it and refreshes this again.
                } else if counts.due == 0
                    || bootstrapKickedDueCount.map({ counts.due >= $0 }) == true {
                    inputs.hasFinishedLoadingFeeds = true
                } else {
                    fetchRemainingBootstrapFeeds(dueCount: counts.due)
                }
            }
        }
        LibraryBootstrapMonitor.shared.update(
            progress: .derive(progress),
            isImportComplete: progress.hasFinishedImport || bootstrapCloudState != nil || isRestoredFromCloudState
        )
        LibraryBootstrapMonitor.shared.update(inputs)
    }

    // MARK: Restoring while the first import runs

    /// The first iCloud import can take many minutes on an account with a long
    /// history, and Core Data reports it only once it is over. Until then
    /// UserState holds a growing, incomplete copy.
    private var isAwaitingFirstCloudImport: Bool {
        LibraryBootstrapMonitor.shared.isInitialRestorePending
            && bootstrapICloudAvailable != false
            && UserDefaults.standard.bool(forKey: Self.bootstrapImportedKey) == false
    }

    /// The records to restore from: everything iCloud holds when it could be
    /// read directly, otherwise whatever Core Data has imported.
    var restoreStateContainer: ModelContainer? {
        (isAwaitingFirstCloudImport ? bootstrapCloudState : nil) ?? preparedUserStateContainer
    }

    /// The directly fetched records are complete and have been projected once.
    /// Core Data's import keeps running in the background after that, and its
    /// records are applied once it is done.
    private var hasRestoredCloudState: Bool {
        LibraryBootstrapMonitor.shared.isInitialRestorePending
            && UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey) == false
            && bootstrapICloudAvailable != false
            && bootstrapHasCloudEpisodeStates && bootstrapCloudProjectedPodcasts != nil
    }

    /// The first import is complete but has not been applied to the library.
    private var isFirstImportUnapplied: Bool {
        LibraryBootstrapMonitor.shared.isInitialRestorePending
            && UserDefaults.standard.bool(forKey: Self.bootstrapImportedKey)
            && UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey) == false
    }

    private var isReceivingFirstCloudImport: Bool {
        isAwaitingFirstCloudImport
            && hasRestoredCloudState == false
            && Date.now.timeIntervalSince(bootstrapLastArrivalAt) < Self.bootstrapStallInterval
    }

    /// Counts and shows what arrives until the import has been applied. After
    /// that, feed commits refresh the progress themselves.
    private func watchInitialRestoreIfNeeded() {
        guard isRuntimeGraphFixture == false, bootstrapWatchTask == nil,
              isWatchingInitialRestore else { return }
        bootstrapLastArrivalAt = .now
        bootstrapWatchTask = Task(priority: .utility) { [weak self] in
            let changes = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.bootstrapReferenceNeedsReload = true }
            }
            defer { NotificationCenter.default.removeObserver(changes) }
            while let self, self.isWatchingInitialRestore, Task.isCancelled == false {
                if self.heavyStoreWorkMayRunInCurrentAppState { await self.noteArrivingUserState() }
                try? await Task.sleep(for: Self.bootstrapWatchInterval)
            }
            self?.bootstrapWatchTask = nil
        }
    }

    /// Without an iCloud account the phase settles while the restore stays
    /// pending; there is nothing to wait for then.
    private var isWatchingInitialRestore: Bool {
        LibraryBootstrapMonitor.shared.isInitialRestorePending
            && (LibraryBootstrapMonitor.shared.phase.isRestoring || isFirstImportUnapplied)
            && UserDefaults.standard.bool(forKey: Self.bootstrapReconciledKey) == false
    }

    /// The applying pass steps aside for an iCloud upload, another pass or the
    /// background. Nothing else would start it again while the app stays open.
    private func retryApplyingFirstImportIfNeeded() async {
        guard isFirstImportUnapplied, userStateImportTask == nil,
              Date.now >= bootstrapApplyRetryAt else { return }
        bootstrapApplyAttempts += 1
        await reconcileInitialRestoreIfNeeded()
        guard isFirstImportUnapplied else { return }
        bootstrapApplyRetryAt = .now.addingTimeInterval(
            LibraryRestoreRetry.delay(afterAttempts: bootstrapApplyAttempts)
        )
        CrashBreadcrumbs.shared.record(
            "initial_restore_apply_retry_pending",
            details: "attempt=\(bootstrapApplyAttempts),reason=\(pendingSplitStoreWorkReason ?? "none")"
        )
    }

    private func noteArrivingUserState() async {
        if bootstrapReferenceNeedsReload || bootstrapReference.isEmpty {
            bootstrapReferenceNeedsReload = false
            let reference = await Task.detached(priority: .utility) { LibraryRestoreReference.load() }.value
            let changed = reference.expectation != bootstrapReference.expectation
            bootstrapReference = reference
            LibraryBootstrapMonitor.shared.show(savedUpNext: reference.savedUpNext)
            if changed { refreshLibraryBootstrap() }
        }
        guard runtimeStoreReadiness == .ready, let userState = preparedUserStateContainer else { return }
        let arrival = await Task.detached(priority: .utility) {
            LibraryRestoreArrival.read(userState: userState)
        }.value
        if arrival != bootstrapArrival {
            bootstrapArrival = arrival
            bootstrapLastArrivalAt = .now
            bootstrapDidLoadFeedsAfterStall = false
            refreshLibraryBootstrap()
        }
        await retryApplyingFirstImportIfNeeded()
        guard isAwaitingFirstCloudImport else { return }
        startCloudStateFetchIfNeeded()
        if bootstrapCloudState != nil {
            await projectCloudStateIfNeeded()
            return
        }
        if arrival.membership != bootstrapProjectedMembership, arrival.membership.isEmpty == false,
           await projectArrivingMembership() {
            bootstrapProjectedMembership = arrival.membership
        }
        // Nothing new for a while: load the podcasts that are already known.
        if isReceivingFirstCloudImport == false, bootstrapDidLoadFeedsAfterStall == false {
            bootstrapDidLoadFeedsAfterStall = true
            Task(priority: .utility) { [weak self] in
                _ = await self?.hydratePendingSubscriptions(reason: "initial_restore_stalled")
            }
        }
    }

    private func startCloudStateFetchIfNeeded() {
        guard bootstrapCloudTask == nil, bootstrapHasCloudEpisodeStates == false,
              bootstrapCloudAttempts < Self.bootstrapCloudMaximumAttempts,
              Date.now >= bootstrapCloudRetryAt,
              LibraryRestoreMonitor.shared.isOffline == false,
              StoreDevelopmentConfiguration.userStateCloudSyncEnabled else { return }
        bootstrapCloudAttempts += 1
        bootstrapCloudTask = Task(priority: .userInitiated) { [weak self] in
            await self?.fetchCloudState()
            self?.bootstrapCloudTask = nil
        }
    }

    private func fetchCloudState() async {
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed(),
              DeleteAllDataService.hasPendingLocalReset == false else { return }
        let startedAt = ContinuousClock.now
        LibraryRestoreTimings.reached(.cloudRequestStarted)
        do {
            if bootstrapCloudState == nil {
                let state = try Self.makeUserStateContainer(isStoredInMemoryOnly: true)
                try await Task.detached(priority: .userInitiated) {
                    try await CloudUserStateFetch.fetchMembership(into: state)
                }.value
                let arrival = LibraryRestoreArrival.read(userState: state)
                guard arrival.membership.isEmpty == false else {
                    // Nothing there: leave the ordinary import in charge.
                    bootstrapCloudAttempts = Self.bootstrapCloudMaximumAttempts
                    CrashBreadcrumbs.shared.record("initial_restore_cloud_fetch_empty")
                    return
                }
                guard isAwaitingFirstCloudImport else { return }
                adoptCloudState(state)
            }
            guard let state = bootstrapCloudState else { return }
            try await Task.detached(priority: .userInitiated) {
                try await CloudUserStateFetch.fetchEpisodeStates(into: state)
            }.value
            guard isAwaitingFirstCloudImport else { return }
            bootstrapCloudArrival = LibraryRestoreArrival.read(userState: state)
            bootstrapHasCloudEpisodeStates = true
            LibraryRestoreTimings.reached(.episodeStatesReceived)
            // Project again, now with played state and positions.
            bootstrapCloudProjectedPodcasts = nil
            refreshLibraryBootstrap()
            CrashBreadcrumbs.shared.record(
                "initial_restore_cloud_fetch_finished",
                details: "subscriptions=\(bootstrapCloudArrival.membership.subscriptions),entries=\(bootstrapCloudArrival.membership.playlistEntries),episode_states=\(bootstrapCloudArrival.episodeStates),duration_ms=\(LibraryRestoreSignposts.milliseconds(startedAt.duration(to: .now)))"
            )
        } catch {
            let code = (error as? CKError)?.code
            // Not queryable in this schema: trying again won't change that.
            if code == .invalidArguments || code == .serverRejectedRequest {
                bootstrapCloudAttempts = Self.bootstrapCloudMaximumAttempts
            }
            let retryAfter = (error as? CKError)?.retryAfterSeconds ?? Double(bootstrapCloudAttempts) * 5
            bootstrapCloudRetryAt = .now.addingTimeInterval(retryAfter)
            CrashBreadcrumbs.shared.record(
                "initial_restore_cloud_fetch_failed",
                details: "ck_code=\(code.map { String($0.rawValue) } ?? "none"),attempt=\(bootstrapCloudAttempts),has_membership=\(bootstrapCloudState != nil)"
            )
        }
    }

    private func adoptCloudState(_ state: ModelContainer) {
        let context = ModelContext(state)
        bootstrapCloudActiveSubscriptions = Set(
            ((try? context.fetch(FetchDescriptor<SubscriptionSync>())) ?? [])
                .filter(\.isSubscribed)
                .map { URL(string: $0.feedURL).map(PodcastFeedIdentity.normalizedFeedURLString) ?? $0.feedURL }
        ).count
        let upNextIDs: Set<String> = [Playlist.upNextMembershipID]
        bootstrapCloudActiveUpNext = ((try? PlaylistMembershipResolver.records(aliasIDs: upNextIDs, in: context))
            .map { PlaylistMembershipResolver.effectiveMembership(playlistEntries: $0, aliasIDs: upNextIDs).count }) ?? 0
        bootstrapCloudArrival = LibraryRestoreArrival.read(userState: state)
        bootstrapCloudState = state
        LibraryRestoreTimings.reached(.membershipReceived)
        bootstrapCloudProjectedPodcasts = nil
        LibraryRestoreMonitor.shared.membershipPublished()
        refreshLibraryBootstrap()
    }

    /// Projects the fetched records, and again whenever more podcasts have
    /// episodes that those records can refer to.
    private func projectCloudStateIfNeeded() async {
        guard let state = bootstrapCloudState, let library = preparedContainer,
              let userState = preparedUserStateContainer else { return }
        let loaded = await Task.detached(priority: .utility) {
            ((try? ModelContext(library).fetch(FetchDescriptor<Podcast>())) ?? [])
                .filter { $0.metaData?.isSubscribed == true }.count
                - SubscriptionHydrationScheduler.dueFeeds(in: library, limit: .max).count
        }.value
        guard bootstrapCloudProjectedPodcasts != loaded else { return }
        // While podcasts are still loading, one pass covers several of them.
        if bootstrapCloudProjectedPodcasts != nil, isFetchingBootstrapFeeds,
           Date.now.timeIntervalSince(bootstrapCloudProjectedAt) < 10 { return }
        do {
            try await Task.detached(priority: .utility) {
                try CloudUserStateFetch.addLocalChanges(from: userState, to: state)
            }.value
        } catch { return }
        if await projectArrivingMembership() {
            bootstrapCloudProjectedPodcasts = loaded
            bootstrapCloudProjectedAt = .now
            bootstrapHasAppliedSubscriptions = true
            refreshLibraryBootstrap()
        }
    }

    /// The part of an importer pass that is safe on incomplete data: it adds
    /// subscriptions and playlist entries, never infers a removal, seeds
    /// nothing, and saves no cursor. The complete pass after the import reads
    /// every record again.
    nonisolated static func applyArrivingMembership(
        library: ModelContainer,
        userState: ModelContainer,
        includesEpisodeStates: Bool = false
    ) async -> StoreSplitUserStateImportResult {
        await StoreSplitUserStateImporter.apply(
            legacyContainer: library,
            userStateContainer: userState,
            projectListeningHistoryToLegacy: false,
            continuesDuringPlayback: true,
            changedStreams: includesEpisodeStates
                ? [.subscriptions, .playlists, .playlistEntries, .episodeState]
                : [.subscriptions, .playlists, .playlistEntries],
            cursorSuiteName: nil,
            preparesPlaylistMembership: false
        )
    }

    private func projectArrivingMembership() async -> Bool {
        // The first library build has to finish on the empty library before
        // podcasts are added; it treats every episode it loads as old.
        if StoreRuntimeProjection.isLibraryBackfillPending { await runLibraryBackfillIfNeeded() }
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed(),
              Task.isCancelled == false,
              isAwaitingFirstCloudImport,
              heavyStoreWorkMayRunInCurrentAppState,
              runtimeStoreReadiness == .ready,
              StoreRuntimeProjection.isLibraryBackfillPending == false,
              StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false,
              StoreDevelopmentConfiguration.userStateImportEnabled,
              compatibilityProjectionTask == nil,
              isLegacyUserStateCopyPending == false,
              DeleteAllDataService.hasPendingLocalReset == false,
              userStateImportTask == nil,
              hydrationPublishApplyTask == nil,
              let library = preparedContainer,
              let userState = restoreStateContainer else { return false }
        let hasCompleteMembership = bootstrapCloudState != nil
        let includesEpisodeStates = hasCompleteMembership && bootstrapHasCloudEpisodeStates
        let startedAt = ContinuousClock.now
        let task = Task {
            await self.withUserStateImportAssertion {
                await Self.applyArrivingMembership(
                    library: library, userState: userState, includesEpisodeStates: includesEpisodeStates
                )
            }
        }
        userStateImportTask = task
        let result = await StoreSplitTaskCancellation.awaitValue(of: task)
        if userStateImportTask == task { userStateImportTask = nil }
        guard result.failed == 0, result.interruptedByPlayback == false else { return false }
        LibraryRestoreTimings.finished(.apply, since: startedAt)
        if includesEpisodeStates { LibraryRestoreTimings.reached(.episodeStatesApplied) }

        if result.subscriptionsApplied > 0 {
            await fillUnreadSubscriptionDetails()
            NotificationCenter.default.post(name: .userStateSubscriptionsDidProject, object: nil)
        }
        recordUnresolvedPlaylistFeeds(result.playlistFeedsToBootstrap)
        LibraryRestoreMonitor.shared.membershipPublished()
        if result.didChangePlaylistProjection {
            NotificationCenter.default.post(name: .splitRuntimeDidHydrate, object: nil)
        }
        refreshLibraryBootstrap()
        CrashBreadcrumbs.shared.record(
            "initial_restore_partial_projection",
            details: "subscriptions=\(result.subscriptionsApplied),entries=\(result.playlistEntriesApplied),pending_feeds=\(result.playlistFeedsToBootstrap.count)"
        )

        // Every subscription is known, so no feed can be mistaken for an
        // unsubscribed one.
        let feeds = hasCompleteMembership
            ? result.playlistFeedsToBootstrap
            : await playlistFeedsReadyToLoad(result.playlistFeedsToBootstrap, in: library)
        if feeds.isEmpty == false {
            Task(priority: .utility) { [weak self] in
                _ = await self?.hydratePendingSubscriptions(
                    requestedFeeds: feeds, requestedPriority: .queue, reason: "initial_restore_arriving"
                )
            }
        }
        return true
    }

    /// A feed whose subscription is still on its way must not be loaded as an
    /// unsubscribed one: its new episodes would never reach the Inbox. The
    /// published subscription list tells the two apart.
    private func playlistFeedsReadyToLoad(_ feeds: [URL], in library: ModelContainer) async -> [URL] {
        let manifest = bootstrapReference.manifest
        return await Task.detached(priority: .utility) {
            let subscribed = ((try? ModelContext(library).fetch(FetchDescriptor<Podcast>())) ?? [])
                .filter { $0.metaData?.isSubscribed == true }
                .compactMap(\.feed)
            let listed = manifest?.entries.compactMap { URL(string: $0.feedURL) }
            return LibraryRestoreFeedSelection.ready(feeds, subscribed: subscribed, listed: listed)
        }.value
    }

    private func fillUnreadSubscriptionDetails() async {
        guard let manifest = bootstrapReference.manifest, let library = preparedContainer else { return }
        await SubscriptionManifestModelActor(modelContainer: library).fillUnreadSubscriptionDetails(from: manifest)
    }

    /// Publishes the preview another device shows while it restores. Coalesces
    /// bursts of queue changes and never runs on a device still restoring.
    func scheduleRestoreSnapshotPublish() {
        guard restoreSnapshotTask == nil, isRuntimeGraphFixture == false,
              LibraryBootstrapMonitor.shared.isInitialRestorePending == false else { return }
        restoreSnapshotTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.publishRestoreSnapshot()
            self?.restoreSnapshotTask = nil
        }
    }

    private func publishRestoreSnapshot() async {
        func mayPublish() -> Bool {
            LibraryBootstrapMonitor.shared.isInitialRestorePending == false
                && StoreDevelopmentConfiguration.userStateCloudSyncEnabled
                && isLegacyUserStateCopyPending == false
                && runtimeStoreReadiness == .ready
                && DeleteAllDataService.hasPendingLocalReset == false
                && DeleteAllDataService.hasPendingCloudReset == false
        }
        guard mayPublish(), heavyStoreWorkMayRunInCurrentAppState,
              let library = preparedContainer,
              let userState = preparedUserStateContainer else { return }
        let generation = DeleteAllDataService.appliedGeneration
        let snapshot = await Task.detached(priority: .utility) {
            try? LibraryRestoreSnapshot.make(library: library, userState: userState, resetGeneration: generation)
        }.value
        guard let snapshot, mayPublish(), generation == DeleteAllDataService.appliedGeneration else { return }
        await Task.detached(priority: .utility) { LibraryRestoreSnapshotStore.publish(snapshot) }.value
    }

    /// One run is capped, so a large library needs more than one.
    private func fetchRemainingBootstrapFeeds(dueCount: Int) {
        guard heavyStoreWorkMayRunInCurrentAppState,
              StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false else { return }
        bootstrapKickedDueCount = dueCount
        bootstrapKickTask = Task(priority: .utility) { [weak self] in
            if StoreRuntimeProjection.isLibraryBackfillPending {
                await self?.runLibraryBackfillIfNeeded()
            }
            await self?.hydratePendingSubscriptionsWhenReady(reason: "initial_restore")
            self?.bootstrapKickTask = nil
            self?.refreshLibraryBootstrap()
        }
    }

    /// The first library build publishes queue entries as their feeds arrive.
    private func libraryFillFinished(
        feed: URL,
        priority: SubscriptionHydrationScheduler.Priority,
        succeeded: Bool,
        startedAt: ContinuousClock.Instant
    ) {
        if succeeded, priority.unblocksPlaylistMembership {
            scheduleHydrationPublish(
                feedKey: PodcastFeedIdentity.normalizedFeedURLString(feed),
                runStartedAt: startedAt
            )
        }
        if succeeded, priority == .currentEpisode { followRemotePlaybackDuringRestore() }
        refreshLibraryBootstrap()
    }

    private func followRemotePlaybackDuringRestore() {
        guard LibraryBootstrapMonitor.shared.phase.isRestoring else { return }
        Task { await Player.shared.followRemotePlaybackSessionIfNeeded() }
    }

    /// Launch, foreground and connectivity trigger. Cheap when nothing is due:
    /// the selection reads only library podcast metadata.
    private func hydratePendingSubscriptionsWhenReady(
        reason: String,
        ignoresFailureBackoff: Bool = false
    ) async {
        guard runtimeStoreReadiness == .ready,
              isRuntimeGraphFixture == false,
              StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false else { return }
        guard await hydratePendingSubscriptions(
            reason: reason,
            ignoresFailureBackoff: ignoresFailureBackoff
        ), Task.isCancelled == false else { return }
        // New episodes may resolve synced state and queue references that the
        // last import left unresolved (their cursors stayed uncommitted).
        _ = await performSplitStoreReconcile(
            force: true,
            refreshMissingFeeds: false,
            reason: "subscription_hydration"
        )
    }

    /// Connectivity came back: resume feeds that failed while offline without
    /// waiting out their backoff. At most once every two minutes.
    private func resumeHydrationAfterConnectivityRecovery() {
        let now = Date()
        if let last = lastConnectivityHydrationAt, now.timeIntervalSince(last) < 120 { return }
        lastConnectivityHydrationAt = now
        bootstrapKickedDueCount = nil
        Task(priority: .utility) { [weak self] in
            await self?.runLibraryBackfillIfNeeded()
            await self?.hydratePendingSubscriptionsWhenReady(
                reason: "connectivity_restored",
                ignoresFailureBackoff: true
            )
        }
    }

    /// Retry from Settings → iCloud Sync: fetch every due never-fetched
    /// subscription now, skipping failure backoff (credential gates remain).
    func retryLibraryFill() async {
        requestedFeedBackoff.removeAll()
        CrashBreadcrumbs.shared.record("library_fill_user_retry")
        await hydratePendingSubscriptionsWhenReady(reason: "user_retry_library", ignoresFailureBackoff: true)
    }

    private typealias HydrationItem = SubscriptionHydrationScheduler.WorkItem

    private enum HydrationOutcome: Sendable {
        case fetched(updated: Bool, milliseconds: Int64)
        case failed(milliseconds: Int64)
        case cancelled
    }

    /// One run of the bounded worker pool. Returns whether any feed was fetched.
    private func runSubscriptionHydration(in container: ModelContainer, reason: String) async -> Bool {
        let startedAt = ContinuousClock.now
        let userState = restoreStateContainer
        let priorities: SubscriptionHydrationScheduler.ReferencePriorities = await Task.detached(
            priority: .utility
        ) {
            userState.map { SubscriptionHydrationScheduler.referencePriorities(userState: $0) }
                ?? SubscriptionHydrationScheduler.ReferencePriorities()
        }.value
        let concurrency = isRunningBackgroundProcessingTask
            ? 1
            : SubscriptionHydrationScheduler.foregroundConcurrency()
        var attempted = Set<String>()
        var explicitQueue: [HydrationItem] = []
        var stubBuffer: [HydrationItem] = []
        var stubsExhausted = false
        var stubsSelected = 0
        var requestsTaken = 0
        var succeeded = 0
        var failed = 0
        var didRefreshAny = false
        var announcedStart = false
        let monitor = LibraryRestoreMonitor.shared

        func drainRequests(now: Date) {
            let requests = pendingHydrationRequests
            pendingHydrationRequests.removeAll()
            let ignoresBackoff = hydrationIgnoresFailureBackoff
            guard requests.isEmpty == false else { return }
            for (key, request) in requests.sorted(by: { $0.key < $1.key }) {
                guard attempted.contains(key) == false else { continue }
                if ignoresBackoff == false,
                   let backoff = requestedFeedBackoff[key], now < backoff.retryAfter {
                    continue
                }
                let priority = min(request.priority, priorities.priority(for: request.feed) ?? .otherReference)
                SubscriptionHydrationScheduler.enqueueExplicitRequest(
                    HydrationItem(key: key, feed: request.feed, explicit: true, priority: priority),
                    in: &explicitQueue, stubs: &stubBuffer
                )
            }
            explicitQueue.sort { $0.priority == $1.priority ? $0.key < $1.key : $0.priority < $1.priority }
        }

        func takeExplicit(now: Date) -> HydrationItem? {
            guard let head = explicitQueue.first,
                  requestsTaken < Self.maximumRequestedHydrationFeedsPerRun,
                  head.priority <= (stubBuffer.first?.priority ?? .subscriptionStub) else { return nil }
            explicitQueue.removeFirst()
            requestsTaken += 1
            attempted.insert(head.key)
            requestedFeedBackoff[head.key] = .attempt(previous: requestedFeedBackoff[head.key], now: now)
            return head
        }

        func next() async -> HydrationItem? {
            let now = Date()
            drainRequests(now: now)
            if subscriptionHydrationRerunRequested {
                subscriptionHydrationRerunRequested = false
                stubsExhausted = false
            }
            // Explicit requests outrank buffered stubs unless a stub is more
            // urgent (a queue feed that is also a never-fetched subscription).
            if let head = takeExplicit(now: now) { return head }
            if stubBuffer.isEmpty, stubsExhausted == false,
               stubsSelected < Self.maximumSubscriptionHydrationStubsPerRun,
               // The first library build fetches every subscription itself.
               StoreRuntimeProjection.isLibraryBackfillPending == false,
               // Wait for the episode state that is still arriving, so played
               // episodes don't show up in the Inbox first.
               isReceivingFirstCloudImport == false {
                let excluded = attempted.union(explicitQueue.map(\.key))
                let limit = min(
                    Self.subscriptionHydrationStubBatch,
                    Self.maximumSubscriptionHydrationStubsPerRun - stubsSelected
                )
                let ignoresBackoff = hydrationIgnoresFailureBackoff
                let stubs = await Task.detached(priority: .utility) {
                    SubscriptionHydrationScheduler.dueFeeds(
                        in: container,
                        excluding: excluded,
                        limit: limit,
                        now: now,
                        priorities: priorities,
                        ignoresFailureBackoff: ignoresBackoff
                    )
                }.value
                if stubs.count < limit { stubsExhausted = true }
                stubsSelected += stubs.count
                stubBuffer = stubs.map {
                    HydrationItem(
                        key: PodcastFeedIdentity.normalizedFeedURLString($0),
                        feed: $0,
                        explicit: false,
                        priority: priorities.priority(for: $0) ?? .subscriptionStub
                    )
                }.filter { excluded.contains($0.key) == false }
                // A request may have arrived during the selection.
                drainRequests(now: Date())
                if let head = takeExplicit(now: Date()) { return head }
            }
            guard stubBuffer.isEmpty == false else { return nil }
            let stub = stubBuffer.removeFirst()
            attempted.insert(stub.key)
            return stub
        }

        func announceIfNeeded(_ item: HydrationItem) {
            guard announcedStart == false else { return }
            announcedStart = true
            monitor.hydrationStarted()
            let backlog = explicitQueue.filter { $0.priority.unblocksPlaylistMembership }.count
                + (item.priority.unblocksPlaylistMembership ? 1 : 0)
            LibraryRestoreSignposts.runStarted(
                requested: explicitQueue.count + (item.explicit ? 1 : 0),
                priorityBacklog: backlog,
                concurrency: concurrency
            )
            CrashBreadcrumbs.shared.record(
                "subscription_hydration_run_started",
                details: "reason=\(reason),priority_backlog=\(backlog),concurrency=\(concurrency)"
            )
        }

        await SubscriptionHydrationScheduler.runBounded(
            maxConcurrent: concurrency,
            next: { () async -> HydrationItem? in
                guard let item = await next() else { return nil }
                announceIfNeeded(item)
                monitor.feedStarted(key: item.key)
                return item
            },
            shouldContinue: { [weak self] in
                Task.isCancelled == false && DeleteAllDataService.hasPendingLocalReset == false
                    && (self?.heavyStoreWorkMayRunInCurrentAppState ?? false)
            },
            operation: { @Sendable (item: HydrationItem) async -> HydrationOutcome in
                let feedStartedAt = ContinuousClock.now
                do {
                    let actor = PodcastModelActor(modelContainer: container)
                    // The queue or resume target may point at a feed that isn't
                    // subscribed, which the ordinary refresh skips (#562).
                    var updated = false
                    if item.explicit, item.priority.unblocksPlaylistMembership {
                        updated = try await actor.importReferencedFeed(item.feed)
                    }
                    if updated == false {
                        updated = try await actor
                            .updatePodcast(item.feed, policy: .validatedImport, silent: true)
                    }
                    return .fetched(
                        updated: updated,
                        milliseconds: LibraryRestoreSignposts.milliseconds(feedStartedAt.duration(to: .now))
                    )
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    // The fetch recorded its failure on the podcast's metadata,
                    // which is the durable backoff for the next stub selection.
                    return .failed(
                        milliseconds: LibraryRestoreSignposts.milliseconds(feedStartedAt.duration(to: .now))
                    )
                }
            },
            completed: { (item: HydrationItem, outcome: HydrationOutcome) in
                monitor.feedFinished(key: item.key)
                switch outcome {
                case .fetched(_, let milliseconds):
                    didRefreshAny = true
                    succeeded += 1
                    LibraryRestoreSignposts.feedFinished(
                        priority: item.priority.rawValue, succeeded: true, milliseconds: milliseconds
                    )
                    LibraryRestoreTimings.finished(.podcastFeed, milliseconds: milliseconds)
                    if item.explicit || item.priority.unblocksPlaylistMembership {
                        scheduleHydrationPublish(feedKey: item.key, runStartedAt: startedAt)
                    }
                    if item.priority == .currentEpisode { followRemotePlaybackDuringRestore() }
                case .failed(let milliseconds):
                    failed += 1
                    if item.explicit {
                        requestedFeedBackoff[item.key] = .next(
                            after: requestedFeedBackoff[item.key], now: Date()
                        )
                    }
                    LibraryRestoreSignposts.feedFinished(
                        priority: item.priority.rawValue, succeeded: false, milliseconds: milliseconds
                    )
                    LibraryRestoreTimings.finished(.failedPodcastFeed, milliseconds: milliseconds)
                case .cancelled:
                    // Not an outcome of the feed; the next trigger retries it.
                    if item.explicit { requestedFeedBackoff.removeValue(forKey: item.key) }
                }
                refreshLibraryBootstrap()
            }
        )

        hydrationIgnoresFailureBackoff = false
        // Requests beyond the per-run cap (or left by cancellation) wait for
        // the next trigger rather than being dropped.
        for item in explicitQueue {
            if let pending = pendingHydrationRequests[item.key], pending.priority <= item.priority { continue }
            pendingHydrationRequests[item.key] = (item.feed, item.priority)
            requestedFeedBackoff.removeValue(forKey: item.key)
        }
        if announcedStart {
            // Hand the importer back to its owner without overlap: the caller
            // re-runs the import (or a reconcile) right after this returns.
            hydrationPublishTask?.cancel()
            hydrationPublishTask = nil
            hydrationPublishRunID = nil
            _ = await hydrationPublishApplyTask?.value
            monitor.hydrationFinished()
            let elapsed = LibraryRestoreSignposts.milliseconds(startedAt.duration(to: .now))
            LibraryRestoreSignposts.runFinished(
                attempted: attempted.count, succeeded: succeeded, failed: failed, milliseconds: elapsed
            )
            CrashBreadcrumbs.shared.record(
                "subscription_hydration_run_finished",
                details: "reason=\(reason),attempted=\(attempted.count),succeeded=\(succeeded),failed=\(failed),duration_ms=\(elapsed)"
            )
        }
        return didRefreshAny
    }

    // MARK: Incremental publication (#483)

    /// The playlist-only projection an incremental publish runs: the same
    /// non-authoritative pass `reconcileSplitRuntimePlaylists` uses. It keeps
    /// UserState order and existing entries, never deletes for a missing
    /// episode, and leaves unresolved references in UserState and the ledger.
    nonisolated static func applyHydratedPlaylistMembership(
        runtime: ModelContainer,
        userState: ModelContainer,
        cache: ModelContainer?
    ) async -> StoreSplitUserStateImportResult {
        await StoreSplitUserStateImporter.apply(
            legacyContainer: runtime,
            userStateContainer: userState,
            cacheContainer: cache,
            authoritativePlaylists: false,
            projectListeningHistoryToLegacy: false,
            continuesDuringPlayback: true,
            changedStreams: [.playlistEntries],
            cursorSuiteName: nil,
            preparesPlaylistMembership: false
        )
    }

    private var hydrationFirstPlayableRecorded = false

    /// Coalesces referenced-feed commits into one playlist projection about
    /// every `hydrationPublishDebounce`. Pending feeds are kept across a
    /// skipped or cancelled publish; the import that follows hydration (or the
    /// post-hydration reconcile) projects anything still pending.
    private func scheduleHydrationPublish(feedKey: String, runStartedAt: ContinuousClock.Instant) {
        hydrationPublishPendingFeeds.insert(feedKey)
        guard hydrationPublishTask == nil else { return }
        let runID = UUID()
        hydrationPublishRunID = runID
        hydrationPublishTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.hydrationPublishRunID == runID {
                    self.hydrationPublishTask = nil
                    self.hydrationPublishRunID = nil
                }
            }
            while true {
                do {
                    try await Task.sleep(for: Self.hydrationPublishDebounce)
                } catch {
                    return
                }
                guard self.hydrationPublishRunID == runID,
                      self.hydrationPublishPendingFeeds.isEmpty == false,
                      !Task.isCancelled,
                      self.heavyStoreWorkMayRunInCurrentAppState else { return }
                if await self.publishHydratedPlaylistMembership(runStartedAt: runStartedAt) == false { return }
            }
        }
    }

    /// Projects playlist and queue references onto episodes that just arrived.
    /// Runs only when no other importer pass is writing: either nothing holds
    /// `userStateImportTask`, or its holder is parked waiting for hydration.
    private func publishHydratedPlaylistMembership(runStartedAt: ContinuousClock.Instant) async -> Bool {
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed(),
              !Task.isCancelled,
              heavyStoreWorkMayRunInCurrentAppState,
              runtimeStoreReadiness == .ready,
              compatibilityProjectionTask == nil,
              isLegacyUserStateCopyPending == false,
              DeleteAllDataService.hasPendingLocalReset == false,
              let runtime = preparedContainer,
              let userState = restoreStateContainer,
              hydrationPublishApplyTask == nil else { return false }
        let ownsImportSlot: Bool
        if userStateImportTask == nil {
            ownsImportSlot = true
        } else if userStateImportAwaitingHydration {
            ownsImportSlot = false
        } else {
            // Another importer pass is writing; it or the import that follows
            // hydration projects these feeds. Keep them pending.
            return false
        }
        let publishedFeeds = hydrationPublishPendingFeeds
        hydrationPublishPendingFeeds.removeAll()
        let cache = preparedCacheContainer
        let publishStartedAt = ContinuousClock.now
        let task = Task {
            await Self.applyHydratedPlaylistMembership(runtime: runtime, userState: userState, cache: cache)
        }
        hydrationPublishApplyTask = task
        if ownsImportSlot { userStateImportTask = task }
        let result = await StoreSplitTaskCancellation.awaitValue(of: task)
        if ownsImportSlot, userStateImportTask == task { userStateImportTask = nil }
        if hydrationPublishApplyTask == task { hydrationPublishApplyTask = nil }
        guard result.failed == 0, result.interruptedByPlayback == false else {
            // Nothing was lost: the references remain unresolved in UserState
            // and the follow-up import retries them.
            hydrationPublishPendingFeeds.formUnion(publishedFeeds)
            if result.playlistProjectionSuperseded {
                pendingSplitRuntimePlaylistReconciliation = true
                if PlaylistProjectionWriteFence.shared.snapshot() != nil {
                    resumePendingPlaylistProjection()
                }
            }
            return false
        }
        recordUnresolvedPlaylistFeeds(result.playlistFeedsToBootstrap)
        resumePendingPlaylistProjection()
        // A feed that was fetched yet still misses its referenced episode backs
        // off instead of being fetched again on the next trigger.
        let stillMissing = Set(result.playlistFeedsToBootstrap.map(PodcastFeedIdentity.normalizedFeedURLString))
        let now = Date()
        for key in publishedFeeds {
            if stillMissing.contains(key) {
                requestedFeedBackoff[key] = .next(after: requestedFeedBackoff[key], now: now)
            } else {
                requestedFeedBackoff.removeValue(forKey: key)
            }
        }
        LibraryRestoreSignposts.membershipPublished(
            applied: result.playlistEntriesApplied,
            unresolvedFeeds: stillMissing.count,
            milliseconds: LibraryRestoreSignposts.milliseconds(publishStartedAt.duration(to: .now))
        )
        if hydrationFirstPlayableRecorded == false,
           result.playlistEntriesApplied > 0,
           localDefaultQueueIsEmpty(in: runtime) == false {
            hydrationFirstPlayableRecorded = true
            LibraryRestoreSignposts.firstPlayable(
                millisecondsSinceRunStart: LibraryRestoreSignposts.milliseconds(runStartedAt.duration(to: .now))
            )
        }
        if result.didChangePlaylistProjection {
            NotificationCenter.default.post(name: .splitRuntimeDidHydrate, object: nil)
        }
        LibraryRestoreMonitor.shared.membershipPublished()
        followRemotePlaybackDuringRestore()
        return true
    }

    private func applySyncedUserStateIfPossible(
        authoritativePlaylists: Bool = false,
        refreshMissingFeeds: Bool = false
    ) async -> StoreSplitUserStateImportResult {
        let emptyResult = StoreSplitUserStateImportResult()
        func deferredResult() -> StoreSplitUserStateImportResult {
            var result = emptyResult
            result.failed = 1
            return result
        }
        guard DeleteAllDataService.hasPendingLocalReset == false else { return deferredResult() }
        // A launch reset-fence check that missed its deadline resolves first,
        // and the deferred cache-only copy finishes, before any import (#518).
        guard await DeleteAllDataService.awaitPortableStatePublicationAllowed() else {
            return deferredResult()
        }
        await awaitDeferredCacheMigrations()
        guard StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false else {
            return deferredResult()
        }
        guard StoreDevelopmentConfiguration.userStateImportEnabled else { return deferredResult() }
        guard StoreSplitMaintenancePolicy.shouldYieldForCloudKitExport(
            exportInProgress: cloudKitExportInProgress()
        ) == false else {
            pendingSplitStoreWorkReason = "waiting for CloudKit export to drain"
            return deferredResult()
        }
        if let userStateImportTask {
            _ = await userStateImportTask.value
        }
        guard Task.isCancelled == false,
              userStateImportTask == nil,
              hydrationPublishApplyTask == nil,
              cloudKitExportInProgress() == false else { return deferredResult() }
        guard let legacyContainer = preparedContainer,
              let userStateContainer = preparedUserStateContainer else {
            return deferredResult()
        }
        // Optional: while a historical cache is still open for migration, the
        // importer may read its retired local-settings/bookmark-detail rows.
        let cacheContainer = preparedCacheContainer
        let subscriptionCreationCutoff = bootstrapMode == .legacyUpgrade
            ? StoreCutoverState.localLibraryStartedAt
            : nil

        // Only a pass that starts after the import has seen its subscriptions.
        let startedAfterImport = UserDefaults.standard.bool(forKey: Self.bootstrapImportedKey)
        // iCloud does not deliver the first import in `updatedAt` order. A
        // cursor saved halfway through it would hide every older record that
        // arrives later, so such a pass must not leave one behind.
        let startedDuringFirstImport = isAwaitingFirstCloudImport
        // Listening while a new device restores must not hold the restore back.
        let continuesDuringPlayback = isFirstImportUnapplied
        defer {
            if startedDuringFirstImport { StoreSplitImportCursorStore.reset() }
        }

        // Each synchronized stream has its own cursor. Playback progress must
        // not unlock subscription, playlist, bookmark, preference, or history
        // projections, and a no-op CloudKit notification must not walk the whole
        // library again.
        let changeStamps: [StoreSplitUserStateStream: StoreSplitUserStateChangeSnapshot]
        do {
            changeStamps = try latestUserStateChangeStamps(userStateContainer)
        } catch {
            var result = emptyResult
            result.failed = 1
            CrashBreadcrumbs.shared.record("store_split_import_change_snapshot_failed")
            return result
        }
        let changedStreams = StoreSplitImportCursorStore.changedStreams(
            current: changeStamps,
            force: authoritativePlaylists
        )
        if changedStreams.isEmpty {
            CrashBreadcrumbs.shared.record(
                "store_split_user_state_import_skipped",
                details: "no_user_state_changes"
            )
#if DEBUG
            StoreSplitMigrationDebugLog.record(
                "reconcile skipped",
                details: "no UserState changes since the last import"
            )
#endif
            if startedAfterImport { noteBootstrapSubscriptionsReconciled() }
            return emptyResult
        }

        CrashBreadcrumbs.shared.record(
            "store_split_user_state_import_started",
            details: "streams=\(changedStreams.map(\.rawValue).sorted().joined(separator: ",")),authoritative_playlists=\(authoritativePlaylists),refresh_missing_feeds=\(refreshMissingFeeds)"
        )
        let task = Task {
            // The importer's SQLite write is the checkpoint-critical section, so
            // the background-task assertion is held ONLY around it: a mid-reconcile
            // backgrounding still reaches a safe checkpoint and releases the
            // shared-container lock (instead of 0xdead10cc). Network feed
            // bootstrapping is deliberately not covered by the assertion and is
            // skipped once the task is cancelled (i.e. backgrounded), so the
            // assertion is never held for tens of seconds in the background.
            func runImport() async -> StoreSplitUserStateImportResult {
                await self.withUserStateImportAssertion {
                    await StoreSplitUserStateImporter.apply(
                        legacyContainer: legacyContainer,
                        userStateContainer: userStateContainer,
                        cacheContainer: cacheContainer,
                        authoritativePlaylists: authoritativePlaylists,
                        projectListeningHistoryToLegacy: StoreDevelopmentConfiguration
                            .projectsListeningHistoryToLegacy,
                        episodeStateProjectionRecencyCutoff: StoreDevelopmentConfiguration
                            .episodeStateProjectionRecencyCutoff,
                        subscriptionCreationCutoff: subscriptionCreationCutoff,
                        continuesDuringPlayback: continuesDuringPlayback,
                        changedStreams: changedStreams
                    )
                }
            }

            let result = await runImport()
            if result.subscriptionsApplied > 0 {
                if LibraryBootstrapMonitor.shared.isInitialRestorePending {
                    await self.fillUnreadSubscriptionDetails()
                }
                NotificationCenter.default.post(name: .userStateSubscriptionsDidProject, object: nil)
            }

            // Only fetch feeds over the network while foreground and not
            // cancelled; otherwise the next trigger picks them up. Never-fetched
            // subscription stubs are selected from durable library rows, so a
            // committed subscription cursor cannot strand them. A subscription
            // change is what makes new stubs; other streams only fetch exact
            // feeds the import asked for.
            let hasPlaylistEpisodeMisses = result.playlistFeedsToBootstrap.isEmpty == false
            let fetchesRequestedFeeds = refreshMissingFeeds || hasPlaylistEpisodeMisses
            guard result.failed == 0, result.interruptedByPlayback == false,
                  fetchesRequestedFeeds || changedStreams.contains(.subscriptions),
                  Task.isCancelled == false else {
                return result
            }

            // Playlist entries are not renderable until their episode feed is
            // present in the library. Prioritize those feeds over the much
            // larger episode-state backlog, while retaining a strict cap.
            var requestedFeeds: [URL] = []
            if fetchesRequestedFeeds {
                let priorityFeeds = result.playlistFeedsToBootstrap
                let maxFeedsPerPass = priorityFeeds.isEmpty
                    ? 5
                    : min(15, max(5, priorityFeeds.count))
                var seenFeedKeys = Set<String>()
                requestedFeeds = Array((priorityFeeds + result.feedsToBootstrap).filter {
                    seenFeedKeys.insert(PodcastFeedIdentity.normalizedFeedURLString($0)).inserted
                }.prefix(maxFeedsPerPass))
            }
            // The importer pass above has finished; incremental publication
            // may project membership while this task waits for hydration.
            self.userStateImportAwaitingHydration = true
            let didRefreshAny = await self.hydratePendingSubscriptions(
                requestedFeeds: requestedFeeds,
                in: legacyContainer,
                reason: "user_state_import"
            )
            self.userStateImportAwaitingHydration = false
            _ = await self.hydrationPublishApplyTask?.value
            if didRefreshAny, Task.isCancelled == false {
                return await runImport()
            }
            return result
        }
        userStateImportTask = task
        var result = await StoreSplitTaskCancellation.awaitValue(of: task)
        userStateImportTask = nil
        if result.playlistProjectionSuperseded {
            pendingSplitRuntimePlaylistReconciliation = true
        }
        resumePendingPlaylistProjection()
        guard Task.isCancelled == false else {
            result.failed += 1
            return result
        }
        guard result.failed == 0, result.interruptedByPlayback == false else { return result }
        if changedStreams.isDisjoint(with: [.playlists, .playlistEntries, .queueEntries]) == false {
            recordUnresolvedPlaylistFeeds(result.playlistFeedsToBootstrap)
            LibraryRestoreMonitor.shared.membershipPublished()
            if result.didChangePlaylistProjection {
                NotificationCenter.default.post(name: .splitRuntimeDidHydrate, object: nil)
            }
        }
        // Only rebuild the hourly statistics when history actually moved.
        // Rebuilding after every reconcile rewrote the whole stats table for no
        // reason and was a large part of the write volume.
        if result.listeningHistoryApplied > 0 {
            await PlaySessionTrackerActor(
                modelContainer: legacyContainer
            ).rebuildListeningStats()
            await MainActor.run {
                NotificationCenter.default.post(name: .listeningHistoryDidChange, object: nil)
            }
            guard Task.isCancelled == false else {
                result.failed += 1
                return result
            }
        }
        await StoreSplitPlaylistPresenceStore.publish(
            modelContainer: userStateContainer
        )
        scheduleRestoreSnapshotPublish()
        guard Task.isCancelled == false else {
            result.failed += 1
            return result
        }
        if result.failed == 0, result.interruptedByPlayback == false {
            let streamsToCommit = StoreSplitImportCursorStore.streamsEligibleForCommit(
                changedStreams: changedStreams,
                hasUnresolvedPlaylistEpisodes: result.playlistFeedsToBootstrap.isEmpty == false
            ).subtracting(result.unresolvedStreams)
            StoreSplitImportCursorStore.commit(
                changeStamps,
                streams: streamsToCommit
            )
            lastUserStateImportAt = .now
            if startedAfterImport { noteBootstrapSubscriptionsReconciled() }
        }
#if DEBUG
        StoreSplitMigrationDebugLog.record(
            "reconcile finished",
            details: "subscriptions=\(result.subscriptionsApplied), states=\(result.episodeStatesApplied), playlists=\(result.playlistsApplied), history=\(result.listeningHistoryApplied), failed=\(result.failed)"
        )
#endif
        return result
    }

    /// Newest timestamp for each synchronized stream. Keeping these separate is
    /// important: a two-second episode-position update must not invalidate the
    /// cursor for every other stream.
    func latestUserStateChangeStamps(
        _ container: ModelContainer
    ) throws -> [StoreSplitUserStateStream: StoreSplitUserStateChangeSnapshot] {
        let context = ModelContext(container)
        func snapshot<Model>(
            latest: () throws -> Model?,
            date: (Model) -> Date,
            idsAtDate: (Date) throws -> [String]
        ) throws -> StoreSplitUserStateChangeSnapshot {
            guard let latest = try latest() else {
                return StoreSplitUserStateChangeSnapshot(date: nil, recordIDsAtTimestamp: [])
            }
            let latestDate = date(latest)
            return StoreSplitUserStateChangeSnapshot(
                date: latestDate,
                recordIDsAtTimestamp: try idsAtDate(latestDate).sorted()
            )
        }

        func latest<Model: PersistentModel>(
            _ type: Model.Type,
            sort: SortDescriptor<Model>
        ) throws -> Model? {
            var descriptor = FetchDescriptor<Model>(sortBy: [sort])
            descriptor.fetchLimit = 1
            return try context.fetch(descriptor).first
        }

        // A timestamp shared by an unusually large number of records cannot
        // be safely represented by the existing cursor without loading the
        // whole group. Leave the import pending instead of recording a partial
        // boundary that could hide later arrivals.
        func idsAtDate<Model: PersistentModel>(
            _ descriptor: FetchDescriptor<Model>, id: KeyPath<Model, String>
        ) throws -> [String] {
            var bounded = descriptor
            bounded.fetchLimit = 501
            let rows = try context.fetch(bounded)
            guard rows.count <= 500 else { throw PlaylistPersistenceError.storageUnavailable }
            return rows.map { $0[keyPath: id] }
        }

        return [
            .subscriptions: try snapshot(
                latest: { try latest(SubscriptionSync.self, sort: SortDescriptor(\SubscriptionSync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<SubscriptionSync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .episodeState: try snapshot(
                latest: { try latest(EpisodeStateSync.self, sort: SortDescriptor(\EpisodeStateSync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<EpisodeStateSync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .playlists: try snapshot(
                latest: { try latest(PlaylistSync.self, sort: SortDescriptor(\PlaylistSync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<PlaylistSync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .playlistEntries: try snapshot(
                latest: { try latest(PlaylistEntrySync.self, sort: SortDescriptor(\PlaylistEntrySync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<PlaylistEntrySync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .queueEntries: try snapshot(
                latest: { try latest(QueueEntrySync.self, sort: SortDescriptor(\QueueEntrySync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<QueueEntrySync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .bookmarks: try snapshot(
                latest: { try latest(BookmarkSync.self, sort: SortDescriptor(\BookmarkSync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<BookmarkSync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .preferences: try snapshot(
                latest: { try latest(PodcastPreferenceSync.self, sort: SortDescriptor(\PodcastPreferenceSync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<PodcastPreferenceSync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .listeningHistory: try snapshot(
                latest: { try latest(ListeningHistorySync.self, sort: SortDescriptor(\ListeningHistorySync.updatedAt, order: .reverse)) },
                date: { $0.updatedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<ListeningHistorySync>(predicate: #Predicate { $0.updatedAt == date }), id: \.id)
                }
            ),
            .listeningBaseline: try snapshot(
                latest: { try latest(ListeningBaselineSync.self, sort: SortDescriptor(\ListeningBaselineSync.capturedAt, order: .reverse)) },
                date: { $0.capturedAt },
                idsAtDate: { date in
                    try idsAtDate(FetchDescriptor<ListeningBaselineSync>(predicate: #Predicate { $0.capturedAt == date }), id: \.id)
                }
            )
        ]
    }

    /// Runs `body` while holding a UIKit background-task assertion named
    /// `StoreSplitUserStateImport`, ending it as soon as `body` returns. Scoping
    /// the assertion to just the SQLite-critical import keeps it from being held
    /// for tens of seconds (and risking termination) during background network work.
    private func withUserStateImportAssertion<T>(
        _ body: () async -> T
    ) async -> T {
#if canImport(UIKit)
        let backgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "StoreSplitUserStateImport"
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.userStateImportTask?.cancel()
            }
        }
        defer {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
            }
        }
        return await body()
#else
        return await body()
#endif
    }

    /// Seconds until another unforced import may run, or nil when it may now.
    nonisolated static func userStateImportThrottleRemaining(
        lastImportAt: Date?,
        now: Date = .now,
        minimumInterval: TimeInterval
    ) -> TimeInterval? {
        guard let lastImportAt else { return nil }
        let remaining = minimumInterval - now.timeIntervalSince(lastImportAt)
        return remaining > 0 ? remaining : nil
    }

    private func shouldRunUserStateImport(
        force: Bool,
        reason: String
    ) -> Bool {
        if force {
            return true
        }

        if Player.shared.isPlaying {
            CrashBreadcrumbs.shared.record(
                "store_split_user_state_import_skipped",
                details: "\(reason):player_session_active"
            )
            return false
        }

        if Self.userStateImportThrottleRemaining(
            lastImportAt: lastUserStateImportAt,
            minimumInterval: minimumForegroundUserStateImportInterval
        ) != nil {
            CrashBreadcrumbs.shared.record(
                "store_split_user_state_import_skipped",
                details: "\(reason):recently_ran"
            )
            return false
        }

        return true
    }

    func updateSplitStoreCoordinatorState(
        currentJob: String?,
        pendingReason: String?
    ) {
        currentSplitStoreJobDescription = currentJob
        pendingSplitStoreWorkReason = pendingReason
    }

    private func apply(
        _ result: Result<ModelContainer, Error>,
        to containerKeyPath: ReferenceWritableKeyPath<ModelContainerManager, ModelContainer?>,
        error errorKeyPath: ReferenceWritableKeyPath<ModelContainerManager, String?>,
        storeName: String
    ) {
        switch result {
        case let .success(container):
            self[keyPath: containerKeyPath] = container
            CrashBreadcrumbs.shared.record("store_split_container_ready", details: storeName)
        case let .failure(error):
            self[keyPath: errorKeyPath] = error.localizedDescription
            CrashBreadcrumbs.shared.record(
                "store_split_container_initialization_failed",
                details: "\(storeName):\(error.localizedDescription)"
            )
        }
    }

    /// The legacy-model container is never attached to CloudKit: it is either
    /// the in-memory runtime graph or an explicit, local file (the frozen
    /// backup being read for the one-time migration).
    nonisolated static func makeLegacyContainer(
        isStoredInMemoryOnly: Bool = false,
        allowsSave: Bool = true,
        storageURL: URL? = nil
    ) throws -> ModelContainer {
        let configuration: ModelConfiguration
        if isStoredInMemoryOnly {
            configuration = ModelConfiguration(
                "Legacy",
                isStoredInMemoryOnly: true,
                allowsSave: allowsSave,
                cloudKitDatabase: .none
            )
        } else if let storageURL {
            configuration = ModelConfiguration(
                "Legacy",
                url: storageURL,
                allowsSave: allowsSave,
                cloudKitDatabase: .none
            )
        } else {
            throw PlaylistPersistenceError.storageUnavailable
        }

        let openStartedAt = ProcessInfo.processInfo.systemUptime
        let cpuStartedAt = SystemProcessCPUTimeSource().sample().cpuTime
        let storeFileName = storageURL?.lastPathComponent ?? "in-memory"
        let storeFileBytes = storageURL.flatMap { url -> Int64? in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber else { return nil }
            return size.int64Value
        } ?? 0
        let walBytes = storageURL.map(StoreWriteAheadLog.sizeInBytes(storeURL:)) ?? 0
        // SharedDatabase.sqlite is the live local library, not an obsolete
        // store; only the Swift model/function names still say "legacy" (#550).
        let storeRole = StoreFileRole.diagnosticLabel(forFileName: storeFileName)
        AppDiagnostics.log(
            "model_container_open_started store=\(storeRole) file=\(storeFileName) file_bytes=\(storeFileBytes) wal_bytes=\(walBytes)"
        )
        let container: ModelContainer
        do {
            container = try ModelContainer(
                for: Podcast.self,
                PodcastMetaData.self,
                Episode.self,
                EpisodeMetaData.self,
                Playlist.self,
                PlaylistEntry.self,
                Marker.self,
                Bookmark.self,
                RateSegment.self,
                PlaySession.self,
                ListeningStat.self,
                PlaySessionSummary.self,
                TranscriptionRecord.self,
                CachedMissingEpisodeReference.self,
                CachedTranscriptAlignment.self,
                CachedTranscriptSynchronizationJob.self,
                configurations: configuration
            )
        } catch {
            AppDiagnostics.log(
                "model_container_open_failed store=\(storeRole) file=\(storeFileName) duration_ms=\(Int((ProcessInfo.processInfo.systemUptime - openStartedAt) * 1_000))"
            )
            throw error
        }
        AppDiagnostics.log(
            "model_container_opened store=\(storeRole) file=\(storeFileName) duration_ms=\(Int((ProcessInfo.processInfo.systemUptime - openStartedAt) * 1_000)) process_cpu_seconds_delta=\(String(format: "%.2f", max(0, SystemProcessCPUTimeSource().sample().cpuTime - cpuStartedAt))) cloudkit_attached=false"
        )
        return container
    }

    nonisolated private static func makeLegacyContainerWithRetry(
        isStoredInMemoryOnly: Bool
    ) throws -> ModelContainer {
        let attempts = isStoredInMemoryOnly ? 1 : 3
        return try makeContainerWithRetry(store: isStoredInMemoryOnly ? "in_memory_runtime" : "local_library", attempts: attempts) {
            try makeLegacyContainer(isStoredInMemoryOnly: isStoredInMemoryOnly)
        }
    }

    nonisolated private static func makeUserStateContainerWithRetry() throws -> ModelContainer {
        try makeContainerWithRetry(store: "user_state", attempts: 3) {
            try makeUserStateContainer()
        }
    }

    nonisolated private static func makeCacheContainerWithRetry() throws -> ModelContainer {
        try makeContainerWithRetry(store: "cache", attempts: 3) {
            try makeCacheContainer()
        }
    }

    nonisolated private static func makeContainerWithRetry(
        store: String,
        attempts: Int,
        open: () throws -> ModelContainer
    ) throws -> ModelContainer {
        for attempt in 0..<max(1, attempts) {
            do { return try open() }
            catch {
                guard attempt + 1 < max(1, attempts) else { break }
                CrashBreadcrumbs.shared.record(
                    "model_container_open_retry",
                    details: "store=\(store),attempt=\(attempt + 1)"
                )
                Thread.sleep(forTimeInterval: attempt == 0 ? 0.12 : 0.28)
            }
        }
        AppDiagnostics.log("model_container_open_exhausted store=\(store)")
        throw StoreBootstrapError.persistentStoreUnavailable
    }

    nonisolated static func makeUserStateContainer(
        isStoredInMemoryOnly: Bool = false,
        storageURL: URL? = nil
    ) throws -> ModelContainer {
        let schema = Schema(UserStateSchema.models)
        let configuration: ModelConfiguration

        if isStoredInMemoryOnly {
            configuration = ModelConfiguration(
                "UserState",
                schema: schema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        } else if let storageURL {
            configuration = ModelConfiguration("UserState", schema: schema, url: storageURL, cloudKitDatabase: .none)
        } else if let userStateStoreURL {
            configuration = ModelConfiguration(
                "UserState",
                schema: schema,
                url: userStateStoreURL,
                cloudKitDatabase: StoreDevelopmentConfiguration.userStateCloudSyncEnabled
                    ? .automatic
                    : .none
            )
        } else {
            throw PlaylistPersistenceError.storageUnavailable
        }

        let openStartedAt = ProcessInfo.processInfo.systemUptime
        let cpuStartedAt = SystemProcessCPUTimeSource().sample().cpuTime
        do {
            let container = try ModelContainer(for: schema, configurations: configuration)
            AppDiagnostics.log(
                "model_container_opened store=user_state duration_ms=\(Int((ProcessInfo.processInfo.systemUptime - openStartedAt) * 1_000)) process_cpu_seconds_delta=\(String(format: "%.2f", max(0, SystemProcessCPUTimeSource().sample().cpuTime - cpuStartedAt))) cloudkit_attached=\(StoreDevelopmentConfiguration.userStateCloudSyncEnabled)"
            )
            return container
        } catch {
            AppDiagnostics.log(
                "model_container_open_failed store=user_state duration_ms=\(Int((ProcessInfo.processInfo.systemUptime - openStartedAt) * 1_000))"
            )
            throw error
        }
    }

    nonisolated static func makeCacheContainer(
        isStoredInMemoryOnly: Bool = false,
        storageURL: URL? = nil
    ) throws -> ModelContainer {
        let schema = Schema([
            StoreSplitMigrationCheckpoint.self,
            CachedMissingEpisodeReference.self,
            CachedListeningBaselineAggregate.self,
            CachedListeningBaselineSource.self,
            StoreSplitMigrationVerification.self,
            StoreSplitFeedCacheCheckpoint.self,
            CachedFeedExtensionElement.self,
            AppliedAIContentRevision.self,
            CachedPodcast.self,
            CachedEpisode.self,
            CachedChapter.self,
            CachedTranscriptLine.self,
            CachedTranscriptAlignment.self,
            CachedTranscriptSynchronizationJob.self,
            CachedTranscriptionRecord.self,
            CachedDownloadRecord.self,
            CachedPlaySession.self,
            CachedRateSegment.self,
            CachedHourlyListeningStat.self,
            CachedPodcastLocalSettings.self,
            CachedBookmarkDetail.self,
            AITranscriptSync.self,
            AITranscriptChunkSync.self,
            AIChapterSetSync.self,
            FeedAlias.self
        ])
        let configuration: ModelConfiguration

        if isStoredInMemoryOnly {
            configuration = ModelConfiguration(
                "PodcastCache",
                schema: schema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        } else if let storageURL {
            configuration = ModelConfiguration("PodcastCache", schema: schema, url: storageURL, cloudKitDatabase: .none)
        } else if let cacheStoreURL {
            configuration = ModelConfiguration(
                "PodcastCache",
                schema: schema,
                url: cacheStoreURL,
                cloudKitDatabase: .none
            )
        } else {
            throw PlaylistPersistenceError.storageUnavailable
        }

        let openStartedAt = ProcessInfo.processInfo.systemUptime
        let cpuStartedAt = SystemProcessCPUTimeSource().sample().cpuTime
        do {
            let container = try ModelContainer(for: schema, configurations: configuration)
            AppDiagnostics.log(
                "model_container_opened store=podcast_cache duration_ms=\(Int((ProcessInfo.processInfo.systemUptime - openStartedAt) * 1_000)) process_cpu_seconds_delta=\(String(format: "%.2f", max(0, SystemProcessCPUTimeSource().sample().cpuTime - cpuStartedAt))) cloudkit_attached=false"
            )
            return container
        } catch {
            AppDiagnostics.log(
                "model_container_open_failed store=podcast_cache duration_ms=\(Int((ProcessInfo.processInfo.systemUptime - openStartedAt) * 1_000))"
            )
            throw error
        }
    }
}

#if DEBUG
enum StoreSplitDevelopmentResetError: LocalizedError {
    case workInProgress
    case storesUnavailable

    var errorDescription: String? {
        switch self {
        case .workInProgress:
            "Migration or synchronization work is still running. Try again in a moment."
        case .storesUnavailable:
            "The split stores could not be opened."
        }
    }
}
#endif

private final class StoreRuntimeBuildCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private struct SplitStoreContainers: @unchecked Sendable {
    let userState: Result<ModelContainer, Error>?
    let cache: Result<ModelContainer, Error>?
}
