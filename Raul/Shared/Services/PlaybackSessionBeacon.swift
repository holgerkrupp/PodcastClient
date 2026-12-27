import Foundation

// Resuming on another device. `PlaybackSessionSync` travels through Core Data,
// which only uploads while the app is open: a pause from the lock screen stayed
// on the iPhone until its next launch. This copy in the iCloud key-value store is
// handed to the system at once and needs no database access in the background.

/// What one device last played. Every device writes only its own entry.
struct PlaybackSessionBeacon: Codable, Sendable, Equatable {
    var resetGeneration: Int64 = 0
    var feedURL: String
    var episodeID: String
    var episodeURL: String
    var position: Double
    var isPlaying: Bool
    var updatedAt: Date
    /// The newest session of another device this one had taken into account.
    /// Tells a deliberate rewind from playback that started at an outdated position.
    var knownThrough: Date?

    var episodeKey: String { StableIdentityKey.make(feedURL, episodeID) }
}

enum PlaybackSessionBeaconStore {
    private static let prefix = "playbackSession.v1."
    private static let ownKey = "playbackSession.own"

    /// The last session of this device. Kept locally too, so it is available
    /// for private feeds, which are never written to the key-value store.
    static var own: PlaybackSessionBeacon? {
        guard let data = UserDefaults.standard.data(forKey: ownKey) else { return nil }
        return try? JSONDecoder().decode(PlaybackSessionBeacon.self, from: data)
    }

    static func publish(_ beacon: PlaybackSessionBeacon, isPrivate: Bool) {
        guard let data = try? JSONEncoder().encode(beacon) else { return }
        UserDefaults.standard.set(data, forKey: ownKey)
        guard isPrivate == false else { return }
        let store = NSUbiquitousKeyValueStore.default
        store.set(data, forKey: prefix + ListeningDeviceIdentity.current().id)
        store.synchronize()
    }

    /// The other devices' sessions, keyed by device. Ignores anything from
    /// before a full reset.
    static func others() -> [String: PlaybackSessionBeacon] {
        let ownDeviceID = ListeningDeviceIdentity.current().id
        let generation = DeleteAllDataService.appliedGeneration
        var beacons: [String: PlaybackSessionBeacon] = [:]
        let store = NSUbiquitousKeyValueStore.default
        store.synchronize()
        for (key, value) in store.dictionaryRepresentation
        where key.hasPrefix(prefix) {
            let deviceID = String(key.dropFirst(prefix.count))
            guard deviceID != ownDeviceID,
                  let data = value as? Data,
                  let beacon = try? JSONDecoder().decode(PlaybackSessionBeacon.self, from: data),
                  generation == 0 || beacon.resetGeneration == generation else { continue }
            beacons[deviceID] = beacon
        }
        return beacons
    }
}

extension RemotePlaybackSession {
    init(_ beacon: PlaybackSessionBeacon) {
        self.init(
            episodeURL: beacon.episodeURL,
            position: beacon.position,
            isPlaying: beacon.isPlaying,
            updatedAt: beacon.updatedAt,
            feedURL: beacon.feedURL,
            episodeID: beacon.episodeID,
            knownThrough: beacon.knownThrough
        )
    }

    var episodeKey: String { StableIdentityKey.make(feedURL, episodeID) }
}

/// Decides between two devices' positions in the same episode.
///
/// A device that knew the other's position moved away from it on purpose, so the
/// later one counts, also for a rewind. If it did not know, for example because
/// iCloud had not delivered it yet, the furthest position counts.
enum PlaybackPositionPolicy {
    /// This device's position and what it is based on.
    struct Local: Sendable, Equatable {
        var position: Double
        var updatedAt: Date
        /// The newest remote session already taken into account here.
        var knownThrough: Date?
    }

    /// Smaller differences are the same position.
    static let tolerance: Double = 2
    /// CloudKit stores dates with less precision than the key-value store.
    private static let dateTolerance: TimeInterval = 1

    /// The session to continue from, or nil to keep the local position.
    /// `sessions` must all belong to the local episode.
    static func continuation(
        from sessions: [RemotePlaybackSession],
        local: Local
    ) -> RemotePlaybackSession? {
        let ahead = sessions.filter {
            $0.position > local.position + tolerance && covers(local.knownThrough, $0.updatedAt) == false
        }
        if let furthest = ahead.max(by: { $0.position < $1.position }) { return furthest }
        return sessions
            .filter {
                $0.position < local.position - tolerance
                    && $0.updatedAt > local.updatedAt
                    && covers($0.knownThrough, local.updatedAt)
                    && covers(local.knownThrough, $0.updatedAt) == false
            }
            .max { $0.updatedAt < $1.updatedAt }
    }

    private static func covers(_ knownThrough: Date?, _ date: Date) -> Bool {
        guard let knownThrough else { return false }
        return knownThrough.addingTimeInterval(dateTolerance) >= date
    }

    /// One session per device: the newer of its key-value entry and its synced row.
    static func merged(
        rows: [String: RemotePlaybackSession],
        beacons: [String: PlaybackSessionBeacon]
    ) -> [RemotePlaybackSession] {
        rows.merging(beacons.mapValues(RemotePlaybackSession.init)) { row, beacon in
            guard row.updatedAt > beacon.updatedAt else { return beacon }
            // The row is written moments after the entry and lacks `knownThrough`.
            let isSameSession = row.episodeKey == beacon.episodeKey
                && abs(row.position - beacon.position) <= tolerance
            return isSameSession ? beacon : row
        }
        .values
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// A device's saved state of one episode.
    struct SavedState: Sendable, Equatable {
        var position: Double
        /// The furthest position the device knew about.
        var furthest: Double
        var isPlayed: Bool
    }

    /// Whether `state` holds progress that the device behind `other` had not
    /// received when it saved its own position. Whichever is newer, taking the
    /// other position would lose progress. A state that knows the furthest
    /// position but is behind it is a rewind.
    static func isProgress(_ state: SavedState, unknownTo other: SavedState) -> Bool {
        state.isPlayed == false
            && other.isPlayed == false
            && max(other.position, other.furthest) + tolerance < state.position
    }
}
