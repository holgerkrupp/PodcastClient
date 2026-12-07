import Foundation
import OSLog

/// Process-safe developer diagnostics. Unlike the previous package logger,
/// this writes to the unified logging system and never performs file I/O or
/// touches the main actor from background callbacks.
enum AppDiagnostics {
    private static let logger = Logger(
        subsystem: "de.holgerkrupp.PodcastClient",
        category: "Diagnostics"
    )

    static func log(_ message: String) {
        logger.log("\(message, privacy: .public)")
    }
}

/// A bounded ring of recent app events, mirrored best effort to a small local
/// file so the last breadcrumbs survive a crash or watchdog kill.
///
/// `@unchecked Sendable`: every mutable property is only read or written while
/// holding `lock`, and file I/O runs on the serial `persistQueue` with the lock
/// released.
final class CrashBreadcrumbs: @unchecked Sendable {
    static let shared = CrashBreadcrumbs()

    /// On-disk format. Bump `version` if the shape changes; an unreadable or
    /// newer file is ignored rather than migrated.
    struct StoredFile: Codable, Equatable {
        static let currentVersion = 1
        var version: Int
        var events: [String]
    }

    /// The UserDefaults key used before breadcrumbs moved to a file (#541).
    static let legacyDefaultsKey = "de.holgerkrupp.raulpodcast.crash_breadcrumbs"

    static var defaultFileURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "Diagnostics", directoryHint: .isDirectory)
            .appending(path: "CrashBreadcrumbs.json", directoryHint: .notDirectory)
    }

    let maxEntries = 80
    private let fileURL: URL
    /// Only read once to migrate, then the old key is removed once. Ongoing
    /// breadcrumbs never go through UserDefaults: `UserDefaults.set` posts
    /// `NSUserDefaultsDidChangeNotification` synchronously and SwiftUI's
    /// observer takes its global update lock. Writing breadcrumbs there made
    /// diagnostics contend with scene teardown (#541) and, earlier, inverted the
    /// lock order against the main thread while `lock` was held.
    private let legacyDefaults: UserDefaults?
    /// Bursts of events coalesce into at most one write per interval.
    private let minimumWriteInterval: TimeInterval
    private let legacyRemovalDelay: TimeInterval
    private let lock = NSLock()
    private let dateFormatter: ISO8601DateFormatter
    /// Persistence runs here, never under `lock`, and nothing ever waits for it.
    private let persistQueue = DispatchQueue(
        label: "de.holgerkrupp.raulpodcast.crash_breadcrumbs.persist",
        qos: .utility
    )
    private static let signposter = OSSignposter(
        subsystem: "de.holgerkrupp.PodcastClient",
        category: "Diagnostics"
    )

    // MARK: State guarded by `lock`

    /// The authoritative copy. The file is only a durable mirror, so a write
    /// that lands late or fails never loses an in-memory entry.
    private var events: [String] = []
    /// False until the persisted history has been merged in. Writes wait for
    /// it so a fresh launch never overwrites the previous session's file.
    private var isLoaded = false
    /// `clear()` ran before the persisted history loaded: drop that history.
    private var clearedBeforeLoad = false
    private var isDirty = false
    private var isWriteScheduled = false
    private var lastWriteUptime: TimeInterval?

    init(
        fileURL: URL = CrashBreadcrumbs.defaultFileURL,
        legacyDefaults: UserDefaults? = .standard,
        minimumWriteInterval: TimeInterval = 2,
        legacyRemovalDelay: TimeInterval = 10
    ) {
        self.legacyRemovalDelay = legacyRemovalDelay
        self.fileURL = fileURL
        self.legacyDefaults = legacyDefaults
        self.minimumWriteInterval = max(0, minimumWriteInterval)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = formatter
        persistQueue.async { [self] in loadPersistedHistory() }
    }

    func record(_ event: String, details: String? = nil) {
        let timestamp = dateFormatter.string(from: Date())
        let detailPart = details.map { " | \($0)" } ?? ""
        let entry = "\(timestamp) | \(event)\(detailPart)"

        lock.lock()
        events.append(entry)
        trimLocked()
        isDirty = true
        let delay = scheduleWriteLocked()
        lock.unlock()

        if let delay { dispatchWrite(after: delay) }
    }

    func recent(_ limit: Int = 12) -> [String] {
        lock.lock()
        let snapshot = events
        lock.unlock()
        return Array(snapshot.suffix(max(0, limit)))
    }

    func recentSummary(limit: Int = 12) -> String {
        recent(limit).joined(separator: " || ")
    }

    func clear() {
        lock.lock()
        events = []
        if isLoaded == false { clearedBeforeLoad = true }
        isDirty = true
        let delay = scheduleWriteLocked()
        lock.unlock()

        if let delay { dispatchWrite(after: delay) }
    }

    /// Asks for the pending entries to be written soon, bypassing the rate
    /// limit. Never blocks: safe to call from lifecycle callbacks.
    func persistSoon() {
        persistQueue.async { [self] in writeIfDirty() }
    }

    /// Test hook: waits for the initial load and any pending write, then
    /// writes the current entries immediately.
    func waitForPersistenceForTesting() {
        persistQueue.sync { writeIfDirty() }
    }

    // MARK: Locked helpers

    private func trimLocked() {
        if events.count > maxEntries {
            events.removeFirst(events.count - maxEntries)
        }
    }

    /// Returns the delay for a new write, or nil when one is already pending
    /// (it will pick up this change) or the history has not loaded yet (the
    /// load writes once it finishes).
    private func scheduleWriteLocked() -> TimeInterval? {
        guard isLoaded, isWriteScheduled == false else { return nil }
        isWriteScheduled = true
        guard let lastWriteUptime else { return 0 }
        let elapsed = ProcessInfo.processInfo.systemUptime - lastWriteUptime
        return max(0, minimumWriteInterval - elapsed)
    }

    // MARK: Persist queue

    private func dispatchWrite(after delay: TimeInterval) {
        if delay <= 0 {
            persistQueue.async { [self] in writeIfDirty() }
        } else {
            persistQueue.asyncAfter(deadline: .now() + delay) { [self] in writeIfDirty() }
        }
    }

    private func loadPersistedHistory() {
        var persisted: [String] = []
        var migratedFromDefaults = false
        let hasLegacyKey = legacyDefaults?.object(forKey: Self.legacyDefaultsKey) != nil
        if let data = try? Data(contentsOf: fileURL),
           let file = try? JSONDecoder().decode(StoredFile.self, from: data),
           file.version == StoredFile.currentVersion {
            persisted = file.events
        } else if let legacy = legacyDefaults?.stringArray(forKey: Self.legacyDefaultsKey) {
            // Reading does not post a change notification.
            persisted = legacy
            migratedFromDefaults = true
        }

        lock.lock()
        // Entries recorded before the load finished are newer than the file.
        if clearedBeforeLoad == false { events = persisted + events }
        trimLocked()
        isLoaded = true
        if migratedFromDefaults { isDirty = true }
        let needsWrite = isDirty
        lock.unlock()

        if needsWrite { writeIfDirty() }
        if hasLegacyKey {
            // Removing the old key posts one change notification. Keep it out
            // of the launch-critical window; it runs once per install.
            let removeLegacyKey: @Sendable () -> Void = { [self] in
                guard fileExists() else { return }
                legacyDefaults?.removeObject(forKey: Self.legacyDefaultsKey)
            }
            if legacyRemovalDelay <= 0 {
                persistQueue.async(execute: removeLegacyKey)
            } else {
                persistQueue.asyncAfter(deadline: .now() + legacyRemovalDelay, execute: removeLegacyKey)
            }
        }
    }

    private func fileExists() -> Bool {
        FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false))
    }

    /// Writes the current snapshot. Each write is the whole ring, so at most
    /// one needs to be pending; an entry recorded after the snapshot was taken
    /// re-arms a new write.
    private func writeIfDirty() {
        lock.lock()
        isWriteScheduled = false
        guard isLoaded, isDirty else {
            lock.unlock()
            return
        }
        let snapshot = events
        isDirty = false
        lastWriteUptime = ProcessInfo.processInfo.systemUptime
        lock.unlock()

        let state = Self.signposter.beginInterval("Breadcrumb persist")
        let succeeded = write(snapshot)
        Self.signposter.endInterval("Breadcrumb persist", state)
        guard succeeded == false else { return }

        // Keep the entries dirty so the next record retries; no tight retry loop.
        lock.lock()
        isDirty = true
        lock.unlock()
    }

    private func write(_ snapshot: [String]) -> Bool {
        do {
            let directory = fileURL.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) == false {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                // Device-local diagnostics: not useful in a backup or on another device.
                var excluded = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? excluded.setResourceValues(values)
            }
            let data = try JSONEncoder().encode(
                StoredFile(version: StoredFile.currentVersion, events: snapshot)
            )
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            AppDiagnostics.log("crash_breadcrumbs_persist_failed error=\(type(of: error))")
            return false
        }
    }
}
