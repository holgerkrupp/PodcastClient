import CryptoKit
import Darwin
import Foundation
import SwiftData
import os

/// Per-process aggregate counts of portable (UserState) write attempts, by
/// origin, so a support report can show which source dominates and how many
/// saves were no-ops (#549). Counts only: no identifiers, URLs or positions.
/// Each record also emits a signpost event for Instruments.
enum PortableWriteCounters {
    enum Origin: String, Sendable, CaseIterable {
        case episodeProgress = "episode_progress"
        case playbackSessionDirect = "playback_session_direct"
        case playbackSessionPublishSkipped = "playback_session_publish_skipped"
        case outboxDrain = "outbox_drain"
    }

    enum Outcome: String, Sendable, CaseIterable {
        case effective, noOp = "no_op", failed
    }

    struct Key: Hashable, Sendable {
        let origin: Origin
        let outcome: Outcome
    }

    private static let counts = OSAllocatedUnfairLock(initialState: [Key: Int]())
    private static let signposter = OSSignposter(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: "PortableWrites"
    )

    static func record(_ origin: Origin, outcome: Outcome, count: Int = 1) {
        guard count > 0 else { return }
        counts.withLock { $0[Key(origin: origin, outcome: outcome), default: 0] += count }
        signposter.emitEvent(
            "PortableWrite",
            "\(origin.rawValue, privacy: .public) \(outcome.rawValue, privacy: .public)"
        )
    }

    static func count(_ origin: Origin, _ outcome: Outcome) -> Int {
        counts.withLock { $0[Key(origin: origin, outcome: outcome)] ?? 0 }
    }

    static func reset() {
        counts.withLock { $0.removeAll() }
    }

    /// e.g. `episode_progress effective=3 no_op=12; outbox_drain effective=1`.
    static var summary: String {
        let snapshot = counts.withLock { $0 }
        let lines = Origin.allCases.compactMap { origin -> String? in
            let parts = Outcome.allCases.compactMap { outcome -> String? in
                snapshot[Key(origin: origin, outcome: outcome)].map { "\(outcome.rawValue)=\($0)" }
            }
            return parts.isEmpty ? nil : "\(origin.rawValue) \(parts.joined(separator: " "))"
        }
        return lines.isEmpty ? "none this session" : lines.joined(separator: "; ")
    }
}
