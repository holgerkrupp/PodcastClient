import CryptoKit
import Foundation

// Small pure helpers shared by the phone and Watch sync paths. They keep the
// WatchConnectivity scheduling rules testable without a WCSession.

/// Privacy-safe log formatting for Watch sync. Episode identifiers are episode
/// URLs, which can carry private-feed tokens in user-info, query or path, so
/// logs only ever see a short opaque digest, never any part of the URL.
enum WatchSyncLogRedaction {
    /// Stable opaque ID for correlating phone and Watch log lines.
    static func diagnosticID(for identifier: String?) -> String {
        guard let identifier, identifier.isEmpty == false else { return "ep-none" }
        let digest = SHA256.hash(data: Data(identifier.utf8))
        return "ep-" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Error domain and code chain only. `localizedDescription` and user-info
    /// regularly embed file paths, URLs or server messages, so neither is used.
    static func describe(_ error: (any Error)?) -> String {
        guard let error else { return "none" }
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 4 {
            parts.append("\(nsError.domain)#\(nsError.code)")
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: "<-")
    }

    /// File names are digests today, but log only the media type to be safe.
    static func describeFile(_ url: URL?) -> String {
        guard let pathExtension = url?.pathExtension, pathExtension.isEmpty == false else {
            return "file"
        }
        let safe = pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }
        return safe.isEmpty || safe.count > 5 ? "file" : "file.\(safe)"
    }
}

/// Identity of one queued WCSessionFileTransfer: the episode plus the time it
/// was queued, so a restarted transfer for the same episode is distinguishable.
enum WatchTransferIdentity {
    static func key(episodeID: String, queuedAt: TimeInterval?) -> String {
        "\(episodeID)|\(queuedAt.map { String(Int64(($0 * 1000).rounded())) } ?? "legacy")"
    }
}

/// Rate limit for progress-only snapshot pushes. Terminal states force a push.
struct WatchProgressPushThrottle: Sendable {
    enum Decision: Equatable, Sendable {
        case pushNow
        case deferUntil(Date)
    }

    let minimumInterval: TimeInterval
    private(set) var lastPushAt: Date?

    init(minimumInterval: TimeInterval = 3) {
        self.minimumInterval = minimumInterval
    }

    func decide(now: Date, force: Bool) -> Decision {
        guard force == false, let lastPushAt else { return .pushNow }
        let due = lastPushAt.addingTimeInterval(minimumInterval)
        return now >= due ? .pushNow : .deferUntil(due)
    }

    mutating func recordPush(at date: Date) {
        lastPushAt = date
    }
}

/// Snapshot of one outstanding transfer, decoupled from WCSessionFileTransfer.
struct WatchOutstandingTransferInfo: Equatable, Sendable {
    let episodeID: String?
    let queuedAt: TimeInterval?
    let fractionCompleted: Double

    var transferKey: String? {
        episodeID.map { WatchTransferIdentity.key(episodeID: $0, queuedAt: queuedAt) }
    }
}

enum WatchTransferCancelReason: String, Sendable {
    case legacy, duplicate, stalled, overflow
}

/// Tracks when each transfer last advanced, so a transfer that made some
/// progress and then stopped is detected, while a slow-but-moving one is not.
struct WatchTransferStallTracker: Sendable {
    struct Record: Equatable, Sendable {
        var progress: Double
        var lastAdvancedAt: Date
    }

    /// No byte moved since queueing (matches the previous 120 s rule).
    var zeroProgressTimeout: TimeInterval = 120
    /// Some bytes moved, then nothing for this long.
    var stalledProgressTimeout: TimeInterval = 300
    var maximumRecoveriesPerEpisode = 3

    private(set) var records: [String: Record] = [:]
    private(set) var recoveriesByEpisodeID: [String: Int] = [:]

    /// Records the current progress and returns when the transfer last moved.
    @discardableResult
    mutating func observe(
        transferKey: String,
        progress: Double,
        queuedAt: TimeInterval?,
        now: Date
    ) -> Record {
        let clamped = min(max(progress, 0), 1)
        if var record = records[transferKey] {
            if clamped > record.progress {
                record.progress = clamped
                record.lastAdvancedAt = now
                records[transferKey] = record
            }
            return record
        }
        // First sighting (also after a relaunch). A zero-progress transfer is
        // aged from its queue time like before; a transfer that has already
        // moved gets a fresh window so a healthy transfer is never cancelled
        // just because this process did not see its earlier progress.
        let start = clamped == 0 ? queuedAt.map(Date.init(timeIntervalSince1970:)) ?? now : now
        let record = Record(progress: clamped, lastAdvancedAt: min(start, now))
        records[transferKey] = record
        return record
    }

    func isStalled(_ record: Record, now: Date) -> Bool {
        let timeout = record.progress > 0 ? stalledProgressTimeout : zeroProgressTimeout
        return now.timeIntervalSince(record.lastAdvancedAt) > timeout
    }

    func hasRecentAdvancement(_ record: Record, now: Date) -> Bool {
        record.progress > 0 && now.timeIntervalSince(record.lastAdvancedAt) <= zeroProgressTimeout
    }

    mutating func forget(transferKey: String) {
        records.removeValue(forKey: transferKey)
    }

    mutating func prune(keeping keys: Set<String>) {
        records = records.filter { keys.contains($0.key) }
    }

    /// Counts a stall recovery; returns false once the episode exhausted its
    /// automatic retries for this process lifetime.
    @discardableResult
    mutating func recordRecovery(episodeID: String) -> Bool {
        let count = (recoveriesByEpisodeID[episodeID] ?? 0) + 1
        recoveriesByEpisodeID[episodeID] = count
        return count < maximumRecoveriesPerEpisode
    }

    func allowsAutomaticRetry(episodeID: String) -> Bool {
        (recoveriesByEpisodeID[episodeID] ?? 0) < maximumRecoveriesPerEpisode
    }

    mutating func resetRecoveries(episodeID: String) {
        recoveriesByEpisodeID.removeValue(forKey: episodeID)
    }
}

/// Decides which outstanding transfers to keep or cancel.
enum WatchTransferReconciler {
    struct Plan: Equatable, Sendable {
        var keep: [Int] = []
        var cancel: [Int: WatchTransferCancelReason] = [:]
    }

    static func plan(
        transfers: [WatchOutstandingTransferInfo],
        tracker: inout WatchTransferStallTracker,
        maximumOutstanding: Int,
        now: Date
    ) -> Plan {
        var plan = Plan()
        var records: [Int: WatchTransferStallTracker.Record] = [:]
        var bestIndexByEpisodeID: [String: Int] = [:]

        for (index, transfer) in transfers.enumerated() {
            guard let episodeID = transfer.episodeID, let key = transfer.transferKey else { continue }
            guard transfer.queuedAt != nil else {
                plan.cancel[index] = .legacy
                continue
            }
            records[index] = tracker.observe(
                transferKey: key,
                progress: transfer.fractionCompleted,
                queuedAt: transfer.queuedAt,
                now: now
            )
            // One transfer per episode: keep the most advanced, then newest.
            if let existing = bestIndexByEpisodeID[episodeID] {
                let current = transfers[existing]
                let isBetter = transfer.fractionCompleted > current.fractionCompleted
                    || (transfer.fractionCompleted == current.fractionCompleted
                        && (transfer.queuedAt ?? 0) > (current.queuedAt ?? 0))
                if isBetter {
                    plan.cancel[existing] = .duplicate
                    bestIndexByEpisodeID[episodeID] = index
                } else {
                    plan.cancel[index] = .duplicate
                }
            } else {
                bestIndexByEpisodeID[episodeID] = index
            }
        }

        let candidates = bestIndexByEpisodeID.values.sorted()
        // Transfers share one link. While any of them is still moving, the
        // others are waiting their turn, not stalled.
        let pipeIsMoving = candidates.contains { index in
            records[index].map { tracker.hasRecentAdvancement($0, now: now) } ?? false
        }

        for index in candidates {
            // Once an episode used up its recoveries, leave its transfer to
            // WatchConnectivity's own queued delivery instead of cycling.
            if pipeIsMoving == false,
               let episodeID = transfers[index].episodeID,
               tracker.allowsAutomaticRetry(episodeID: episodeID),
               let record = records[index],
               tracker.isStalled(record, now: now) {
                plan.cancel[index] = .stalled
                continue
            }
            if plan.keep.count >= maximumOutstanding {
                plan.cancel[index] = .overflow
                continue
            }
            plan.keep.append(index)
        }
        return plan
    }
}

/// Watch-side guard against re-sending the same fallback transfer request on
/// every snapshot. A request is repeated only after a cooldown, which also
/// bounds recovery when the phone dropped or cancelled the transfer.
struct WatchFallbackRequestLedger: Sendable {
    var cooldown: TimeInterval = 300
    private(set) var requestedAt: [String: Date] = [:]

    mutating func shouldRequest(episodeID: String, now: Date, force: Bool = false) -> Bool {
        if force == false, let last = requestedAt[episodeID], now.timeIntervalSince(last) < cooldown {
            return false
        }
        requestedAt[episodeID] = now
        return true
    }

    mutating func clear(episodeID: String) {
        requestedAt.removeValue(forKey: episodeID)
    }
}
