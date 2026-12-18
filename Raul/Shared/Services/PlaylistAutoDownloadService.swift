//
//  PlaylistAutoDownloadService.swift
//  Raul
//

import Foundation
import SwiftData

enum PlaylistAutoDownloadPolicyResult: Sendable, Equatable {
    case completed
    case deferred(reason: String)
}

/// Device-local handoff state for playlist policy work. Playlist membership is
/// the source of truth; these IDs only make a committed mutation recoverable if
/// the process ends before URLSession registration. No feed URL or episode
/// content is stored here.
final class PlaylistAutoDownloadIntentStore: @unchecked Sendable {
    static let shared = PlaylistAutoDownloadIntentStore()

    private static let key = "playlist-auto-download.pending.v1"
    private let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    @discardableResult
    func enqueue(playlistID: UUID) -> String {
        lock.lock()
        defer { lock.unlock() }
        var intents = storedIntents()
        let token = UUID().uuidString
        intents[playlistID.uuidString] = token
        defaults.set(intents, forKey: Self.key)
        return token
    }

    func remove(playlistID: UUID, token: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        var intents = storedIntents()
        guard token == nil || intents[playlistID.uuidString] == token else { return }
        intents[playlistID.uuidString] = nil
        defaults.set(intents, forKey: Self.key)
    }

    func token(for playlistID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storedIntents()[playlistID.uuidString]
    }

    func pendingPlaylistIDs() -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(storedIntents().keys.compactMap(UUID.init(uuidString:)))
    }

    func pendingIntents() -> [(playlistID: UUID, token: String)] {
        lock.lock()
        defer { lock.unlock() }
        return storedIntents().compactMap { key, token in
            guard let playlistID = UUID(uuidString: key) else { return nil }
            return (playlistID: playlistID, token: token)
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: Self.key)
    }

    private func storedIntents() -> [String: String] {
        if let intents = defaults.dictionary(forKey: Self.key) as? [String: String] {
            return intents
        }
        // Migrate the first implementation, which stored only coalesced IDs.
        let legacyIDs = defaults.stringArray(forKey: Self.key) ?? []
        return Dictionary(uniqueKeysWithValues: legacyIDs.map { ($0, UUID().uuidString) })
    }
}

/// Keeps a playlist's first episodes downloaded.
///
/// This is deliberately independent of `EpisodeActor.applyAutomaticDownloadPolicy`,
/// which only ever looks at a single podcast's newest or oldest unplayed
/// episodes. A playlist mixes shows and carries a user-defined order, so the
/// only thing that decides what to fetch here is the playlist order itself.
///
/// The policy never deletes anything: leaving the playlist (or the per-podcast
/// policy) stays the only thing that removes a downloaded file.
@ModelActor
actor PlaylistAutoDownloadService {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PlaylistAutoDownloadService")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    /// Why a read could not produce a trustworthy answer. Always retryable.
    private struct TransientReadError: Error {
        let reason: String
    }

    private enum SelectionState {
        case missing
        case disabled
        case smartPlaylist
        case ready(limit: Int?, urls: [URL], entryCount: Int, unresolvedEpisodes: Int)
    }

    private func log(_ message: String) async {
        await PlaylistAutoDownloadLog.log(message)
    }

    private func playlist(id: UUID) throws -> Playlist? {
        var descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == id }
        )
        descriptor.fetchLimit = 1
        do {
            return try modelContext.fetch(descriptor).first
        } catch {
            throw TransientReadError(reason: "transient-playlist-read")
        }
    }

    /// Entries are read through their own fetch rather than through
    /// `playlist.items`, so an invalidated relationship object cannot trap while
    /// another context is writing the playlist. See `PlaylistModelActor`.
    private func orderedEntries(in playlistID: UUID) throws -> [PlaylistEntry] {
        let descriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.playlist?.id == playlistID
            },
            sortBy: [
                SortDescriptor(\PlaylistEntry.order, order: .forward),
                SortDescriptor(\PlaylistEntry.dateAdded, order: .forward)
            ]
        )
        do {
            return try modelContext.fetch(descriptor)
        } catch {
            throw TransientReadError(reason: "transient-entries-read")
        }
    }

    private func autoDownloadPlaylistIDs() throws -> [UUID] {
        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.autoDownloadEnabled == true }
        )
        do {
            return try modelContext.fetch(descriptor)
                .filter { $0.isSmartPlaylist == false }
                .map(\.id)
        } catch {
            throw TransientReadError(reason: "transient-playlists-read")
        }
    }

    /// Whether any playlist would need the network gate re-checked once Wi-Fi
    /// comes back. A failed read answers true so recovery is not skipped.
    func hasPlaylistsWithAutoDownload() -> Bool {
        guard let ids = try? autoDownloadPlaylistIDs() else { return true }
        return ids.isEmpty == false
    }

    func applyPolicyToAllPlaylists(
        force: Bool = false,
        excluding excluded: Set<UUID> = [],
        origin: String = "apply-all"
    ) async {
        let allIDs: [UUID]
        do {
            allIDs = try autoDownloadPlaylistIDs()
        } catch {
            await log("origin=\(origin) apply-all read-failed retry=scheduled")
            await PlaylistAutoDownloadRuntime.current.drain.scheduleSweepRetry(
                modelContainer: modelContainer,
                origin: origin
            )
            return
        }
        let playlistIDs = allIDs.filter { excluded.contains($0) == false }
        guard playlistIDs.isEmpty == false else { return }

        await log("origin=\(origin) apply-all count=\(playlistIDs.count) excluded=\(excluded.count) force=\(force)")
        for playlistID in playlistIDs {
            _ = await applyPolicy(for: playlistID, force: force, origin: origin)
        }
    }

    private func selection(for playlistID: UUID) throws -> SelectionState {
        guard let playlist = try playlist(id: playlistID) else { return .missing }
        guard playlist.autoDownloadEnabled else { return .disabled }
        guard playlist.isSmartPlaylist == false else { return .smartPlaylist }

        let limit = playlist.resolvedAutoDownloadEpisodeLimit
        let entries = try orderedEntries(in: playlistID)

        // Walk in playlist order; entries whose episode relationship is not
        // resolved yet are counted so the caller can retry rather than
        // acknowledge work it could not see.
        var targetEpisodes: [Episode] = []
        var unresolved = 0
        for entry in entries {
            if let limit, targetEpisodes.count >= limit { break }
            if let episode = entry.episode {
                targetEpisodes.append(episode)
            } else {
                unresolved += 1
            }
        }

        let globalTitle = "de.holgerkrupp.podbay.queue"
        var globalDescriptor = FetchDescriptor<PodcastSettings>(
            predicate: #Predicate<PodcastSettings> { $0.title == globalTitle }
        )
        globalDescriptor.fetchLimit = 1
        let globalSettings: PodcastSettings?
        do {
            globalSettings = try modelContext.fetch(globalDescriptor).first
        } catch {
            throw TransientReadError(reason: "transient-settings-read")
        }

        let urls = targetEpisodes.compactMap { episode -> URL? in
            guard let episodeURL = episode.url else { return nil }
            // A sideloaded file has no remote to fetch, and anything already on
            // disk is nothing to re-fetch.
            guard episode.source != .sideLoaded else { return nil }
            guard episode.metaData?.calculatedIsAvailableLocally != true else { return nil }
            let customSettings = episode.podcast?.settings
            let resolvedSettings = customSettings?.isEnabled == true ? customSettings : globalSettings
            if let resolvedSettings,
               resolvedSettings.autoDownloadFilter
                   .eligibility(for: SmartPlaylistEngine.eligibilityValues(for: episode))
                   .isEligible == false {
                return nil
            }
            return episodeURL
        }
        return .ready(limit: limit, urls: urls, entryCount: entries.count, unresolvedEpisodes: unresolved)
    }

    /// The episodes this playlist's policy would fetch, in playlist order.
    ///
    /// Split out of `applyPolicy` so the selection rule stays verifiable without
    /// a network round trip. Returns nothing for a playlist whose policy is off
    /// (or when the read fails; `applyPolicy` treats that as retryable instead).
    func pendingDownloadURLs(for playlistID: UUID) -> [URL] {
        guard case .ready(_, let urls, _, _)? = try? selection(for: playlistID) else { return [] }
        return urls
    }

    func applyPolicy(
        for playlistID: UUID,
        force: Bool = false,
        origin: String = "direct"
    ) async -> PlaylistAutoDownloadPolicyResult {
        let runtime = PlaylistAutoDownloadRuntime.current
        let id = PlaylistAutoDownloadLog.shortID(playlistID)
        let generation = PlaylistAutoDownloadLog.generation(runtime.store.token(for: playlistID))

        switch await runtime.throttle.begin(playlistID: playlistID, force: force) {
        case .run:
            break
        case .skip(let reason, let retryAfter):
            await log("origin=\(origin) playlist=\(id) gen=\(generation) throttled reason=\(reason) force=\(force)")
            if let retryAfter {
                // Cooldown: one coalesced trailing pass when it expires.
                await runtime.drain.scheduleTrailing(
                    playlistID: playlistID,
                    after: retryAfter,
                    modelContainer: modelContainer,
                    reason: reason
                )
            }
            // In-flight: the running pass reports back through
            // `throttle.finish`, which schedules the trailing pass.
            return .deferred(reason: reason)
        }

        let result = await runPolicy(playlistID: playlistID, origin: origin, id: id, generation: generation)

        // Awaited inline (not in a detached task) so a caller that re-enters
        // right after this pass cannot observe a stale in-flight flag.
        let blockedWhileRunning = await runtime.throttle.finish(playlistID: playlistID)
        if blockedWhileRunning {
            await runtime.drain.scheduleTrailing(
                playlistID: playlistID,
                after: 0,
                modelContainer: modelContainer,
                reason: "was-blocked-in-flight"
            )
        }
        return result
    }

    private func runPolicy(
        playlistID: UUID,
        origin: String,
        id: String,
        generation: String
    ) async -> PlaylistAutoDownloadPolicyResult {
        let state: SelectionState
        do {
            state = try selection(for: playlistID)
        } catch let error as TransientReadError {
            await log("origin=\(origin) playlist=\(id) gen=\(generation) read-failed reason=\(error.reason)")
            return .deferred(reason: error.reason)
        } catch {
            await log("origin=\(origin) playlist=\(id) gen=\(generation) read-failed reason=transient-unknown")
            return .deferred(reason: "transient-unknown")
        }

        let limit: Int?
        let pendingEpisodeURLs: [URL]
        let unresolved: Int
        switch state {
        case .missing:
            await log("origin=\(origin) playlist=\(id) gen=\(generation) complete reason=playlist-not-found")
            return .completed
        case .disabled:
            await log("origin=\(origin) playlist=\(id) gen=\(generation) complete reason=disabled enabled=false")
            return .completed
        case .smartPlaylist:
            // Smart playlists resolve their contents by scanning every episode,
            // which is far too heavy to run on every playlist mutation.
            await log("origin=\(origin) playlist=\(id) gen=\(generation) complete reason=smart-playlist")
            return .completed
        case .ready(let readyLimit, let urls, let entryCount, let unresolvedEpisodes):
            limit = readyLimit
            pendingEpisodeURLs = urls
            unresolved = unresolvedEpisodes
            await log(
                "origin=\(origin) playlist=\(id) gen=\(generation) enabled=true limit=\(limit.map(String.init) ?? "all") entries=\(entryCount) eligible=\(urls.count) unresolved=\(unresolvedEpisodes)"
            )
        }

        var deferredReasons: [String] = []
        if pendingEpisodeURLs.isEmpty == false {
            let networkMode = await PodcastSettingsModelActor(modelContainer: modelContainer)
                .globalAutoDownloadNetworkMode()
            guard await AutoDownloadNetworkGate.canScheduleDownloads(for: networkMode) else {
                await log(
                    "origin=\(origin) playlist=\(id) gen=\(generation) deferred reason=network-gate network=\(networkMode.rawValue) eligible=\(pendingEpisodeURLs.count) retry=on-network-recovery"
                )
                return .deferred(reason: "network-gate")
            }

            let episodeActor = EpisodeActor(modelContainer: modelContainer)
            for episodeURL in pendingEpisodeURLs {
                let outcome = await episodeActor.download(
                    episodeURL: episodeURL,
                    networkMode: networkMode
                )
                switch outcome {
                case .deferred(let reason), .failed(let reason):
                    deferredReasons.append(reason)
                case .alreadyAvailable, .alreadyScheduled, .scheduled:
                    break
                }
            }
            await log("origin=\(origin) playlist=\(id) gen=\(generation) registered=\(pendingEpisodeURLs.count - deferredReasons.count) deferred=\(deferredReasons.count)")
        } else {
            await log("origin=\(origin) playlist=\(id) gen=\(generation) nothing-to-download")
        }

        if let reason = deferredReasons.first {
            return .deferred(reason: reason)
        }
        if unresolved > 0 {
            return .deferred(reason: "transient-unresolved-episodes")
        }
        return .completed
    }
}

/// Redacted `[AutoDL]` logging helpers. Playlist IDs are shortened and no feed
/// or episode URLs are ever included.
enum PlaylistAutoDownloadLog {
    static func log(_ message: String) async {
        await MainActor.run {
            AppDiagnostics.log("[AutoDL] \(message)")
        }
    }

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }

    static func generation(_ token: String?) -> String {
        token.map { String($0.prefix(6)) } ?? "none"
    }
}

enum PlaylistAutoDownloadThrottleDecision: Sendable, Equatable {
    case run
    /// `retryAfter` is set for a cooldown (a timer should fire then); it is nil
    /// for an in-flight skip (the running pass wakes the trailing edge).
    case skip(reason: String, retryAfter: TimeInterval?)
}

/// Playlists change far more often than feeds do — every queue insert, removal
/// and reorder is a reason to re-check — so the policy is rate limited the same
/// way the per-podcast policy is. The in-flight guard applies to `force` too.
actor PlaylistAutoDownloadThrottle {
    static let shared = PlaylistAutoDownloadThrottle()

    private let minimumInterval: TimeInterval
    private let clock: @Sendable () -> Date
    private var lastStartedAtByPlaylist: [UUID: Date] = [:]
    private var inFlightPlaylists = Set<UUID>()
    private var blockedWhileInFlight = Set<UUID>()

    init(minimumInterval: TimeInterval = 60, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.minimumInterval = minimumInterval
        self.clock = clock
    }

    func begin(playlistID: UUID, force: Bool) -> PlaylistAutoDownloadThrottleDecision {
        let now = clock()
        if inFlightPlaylists.contains(playlistID) {
            blockedWhileInFlight.insert(playlistID)
            return .skip(reason: "already-in-flight", retryAfter: nil)
        }

        if force == false,
           let lastStartedAt = lastStartedAtByPlaylist[playlistID] {
            let elapsed = now.timeIntervalSince(lastStartedAt)
            if elapsed < minimumInterval {
                let remaining = minimumInterval - elapsed
                return .skip(reason: "cooldown-\(Int(remaining.rounded(.up)))s-remaining", retryAfter: remaining)
            }
        }

        inFlightPlaylists.insert(playlistID)
        lastStartedAtByPlaylist[playlistID] = now
        return .run
    }

    /// Returns whether another request was turned away while this pass ran.
    @discardableResult
    func finish(playlistID: UUID) -> Bool {
        inFlightPlaylists.remove(playlistID)
        return blockedWhileInFlight.remove(playlistID) != nil
    }
}

/// Dirty-state scheduler on top of the persisted intent generation.
///
/// - One drain per playlist at a time; requests that arrive meanwhile coalesce
///   into a single re-run against fresh membership.
/// - A newer intent generation observed after an evaluation triggers another
///   evaluation before the token is acknowledged.
/// - Cooldown / in-flight / transient-read skips get exactly one coalesced
///   trailing timer per playlist. Network-gate and other permanent results are
///   never retried here (network recovery and launch/foreground drains own them).
actor PlaylistAutoDownloadDrain {
    static let transientReasonPrefix = "transient-"

    private let store: PlaylistAutoDownloadIntentStore
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let clock: @Sendable () -> Date
    private let transientRetryBase: TimeInterval
    private let maxTransientAttempts: Int
    private let maxPassesPerDrain = 8

    private var running = Set<UUID>()
    private var rerun = Set<UUID>()
    private var trailing: [UUID: (fireAt: Date, task: Task<Void, Never>)] = [:]
    private var transientAttempts: [UUID: Int] = [:]
    private var sweepRetry: Task<Void, Never>?

    init(
        store: PlaylistAutoDownloadIntentStore,
        transientRetryBase: TimeInterval = 15,
        maxTransientAttempts: Int = 5,
        clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
        }
    ) {
        self.store = store
        self.transientRetryBase = transientRetryBase
        self.maxTransientAttempts = maxTransientAttempts
        self.clock = clock
        self.sleep = sleep
    }

    /// Test hook: whether any drain or trailing timer is outstanding.
    func isIdle() -> Bool {
        running.isEmpty && trailing.isEmpty && sweepRetry == nil
    }

    /// Evaluates a playlist, repeating while the intent generation keeps
    /// changing, and acknowledges only the token that was actually evaluated.
    func drain(
        playlistID: UUID,
        modelContainer: ModelContainer,
        force: Bool,
        origin: String
    ) async {
        let id = PlaylistAutoDownloadLog.shortID(playlistID)
        if running.contains(playlistID) {
            rerun.insert(playlistID)
            await PlaylistAutoDownloadLog.log("origin=\(origin) playlist=\(id) coalesced reason=drain-running")
            return
        }
        running.insert(playlistID)
        var passForce = force
        var passes = 0

        repeat {
            rerun.remove(playlistID)
            passes += 1
            let token = store.token(for: playlistID)
            let result = await PlaylistAutoDownloadService(modelContainer: modelContainer)
                .applyPolicy(for: playlistID, force: passForce, origin: origin)
            passForce = false

            switch result {
            case .completed:
                transientAttempts[playlistID] = nil
                let current = store.token(for: playlistID)
                if current == token {
                    if let token {
                        store.remove(playlistID: playlistID, token: token)
                        await PlaylistAutoDownloadLog.log(
                            "origin=\(origin) playlist=\(id) gen=\(PlaylistAutoDownloadLog.generation(token)) acknowledged"
                        )
                    }
                } else {
                    await PlaylistAutoDownloadLog.log(
                        "origin=\(origin) playlist=\(id) gen=\(PlaylistAutoDownloadLog.generation(token))->\(PlaylistAutoDownloadLog.generation(current)) generation-changed rerun=true"
                    )
                    rerun.insert(playlistID)
                }
            case .deferred(let reason):
                if reason.hasPrefix(Self.transientReasonPrefix) {
                    await scheduleTransientRetry(
                        playlistID: playlistID,
                        modelContainer: modelContainer,
                        reason: reason
                    )
                } else if store.token(for: playlistID) != token {
                    // Cooldown/in-flight/network results already arranged their
                    // own wakeup; a newer generation just needs another look.
                    rerun.insert(playlistID)
                }
            }
        } while rerun.contains(playlistID) && passes < maxPassesPerDrain

        let needsMore = rerun.remove(playlistID) != nil
        running.remove(playlistID)
        if needsMore {
            scheduleTrailing(
                playlistID: playlistID,
                after: 0,
                modelContainer: modelContainer,
                reason: "pass-limit"
            )
        }
    }

    /// Arms the single trailing evaluation for a playlist. An earlier pending
    /// fire time wins; a later request never postpones it.
    func scheduleTrailing(
        playlistID: UUID,
        after delay: TimeInterval,
        modelContainer: ModelContainer,
        reason: String
    ) {
        let fireAt = clock().addingTimeInterval(max(0, delay))
        if let existing = trailing[playlistID], existing.fireAt <= fireAt {
            return
        }
        trailing[playlistID]?.task.cancel()

        let sleepHook = sleep
        let task = Task { [weak self] in
            await sleepHook(delay)
            guard Task.isCancelled == false else { return }
            await self?.fireTrailing(playlistID: playlistID, modelContainer: modelContainer)
        }
        trailing[playlistID] = (fireAt, task)
        let id = PlaylistAutoDownloadLog.shortID(playlistID)
        Task {
            await PlaylistAutoDownloadLog.log(
                "playlist=\(id) retry-scheduled in=\(Int(delay.rounded(.up)))s reason=\(reason)"
            )
        }
    }

    private func fireTrailing(playlistID: UUID, modelContainer: ModelContainer) async {
        trailing[playlistID] = nil
        await drain(
            playlistID: playlistID,
            modelContainer: modelContainer,
            force: false,
            origin: "trailing"
        )
    }

    private func scheduleTransientRetry(
        playlistID: UUID,
        modelContainer: ModelContainer,
        reason: String
    ) async {
        let attempt = (transientAttempts[playlistID] ?? 0) + 1
        guard attempt <= maxTransientAttempts else {
            transientAttempts[playlistID] = nil
            await PlaylistAutoDownloadLog.log(
                "playlist=\(PlaylistAutoDownloadLog.shortID(playlistID)) retry-exhausted reason=\(reason) intent=retained"
            )
            return
        }
        transientAttempts[playlistID] = attempt
        let delay = min(transientRetryBase * pow(2, Double(attempt - 1)), 300)
        scheduleTrailing(playlistID: playlistID, after: delay, modelContainer: modelContainer, reason: reason)
    }

    /// Used when the sweep over enabled playlists could not even be read.
    func scheduleSweepRetry(modelContainer: ModelContainer, origin: String) {
        guard sweepRetry == nil else { return }
        let sleepHook = sleep
        let delay = transientRetryBase
        sweepRetry = Task { [weak self] in
            await sleepHook(delay)
            guard Task.isCancelled == false else { return }
            await self?.finishSweepRetry(modelContainer: modelContainer)
        }
    }

    private func finishSweepRetry(modelContainer: ModelContainer) async {
        sweepRetry = nil
        await PlaylistAutoDownloadService(modelContainer: modelContainer)
            .applyPolicyToAllPlaylists(force: false, origin: "sweep-retry")
    }
}

struct PlaylistAutoDownloadEnvironment: Sendable {
    let store: PlaylistAutoDownloadIntentStore
    let throttle: PlaylistAutoDownloadThrottle
    let drain: PlaylistAutoDownloadDrain

    init(
        store: PlaylistAutoDownloadIntentStore = .shared,
        throttle: PlaylistAutoDownloadThrottle = .shared,
        drain: PlaylistAutoDownloadDrain? = nil
    ) {
        self.store = store
        self.throttle = throttle
        self.drain = drain ?? PlaylistAutoDownloadDrain(store: store)
    }
}

/// Process-wide scheduler wiring. Tests install short-timing instances with
/// `install(_:)` and call `reset()` afterwards.
enum PlaylistAutoDownloadRuntime {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var override: PlaylistAutoDownloadEnvironment?
    private static let standard = PlaylistAutoDownloadEnvironment()

    static var current: PlaylistAutoDownloadEnvironment {
        lock.lock()
        defer { lock.unlock() }
        return override ?? standard
    }

    static func install(_ environment: PlaylistAutoDownloadEnvironment) {
        lock.lock()
        override = environment
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        override = nil
        lock.unlock()
    }
}

/// Fire-and-forget entry points for callers that only have a container.
enum PlaylistAutoDownloadCoordinator {
    /// Synchronously records the affected playlist before a caller commits a
    /// membership change. The actual policy evaluation remains asynchronous.
    static func recordPending(playlistID: UUID) {
        PlaylistAutoDownloadRuntime.current.store.enqueue(playlistID: playlistID)
    }

    /// Synchronous-to-the-caller reconciliation used by feed routing and queue
    /// insertion. It waits only until audio task registration (or a truthful
    /// deferral) is known; transfer completion and enrichment remain background
    /// work. Anything deferred is picked up by the trailing scheduler.
    static func reconcileNow(
        playlistID: UUID,
        modelContainer: ModelContainer,
        force: Bool = false
    ) async {
        let runtime = PlaylistAutoDownloadRuntime.current
        runtime.store.enqueue(playlistID: playlistID)
        await runtime.drain.drain(
            playlistID: playlistID,
            modelContainer: modelContainer,
            force: force,
            origin: "reconcile"
        )
    }

    static func schedule(
        playlistID: UUID,
        modelContainer: ModelContainer,
        force: Bool = false
    ) {
        let runtime = PlaylistAutoDownloadRuntime.current
        runtime.store.enqueue(playlistID: playlistID)
        Task.detached(priority: .utility) {
            await runtime.drain.drain(
                playlistID: playlistID,
                modelContainer: modelContainer,
                force: force,
                origin: "schedule"
            )
        }
    }

    static func scheduleAll(
        modelContainer: ModelContainer,
        force: Bool = false
    ) {
        let runtime = PlaylistAutoDownloadRuntime.current
        Task.detached(priority: .utility) {
            let pendingIDs = Set(runtime.store.pendingIntents().map(\.playlistID))
            for playlistID in pendingIDs {
                await runtime.drain.drain(
                    playlistID: playlistID,
                    modelContainer: modelContainer,
                    force: force,
                    origin: "schedule-all-pending"
                )
            }
            // Playlists drained above were just evaluated; do not apply twice.
            await PlaylistAutoDownloadService(modelContainer: modelContainer)
                .applyPolicyToAllPlaylists(force: force, excluding: pendingIDs, origin: "schedule-all-sweep")
        }
    }
}

/// Restores the pre-December-2026 behaviour where adding an episode to Up
/// Next also downloaded it. Since Up Next started following its own playlist
/// download setting (which defaults to off), upgraded installs stopped
/// downloading queued episodes without ever choosing that. This turns the
/// setting on once per device; later changes in Up Next's settings stay the
/// user's choice. Custom playlists are not touched.
@MainActor
enum UpNextAutoDownloadDefaultMigration {
    static let completedKey = "playlist-auto-download.up-next-default.v1"

    /// Returns whether the setting was changed.
    @discardableResult
    static func runIfNeeded(
        modelContainer: ModelContainer,
        defaults: UserDefaults = .standard,
        userStateContainer: ModelContainer? = nil
    ) -> Bool {
        guard defaults.bool(forKey: completedKey) == false else { return false }
        let context = modelContainer.mainContext
        let title = Playlist.defaultQueueTitle
        let candidates = (try? context.fetch(
            FetchDescriptor<Playlist>(predicate: #Predicate<Playlist> { $0.title == title })
        )) ?? []
        // Without the built-in queue there is nothing to migrate yet; try
        // again on a later launch instead of marking the work done.
        guard let queue = candidates.first(where: { $0.deleteable == false }) ?? candidates.first else {
            return false
        }
        guard queue.autoDownloadEnabled == false else {
            defaults.set(true, forKey: completedKey)
            return false
        }
        queue.autoDownloadEnabled = true
        queue.autoDownloadEpisodeLimit = nil
        do {
            try context.commitChangesIfNeeded()
            try StoreSplitPlaylistSyncCoordinator.publishSettings(queue, userStateContainer: userStateContainer)
        } catch {
            // Background work: no user-facing error. Leave the flag unset so
            // a later launch retries.
            if context.hasChanges { context.rollback() }
            CrashBreadcrumbs.shared.record("up_next_default_auto_download_failed")
            return false
        }
        defaults.set(true, forKey: completedKey)
        AppDiagnostics.log("[AutoDL] up-next-default/enabled")
        return true
    }
}
