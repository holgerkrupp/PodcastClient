import Combine
import Foundation
import OSLog
import SwiftData

/// Stage A contains only immutable inputs and network/parser work. Its output
/// carries a typed parsed feed to the model actor; no SwiftData model or raw
/// `[String: Any]` dictionary crosses this boundary.
enum PodcastRefreshNetworkPreparer {
    struct Endpoint: Sendable {
        let url: URL
        let firstPage: PreparedPodcastFeedSeed?
    }

    enum Outcome: Sendable {
        case complete(PreparedPodcastFeed)
        case partial(PreparedPodcastFeed)

        var feed: PreparedPodcastFeed {
            switch self {
            case .complete(let feed), .partial(let feed): feed
            }
        }

        var isPartial: Bool {
            if case .partial = self { return true }
            return false
        }
    }

    static func resolveEndpoint(
        from url: URL,
        profile: PodcastAccessProfile?,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers,
        client: PodcastHTTPClient
    ) async throws -> Endpoint {
        let resolved = try await PodcastFeedResolver.resolvePreparedExistingEndpoint(
            from: url,
            profile: profile,
            knownEpisodeIdentifiers: knownEpisodeIdentifiers,
            client: client
        )
        return Endpoint(url: resolved.url, firstPage: resolved.firstPage)
    }

    static func preparePages(
        from url: URL,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers,
        profile: PodcastAccessProfile?,
        firstPage: PreparedPodcastFeedSeed?,
        startingAt: URL?,
        client: PodcastHTTPClient,
        deadline: Date? = nil
    ) async throws -> Outcome {
        if let deadline {
            try Task.checkCancellation()
            guard deadline > Date() else { throw CancellationError() }
            return try await withThrowingTaskGroup(of: Outcome.self) { group in
                group.addTask {
                    try await preparePages(
                        from: url, knownEpisodeIdentifiers: knownEpisodeIdentifiers,
                        profile: profile, firstPage: firstPage, startingAt: startingAt,
                        client: client
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                    throw CancellationError()
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
        }
        let feed = try await PodcastParser.prepareAllPages(
            from: url,
            knownEpisodeIdentifiers: knownEpisodeIdentifiers,
            profile: profile,
            firstPage: firstPage,
            startingAt: startingAt,
            client: client
        )
        return feed.isPartial ? .partial(feed) : .complete(feed)
    }
}

/// Serializes destructive and refresh writes for one feed while allowing
/// unrelated podcasts to continue independently.
actor PodcastMutationCoordinator {
    static let shared = PodcastMutationCoordinator()

    private var activeKeys = Set<String>()
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var waiters: [String: [Waiter]] = [:]

    func withExclusive<T: Sendable>(
        feedURL: URL,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let key = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        try await acquire(key)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            release(key)
            return result
        } catch {
            release(key)
            throw error
        }
    }

    private func acquire(_ key: String) async throws {
        try Task.checkCancellation()
        if activeKeys.insert(key).inserted { return }
        let waiterID = UUID()
        let _: Void = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // The holder may release while this task suspends to install
                // its cancellation handler. Recheck ownership atomically on
                // the actor before appending a waiter.
                if activeKeys.insert(key).inserted {
                    continuation.resume(returning: ())
                    return
                }
                waiters[key, default: []].append(
                    Waiter(id: waiterID, continuation: continuation)
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(key, id: waiterID) }
        }
    }

    private func cancelWaiter(_ key: String, id: UUID) {
        guard var queued = waiters[key],
              let index = queued.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queued.remove(at: index)
        waiters[key] = queued.isEmpty ? nil : queued
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(_ key: String) {
        if var queued = waiters[key], queued.isEmpty == false {
            let next = queued.removeFirst()
            waiters[key] = queued.isEmpty ? nil : queued
            next.continuation.resume(returning: ())
        } else {
            activeKeys.remove(key)
        }
    }
}

/// One writer gate for feed-to-episode graph imports. It prevents model actors
/// from interleaving relationship mutations and saves in shared SwiftData stores.
struct PodcastFeedWriterCorrelationContext: Sendable {
    let runID: UUID
    let hashedFeedID: String

    init?(runID: UUID, hashedFeedID: String) {
        let bytes = Array(hashedFeedID.utf8)
        guard bytes.count == 16,
              bytes.allSatisfy({
                  (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
              }) else {
            return nil
        }
        self.runID = runID
        self.hashedFeedID = hashedFeedID
    }
}

actor PodcastFeedCommitCoordinator {
    static let shared = PodcastFeedCommitCoordinator()
    private static let signpostLog = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: .pointsOfInterest
    )

    private struct Waiter {
        let id: UUID
        let queueDepthAtRequest: Int
        let context: PodcastFeedWriterCorrelationContext?
        let continuation: CheckedContinuation<Int, any Error>
    }
    private var occupied = false
    private var waiters: [Waiter] = []
    private var permitStartedAt: ContinuousClock.Instant?
    private var permitContext: PodcastFeedWriterCorrelationContext?

    func acquire(context: PodcastFeedWriterCorrelationContext? = nil) async throws {
        do {
            try Task.checkCancellation()
        } catch {
            Self.logCancellation(queueDepth: waiters.count, context: context)
            throw error
        }
        let requestedAt = ContinuousClock.now
        if occupied == false {
            occupied = true
            permitStartedAt = .now
            permitContext = context
            Self.logAcquire(wait: .zero, queueDepth: 0, context: context)
            return
        }
        let waiterID = UUID()
        let queueDepthAtRequest = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
                if Task.isCancelled {
                    Self.logCancellation(queueDepth: waiters.count, context: context)
                    continuation.resume(throwing: CancellationError())
                } else if occupied == false {
                    occupied = true
                    permitStartedAt = .now
                    permitContext = context
                    continuation.resume(returning: 0)
                } else {
                    let queueDepth = waiters.count + 1
                    waiters.append(
                        Waiter(
                            id: waiterID,
                            queueDepthAtRequest: queueDepth,
                            context: context,
                            continuation: continuation
                        )
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        if Task.isCancelled {
            Self.logCancellation(queueDepth: waiters.count, context: permitContext)
            release()
            throw CancellationError()
        }
        Self.logAcquire(
            wait: requestedAt.duration(to: .now),
            queueDepth: queueDepthAtRequest,
            context: context
        )
    }

    func release() {
        let holdDuration = permitStartedAt.map { $0.duration(to: .now) } ?? .zero
        Self.logRelease(hold: holdDuration, queueDepth: waiters.count, context: permitContext)
        if waiters.isEmpty {
            occupied = false
            permitStartedAt = nil
            permitContext = nil
        } else {
            let next = waiters.removeFirst()
            permitStartedAt = .now
            permitContext = next.context
            next.continuation.resume(returning: next.queueDepthAtRequest)
        }
    }

    private static func logAcquire(
        wait: Duration,
        queueDepth: Int,
        context: PodcastFeedWriterCorrelationContext?
    ) {
        if let context {
            os_signpost(
                .event,
                log: signpostLog,
                name: "Podcast feed writer acquired",
                "run_id=%{public}@ feed_id=%{public}@ queue_depth_at_request=%{public}d wait_ms=%{public}lld",
                context.runID.uuidString as NSString,
                context.hashedFeedID as NSString,
                queueDepth,
                milliseconds(wait)
            )
            return
        }
        os_signpost(
            .event,
            log: signpostLog,
            name: "Podcast feed writer acquired",
            "queue_depth_at_request=%{public}d wait_ms=%{public}lld",
            queueDepth,
            milliseconds(wait)
        )
    }

    private static func logRelease(
        hold: Duration,
        queueDepth: Int,
        context: PodcastFeedWriterCorrelationContext?
    ) {
        if let context {
            os_signpost(
                .event,
                log: signpostLog,
                name: "Podcast feed writer released",
                "run_id=%{public}@ feed_id=%{public}@ queue_depth_at_release=%{public}d hold_ms=%{public}lld",
                context.runID.uuidString as NSString,
                context.hashedFeedID as NSString,
                queueDepth,
                milliseconds(hold)
            )
            return
        }
        os_signpost(
            .event,
            log: signpostLog,
            name: "Podcast feed writer released",
            "queue_depth_at_release=%{public}d hold_ms=%{public}lld",
            queueDepth,
            milliseconds(hold)
        )
    }

    private static func logCancellation(
        queueDepth: Int,
        context: PodcastFeedWriterCorrelationContext?
    ) {
        if let context {
            os_signpost(
                .event,
                log: signpostLog,
                name: "Podcast feed writer wait cancelled",
                "run_id=%{public}@ feed_id=%{public}@ queue_depth_after_cancel=%{public}d",
                context.runID.uuidString as NSString,
                context.hashedFeedID as NSString,
                queueDepth
            )
            return
        }
        os_signpost(
            .event,
            log: signpostLog,
            name: "Podcast feed writer wait cancelled",
            "queue_depth_after_cancel=%{public}d",
            queueDepth
        )
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000
            + Int64(components.attoseconds / 1_000_000_000_000_000)
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        Self.logCancellation(queueDepth: waiters.count, context: waiter.context)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

/// Shares one refresh result with callers whose requested work is satisfied by
/// the active request. A stronger request waits and then starts its own pass;
/// a HEAD-only result cannot complete a manual GET request. Waiters own their
/// interest independently, so cancellation of one caller does not stop a run
/// that another caller still needs.
actor FeedRefreshCoordinator {
    static let shared = FeedRefreshCoordinator()
    private struct FlightChanged: Error {}

    struct Intent: Sendable {
        let requiresGET: Bool
        let visible: Bool
        let resolvesMissingDurations: Bool
        let processesNewEpisodes: Bool
        let deadline: Date?

        var reconciliationKey: String? = nil

        func satisfies(_ requested: Intent) -> Bool {
            (requested.reconciliationKey == nil || reconciliationKey == requested.reconciliationKey)
                && (!requested.requiresGET || requiresGET)
                && (!requested.visible || visible)
                && (!requested.resolvesMissingDurations || resolvesMissingDurations)
                && (!requested.processesNewEpisodes || processesNewEpisodes)
                && (deadline == nil || requested.deadline != nil && deadline! >= requested.deadline!)
        }
    }

    private struct Flight {
        let id: UUID
        let intent: Intent
        let task: Task<Void, Never>
        var resultWaiters: [UUID: CheckedContinuation<PodcastUpdateSummary, any Error>]
        var completionWaiters: [UUID: CheckedContinuation<Void, any Error>]
        var progressObservers: [UUID: SubscriptionProgressHandler]
        var latestProgress: SubscriptionProgressUpdate?
        /// Every caller left and the task was cancelled. A later caller must not
        /// inherit that cancellation; it waits for the unwind and starts anew.
        var isAbandoned = false
    }

    private var flights: [String: Flight] = [:]
    private var reconciliationAttempts: [String: Date] = [:]

    /// Check inside the mutation lock, after confirming missing stable identities.
    func beginReconciliation(key: String, now: Date = Date()) -> Bool {
        reconciliationAttempts = reconciliationAttempts.filter { now.timeIntervalSince($0.value) < 600 }
        guard reconciliationAttempts[key] == nil else { return false }
        reconciliationAttempts[key] = now
        return true
    }

    private var isPausedForFullReset = false

    func pauseForFullReset() async {
        isPausedForFullReset = true
        let activeFlights = Array(flights.values)
        activeFlights.forEach { $0.task.cancel() }
        for flight in activeFlights {
            await flight.task.value
        }
    }

    func resumeAfterFullReset() {
        isPausedForFullReset = false
    }

    func run(
        feedURL: URL,
        profileScope: String? = nil,
        intent: Intent,
        operation: @escaping @Sendable () async throws -> PodcastUpdateSummary
    ) async throws -> PodcastUpdateSummary {
        try await run(feedURL: feedURL, profileScope: profileScope, intent: intent, progress: nil) { _ in
            try await operation()
        }
    }

    func run(
        feedURL: URL,
        profileScope: String? = nil,
        intent: Intent,
        progress: SubscriptionProgressHandler?,
        operation: @escaping @Sendable (SubscriptionProgressHandler?) async throws -> PodcastUpdateSummary
    ) async throws -> PodcastUpdateSummary {
        // A profile ID separates credentials without placing secrets in logs
        // or coalescing independent access scopes for the same endpoint.
        let key = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
            + "|" + (profileScope ?? "public")
        while true {
            guard isPausedForFullReset == false else { throw CancellationError() }
            try Task.checkCancellation()
            if let flight = flights[key] {
                let waiterID = UUID()
                if flight.isAbandoned == false, flight.intent.satisfies(intent) {
                    do {
                        let result: PodcastUpdateSummary = try await withTaskCancellationHandler {
                            try await withCheckedThrowingContinuation { continuation in
                                guard var current = flights[key], current.id == flight.id,
                                      current.isAbandoned == false else {
                                    continuation.resume(throwing: FlightChanged())
                                    return
                                }
                                current.resultWaiters[waiterID] = continuation
                                if let progress {
                                    current.progressObservers[waiterID] = progress
                                    if let latest = current.latestProgress {
                                        Task { await progress(latest) }
                                    }
                                }
                                flights[key] = current
                            }
                        } onCancel: {
                            Task { await self.cancelWaiter(key: key, flightID: flight.id, waiterID: waiterID) }
                        }
                        try Task.checkCancellation()
                        return result
                    } catch is FlightChanged {
                        continue
                    }
                }
                do {
                    let _: Void = try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                            guard var current = flights[key], current.id == flight.id else {
                                continuation.resume(throwing: FlightChanged())
                                return
                            }
                            current.completionWaiters[waiterID] = continuation
                            flights[key] = current
                        }
                    } onCancel: {
                        Task { await self.cancelWaiter(key: key, flightID: flight.id, waiterID: waiterID) }
                    }
                } catch is FlightChanged {
                    continue
                }
                continue
            }

            let flightID = UUID()
            let task = Task {
                let result: Result<PodcastUpdateSummary, any Error>
                do {
                    let broadcaster: SubscriptionProgressHandler = { update in
                        await self.publish(update, key: key, flightID: flightID)
                    }
                    result = .success(try await operation(broadcaster))
                } catch {
                    result = .failure(error)
                }
                self.complete(key: key, flightID: flightID, result: result)
            }
            flights[key] = Flight(
                id: flightID,
                intent: intent,
                task: task,
                resultWaiters: [:],
                completionWaiters: [:],
                progressObservers: [:],
                latestProgress: nil
            )
        }
    }

    private func publish(_ update: SubscriptionProgressUpdate, key: String, flightID: UUID) async {
        guard var flight = flights[key], flight.id == flightID else { return }
        flight.latestProgress = update
        flights[key] = flight
        for observer in flight.progressObservers.values {
            await observer(update)
        }
    }

    private func cancelWaiter(key: String, flightID: UUID, waiterID: UUID) {
        guard var flight = flights[key], flight.id == flightID else { return }
        if let waiter = flight.resultWaiters.removeValue(forKey: waiterID) {
            waiter.resume(throwing: CancellationError())
        }
        if let waiter = flight.completionWaiters.removeValue(forKey: waiterID) {
            waiter.resume(throwing: CancellationError())
        }
        flight.progressObservers[waiterID] = nil
        if flight.resultWaiters.isEmpty && flight.completionWaiters.isEmpty {
            flight.isAbandoned = true
            flight.task.cancel()
        }
        flights[key] = flight
    }

    private func complete(
        key: String,
        flightID: UUID,
        result: Result<PodcastUpdateSummary, any Error>
    ) {
        guard let flight = flights[key], flight.id == flightID else { return }
        flights[key] = nil
        for waiter in flight.resultWaiters.values {
            waiter.resume(with: result)
        }
        for waiter in flight.completionWaiters.values {
            waiter.resume(returning: ())
        }
    }
}

/// Snapshot of a "refresh all podcasts" run, as the UI needs to draw it.
struct PodcastRefreshProgress: Sendable, Equatable {
    var isRefreshing: Bool = false
    var completed: Int = 0
    var total: Int = 0
    var lastFetchDate: Date?
    var errorMessage: String?

    static let idle = PodcastRefreshProgress()
}

/// Shared state of a user-initiated "refresh all podcasts" run.
///
/// The library and the inbox both offer a refresh button, and both used to own a
/// private view model. A refresh started in the library therefore left the inbox
/// looking idle even though feeds were being fetched. Both screens now observe
/// this one coordinator, so whichever screen starts the run, every screen shows
/// the same progress and the same disabled button.
///
/// The coordinator itself has no actor isolation: feed workers report progress
/// from whatever executor they happen to run on, and a lock keeps the snapshot
/// consistent. Announcements reach the UI through ``progressPublisher``, which
/// hops to the main queue for its subscribers, so the refresh never has to hop
/// to the main actor just to record a number.
final class PodcastRefreshCoordinator: @unchecked Sendable {
    static let shared = PodcastRefreshCoordinator()

    private struct RefreshHandle: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let lock = NSLock()
    private let subject = CurrentValueSubject<PodcastRefreshProgress, Never>(.idle)
    private var activeRefresh: Task<Void, Never>?
    private var activeRefreshID: UUID?
    private var refreshWaiters: [UUID: Set<UUID>] = [:]

    /// Announces every change to the snapshot, on the main queue.
    ///
    /// Stored rather than computed: a fresh `AnyPublisher` per body evaluation
    /// makes SwiftUI tear the subscription down and build it up again on every
    /// redraw.
    let progressPublisher: AnyPublisher<PodcastRefreshProgress, Never>

    private init() {
        progressPublisher = subject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    /// The latest snapshot, for a view that needs a value before its first
    /// publisher delivery.
    var progress: PodcastRefreshProgress {
        subject.value
    }

    /// Refreshes every subscribed feed, or joins the run that is already going so
    /// a second screen waits for the same work instead of starting a duplicate pass.
    #if DEBUG
    func refreshAllPodcasts(
        modelContainer: ModelContainer,
        trigger: RefreshHistoryTrigger = .userInitiatedBulk
    ) async {
        let handle = startOrJoinRefresh(
            modelContainer: modelContainer,
            historyTrigger: trigger.rawValue
        )
        await waitForRefresh(handle)
    }
    #else
    func refreshAllPodcasts(modelContainer: ModelContainer) async {
        let handle = startOrJoinRefresh(modelContainer: modelContainer, historyTrigger: nil)
        await waitForRefresh(handle)
    }
    #endif

    private func waitForRefresh(_ handle: RefreshHandle) async {
        let waiterID = UUID()
        addWaiter(waiterID, to: handle.id)
        defer { removeWaiter(waiterID, from: handle.id, cancelIfLast: false) }

        await withTaskCancellationHandler {
            await handle.task.value
        } onCancel: {
            self.removeWaiter(waiterID, from: handle.id, cancelIfLast: true)
        }
    }

    /// Synchronous so the whole decision — join or start, and announce the start —
    /// happens in one critical section. `NSLock` is off limits in an async context.
    private func startOrJoinRefresh(
        modelContainer: ModelContainer,
        historyTrigger: String?
    ) -> RefreshHandle {
        lock.lock()
        defer { lock.unlock() }

        if let activeRefresh, let activeRefreshID {
            return RefreshHandle(id: activeRefreshID, task: activeRefresh)
        }

        var started = subject.value
        started.isRefreshing = true
        started.completed = 0
        started.total = 0
        started.errorMessage = nil

        #if DEBUG
        let historyID: UUID? = UUID()
        let trigger = RefreshHistoryTrigger(rawValue: historyTrigger ?? "") ?? .userInitiatedBulk
        #else
        let historyID: UUID? = nil
        #endif

        let refreshID = UUID()
        let task = Task {
            #if DEBUG
            if let historyID {
                await RefreshHistoryStore.shared.begin(id: historyID, trigger: trigger)
                AppDiagnostics.log("[RefreshHistory] started trigger=\(trigger.rawValue)")
            }
            #endif
            await self.performRefresh(
                modelContainer: modelContainer,
                historyID: historyID,
                refreshID: refreshID
            )
        }
        activeRefresh = task
        activeRefreshID = refreshID
        refreshWaiters[refreshID] = []
        // Announced inside the lock so the "started" snapshot can never land after
        // a progress update from the task it started.
        subject.send(started)
        return RefreshHandle(id: refreshID, task: task)
    }

    private func addWaiter(_ waiterID: UUID, to refreshID: UUID) {
        lock.lock()
        refreshWaiters[refreshID, default: []].insert(waiterID)
        lock.unlock()
    }

    private func removeWaiter(
        _ waiterID: UUID,
        from refreshID: UUID,
        cancelIfLast: Bool
    ) {
        lock.lock()
        guard var waiters = refreshWaiters[refreshID],
              waiters.remove(waiterID) != nil else {
            lock.unlock()
            return
        }
        let isLast = waiters.isEmpty
        refreshWaiters[refreshID] = isLast ? nil : waiters
        let taskToCancel = cancelIfLast && isLast && activeRefreshID == refreshID
            ? activeRefresh
            : nil
        lock.unlock()
        taskToCancel?.cancel()
    }

    private func performRefresh(
        modelContainer: ModelContainer,
        historyID: UUID?,
        refreshID: UUID
    ) async {
        var errorMessage: String?
        var wasCancelled = false

        do {
            let actor = PodcastModelActor(modelContainer: modelContainer)
            #if DEBUG
            let feedResult: PodcastRefreshFeedResultHandler?
            if let historyID {
                feedResult = { title, feed, didUpdate, newEpisodeCount, errorMessage in
                    let result: RefreshHistoryPodcastResult
                    if let errorMessage {
                        result = .failed(errorMessage)
                    } else if didUpdate {
                        result = .refreshed(newEpisodeCount: newEpisodeCount)
                    } else {
                        result = .feedNotUpdated
                    }
                    await RefreshHistoryStore.shared.update(
                        id: historyID,
                        podcast: RefreshHistoryPodcastCheck(
                            title: title,
                            feedURL: feed,
                            result: result
                        )
                    )
                }
            } else {
                feedResult = nil
            }
            #else
            let feedResult: PodcastRefreshFeedResultHandler? = nil
            #endif
            try await actor.refreshAllPodcasts(
                progress: { [weak self] completed, total in
                    self?.report(completed: completed, total: total, historyID: historyID)
                },
                feedResult: feedResult
            )
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            errorMessage = error.localizedDescription
        }

        finish(
            errorMessage: errorMessage,
            historyID: historyID,
            refreshID: refreshID,
            wasCancelled: wasCancelled
        )
    }

    private func report(completed: Int, total: Int, historyID: UUID?) {
        lock.lock()
        defer { lock.unlock() }

        var snapshot = subject.value
        guard snapshot.isRefreshing else { return }
        snapshot.completed = completed
        snapshot.total = total
        subject.send(snapshot)

        #if DEBUG
        if let historyID {
            Task {
                await RefreshHistoryStore.shared.update(
                    id: historyID,
                    completed: completed,
                    total: total
                )
            }
        }
        #endif
    }

    private func finish(
        errorMessage: String?,
        historyID: UUID?,
        refreshID: UUID,
        wasCancelled: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }

        guard activeRefreshID == refreshID else { return }
        activeRefresh = nil
        activeRefreshID = nil

        var snapshot = subject.value
        snapshot.isRefreshing = false
        snapshot.errorMessage = errorMessage
        if errorMessage == nil {
            snapshot.lastFetchDate = Date()
        }
        subject.send(snapshot)

        #if DEBUG
        if let historyID {
            let status: RefreshHistoryStatus = wasCancelled
                ? .cancelled
                : (errorMessage == nil ? .completed : .failed)
            Task {
                await RefreshHistoryStore.shared.finish(
                    id: historyID,
                    status: status,
                    completed: snapshot.completed,
                    total: snapshot.total
                )
                AppDiagnostics.log(
                    "[RefreshHistory] finished status=\(status.rawValue) completed=\(snapshot.completed) total=\(snapshot.total)"
                )
            }
        }
        #endif
    }
}
