import Foundation
import os

/// What the first connection would change. It never removes anything.
struct GPodderMergePlan: Sendable, Equatable {
    var toAddLocally: [String]
    var toAddRemotely: [String]
    /// Server timestamp of the snapshot the plan was computed from.
    var remoteTimestamp: Int
    /// Normalized keys of every podcast the server lists.
    var remoteKeys: [String: String]

    var isEmpty: Bool { toAddLocally.isEmpty && toAddRemotely.isEmpty }
}

/// Pure decisions, kept separate from I/O so they are easy to test.
enum GPodderSyncRules {
    /// First connection: union both sides, never remove.
    static func initialMergePlan(
        local: [GPodderLocalSubscription],
        remote: GPodderSubscriptionChanges
    ) -> GPodderMergePlan {
        let localKeys = Set(local.map(\.key))
        var remoteKeys: [String: String] = [:]
        for url in remote.add {
            guard let parsed = URL(string: url), GPodderPrivacy.isEligibleEpisodeURL(parsed) else { continue }
            remoteKeys[GPodderPrivacy.feedKey(parsed)] = url
        }
        let toAddLocally = remoteKeys
            .filter { localKeys.contains($0.key) == false }
            .map(\.value)
            .sorted()
        let toAddRemotely = local
            .filter { $0.isEligible && remoteKeys[$0.key] == nil }
            .map(\.url)
            .sorted()
        return GPodderMergePlan(
            toAddLocally: toAddLocally,
            toAddRemotely: toAddRemotely,
            remoteTimestamp: remote.timestamp,
            remoteKeys: remoteKeys
        )
    }

    /// Builds an upload action for a local progress commit, or `nil` when it
    /// must not be exported (private, imported from the server, no duration).
    static func playAction(
        for playback: GPodderLocalPlayback,
        deviceID: String,
        importedMarkers: [String: Date]
    ) -> GPodderEpisodeAction? {
        guard GPodderPrivacy.isEligibleFeed(playback.feedURL, accessProfileID: nil, accessKindRawValue: nil),
              GPodderPrivacy.isEligibleEpisodeURL(playback.episodeURL) else {
            return nil
        }
        if let imported = importedMarkers[playback.episodeURL.absoluteString],
           abs(imported.timeIntervalSince(playback.lastPlayed)) < 1 {
            return nil
        }
        guard let duration = playback.duration, duration.isFinite, duration >= 1 else { return nil }
        let position = Int(min(max(0, playback.position), duration).rounded())
        return GPodderEpisodeAction(
            podcast: playback.feedURL.absoluteString,
            episode: playback.episodeURL.absoluteString,
            device: deviceID,
            action: "play",
            timestamp: GPodderTimestamp.string(from: playback.lastPlayed),
            // The exact start of the listening segment is not tracked; a
            // zero-length segment avoids claiming listening that didn't happen.
            started: position,
            position: position,
            total: Int(duration.rounded())
        )
    }

    /// Newest play action per episode, ignoring this device's own uploads,
    /// actions without a timestamp or position, and every non-play action.
    static func applicablePlayActions(
        _ actions: [GPodderEpisodeAction],
        ownDeviceID: String
    ) -> [GPodderEpisodeAction] {
        var newest: [String: GPodderEpisodeAction] = [:]
        for action in actions where action.isPlay {
            guard action.device != ownDeviceID,
                  let date = action.date,
                  action.position != nil,
                  URL(string: action.podcast) != nil,
                  URL(string: action.episode) != nil else { continue }
            if let existing = newest[action.episode], let existingDate = existing.date, existingDate >= date {
                continue
            }
            newest[action.episode] = action
        }
        return newest.values.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }
}

/// Runs one sync pass against one account. State is persisted after every
/// step so an interruption resumes rather than repeats or loses work.
actor GPodderSyncEngine {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "UpNext", category: "GPodderSync")
    static let playbackScanLimit = 200

    private let client: GPodderClient
    private let makeLibrary: @Sendable () -> any GPodderLibrary
    private var cachedLibrary: (any GPodderLibrary)?
    private let stateFile: GPodderStateFile
    private let deviceID: String
    private let now: @Sendable () -> Date
    private(set) var state: GPodderSyncState

    init(
        client: GPodderClient,
        library: @escaping @Sendable () -> any GPodderLibrary,
        stateFile: GPodderStateFile,
        deviceID: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.makeLibrary = library
        self.stateFile = stateFile
        self.deviceID = deviceID
        self.now = now
        self.state = stateFile.load()
    }

    /// Created lazily on this actor: a SwiftData model actor created on the
    /// main thread would run its fetches there.
    private var library: any GPodderLibrary {
        if let cachedLibrary { return cachedLibrary }
        let library = makeLibrary()
        cachedLibrary = library
        return library
    }

    private func persist() throws {
        try stateFile.save(state)
    }

    // MARK: Subscriptions

    /// Reads both sides without changing either.
    func prepareInitialMerge() async throws -> GPodderMergePlan {
        guard let local = await library.subscriptions() else { throw GPodderError.invalidResponse }
        let remote = try await client.subscriptionChanges(deviceID: deviceID, since: 0)
        return GPodderSyncRules.initialMergePlan(local: local, remote: remote)
    }

    /// Applies a merge the user confirmed. Adds on both sides; removes nothing.
    func applyInitialMerge(_ plan: GPodderMergePlan) async throws {
        var known = plan.remoteKeys
        var failedLocalAdds = 0
        for url in plan.toAddLocally {
            try Task.checkCancellation()
            guard let feedURL = URL(string: url) else { continue }
            do {
                try await library.subscribe(feedURL: feedURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Not known: a podcast that is missing locally must never be
                // pushed as a removal. The user can subscribe manually.
                known.removeValue(forKey: GPodderPrivacy.feedKey(feedURL))
                failedLocalAdds += 1
            }
        }
        if plan.toAddRemotely.isEmpty == false {
            let response = try await client.uploadSubscriptionChanges(
                deviceID: deviceID,
                add: plan.toAddRemotely,
                remove: []
            )
            for url in plan.toAddRemotely {
                if let key = GPodderPrivacy.feedKey(url) { known[key] = url }
            }
            applyRewrites(response.updateURLs, to: &known)
        }
        state.knownFeeds = known
        state.subscriptionsSince = plan.remoteTimestamp
        state.initialMergeCompleted = true
        try persist()
        Self.logger.info("gpodder initial merge: local_adds=\(plan.toAddLocally.count) remote_adds=\(plan.toAddRemotely.count) failed=\(failedLocalAdds)")
    }

    func syncSubscriptions() async throws {
        guard state.initialMergeCompleted, let since = state.subscriptionsSince else { return }
        // An unreadable library must never become a list of removals.
        guard let local = await library.subscriptions() else { return }
        var localKeys = Set(local.map(\.key))

        // Pull first and apply, then advance the cursor.
        let changes = try await client.subscriptionChanges(deviceID: deviceID, since: since)
        for url in changes.add {
            try Task.checkCancellation()
            guard let feedURL = URL(string: url), GPodderPrivacy.isEligibleEpisodeURL(feedURL) else { continue }
            let key = GPodderPrivacy.feedKey(feedURL)
            state.pendingRemoteRemovals.removeAll { $0 == key }
            if localKeys.contains(key) {
                state.knownFeeds[key] = url
                continue
            }
            do {
                try await library.subscribe(feedURL: feedURL)
                state.knownFeeds[key] = url
                localKeys.insert(key)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Leave it unknown: it will not be pushed as a removal, and
                // the user can subscribe manually.
            }
        }
        for url in changes.remove {
            guard let key = GPodderPrivacy.feedKey(url) else { continue }
            let wasKnown = state.knownFeeds.removeValue(forKey: key) != nil
            // Only a podcast this account knew about is offered for removal,
            // and only after the user reviews it.
            if wasKnown, localKeys.contains(key), state.pendingRemoteRemovals.contains(key) == false {
                state.pendingRemoteRemovals.append(key)
            }
        }
        state.subscriptionsSince = changes.timestamp
        try persist()

        // Push local changes since the last agreed set.
        state.pendingRemoteRemovals.removeAll { localKeys.contains($0) == false }
        let pendingRemoval = Set(state.pendingRemoteRemovals)
        let adds = local.filter {
            $0.isEligible && state.knownFeeds[$0.key] == nil && pendingRemoval.contains($0.key) == false
        }
        let removedKeys = local.isEmpty
            ? []
            : state.knownFeeds.keys.filter { localKeys.contains($0) == false && pendingRemoval.contains($0) == false }
        guard adds.isEmpty == false || removedKeys.isEmpty == false else {
            try persist()
            return
        }
        let removeURLs = removedKeys.compactMap { state.knownFeeds[$0] }
        let response = try await client.uploadSubscriptionChanges(
            deviceID: deviceID,
            add: adds.map(\.url),
            remove: removeURLs
        )
        for add in adds { state.knownFeeds[add.key] = add.url }
        for key in removedKeys { state.knownFeeds.removeValue(forKey: key) }
        applyRewrites(response.updateURLs, to: &state.knownFeeds)
        try persist()
        Self.logger.info("gpodder subscriptions: pulled_adds=\(changes.add.count) pulled_removes=\(changes.remove.count) pushed_adds=\(adds.count) pushed_removes=\(removeURLs.count)")
    }

    /// The server's sanitized URL replaces ours for future uploads; the local
    /// library keeps its own feed URL.
    private func applyRewrites(_ rewrites: [[String]]?, to known: inout [String: String]) {
        for pair in rewrites ?? [] where pair.count == 2 {
            guard let oldKey = GPodderPrivacy.feedKey(pair[0]), known[oldKey] != nil else { continue }
            if pair[1].isEmpty {
                known.removeValue(forKey: oldKey)
            } else {
                known[oldKey] = pair[1]
            }
        }
    }

    func resolveRemoteRemoval(feedKey: String, removeLocally: Bool) async throws {
        if removeLocally {
            try await library.removePodcast(feedKey: feedKey)
        }
        state.pendingRemoteRemovals.removeAll { $0 == feedKey }
        if removeLocally == false {
            // Keeping it locally makes it a local add again on the next sync.
            state.knownFeeds.removeValue(forKey: feedKey)
        }
        try persist()
    }

    // MARK: Playback

    func syncPlayback() async throws {
        let scanStart = now()
        guard let watermark = state.playbackWatermark else {
            // No history backfill: only listening after enabling is exported.
            state.playbackWatermark = scanStart
            try persist()
            try await pullPlayback()
            return
        }

        // 1. Collect local progress commits into the durable outbox.
        if let scan = await library.playbackChanges(since: watermark, limit: Self.playbackScanLimit) {
            let actions = scan.items.compactMap {
                GPodderSyncRules.playAction(for: $0, deviceID: deviceID, importedMarkers: state.importedMarkers)
            }
            state.appendToOutbox(actions)
            if let newest = scan.newestScanned {
                state.playbackWatermark = max(newest, watermark)
            }
            try persist()
        }

        // 2. Upload; the outbox is cleared only after the server accepted it.
        if state.outbox.isEmpty == false {
            let pending = state.outbox
            try await client.uploadEpisodeActions(pending)
            state.outbox.removeAll { pending.contains($0) }
            try persist()
        }

        try await pullPlayback()
    }

    private func pullPlayback() async throws {
        let response = try await client.episodeActions(since: state.actionsSince ?? 0)
        let incoming = GPodderSyncRules.applicablePlayActions(
            state.unmatchedActions + response.actions,
            ownDeviceID: deviceID
        )
        var retained: [GPodderEpisodeAction] = []
        var applied = 0
        for action in incoming {
            try Task.checkCancellation()
            guard let feedURL = URL(string: action.podcast),
                  let episodeURL = URL(string: action.episode),
                  let date = action.date,
                  let position = action.position else { continue }
            switch await library.applyRemotePlay(
                feedURL: feedURL,
                episodeURL: episodeURL,
                position: Double(position),
                at: date
            ) {
            case .applied(let lastPlayed):
                state.recordImported(episodeURL: episodeURL.absoluteString, lastPlayed: lastPlayed)
                applied += 1
            case .notNewer:
                break
            case .unmatched, .failed:
                retained.append(action)
            }
        }
        state.unmatchedActions = []
        state.retainUnmatched(retained)
        // Advance only after everything pulled was applied or retained.
        state.actionsSince = response.timestamp
        state.lastSuccessfulSync = now()
        state.lastErrorCategory = nil
        try persist()
        Self.logger.info("gpodder playback: pulled=\(response.actions.count) applied=\(applied) retained=\(retained.count)")
    }

    func recordSuccess() throws {
        state.lastSuccessfulSync = now()
        state.lastErrorCategory = nil
        try persist()
    }

    func recordFailure(_ category: String) {
        state.lastErrorCategory = category
        try? persist()
        Self.logger.notice("gpodder sync failed: \(category, privacy: .public)")
    }
}
