import Foundation
import SwiftData

/// What one device was last doing with the player. Syncs through UserState so
/// another device can follow along while it is paused.
struct PlaybackSessionSnapshot: Codable, Sendable, Equatable {
    let identity: EpisodeStableIdentity
    let episodeURL: String
    let position: Double
    let isPlaying: Bool
}

struct RemotePlaybackSession: Sendable, Equatable {
    let episodeURL: String
    let position: Double
    let isPlaying: Bool
    let updatedAt: Date
    var feedURL: String = ""
}

enum PlaybackSessionSyncPolicy {
    private static let handledThroughKey = "playbackSession.handledThrough"

    /// Newest session this device published or already followed. Keeping it in
    /// defaults covers a publish still waiting in the outbox, which the store
    /// cannot show yet.
    @MainActor
    static var handledThrough: Date? {
        get { UserDefaults.standard.object(forKey: handledThroughKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: handledThroughKey) }
    }

    static func shouldFollow(_ session: RemotePlaybackSession, handledThrough: Date?) -> Bool {
        guard let handledThrough else { return true }
        return session.updatedAt > handledThrough
    }

    /// Each device owns one row, so devices never compete for the same record.
    static func newestRemoteSession(
        in container: ModelContainer,
        excludingDeviceID deviceID: String
    ) -> RemotePlaybackSession? {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<PlaybackSessionSync>(
            predicate: #Predicate { $0.id != deviceID },
            sortBy: [SortDescriptor(\PlaybackSessionSync.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        guard let row = try? context.fetch(descriptor).first else { return nil }
        return RemotePlaybackSession(
            episodeURL: row.episodeURL,
            position: row.position,
            isPlaying: row.isPlaying,
            updatedAt: row.updatedAt,
            feedURL: row.feedURL
        )
    }
}

/// Result of one playback-session upsert, so callers can tell an export-worthy
/// change from an equivalent republish (#549).
enum PlaybackSessionUpsertOutcome: Sendable, Equatable {
    case inserted
    case updated
    /// Same episode, play state and (within tolerance) position: the row and
    /// its `updatedAt` stay untouched, so other devices' ordering is unchanged.
    case unchanged
    /// An older queued snapshot drained after a newer write.
    case stale
}

@ModelActor
actor PlaybackSessionSyncWriter {
    /// Positions closer than this are the same session for followers, which
    /// only move a paused player for a difference of two seconds or more.
    static let equivalentPositionTolerance: Double = 1

    static func isEquivalent(_ snapshot: PlaybackSessionSnapshot, to row: PlaybackSessionSync) -> Bool {
        row.episodeURL == snapshot.episodeURL
            && row.feedURL == snapshot.identity.feedURL
            && row.episodeID == snapshot.identity.episodeID
            && row.isPlaying == snapshot.isPlaying
            && abs(row.position - snapshot.position) < equivalentPositionTolerance
    }

    @discardableResult
    func upsert(
        _ snapshot: PlaybackSessionSnapshot,
        at date: Date,
        deviceID: String = ListeningDeviceIdentity.current().id,
        origin: PortableWriteCounters.Origin = .playbackSessionDirect,
        save: @Sendable (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> PlaybackSessionUpsertOutcome {
        do {
            var descriptor = FetchDescriptor<PlaybackSessionSync>(
                predicate: #Predicate { $0.id == deviceID }
            )
            descriptor.fetchLimit = 1
            let outcome: PlaybackSessionUpsertOutcome
            if let row = try modelContext.fetch(descriptor).first {
                // A queued snapshot can drain after a newer direct write.
                guard date >= row.updatedAt else {
                    PortableWriteCounters.record(origin, outcome: .noOp)
                    return .stale
                }
                // Assigning equal values still restamped updatedAt and pulled
                // other devices back to this session on an idle republish.
                guard Self.isEquivalent(snapshot, to: row) == false else {
                    PortableWriteCounters.record(origin, outcome: .noOp)
                    return .unchanged
                }
                row.feedURL = snapshot.identity.feedURL
                row.episodeID = snapshot.identity.episodeID
                row.episodeURL = snapshot.episodeURL
                row.position = snapshot.position
                row.isPlaying = snapshot.isPlaying
                row.updatedAt = date
                outcome = .updated
            } else {
                modelContext.insert(PlaybackSessionSync(deviceID: deviceID, snapshot: snapshot, updatedAt: date))
                outcome = .inserted
            }
            if modelContext.hasChanges { try save(modelContext) }
            PortableWriteCounters.record(origin, outcome: .effective)
            return outcome
        } catch {
            modelContext.rollback()
            PortableWriteCounters.record(origin, outcome: .failed)
            throw error
        }
    }
}
