import Foundation
import SwiftData

struct RemotePlaybackSession: Sendable, Equatable {
    let episodeURL: String
    let position: Double
    let isPlaying: Bool
    let updatedAt: Date
    var feedURL: String = ""
    var episodeID: String = ""
    /// See `PlaybackSessionBeacon.knownThrough`. Synced rows do not carry it.
    var knownThrough: Date?
}

enum PlaybackSessionSyncPolicy {
    private static let handledThroughKey = "playbackSession.handledThrough"

    /// Newest local session this device published. Keeping it in defaults
    /// covers a publish still waiting in the outbox. A remote preview uses an
    /// in-memory cursor so an untouched preview can be offered again on launch.
    @MainActor
    static var handledThrough: Date? {
        get { UserDefaults.standard.object(forKey: handledThroughKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: handledThroughKey) }
    }

    static func shouldFollow(_ session: RemotePlaybackSession, handledThrough: Date?) -> Bool {
        guard let handledThrough else { return true }
        return session.updatedAt > handledThrough
    }

    private static let seenThroughKey = "playbackSession.seenThrough"

    /// The newest remote session taken into account when this device last
    /// published. Falls back to that publish for installs from before this key.
    @MainActor
    static var seenThrough: Date? {
        get { UserDefaults.standard.object(forKey: seenThroughKey) as? Date ?? handledThrough }
        set { UserDefaults.standard.set(newValue, forKey: seenThroughKey) }
    }

    /// Each device owns one row, so devices never compete for the same record.
    static func remoteSessions(
        in container: ModelContainer,
        excludingDeviceID deviceID: String
    ) -> [String: RemotePlaybackSession] {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<PlaybackSessionSync>(
            predicate: #Predicate { $0.id != deviceID },
            sortBy: [SortDescriptor(\PlaybackSessionSync.updatedAt, order: .reverse), SortDescriptor(\PlaybackSessionSync.id)]
        )
        descriptor.fetchLimit = 20
        let rows = (try? context.fetch(descriptor)) ?? []
        return Dictionary(rows.map { row in
            (row.id, RemotePlaybackSession(
                episodeURL: row.episodeURL,
                position: row.position,
                isPlaying: row.isPlaying,
                updatedAt: row.updatedAt,
                feedURL: row.feedURL,
                episodeID: row.episodeID
            ))
        }, uniquingKeysWith: { newer, _ in newer })
    }

#if !os(tvOS)
    /// Resolve within the same feed. Older rows without episode identity can
    /// still use the enclosure, provided it identifies one unambiguous episode.
    static func localEpisodeID(for session: RemotePlaybackSession, in container: ModelContainer) throws -> PersistentIdentifier? {
        guard let enclosure = URL(string: session.episodeURL),
              let scheme = enclosure.scheme?.lowercased(),
              ["http", "https"].contains(scheme), enclosure.host() != nil else { return nil }
        let context = ModelContext(container)
        let feedKeys = session.feedURL.isEmpty
            ? [] : URL(string: session.feedURL)?.podcastFeedComparisonKeys ?? []
        let hasIdentity = session.episodeID.isEmpty == false

        func matches(_ episode: Episode) -> Bool {
            if feedKeys.isEmpty == false {
                guard let feed = episode.podcast?.feed,
                      feed.podcastFeedComparisonKeys.isDisjoint(with: feedKeys) == false else { return false }
            }
            return hasIdentity == false || episode.stableEpisodeIdentity.episodeID == session.episodeID
        }

        let exact = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.url == enclosure }))
            .filter(matches)
        if exact.count == 1 { return exact.first?.persistentModelID }
        guard exact.isEmpty, feedKeys.isEmpty == false, session.episodeID.hasPrefix("guid:") else { return nil }

        // A feed or enclosure spelling can change. A GUID alone cannot prove
        // that a different enclosure has the same playback timeline.
        let guid = String(session.episodeID.dropFirst("guid:".count))
        let enclosureKey = enclosedTimelineURL(enclosure)
        let candidates = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid }))
            .filter { episode in
                matches(episode) && episode.url.flatMap(enclosedTimelineURL) == enclosureKey
            }
        return candidates.count == 1 ? candidates.first?.persistentModelID : nil
    }

    private static func enclosedTimelineURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.host = components.host?.lowercased()
        components.scheme = components.scheme?.lowercased()
        components.fragment = nil
        return components.url
    }
#endif

    static func continuationPosition(_ position: TimeInterval, duration: TimeInterval?) -> TimeInterval? {
        guard position.isFinite, position >= 0 else { return nil }
        if let duration, duration.isFinite, duration > 0, position >= duration { return nil }
        return position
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
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PlaybackSessionSyncWriter")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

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
