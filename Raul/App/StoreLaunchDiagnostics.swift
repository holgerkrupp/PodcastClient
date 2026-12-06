import Foundation
import SQLite3
import os
import Darwin
#if canImport(UIKit)
import UIKit
#endif

/// Times the store opens at launch. The event timeline only covers the last five
/// minutes, so the latest result is kept for a report taken any time later.
///
/// Every mark is also written as the "in progress" summary, so a launch that is
/// still on the launch screen (or was killed there) shows which phase it is in.
/// Phase names and durations only: no paths, feed URLs or user data (#518).
struct StoreLaunchTimer {
    static let latestKey = "storeLaunch.latestTimings"
    static let inProgressKey = "storeLaunch.inProgressTimings"
    static let interruptedKey = "storeLaunch.interruptedTimings"
    static let firstUsableShellKey = "storeLaunch.firstUsableShell"
    static let deferredMaintenanceKey = "storeLaunch.deferredMaintenance"
    static let milestonesKey = "storeLaunch.milestones"
    /// Steps after the shell that decide how soon someone can listen (#518):
    /// `store_ready`, `player_restored`, `play_command`, `playback_started`.
    nonisolated(unsafe) private static var recordedMilestones: Set<String> = []
    private static let milestoneLock = NSLock()

    static let signposter = OSSignposter(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: "StoreLaunch"
    )

    private let startedAt = ProcessInfo.processInfo.systemUptime
    private var lastMarkAt = ProcessInfo.processInfo.systemUptime
    private var parts: [String] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = StoreLaunchDiagnostics.defaults) {
        self.defaults = defaults
        // An opening that never finished (killed on the launch screen, or a
        // failed attempt) is kept for the next report instead of overwritten.
        if let unfinished = defaults.string(forKey: Self.inProgressKey) {
            defaults.set(unfinished, forKey: Self.interruptedKey)
        }
        defaults.set("started", forKey: Self.inProgressKey)
    }

    /// Call when a step ends. A step's name is reported with its duration.
    mutating func mark(_ step: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let milliseconds = Int((now - lastMarkAt) * 1_000)
        parts.append("\(step)=\(milliseconds)ms")
        lastMarkAt = now
        Self.signposter.emitEvent("StoreLaunchPhase", "\(step, privacy: .public) \(milliseconds)ms")
        defaults.set(parts.joined(separator: " "), forKey: Self.inProgressKey)
    }

    /// Adds a fact (not a duration) to the summary, e.g. `remote_fence=deferred`.
    mutating func note(_ fact: String) {
        parts.append(fact)
        defaults.set(parts.joined(separator: " "), forKey: Self.inProgressKey)
    }

    func finish(libraryLogBytes: Int64, defaults: UserDefaults? = nil) {
        let defaults = defaults ?? self.defaults
        let total = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        let logMegabytes = libraryLogBytes / (1_024 * 1_024)
        let summary = (parts + ["total=\(total)ms", "library_log_at_start=\(logMegabytes)MB"]).joined(separator: " ")
        defaults.set(summary, forKey: Self.latestKey)
        defaults.removeObject(forKey: Self.inProgressKey)
        self.defaults.removeObject(forKey: Self.inProgressKey)
    }

    /// Records how long after process start the main library became usable
    /// (the launch screen was replaced by the app shell).
    static func recordFirstUsableShell(defaults: UserDefaults = StoreLaunchDiagnostics.defaults) {
        let milliseconds = StoreLaunchDiagnostics.processAgeMilliseconds()
        signposter.emitEvent("FirstUsableShell", "\(milliseconds ?? -1)ms")
        defaults.set(
            milliseconds.map { "\($0)ms after process start" } ?? "recorded (process start unavailable)",
            forKey: firstUsableShellKey
        )
    }

    /// Records the first time this process reached `name`, in milliseconds
    /// after process start. Later calls in the same process are ignored, and a
    /// new process replaces the previous launch's values.
    static func recordMilestone(_ name: String, defaults: UserDefaults = StoreLaunchDiagnostics.defaults) {
        milestoneLock.lock()
        let isFirstMilestone = recordedMilestones.isEmpty
        let inserted = recordedMilestones.insert(name).inserted
        milestoneLock.unlock()
        guard inserted else { return }
        let milliseconds = StoreLaunchDiagnostics.processAgeMilliseconds()
        signposter.emitEvent("LaunchMilestone", "\(name, privacy: .public) \(milliseconds ?? -1)ms")
        var entries = isFirstMilestone
            ? [:]
            : (defaults.dictionary(forKey: milestonesKey) as? [String: String]) ?? [:]
        entries[name] = milliseconds.map { "\($0)ms" } ?? "recorded"
        defaults.set(entries, forKey: milestonesKey)
    }

    /// Records the latest duration and outcome of a post-launch maintenance step
    /// that used to run on the launch critical path.
    static func recordDeferredMaintenance(
        _ step: String,
        milliseconds: Int,
        outcome: String,
        defaults: UserDefaults = StoreLaunchDiagnostics.defaults
    ) {
        var entries = (defaults.dictionary(forKey: deferredMaintenanceKey) as? [String: String]) ?? [:]
        entries[step] = "\(milliseconds)ms \(outcome)"
        defaults.set(entries, forKey: deferredMaintenanceKey)
    }
}

enum StoreLaunchDiagnostics {
    private static let contentsKey = "storeLaunch.libraryContents"
    private static let contentsDateKey = "storeLaunch.libraryContentsDate"
    private static let contentsTimeLimit: TimeInterval = 20
    private static let contentsInterval: TimeInterval = 24 * 60 * 60

    nonisolated static var defaults: UserDefaults {
        UserDefaults(suiteName: ModelContainerManager.appGroupID) ?? .standard
    }

    static var latestTimings: String {
        defaults.string(forKey: StoreLaunchTimer.latestKey) ?? "not recorded yet"
    }

    /// Set only while a store opening is in progress or was interrupted.
    static var inProgressTimings: String? {
        defaults.string(forKey: StoreLaunchTimer.inProgressKey)
    }

    static var interruptedTimings: String {
        defaults.string(forKey: StoreLaunchTimer.interruptedKey) ?? "none recorded"
    }

    static var firstUsableShell: String {
        defaults.string(forKey: StoreLaunchTimer.firstUsableShellKey) ?? "not recorded yet"
    }

    static var launchMilestones: String {
        guard let entries = defaults.dictionary(forKey: StoreLaunchTimer.milestonesKey) as? [String: String],
              entries.isEmpty == false else { return "none recorded" }
        return entries.keys.sorted().map { "\($0)=\(entries[$0] ?? "")" }.joined(separator: ", ")
    }

    static var deferredMaintenance: String {
        guard let entries = defaults.dictionary(forKey: StoreLaunchTimer.deferredMaintenanceKey) as? [String: String],
              entries.isEmpty == false else { return "none recorded" }
        return entries.keys.sorted().map { "\($0)=\(entries[$0] ?? "")" }.joined(separator: ", ")
    }

    /// Historical PodcastCache.sqlite retirement (#394): open backoff,
    /// abandoned migration rows and the legacy copy's temporary checkpoints.
    /// Counts and flags only.
    static var historicalCacheStatus: String {
        "open=\(StoreCacheOpenBackoff.diagnosticSummary); "
            + "migrations=\(StoreCacheMigrationGiveUp.diagnosticSummary()); "
            + "legacy_copy_temporary_checkpoints=\(StoreCutoverState.temporaryCheckpointSummary)"
    }

    /// Milliseconds since this process started, from the kernel's process
    /// record. Nil if the record can't be read.
    static func processAgeMilliseconds() -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        let age = Date().timeIntervalSince1970 - started
        guard age >= 0, age < 24 * 60 * 60 else { return nil }
        return Int(age * 1_000)
    }

    static var libraryContents: String {
        defaults.string(forKey: contentsKey) ?? "not measured yet"
    }

    /// Reads every page of the library, so it runs only when a support snapshot is
    /// taken, at most daily. iOS terminates an app suspended while holding a lock
    /// on an App Group file, so the time limit stays inside a background assertion.
    @MainActor
    static func refreshLibraryContentsIfDue() async {
        if let last = defaults.object(forKey: contentsDateKey) as? Date,
           Date().timeIntervalSince(last) < contentsInterval { return }
        guard let storeURL = ModelContainerManager.sharedStoreURL else { return }
#if canImport(UIKit)
        var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "MeasureLibraryContents") {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
        defer {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
            }
        }
#endif
        let limit = contentsTimeLimit
        let summary = await Task.detached(priority: .utility) {
            describeContents(storeURL: storeURL, timeLimit: limit)
        }.value
        defaults.set(summary, forKey: contentsKey)
        defaults.set(Date(), forKey: contentsDateKey)
    }

    /// Sizes by table and index name only: these are schema names, never user data.
    static func describeContents(storeURL: URL, timeLimit: TimeInterval) -> String {
        var handle: OpaquePointer?
        guard FileManager.default.fileExists(atPath: storeURL.path),
              sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return "unavailable"
        }
        defer { sqlite3_close(handle) }

        let pageSize = integer(handle, "PRAGMA page_size") ?? 0
        let total = (integer(handle, "PRAGMA page_count") ?? 0) * pageSize
        let free = (integer(handle, "PRAGMA freelist_count") ?? 0) * pageSize
        let overview = "total=\(megabytes(total)) free=\(megabytes(free))"

        var deadline = Date().addingTimeInterval(timeLimit).timeIntervalSinceReferenceDate
        return withUnsafeMutablePointer(to: &deadline) { pointer in
            sqlite3_progress_handler(handle, 100_000, { context in
                let deadline = context!.assumingMemoryBound(to: TimeInterval.self).pointee
                return Date().timeIntervalSinceReferenceDate > deadline ? 1 : 0
            }, pointer)
            defer { sqlite3_progress_handler(handle, 0, nil, nil) }

            var statement: OpaquePointer?
            let sql = "SELECT name, SUM(pgsize) AS size FROM dbstat GROUP BY name ORDER BY size DESC LIMIT 8"
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
                return "\(overview); tables unavailable"
            }
            defer { sqlite3_finalize(statement) }

            var tables: [String] = []
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                let name = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "unknown"
                tables.append("\(name)=\(megabytes(sqlite3_column_int64(statement, 1)))")
                result = sqlite3_step(statement)
            }
            guard result == SQLITE_DONE else { return "\(overview); tables not finished in time" }
            return "\(overview); \(tables.joined(separator: " "))"
        }
    }

    private static func integer(_ handle: OpaquePointer, _ sql: String) -> Int64? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int64(statement, 0) : nil
    }

    private static func megabytes(_ bytes: Int64) -> String {
        "\(bytes / (1_024 * 1_024))MB"
    }
}

/// What each store file is for, in logs and Support Diagnostics. The Swift
/// model and factory names still say "legacy" for SharedDatabase.sqlite, but
/// it is the permanent live local library and must never be reported (or
/// treated) as obsolete (#550).
enum StoreFileRole {
    static func diagnosticLabel(forFileName name: String) -> String {
        switch name {
        case "SharedDatabase.sqlite": "local_library"
        case "UserState.sqlite": "user_state_sync"
        case "PodcastCache.sqlite", "LibraryRuntime.sqlite": "historical_migration_input"
        case "in-memory": "in_memory_runtime"
        default: "other"
        }
    }

    static func isHistorical(_ name: String) -> Bool {
        diagnosticLabel(forFileName: name) == "historical_migration_input"
    }
}

/// Why launch did or did not open the historical PodcastCache.sqlite: the
/// decision and the names of the flags still pending. Flag names and counts
/// only, never paths or identifiers (#550).
enum StoreCacheOpenDiagnostics {
    static let latestKey = "storeLaunch.cacheOpenDecision"

    static func summary(
        decision: String,
        pendingWork: [String],
        historicalFileExists: Bool,
        bootstrapMode: String,
        openBackedOff: Bool
    ) -> String {
        "decision=\(decision) "
            + "pending=\(pendingWork.isEmpty ? "none" : pendingWork.joined(separator: ",")) "
            + "historical_file=\(historicalFileExists ? "present" : "absent") "
            + "bootstrap=\(bootstrapMode)"
            + (openBackedOff ? " open_backed_off=true" : "")
    }

    static func record(
        decision: String,
        pendingWork: [String],
        historicalFileExists: Bool,
        bootstrapMode: String,
        openBackedOff: Bool,
        defaults: UserDefaults = StoreLaunchDiagnostics.defaults
    ) {
        let text = summary(
            decision: decision, pendingWork: pendingWork,
            historicalFileExists: historicalFileExists,
            bootstrapMode: bootstrapMode, openBackedOff: openBackedOff
        )
        defaults.set(text, forKey: latestKey)
        AppDiagnostics.log("store_cache_open_decision \(text)")
    }

    static func latest(defaults: UserDefaults = StoreLaunchDiagnostics.defaults) -> String {
        defaults.string(forKey: latestKey) ?? "not recorded yet"
    }
}

/// Read-only, on-demand size breakdown of the store files (#550). Opens each
/// existing SQLite file read-only and reads only the header pragmas
/// (`page_size`, `page_count`, `freelist_count`), so it costs milliseconds
/// even for a multi-gigabyte library. Never run at launch or during playback;
/// it never vacuums, checkpoints, deletes or rewrites anything.
struct StoreStorageBreakdown: Sendable, Equatable {
    struct File: Sendable, Equatable {
        let name: String
        let role: String
        let fileBytes: Int64
        let walBytes: Int64
        /// Pages in use (`(page_count - freelist_count) * page_size`).
        let allocatedBytes: Int64?
        /// Free pages a VACUUM could give back (`freelist_count * page_size`).
        let reclaimableBytes: Int64?
    }

    /// A rebuild of the live library needs roughly its size again in free
    /// space and minutes of exclusive I/O. Below these thresholds it is not
    /// worth suggesting at all.
    static let reclaimableThresholdBytes: Int64 = 512 * 1_024 * 1_024
    static let reclaimableThresholdFraction = 0.25

    let files: [File]

    static let storeNames = [
        "SharedDatabase.sqlite", "UserState.sqlite", "PodcastCache.sqlite", "LibraryRuntime.sqlite"
    ]

    static func measure(directory: URL?) -> StoreStorageBreakdown {
        guard let directory else { return StoreStorageBreakdown(files: []) }
        let files = storeNames.compactMap { name -> File? in
            let url = directory.appendingPathComponent(name)
            guard let size = fileSize(url) else { return nil }
            let pages = pageCounts(url)
            return File(
                name: name,
                role: StoreFileRole.diagnosticLabel(forFileName: name),
                fileBytes: size,
                walBytes: fileSize(directory.appendingPathComponent(name + "-wal")) ?? 0,
                allocatedBytes: pages.map { ($0.pageCount - $0.freePages) * $0.pageSize },
                reclaimableBytes: pages.map { $0.freePages * $0.pageSize }
            )
        }
        return StoreStorageBreakdown(files: files)
    }

    /// Whether a manual, user-approved compaction of the live library would
    /// be worth its cost. Historical files are reported separately; their
    /// space comes back only through an explicit, verified retirement (#394).
    var libraryMaintenanceJustified: Bool {
        guard let library = files.first(where: { $0.name == "SharedDatabase.sqlite" }),
              let reclaimable = library.reclaimableBytes, library.fileBytes > 0 else { return false }
        return reclaimable >= Self.reclaimableThresholdBytes
            && Double(reclaimable) / Double(library.fileBytes) >= Self.reclaimableThresholdFraction
    }

    var historicalBytes: Int64 {
        files.filter { StoreFileRole.isHistorical($0.name) }.reduce(0) { $0 + $1.fileBytes + $1.walBytes }
    }

    var summary: String {
        guard files.isEmpty == false else { return "no store files found" }
        func mb(_ bytes: Int64?) -> String { bytes.map { "\($0 / (1_024 * 1_024))MB" } ?? "unavailable" }
        let live = files.filter { StoreFileRole.isHistorical($0.name) == false }
        let historical = files.filter { StoreFileRole.isHistorical($0.name) }
        func line(_ file: File) -> String {
            "\(file.role) (\(file.name)): file=\(mb(file.fileBytes)) wal=\(mb(file.walBytes)) "
                + "allocated=\(mb(file.allocatedBytes)) reclaimable=\(mb(file.reclaimableBytes))"
        }
        var lines = live.map(line)
        lines.append(historical.isEmpty
            ? "historical migration inputs: none on disk"
            : "historical migration inputs (kept until retirement is verified; total \(mb(historicalBytes))): "
                + historical.map(line).joined(separator: "; "))
        lines.append(libraryMaintenanceJustified
            ? "local library compaction: may be worthwhile as a manual, approved step (not performed)"
            : "local library compaction: not justified (reclaimable space below threshold)")
        return lines.joined(separator: "\n")
    }

    private static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))
            .flatMap { ($0[.size] as? NSNumber)?.int64Value }
    }

    private struct PageCounts {
        let pageSize: Int64
        let pageCount: Int64
        let freePages: Int64
    }

    private static func pageCounts(_ url: URL) -> PageCounts? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(handle) }
        // A busy writer must not stall the diagnostics screen.
        sqlite3_busy_timeout(handle, 200)
        func integer(_ sql: String) -> Int64? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int64(statement, 0) : nil
        }
        guard let pageSize = integer("PRAGMA page_size"),
              let pageCount = integer("PRAGMA page_count"),
              let freePages = integer("PRAGMA freelist_count") else { return nil }
        return PageCounts(pageSize: pageSize, pageCount: pageCount, freePages: freePages)
    }
}
