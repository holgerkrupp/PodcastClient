import SwiftUI
import SwiftData
import BackgroundTasks
import ESADesignKit
import TipKit
import CloudKitSyncMonitor

enum BackgroundTaskConfiguration {
    static let feedRefreshIdentifier = "checkFeedUpdates"
    static let predictedReleaseRefreshIdentifier = "refreshPredictedRelease"
    static let feedProcessingIdentifier = "processFeedUpdates"
    static let storageCleanupIdentifier = "storageCleanup"
    static let automaticTranscriptionIdentifier = "automaticTranscriptionProcessing"
    static let publisherTranscriptSynchronizationIdentifier = "publisherTranscriptSynchronization"
    static let storeSplitMigrationIdentifier = "processStoreSplitMigration"
    /// Requested interval for another general feed refresh. This is only an
    /// eligibility floor; iOS decides whether and when to launch the task.
    static let feedRefreshInterval: TimeInterval = 60 * 30
    static let feedRefreshMinimumDelay: TimeInterval = 60 * 15
    static let predictedReleaseRefreshOffset: TimeInterval = 90
    static let predictedReleaseRefreshMinimumScheduleDelay: TimeInterval = 60
    static let predictedReleaseRefreshRetryDelay: TimeInterval = 5 * 60
    static let refreshScheduleSnapshotMaximumAge: TimeInterval = 60 * 60 * 6
    static let predictedReleaseRefreshPodcastLimit = 5
    /// Floor for the overnight migration pass. `requiresExternalPower` already
    /// restricts it to charging, so a short floor just makes the request eligible
    /// sooner and lets iOS pick the moment. A multi-hour floor only delayed the
    /// first opportunity without buying anything.
    static let storeSplitMigrationInterval: TimeInterval = 60 * 15
    static let feedProcessingInterval: TimeInterval = 60 * 30
    static let backgroundFeedCheckInterval: TimeInterval = 60 * 30
    static let nightlyStorageCleanupInterval: TimeInterval = 60 * 60 * 24
    static let weeklyStorageCleanupFallbackInterval: TimeInterval = 60 * 60 * 24 * 7
    /// Floor for the automatic transcription pass. The request is a floor, not a
    /// schedule — iOS still picks the moment — so a short one just makes the task
    /// eligible sooner and gets more episodes transcribed per day.
    static let automaticTranscriptionInterval: TimeInterval = 60 * 5
    static let publisherTranscriptSynchronizationInterval: TimeInterval = 60 * 5
    static let publisherTranscriptSynchronizationEpisodeLimit = 2
    /// Wall-clock budget for one background transcription pass. Checked before
    /// starting another episode, never mid-analysis.
    static let automaticTranscriptionBackgroundBudget: TimeInterval = 60 * 20
    /// Upper bound on episodes handled in one background pass.
    static let automaticTranscriptionBackgroundEpisodeLimit = 6
    /// Feed processing rides along by importing published transcripts for
    /// playlist episodes. Keep this short because it follows the feed refresh
    /// in the same BGProcessingTask; together they must yield well before the
    /// background CPU watchdog window rather than consuming the whole grant.
    static let feedProcessingTranscriptImportBudget: TimeInterval = 15
    static let feedProcessingTranscriptImportLimit = 3
    static let lastStorageCleanupKey = "LastStorageCleanup"
    static let lastForegroundDownloadCleanupKey = "LastForegroundDownloadCleanup"
    static let foregroundDownloadCleanupMinimumInterval: TimeInterval = 60 * 60 * 12
}

enum FeedProcessingScheduler {
    static func schedule() async {
#if os(iOS) || os(visionOS)
        let identifier = BackgroundTaskConfiguration.feedProcessingIdentifier
        let earliestBeginDate = Date(timeIntervalSinceNow: BackgroundTaskConfiguration.feedProcessingInterval)
        let pendingRequest = await BGTaskScheduler.shared.pendingTaskRequests().first {
            $0.identifier == identifier
        }
        if let pendingRequest,
           let pendingProcessing = pendingRequest as? BGProcessingTaskRequest,
           pendingProcessing.requiresNetworkConnectivity,
           pendingProcessing.requiresExternalPower == false,
           pendingRequest.earliestBeginDate.map({ $0 <= earliestBeginDate }) == true {
            CrashBreadcrumbs.shared.record(
                "feed_processing_background_task_preserved",
                details: "earliest=\(pendingRequest.earliestBeginDate!)"
            )
            return
        }

        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = earliestBeginDate
        do {
            // Submitting the same identifier replaces a request only when its
            // timing or requirements need adjustment. Keep the previous one
            // intact if this submission fails.
            try BGTaskScheduler.shared.submit(request)
            CrashBreadcrumbs.shared.record(
                "feed_processing_background_task_scheduled",
                details: "earliest=\(earliestBeginDate)"
            )
        } catch {
            let pending = await BGTaskScheduler.shared.pendingTaskRequests().first {
                $0.identifier == identifier
            }
            CrashBreadcrumbs.shared.record(
                "feed_processing_background_task_schedule_failed",
                details: "pending_request_available=\(pending != nil),earliest=\(pending?.earliestBeginDate?.description ?? "unavailable")"
            )
            AppDiagnostics.log("feed_processing_schedule_failed pending=\(pending != nil)")
        }
#endif
    }
}

/// A small, durable snapshot of the scheduling decisions that were made while
/// the app had a safe foreground window. Scene background transitions only
/// read this value; they never open a SwiftData context or walk the library.
struct BackgroundRefreshScheduleSnapshot: Sendable {
    let computedAt: Date
    let feedEarliestBeginDate: Date
    let predictedReleaseTarget: SubscriptionManager.PredictedReleaseRefreshTarget?
    let predictedReleaseTargetFeed: URL?
    let predictedReleaseEarliestBeginDate: Date?
    let hasPredictedReleaseTarget: Bool

    init(
        computedAt: Date,
        feedEarliestBeginDate: Date,
        predictedReleaseTarget: SubscriptionManager.PredictedReleaseRefreshTarget?,
        predictedReleaseEarliestBeginDate: Date?,
        predictedReleaseTargetFeed: URL? = nil,
        hasPredictedReleaseTarget: Bool? = nil
    ) {
        self.computedAt = computedAt
        self.feedEarliestBeginDate = feedEarliestBeginDate
        self.predictedReleaseTarget = predictedReleaseTarget
        self.predictedReleaseTargetFeed = predictedReleaseTargetFeed ?? predictedReleaseTarget?.feed
        self.predictedReleaseEarliestBeginDate = predictedReleaseEarliestBeginDate
        self.hasPredictedReleaseTarget = hasPredictedReleaseTarget ?? (predictedReleaseTarget != nil)
    }
}

/// One in-process timer for the earliest high-confidence slot. It is cancelled
/// whenever the app loses its legitimate foreground runtime; suspended iOS
/// execution is handled only by the existing BGAppRefreshTask.
actor PredictedReleaseRefreshTimer {
    static let shared = PredictedReleaseRefreshTimer()

    private var task: Task<Void, Never>?
    private var generation = 0

    func schedule(
        for date: Date,
        action: @escaping @Sendable () async -> Void
    ) {
        generation += 1
        let currentGeneration = generation
        task?.cancel()
        let delay = max(0, date.timeIntervalSinceNow)
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self,
                  await self.isCurrent(currentGeneration) else { return }
            await action()
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func isCurrent(_ expectedGeneration: Int) -> Bool {
        generation == expectedGeneration
    }
}

private struct PersistedBackgroundRefreshScheduleDates: Codable {
    let computedAt: Date
    let feedEarliestBeginDate: Date
    let predictedReleaseEarliestBeginDate: Date?
    let predictedReleaseTargetFeed: URL?
    let hasPredictedReleaseTarget: Bool
}

actor BackgroundRefreshScheduleSnapshotStore {
    static let shared = BackgroundRefreshScheduleSnapshotStore()

    private static let defaultsKey = "BackgroundRefreshScheduleSnapshot.v1"

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var snapshot: BackgroundRefreshScheduleSnapshot?
    private var refreshTask: Task<BackgroundRefreshScheduleSnapshot?, Never>?
    private var refreshID: UUID?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func cachedSnapshot() -> BackgroundRefreshScheduleSnapshot? {
        if let snapshot { return snapshot }
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let restored = try? decoder.decode(PersistedBackgroundRefreshScheduleDates.self, from: data) else {
            return nil
        }
        let restoredSnapshot = BackgroundRefreshScheduleSnapshot(
            computedAt: restored.computedAt,
            feedEarliestBeginDate: restored.feedEarliestBeginDate,
            predictedReleaseTarget: nil,
            predictedReleaseEarliestBeginDate: restored.predictedReleaseEarliestBeginDate,
            predictedReleaseTargetFeed: restored.predictedReleaseTargetFeed,
            hasPredictedReleaseTarget: restored.hasPredictedReleaseTarget
        )
        snapshot = restoredSnapshot
        return restoredSnapshot
    }

    /// Coalesces overlapping foreground requests into one pass. The actual
    /// SwiftData reads run away from the scene callback and the cached value is
    /// readable while the pass is in flight.
    func refresh(using container: ModelContainer) async -> BackgroundRefreshScheduleSnapshot? {
        guard Task.isCancelled == false else { return nil }
        if let existingTask = refreshTask {
            let existingID = refreshID
            let inFlight = await existingTask.value
            guard Task.isCancelled == false else { return nil }
            if refreshID == existingID {
                self.refreshTask = nil
                refreshID = nil
                guard let inFlight else { return nil }
                persist(inFlight)
                return inFlight
            }
            // Another waiter already retired this worker. If it replaced the
            // task, join that new flight; if it published a result, reuse it.
            if refreshTask != nil {
                return await refresh(using: container)
            }
            return snapshot
        }
        guard Task.isCancelled == false else { return nil }

        let id = UUID()
        let task = Task.detached(priority: .utility) { () -> BackgroundRefreshScheduleSnapshot? in
            var didAcquirePredictionWindow = false
            for _ in 0..<30 {
                guard Task.isCancelled == false else { return nil }
                if await FeedRefreshRunCoordinator.shared.beginSchedulePrediction() {
                    didAcquirePredictionWindow = true
                    break
                }
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return nil
                }
            }
            guard didAcquirePredictionWindow else { return nil }

            let feedDate = await FeedRefreshScheduler.predictedBeginDate(using: container)
                ?? Date(timeIntervalSinceNow: BackgroundTaskConfiguration.feedRefreshInterval)
            guard Task.isCancelled == false else {
                await FeedRefreshRunCoordinator.shared.finishSchedulePrediction()
                return nil
            }
#if os(iOS) || os(visionOS)
            let predictedRelease = await PredictedReleaseRefreshScheduler
                .predictedReleaseRefreshSchedule(using: container)
#else
            let predictedRelease: (
                target: SubscriptionManager.PredictedReleaseRefreshTarget,
                earliestBeginDate: Date
            )? = nil
#endif
            await FeedRefreshRunCoordinator.shared.finishSchedulePrediction()
            guard Task.isCancelled == false else { return nil }
            return BackgroundRefreshScheduleSnapshot(
                computedAt: Date(),
                feedEarliestBeginDate: feedDate,
                predictedReleaseTarget: predictedRelease?.target,
                predictedReleaseEarliestBeginDate: predictedRelease?.earliestBeginDate
            )
        }
        refreshID = id
        refreshTask = task

        let updated = await task.value
        guard Task.isCancelled == false else {
            if refreshID == id {
                refreshTask = nil
                refreshID = nil
            }
            return nil
        }
        guard refreshID == id else {
            if refreshTask != nil {
                return await refresh(using: container)
            }
            return snapshot
        }
        refreshTask = nil
        refreshID = nil
        guard let updated else { return nil }
        persist(updated)
        return updated
    }

    private func persist(_ updated: BackgroundRefreshScheduleSnapshot) {
        let persisted = PersistedBackgroundRefreshScheduleDates(
            computedAt: updated.computedAt,
            feedEarliestBeginDate: updated.feedEarliestBeginDate,
            predictedReleaseEarliestBeginDate: updated.predictedReleaseEarliestBeginDate,
            predictedReleaseTargetFeed: updated.predictedReleaseTargetFeed,
            hasPredictedReleaseTarget: updated.hasPredictedReleaseTarget
        )
        if let data = try? encoder.encode(persisted) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        snapshot = updated
    }

    func cancelForegroundRefresh() {
        refreshTask?.cancel()
    }
}

enum BackgroundRefreshScheduleSnapshotCoordinator {
    /// Refresh prediction data only while the application is active. This is
    /// intentionally safe to call from startup and foreground refresh paths:
    /// concurrent requests share the same single in-flight computation.
    static func refreshIfSafe(using container: ModelContainer) async {
#if os(iOS) || os(visionOS)
        guard await waitForSafeForegroundWindow() else { return }
        guard let snapshot = await BackgroundRefreshScheduleSnapshotStore.shared.refresh(using: container) else {
            return
        }
        guard await waitForSafeForegroundWindow() else { return }
        _ = await FeedRefreshScheduler.schedule(using: nil)
        await PredictedReleaseRefreshScheduler.schedule(using: nil)
        if let earliest = snapshot.predictedReleaseEarliestBeginDate {
            await PredictedReleaseRefreshTimer.shared.schedule(for: earliest) {
#if canImport(UIKit)
                let active = await MainActor.run {
                    UIApplication.shared.applicationState == .active
                }
                guard active else { return }
#endif
                guard Task.isCancelled == false else { return }
                _ = await SubscriptionManager(modelContainer: container)
                    .refreshNextPredictedReleasePodcasts(
                        limit: 1,
                        releaseDelay: BackgroundTaskConfiguration.predictedReleaseRefreshOffset,
                        retryDelay: BackgroundTaskConfiguration.predictedReleaseRefreshRetryDelay
                    )
                guard Task.isCancelled == false else { return }
                await BackgroundRefreshScheduleSnapshotCoordinator.refreshIfSafe(using: container)
            }
        } else {
            await PredictedReleaseRefreshTimer.shared.cancel()
        }
        CrashBreadcrumbs.shared.record(
            "background_refresh_schedule_snapshot_updated",
            details: "release_target=\(snapshot.predictedReleaseTarget != nil)"
        )
#endif
    }

#if os(iOS) || os(visionOS)
    private static func waitForSafeForegroundWindow() async -> Bool {
        for _ in 0..<15 {
            guard Task.isCancelled == false else { return false }
#if canImport(UIKit)
            let isActive = await MainActor.run(body: {
                UIApplication.shared.applicationState == .active
            })
            guard isActive else { return false }
#endif
            let canPredict = await MainActor.run(body: {
                Player.hasActivePlaybackInProcess == false
                    && ModelContainerManager.shared.isCloudKitExportInProgress == false
            })
            guard canPredict else { return false }

            if await FeedRefreshRunCoordinator.shared.hasActiveRefreshRun() == false {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return false
                }
                guard Task.isCancelled == false,
                      await FeedRefreshRunCoordinator.shared.hasActiveRefreshRun() == false else {
                    continue
                }
                let stillSafe = await MainActor.run(body: {
                    Player.hasActivePlaybackInProcess == false
                        && ModelContainerManager.shared.isCloudKitExportInProgress == false
                })
                if stillSafe { return true }
                return false
            }

            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return false
            }
        }
        return false
    }
#endif
}

/// Submits the general feed-refresh background task.
///
/// Free-standing so foreground snapshot calculation and BGTask submission do
/// not depend on the SwiftUI App value. `schedule` only consumes cached data;
/// the library read happens in the foreground snapshot coordinator.
enum FeedRefreshScheduler {
    static func schedule(using container: ModelContainer?) async -> Date? {
#if os(iOS) || os(visionOS)
        CrashBreadcrumbs.shared.record("schedule_feed_refresh_requested")
        AppDiagnostics.log("schedule checkFeedUpdates")

        _ = container // Scene and task handoffs must not calculate predictions.
        let snapshot = await BackgroundRefreshScheduleSnapshotStore.shared.cachedSnapshot()
        let fallback = Date(timeIntervalSinceNow: BackgroundTaskConfiguration.feedRefreshInterval)
        let snapshotIsFresh = snapshot.map {
            Date().timeIntervalSince($0.computedAt)
                <= BackgroundTaskConfiguration.refreshScheduleSnapshotMaximumAge
        } ?? false
        let predicted = snapshotIsFresh ? snapshot?.feedEarliestBeginDate ?? fallback : fallback
        let minimumDelay = Date(timeIntervalSinceNow: BackgroundTaskConfiguration.feedRefreshMinimumDelay)
        let earliestBeginDate = min(max(predicted, minimumDelay), fallback)
        let request = BGAppRefreshTaskRequest(
            identifier: BackgroundTaskConfiguration.feedRefreshIdentifier
        )
        request.earliestBeginDate = earliestBeginDate

        let pendingRequest = await BGTaskScheduler.shared.pendingTaskRequests().first {
            $0.identifier == BackgroundTaskConfiguration.feedRefreshIdentifier
        }
        if let pendingRequest,
           pendingRequest is BGAppRefreshTaskRequest,
           pendingRequest.earliestBeginDate.map({ $0 <= earliestBeginDate }) ?? true {
            CrashBreadcrumbs.shared.record(
                "schedule_feed_refresh_preserved",
                details: "earliest=\(pendingRequest.earliestBeginDate!)"
            )
            return pendingRequest.earliestBeginDate
        }

        do {
            // Submitting the same identifier replaces a later request. Avoid
            // cancelling first so a failed submission cannot discard it.
            try BGTaskScheduler.shared.submit(request)
            CrashBreadcrumbs.shared.record(
                "schedule_feed_refresh_submitted",
                details: "earliest=\(earliestBeginDate)"
            )
        } catch {
            let pending = await BGTaskScheduler.shared.pendingTaskRequests().first {
                $0.identifier == BackgroundTaskConfiguration.feedRefreshIdentifier
            }
            CrashBreadcrumbs.shared.record(
                "schedule_feed_refresh_failed",
                details: "pending=\(pending != nil),earliest=\(pending?.earliestBeginDate?.description ?? "unavailable")"
            )
            AppDiagnostics.log("schedule_feed_refresh_failed")
        }
        return earliestBeginDate
#else
        return nil
#endif
    }

    static func predictedBeginDate(using container: ModelContainer?) async -> Date? {
        let fallback = Date(timeIntervalSinceNow: BackgroundTaskConfiguration.feedRefreshInterval)
        guard let container else { return fallback }
        guard let predicted = await SubscriptionManager(modelContainer: container)
            .nextPredictedFeedRefreshDate() else {
            return fallback
        }

        let minimumDelay = Date(timeIntervalSinceNow: BackgroundTaskConfiguration.feedRefreshMinimumDelay)
        return min(max(predicted, minimumDelay), fallback)
    }
}

enum PredictedReleaseRefreshScheduler {
    static func schedule(using container: ModelContainer?) async {
#if os(iOS) || os(visionOS)
        CrashBreadcrumbs.shared.record("schedule_predicted_release_refresh_requested")
        AppDiagnostics.log("schedule refreshPredictedRelease")
        _ = container // Scheduling consumes a foreground-computed snapshot only.
        guard let snapshot = await BackgroundRefreshScheduleSnapshotStore.shared.cachedSnapshot() else {
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_not_scheduled",
                details: "reason=no_snapshot_existing_request_preserved"
            )
            return
        }
        guard Task.isCancelled == false else { return }

        guard Date().timeIntervalSince(snapshot.computedAt)
                <= BackgroundTaskConfiguration.refreshScheduleSnapshotMaximumAge else {
            if snapshot.hasPredictedReleaseTarget {
                CrashBreadcrumbs.shared.record(
                    "schedule_predicted_release_refresh_not_scheduled",
                    details: "reason=stale_snapshot_retry"
                )
                // Keep the previously targeted request in place. A stale
                // foreground prediction is not a reason to replace its timing
                // with a generic retry window.
            } else {
                CrashBreadcrumbs.shared.record(
                    "schedule_predicted_release_refresh_not_scheduled",
                    details: "reason=stale_snapshot_without_target"
                )
            }
            return
        }

        guard snapshot.hasPredictedReleaseTarget,
              let cachedEarliestBeginDate = snapshot.predictedReleaseEarliestBeginDate else {
                let pending = await BGTaskScheduler.shared.pendingTaskRequests().first {
                    $0.identifier == BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
                }
                if pending != nil {
                    BGTaskScheduler.shared.cancel(
                        taskRequestWithIdentifier: BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
                    )
                }
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_not_scheduled",
                details: "reason=no_prediction"
            )
#if DEBUG
            await PredictedReleaseRefreshScheduleStore.shared.clear()
#endif
            return
        }

        let request = BGAppRefreshTaskRequest(
            identifier: BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
        )
        let minimumBeginDate = Date(
            timeIntervalSinceNow: BackgroundTaskConfiguration.predictedReleaseRefreshMinimumScheduleDelay
        )
        let earliestBeginDate = max(cachedEarliestBeginDate, minimumBeginDate)
        request.earliestBeginDate = earliestBeginDate

        let pendingRequest = await BGTaskScheduler.shared.pendingTaskRequests().first {
            $0.identifier == BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
        }
        if let pendingRequest,
           pendingRequest is BGAppRefreshTaskRequest,
           pendingRequest.earliestBeginDate.map({ $0 <= earliestBeginDate }) ?? true {
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_preserved",
                details: "earliest=\(pendingRequest.earliestBeginDate!)"
            )
            return
        }

        do {
            try BGTaskScheduler.shared.submit(request)
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_submitted",
                details: "earliest=\(earliestBeginDate)"
            )
#if DEBUG
            if let target = snapshot.predictedReleaseTarget {
                await PredictedReleaseRefreshScheduleStore.shared.record(
                    PredictedReleaseRefreshSchedule(
                        scheduledAt: Date(),
                        title: target.title,
                        feedURL: target.feed.absoluteString,
                        releaseDate: target.releaseDate,
                        earliestBeginDate: earliestBeginDate
                    )
                )
            }
#endif
        } catch {
            let pending = await BGTaskScheduler.shared.pendingTaskRequests().first {
                $0.identifier == BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
            }
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_failed",
                details: "pending=\(pending != nil),earliest=\(pending?.earliestBeginDate?.description ?? "unavailable")"
            )
            AppDiagnostics.log("schedule_predicted_release_refresh_failed")
        }
#endif
    }

    /// A feed import can fulfill the release that a pending request was meant
    /// to check. Recompute only when the foreground snapshot identifies that
    /// feed as the old target, then submit the replacement before touching the
    /// existing request. If submission fails, the old request remains intact.
    static func retargetAfterImport(
        using container: ModelContainer,
        fulfilledFeed: URL
    ) async {
#if os(iOS) || os(visionOS)
        guard let snapshot = await BackgroundRefreshScheduleSnapshotStore.shared.cachedSnapshot(),
              (snapshot.predictedReleaseTarget?.feed ?? snapshot.predictedReleaseTargetFeed) == fulfilledFeed else {
            return
        }

        let pending = await BGTaskScheduler.shared.pendingTaskRequests().first {
            $0.identifier == BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
        }
        guard pending != nil else { return }

        guard let schedule = await predictedReleaseRefreshSchedule(using: container) else {
            BGTaskScheduler.shared.cancel(
                taskRequestWithIdentifier: BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
            )
#if DEBUG
            await PredictedReleaseRefreshScheduleStore.shared.clear()
#endif
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_retargeted",
                details: "replacement=none"
            )
            return
        }

        let request = BGAppRefreshTaskRequest(
            identifier: BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
        )
        request.earliestBeginDate = schedule.earliestBeginDate
        do {
            // Submitting the same identifier replaces the old request. This is
            // deliberately attempted before any cancellation so a scheduling
            // failure cannot discard the still-pending request.
            try BGTaskScheduler.shared.submit(request)
#if DEBUG
            await PredictedReleaseRefreshScheduleStore.shared.record(
                PredictedReleaseRefreshSchedule(
                    scheduledAt: Date(),
                    title: schedule.target.title,
                    feedURL: schedule.target.feed.absoluteString,
                    releaseDate: schedule.target.releaseDate,
                    earliestBeginDate: schedule.earliestBeginDate
                )
            )
#endif
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_retargeted",
                details: "replacement=next_target"
            )
        } catch {
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_retarget_failed",
                details: "pending_preserved=true"
            )
            AppDiagnostics.log("schedule_predicted_release_refresh_retarget_failed")
        }
#endif
    }

    /// Re-arms a request after a granted background pass. When the container is
    /// available, recompute from durable slot attempts so a fulfilled slot is
    /// not retried and the next bounded attempt is selected.
    static func scheduleRetryAfterBackgroundPass(
        delay: TimeInterval = BackgroundTaskConfiguration.predictedReleaseRefreshRetryDelay
    ) async {
        await scheduleRetryAfterBackgroundPassImpl(using: nil, delay: delay)
    }

    static func scheduleRetryAfterBackgroundPass(
        using container: ModelContainer,
        delay: TimeInterval = BackgroundTaskConfiguration.predictedReleaseRefreshRetryDelay
    ) async {
        await scheduleRetryAfterBackgroundPassImpl(using: container, delay: delay)
    }

    private static func scheduleRetryAfterBackgroundPassImpl(
        using container: ModelContainer?,
        delay: TimeInterval
    ) async {
#if os(iOS) || os(visionOS)
        let earliestBeginDate: Date
        if let container {
            guard let schedule = await predictedReleaseRefreshSchedule(using: container) else {
                CrashBreadcrumbs.shared.record(
                    "schedule_predicted_release_refresh_not_scheduled",
                    details: "reason=no_remaining_targeted_slot"
                )
                return
            }
            earliestBeginDate = schedule.earliestBeginDate
        } else {
            // Keep the source-compatible recovery path for a launch where the
            // model container could not be opened.
            earliestBeginDate = Date(timeIntervalSinceNow: delay)
        }
        let request = BGAppRefreshTaskRequest(
            identifier: BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
        )
        request.earliestBeginDate = earliestBeginDate
        do {
            // A successor is submitted only after a granted pass. Submitting
            // the same identifier replaces any existing later request.
            try BGTaskScheduler.shared.submit(request)
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_retry_submitted",
                details: "earliest=\(earliestBeginDate)"
            )
        } catch {
            let pending = await BGTaskScheduler.shared.pendingTaskRequests().first {
                $0.identifier == BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier
            }
            CrashBreadcrumbs.shared.record(
                "schedule_predicted_release_refresh_retry_failed",
                details: "pending=\(pending != nil),earliest=\(pending?.earliestBeginDate?.description ?? "unavailable")"
            )
            AppDiagnostics.log("schedule_predicted_release_refresh_retry_failed")
        }
#endif
    }

#if os(iOS) || os(visionOS)
    static func predictedReleaseRefreshSchedule(
        using container: ModelContainer
    ) async -> (
        target: SubscriptionManager.PredictedReleaseRefreshTarget,
        earliestBeginDate: Date
    )? {
        guard let target = await SubscriptionManager(modelContainer: container)
            .nextPredictedReleaseRefreshTarget(
                releaseDelay: BackgroundTaskConfiguration.predictedReleaseRefreshOffset,
                retryDelay: BackgroundTaskConfiguration.predictedReleaseRefreshRetryDelay
            ) else {
            return nil
        }

        let predictedBeginDate = target.nextAttemptDate(
            releaseDelay: BackgroundTaskConfiguration.predictedReleaseRefreshOffset,
            retryDelay: BackgroundTaskConfiguration.predictedReleaseRefreshRetryDelay
        )
        let minimumBeginDate = Date(
            timeIntervalSinceNow: BackgroundTaskConfiguration.predictedReleaseRefreshMinimumScheduleDelay
        )
        return (target, max(predictedBeginDate, minimumBeginDate))
    }
#endif
}

#if !SCREENSHOT_MODE
@main
#endif
struct RaulApp: App {
    @StateObject private var modelContainerManager = ModelContainerManager.shared
    @StateObject private var syncMonitor = SyncMonitor.default
    @StateObject private var storeCloudKitMonitor = StoreCloudKitActivityMonitor.shared
    @State private var downloadedFilesManager = DownloadedFilesManager.shared
    @State private var settingsRequest = SettingsWindowRequest.global
    @State private var deferredStoreSplitTask: Task<Void, Never>?
    @State private var deferredForegroundFeedRefreshTask: Task<Void, Never>?
    @State private var cloudImportReconciliationTask: Task<Void, Never>?
    @State private var launchHealthTask: Task<Void, Never>?
    @State private var foregroundCleanupTask: Task<Void, Never>?
    @State private var foregroundStorageTask: Task<Void, Never>?
    @State private var foregroundTranscriptionTask: Task<Void, Never>?
    @State private var foregroundWriteAheadLogTask: Task<Void, Never>?
    @State private var foregroundScheduleSnapshotTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase
#if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(MacAppDelegate.self)
    private var macAppDelegate

    @AppStorage(MacMenuBarPlayerPreferenceKeys.isEnabled)
    private var isMacMenuBarPlayerEnabled = true

    private var isMacMenuBarPlayerInserted: Binding<Bool> {
        Binding(
            get: {
                MacMenuBarPlayerSupport.isAvailable && isMacMenuBarPlayerEnabled
            },
            set: { newValue in
                // MenuBarExtra reports its visibility on every scene update.
                // Storing an unchanged value updates the scenes again, which
                // never ends and keeps the app on its launch screen.
                guard MacMenuBarPlayerSupport.isAvailable,
                      newValue != isMacMenuBarPlayerEnabled else { return }
                isMacMenuBarPlayerEnabled = newValue
            }
        )
    }
#endif
#if canImport(UIKit)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
#endif

    init() {
        // Install the store-aware event observer before SwiftData opens either
        // mirrored container. The aggregate CloudKitSyncMonitor is UI-only and
        // can lose the legacy export when two stores overlap.
        _ = StoreCloudKitActivityMonitor.shared
        SupportDiagnosticsRecorder.shared.record("App session started")
        SiriShortcutVocabularyCoordinator.start()
        CrashBreadcrumbs.shared.record("raul_app_init_start")
        CrashBreadcrumbs.shared.record("raul_app_init_completed")
    }

    var body: some Scene {

        
#if os(macOS)
        // The Mac app has one primary window. Using `Window` instead of a
        // `WindowGroup` prevents multiple restored copies of the main window
        // from starting competing launch views.
        let mainWindow = Window("Up Next", id: AppWindowID.main) {
            RootWindowView(
                modelContainerManager: modelContainerManager,
                downloadedFilesManager: downloadedFilesManager,
                settingsRequest: $settingsRequest
            )
        }
#elseif os(visionOS)
        // One instance per window, so opening a window that is already there
        // brings it forward instead of duplicating it.
        let mainWindow = Window("Up Next", id: AppWindowID.main, content: RootWindowView.make)
            .windowResizability(.contentMinSize)
#elseif os(iOS) && !targetEnvironment(macCatalyst)
        // SwiftUI may evaluate a WindowGroup's static content callback on its
        // async-renderer thread. Pass a genuinely nonisolated function value:
        // writing an equivalent trailing closure here makes Swift emit a main-
        // actor executor guard, which is the guard seen in the crash reports.
        let mainWindow = WindowGroup<RootWindowView>(
            "Up Next",
            id: AppWindowID.main,
            makeContent: RootWindowView.make
        )
#else
        let mainWindow = WindowGroup("Up Next", id: AppWindowID.main) {
            RootWindowView(
                modelContainerManager: modelContainerManager,
                downloadedFilesManager: downloadedFilesManager,
                settingsRequest: $settingsRequest
            )
        }
#endif
        mainWindow
#if os(macOS)
        .defaultLaunchBehavior(.presented)
#endif
#if os(macOS) || os(iOS) || targetEnvironment(macCatalyst)
        .commands {
#if os(iOS) && !targetEnvironment(macCatalyst)
            AppCommands()
#else
            AppCommands(settingsRequest: $settingsRequest)
#endif
        }
#endif
        .onChange(of: phase, {
            CrashBreadcrumbs.shared.record("scene_phase_changed", details: "\(phase)")
            switch phase {
            case .background:
                Task { await PredictedReleaseRefreshTimer.shared.cancel() }
                launchHealthTask?.cancel()
                launchHealthTask = nil
                foregroundScheduleSnapshotTask?.cancel()
                foregroundScheduleSnapshotTask = nil
                Task {
                    await BackgroundRefreshScheduleSnapshotStore.shared.cancelForegroundRefresh()
                }
                foregroundCleanupTask?.cancel()
                foregroundCleanupTask = nil
                foregroundStorageTask?.cancel()
                foregroundStorageTask = nil
                foregroundTranscriptionTask?.cancel()
                foregroundTranscriptionTask = nil
                foregroundWriteAheadLogTask?.cancel()
                foregroundWriteAheadLogTask = nil
                modelContainerManager.pauseSplitStoreWorkForBackground()
                deferredStoreSplitTask?.cancel()
                deferredStoreSplitTask = nil
                deferredForegroundFeedRefreshTask?.cancel()
                deferredForegroundFeedRefreshTask = nil
                // Armed by a CloudKit import that succeeded shortly before this
                // transition. Left running it fired 30s into the background and
                // started the full reconcile with no granted budget.
                cloudImportReconciliationTask?.cancel()
                cloudImportReconciliationTask = nil
                // These calls only read the precomputed snapshot or choose a
                // safe fallback. The library prediction pass runs opportunistically
                // while the scene is active, never during this handoff.
                let containerForScheduling = modelContainerManager.preparedContainer
                Task.detached(priority: .utility) {
                    _ = await FeedRefreshScheduler.schedule(using: containerForScheduling)
                    await PredictedReleaseRefreshScheduler.schedule(using: containerForScheduling)
                }
                scheduleFeedProcessing()
                scheduleStorageCleanup()
#if os(iOS)
                Task.detached(priority: .utility) {
                    await LibraryStorageMaintenanceScheduler.schedule()
                }
#endif
                guard modelContainerManager.preparedContainer != nil else {
                    CrashBreadcrumbs.shared.record(
                        "background_transition_deferred",
                        details: "reason=model_container_not_prepared"
                    )
                    return
                }
                Player.shared.enterBackgroundPlaybackMode()
#if canImport(UIKit)
                Task {
                    await AppDelegate.scheduleAutomaticTranscriptionProcessingIfNeeded()
                }
                AppDelegate.scheduleStoreSplitBackgroundProcessingIfNeeded()
#endif
             
                
            case .active:
                launchHealthTask?.cancel()
                launchHealthTask = nil
                // Optional gpodder.net sync (#551): no-op without an account,
                // delayed and throttled, never on the launch-critical path.
                GPodderSyncService.shared.appDidBecomeActive()
                foregroundCleanupTask?.cancel()
                foregroundStorageTask?.cancel()
                foregroundTranscriptionTask?.cancel()
                foregroundScheduleSnapshotTask?.cancel()
                foregroundScheduleSnapshotTask = nil
                Task {
                    await BackgroundRefreshScheduleSnapshotStore.shared.cancelForegroundRefresh()
                }
                // Initial container preparation may have been deferred while
                // iOS ran the app in the background (for example, during an
                // unfinished CloudKit export). Retry on foreground activation
                // so the launch view cannot remain indefinitely without a
                // container or an actionable error.
                Task(priority: .userInitiated) {
                    await modelContainerManager.prepareContainer()
                    if DeleteAllDataService.hasPendingCloudReset {
                        _ = await modelContainerManager.retryPendingDeleteAllDataSync()
                    }
                    guard isAppActiveForForegroundWork,
                          modelContainerManager.preparedContainer != nil else { return }
                    CrashBreadcrumbs.shared.record(
                        "foreground_feed_refresh_container_ready",
                        details: "catch_up_requested=true"
                    )
                    refreshOnActive()
                }
                guard modelContainerManager.preparedContainer != nil else { return }
                if let container = modelContainerManager.preparedContainer {
                    foregroundScheduleSnapshotTask = Task(priority: .utility) {
                        try? await Task.sleep(for: .seconds(3))
                        guard Task.isCancelled == false,
                              isAppActiveForForegroundWork else { return }
                        await BackgroundRefreshScheduleSnapshotCoordinator.refreshIfSafe(using: container)
                        foregroundScheduleSnapshotTask = nil
                        // Chapter reads that new episodes skipped in the background.
                        EpisodeActor.resumeSkippedRemoteChapterFetches(modelContainer: container)
                        // Pick up playlist downloads deferred while inactive
                        // (pending adds, cellular deferrals). Throttled.
                        PlaylistAutoDownloadCoordinator.scheduleAll(modelContainer: container)
                    }
                }
                SiriShortcutVocabularyCoordinator.scheduleRefresh()
                modelContainerManager.resumeSplitStoreWorkForForeground()
                launchHealthTask = Task(priority: .utility) {
                    // Do not clear the launch-health marker during the exporter
                    // crash window. A healthy checkpoint requires the app to
                    // remain usable long enough for the launch-time exporter to
                    // prove it is not immediately exhausting the CPU budget.
                    try? await Task.sleep(for: .seconds(75))
                    guard Task.isCancelled == false else { return }
#if canImport(UIKit)
                    // `phase` belongs to the Scene value captured when this
                    // task was created; query the live application state.
                    guard UIApplication.shared.applicationState == .active else { return }
#else
                    guard phase == .active else { return }
#endif
                    StoreSplitLaunchHealth.markHealthy()
                    CrashBreadcrumbs.shared.record("store_split_launch_marked_healthy")
                }
                scheduleDeferredStoreSplitWork()
                Task(priority: .userInitiated) {
                    await Task.yield()
                    await Player.shared.enterForegroundPlaybackMode()
                    await Player.shared.reloadPlaybackStateFromPersistenceIfNeeded()
                    await modelContainerManager.importRemotePlaybackState()
                }
                foregroundCleanupTask = Task(priority: .utility) {
                    try? await Task.sleep(for: .seconds(4))
                    guard Task.isCancelled == false,
                          isAppActiveForForegroundWork else { return }
                    await cleanUp()
                }
                foregroundStorageTask = Task(priority: .background) {
                    try? await Task.sleep(for: .seconds(8))
                    guard Task.isCancelled == false,
                          isAppActiveForForegroundWork else { return }
                    await runScheduledStorageCleanupIfNeeded(
                        minimumInterval: BackgroundTaskConfiguration.weeklyStorageCleanupFallbackInterval,
                        reason: "active fallback"
                    )
                }
                foregroundTranscriptionTask = Task(priority: .background) {
                    try? await Task.sleep(for: .seconds(10))
                    guard Task.isCancelled == false,
                          isAppActiveForForegroundWork else { return }
                    await RaulApp.runAutomaticTranscriptionSweep(reason: "active")
                }
                foregroundWriteAheadLogTask?.cancel()
                foregroundWriteAheadLogTask = Task(priority: .utility) {
                    try? await Task.sleep(for: .seconds(30))
                    while Task.isCancelled == false, isAppActiveForForegroundWork {
                        await StoreWriteAheadLog.trimLibraryStores()
                        try? await Task.sleep(for: StoreWriteAheadLog.foregroundCheckInterval)
                    }
                }
          
                
            case .inactive:
                Task { await PredictedReleaseRefreshTimer.shared.cancel() }
                launchHealthTask?.cancel()
                launchHealthTask = nil
                foregroundScheduleSnapshotTask?.cancel()
                foregroundScheduleSnapshotTask = nil
                Task {
                    await BackgroundRefreshScheduleSnapshotStore.shared.cancelForegroundRefresh()
                }
                foregroundCleanupTask?.cancel()
                foregroundCleanupTask = nil
                foregroundStorageTask?.cancel()
                foregroundStorageTask = nil
                foregroundTranscriptionTask?.cancel()
                foregroundTranscriptionTask = nil
                foregroundWriteAheadLogTask?.cancel()
                foregroundWriteAheadLogTask = nil
            @unknown default: break
            }
        })
        .onChange(of: storeCloudKitMonitor.latestCompletedImport) { _, event in
            guard let event, event.succeeded else { return }
            scheduleStoreAwareCloudImportReconciliation(for: event.storeKind)
        }
        .onChange(of: storeCloudKitMonitor.isAnyStoreExporting) { _, exporting in
            guard exporting else {
                modelContainerManager.retryPortableWritesAfterExport()
                return
            }
            // An automatic transcript can add hundreds of related rows to the
            // legacy mirror. Stop it when Core Data starts draining history;
            // manual transcription remains under the user's control.
            Task {
                await TranscriptionManager.shared
                    .cancelAutomaticTranscriptionsForCloudKitExport()
            }
        }
        .onChange(of: syncMonitor.exportState) { _, state in
            switch state {
            case .notStarted:
                break
            case .inProgress:
                CrashBreadcrumbs.shared.record("cloudkit_export_started")
            case .succeeded:
                CrashBreadcrumbs.shared.record("cloudkit_export_succeeded")
                Task {
                    await StoreSplitWorkCoordinator.shared.resumeAfterCloudKitExport()
                }
            case .failed(_, _, let error):
                CrashBreadcrumbs.shared.record(
                    "cloudkit_export_failed",
                    details: error?.localizedDescription ?? "unknown error"
                )
                Task {
                    await StoreSplitWorkCoordinator.shared.resumeAfterCloudKitExport()
                }
            }
        }

#if os(iOS) || os(visionOS)
        .backgroundTask(.appRefresh(BackgroundTaskConfiguration.feedRefreshIdentifier)) { task in
            CrashBreadcrumbs.shared.record("feed_refresh_background_task_started")
            guard Task.isCancelled == false else { return }
            guard Task.isCancelled == false else { return }
            await scheduleFeedRefresh()
            guard Task.isCancelled == false else { return }
            await schedulePredictedReleaseRefresh()
            guard Task.isCancelled == false else { return }
            await modelContainerManager.prepareContainer()
            guard Task.isCancelled == false else { return }

            guard let container = await MainActor.run(body: {
                modelContainerManager.preparedContainer
            }) else {
                CrashBreadcrumbs.shared.record(
                    "feed_refresh_background_task_aborted",
                    details: "reason=model_container_unavailable"
                )
                return
            }

            await SubscriptionManager(modelContainer: container).bgupdateFeeds(reason: .appRefresh)
            guard Task.isCancelled == false else { return }
            let exportDrainStartedAt = Date()
            let exportSettled = await StoreCloudKitActivityMonitor.shared
                .waitForExportQuiescence(maximumDuration: 8)
            CrashBreadcrumbs.shared.record("feed_refresh_background_task_completed")
            let cancelled = Task.isCancelled
            await MainActor.run {
                self.recordAppRefreshExportDrain(
                    taskIdentifier: BackgroundTaskConfiguration.feedRefreshIdentifier,
                    operation: "feed_refresh",
                    startedAt: exportDrainStartedAt,
                    settled: exportSettled,
                    cancelled: cancelled
                )
            }
        }
        .backgroundTask(.appRefresh(BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier)) { task in
            CrashBreadcrumbs.shared.record("predicted_release_refresh_background_task_started")
            guard Task.isCancelled == false else { return }
            await modelContainerManager.prepareContainer()
            guard Task.isCancelled == false else { return }

            guard let container = await MainActor.run(body: {
                modelContainerManager.preparedContainer
            }) else {
                CrashBreadcrumbs.shared.record(
                    "predicted_release_refresh_background_task_aborted",
                    details: "reason=model_container_unavailable"
                )
                guard Task.isCancelled == false else { return }
                await PredictedReleaseRefreshScheduler.scheduleRetryAfterBackgroundPass()
                return
            }

            let attemptedCount = await SubscriptionManager(modelContainer: container)
                .refreshNextPredictedReleasePodcasts(
                    limit: BackgroundTaskConfiguration.predictedReleaseRefreshPodcastLimit,
                    releaseDelay: BackgroundTaskConfiguration.predictedReleaseRefreshOffset
                )

            guard Task.isCancelled == false else { return }
            await PredictedReleaseRefreshScheduler.scheduleRetryAfterBackgroundPass(using: container)
            let exportDrainStartedAt = Date()
            let exportSettled = await StoreCloudKitActivityMonitor.shared
                .waitForExportQuiescence(maximumDuration: 8)
            CrashBreadcrumbs.shared.record(
                "predicted_release_refresh_background_task_completed",
                details: "attempted_count=\(attemptedCount)"
            )
            let cancelled = Task.isCancelled
            await MainActor.run {
                self.recordAppRefreshExportDrain(
                    taskIdentifier: BackgroundTaskConfiguration.predictedReleaseRefreshIdentifier,
                    operation: "predicted_release_refresh",
                    startedAt: exportDrainStartedAt,
                    settled: exportSettled,
                    cancelled: cancelled
                )
            }
        }
        .backgroundTask(.appRefresh(BackgroundTaskConfiguration.storageCleanupIdentifier)) { task in
            await scheduleStorageCleanup()
            CrashBreadcrumbs.shared.record("skip_storage_cleanup_in_background_task")
        }
#endif

#if os(macOS)
        Window("Now Playing", id: AppWindowID.player) {
            if let container = modelContainerManager.preparedContainer {
                MacPlayerWindowContent()
                    .modelContainer(container)
                    .environment(downloadedFilesManager)
                    .accentColor(.accent)
                    .withDeviceStyle()
                    .upNextVisualDesignRoot()
            } else {
                ModelContainerLaunchView(
                    errorMessage: modelContainerManager.initializationError,
                    retry: {
                        Task {
                            await modelContainerManager.prepareContainer()
                        }
                    }
                )
                .task {
                    await modelContainerManager.prepareContainer()
                }
            }
        }
        .defaultSize(width: 1000, height: 660)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(isInserted: isMacMenuBarPlayerInserted) {
            if let container = modelContainerManager.preparedContainer {
                MacMenuBarPlayerView(openSettings: {
                    settingsRequest = .global
                    openWindow(id: SettingsWindowRequest.sceneID)
                })
                    .modelContainer(container)
                    .environment(downloadedFilesManager)
                    .accentColor(.accent)
                    .upNextVisualDesignRoot()
            } else {
                ModelContainerLaunchView(
                    errorMessage: modelContainerManager.initializationError,
                    retry: {
                        Task {
                            await modelContainerManager.prepareContainer()
                        }
                    }
                )
                .frame(width: 320, height: 240)
                .task {
                    await modelContainerManager.prepareContainer()
                }
            }
        } label: {
            MacMenuBarLabel(
                isPlayerReady: modelContainerManager.preparedContainer != nil
            )
        }
        .menuBarExtraStyle(.window)

        Window("Settings", id: SettingsWindowRequest.sceneID) {
            settingsSceneContent
        }
        .defaultSize(width: 820, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // Settings belongs in the app menu, not also in the Window menu.
        .commandsRemoved()
#elseif targetEnvironment(macCatalyst)
        WindowGroup("Now Playing", id: AppWindowID.player) {
            if let container = modelContainerManager.preparedContainer {
                MacPlayerWindowContent()
                    .modelContainer(container)
                    .environment(downloadedFilesManager)
                    .accentColor(.accent)
                    .withDeviceStyle()
                    .upNextVisualDesignRoot()
            } else {
                ModelContainerLaunchView(
                    errorMessage: modelContainerManager.initializationError,
                    retry: {
                        Task {
                            await modelContainerManager.prepareContainer()
                        }
                    }
                )
                .task {
                    await modelContainerManager.prepareContainer()
                }
            }
        }
        .defaultSize(width: 760, height: 820)

        WindowGroup("Settings", id: SettingsWindowRequest.sceneID) {
            settingsSceneContent
        }
        .defaultSize(width: 820, height: 680)
#else
#if os(visionOS)
        // People can leave these floating or snap them to a wall or table;
        // visionOS restores them there.
        Window("Now Playing", id: AppWindowID.player, content: RootWindowView.makePlayer)
            .defaultSize(width: 1040, height: 760)
            .windowResizability(.contentMinSize)
            .placedBesideMainWindow()
        Window("Queue", id: AppWindowID.queue, content: RootWindowView.makeQueue)
            .defaultSize(width: 620, height: 860)
            .windowResizability(.contentMinSize)
            .placedBesideMainWindow(leading: true)
#endif
        WindowGroup(
            "Settings",
            id: SettingsWindowRequest.sceneID,
            for: SettingsWindowRequest.self
        ) { request in
            if let container = modelContainerManager.preparedContainer {
                SettingsWindowContent(request: request.wrappedValue ?? .global)
                    .modelContainer(container)
                    .environment(downloadedFilesManager)
                    .accentColor(.accent)
                    .withDeviceStyle()
                    .upNextVisualDesignRoot()
            } else {
                ModelContainerLaunchView(
                    errorMessage: modelContainerManager.initializationError,
                    retry: {
                        Task {
                            await modelContainerManager.prepareContainer()
                        }
                    }
                )
                .task {
                    await modelContainerManager.prepareContainer()
                }
            }
        }
        .defaultSize(width: 680, height: 760)
#endif
    }

#if os(macOS) || targetEnvironment(macCatalyst)
    @ViewBuilder
    private var settingsSceneContent: some View {
        if let container = modelContainerManager.preparedContainer {
            SettingsWindowContent(
                request: settingsRequest,
                onOpenAllSettings: {
                    settingsRequest = .global
                }
            )
                .modelContainer(container)
                .environment(downloadedFilesManager)
                .accentColor(.accent)
                .withDeviceStyle()
                .upNextVisualDesignRoot()
        } else {
            ModelContainerLaunchView(
                errorMessage: modelContainerManager.initializationError,
                retry: {
                    Task {
                        await modelContainerManager.prepareContainer()
                    }
                }
            )
            .task {
                await modelContainerManager.prepareContainer()
            }
        }
    }
#endif
    



    func refreshOnActive(){
        guard let container = modelContainerManager.preparedContainer else { return }
        deferredForegroundFeedRefreshTask?.cancel()
        deferredForegroundFeedRefreshTask = Task(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard Task.isCancelled == false,
                  isAppActiveForForegroundWork else { return }

            WatchSyncCoordinator.refreshSoon()
            await PlayNextWidgetSync.refresh(using: container)
            await CloudSyncProgressReferenceStore.publish(modelContainer: container)

            // Keep one coalesced catch-up alive while the app stays active:
            // repeat passes until every feed had its daily check, and retry if
            // CloudKit export, library backfill, or another refresh blocks it.
            // Feed refresh itself is playback-limited.
            var blockedAttempts = 0
            var passes = 0
            while blockedAttempts < 10, passes < 40 {
                guard Task.isCancelled == false,
                      isAppActiveForForegroundWork else { return }

                let refreshAlreadyRunning = await FeedRefreshRunCoordinator.shared.hasActiveRefreshRun()
                let canRefresh = modelContainerManager.isCloudKitExportInProgress == false
                    && StoreRuntimeProjection.isLibraryBackfillPending == false
                    && refreshAlreadyRunning == false
                if canRefresh {
                    CrashBreadcrumbs.shared.record("foreground_feed_refresh_scheduled")
                    passes += 1
                    let manager = SubscriptionManager(modelContainer: container)
                    await manager.bgupdateFeeds(reason: .foregroundCatchUp)
                    // Each pass removes the feeds it attempted from the due
                    // list, so this ends once the backlog is worked off.
                    guard await manager.hasFeedsDueForDailyCheck() else { break }
                    do {
                        try await Task.sleep(for: .seconds(Player.hasActivePlaybackInProcess ? 30 : 10))
                    } catch {
                        return
                    }
                    continue
                }

                let skipReason: String
                if modelContainerManager.isCloudKitExportInProgress {
                    skipReason = "cloudkit_export"
                } else if StoreRuntimeProjection.isLibraryBackfillPending {
                    skipReason = "library_backfill_pending"
                } else {
                    skipReason = "already_running"
                }
                blockedAttempts += 1
                CrashBreadcrumbs.shared.record(
                    "foreground_feed_refresh_skipped",
                    details: "reason=\(skipReason),attempt=\(blockedAttempts)"
                )
                guard blockedAttempts < 10 else { break }
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
            }

            await MainActor.run {
                deferredForegroundFeedRefreshTask = nil
            }
        }
    }

    func scheduleDeferredStoreSplitWork() {
        deferredStoreSplitTask?.cancel()
        guard StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false,
              StoreDevelopmentConfiguration.splitStoresEnabled else {
            deferredStoreSplitTask = nil
            return
        }
        deferredStoreSplitTask = Task {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            guard Task.isCancelled == false else { return }
            SupportDiagnosticsRecorder.shared.record("Playlist reconciliation scheduled")
            await ModelContainerManager.shared.reconcileSplitRuntimePlaylists()
            if StoreDevelopmentConfiguration.userStateImportEnabled {
                await StoreSplitWorkCoordinator.shared.scheduleCloudImportReconcile()
            }
#if canImport(UIKit)
            // Arm the system request for outbox/import work that is still
            // pending; the foreground reconcile above handles the rest.
            AppDelegate.scheduleStoreSplitBackgroundProcessingIfNeeded()
#endif
            await MainActor.run {
                deferredStoreSplitTask = nil
            }
        }
    }

    func scheduleStoreAwareCloudImportReconciliation(
        for storeKind: StoreCloudKitActivityMonitor.StoreKind
    ) {
        // Only UserState mirrors to CloudKit; the legacy-model graph is local.
        guard StoreDevelopmentConfiguration.splitStoreHeavyWorkPaused == false,
              storeKind == .userState else { return }
        cloudImportReconciliationTask?.cancel()
        SupportDiagnosticsRecorder.shared.record(
            "CloudKit reconciliation scheduled",
            detail: "store=User State"
        )
        cloudImportReconciliationTask = Task {
            defer {
                if !Task.isCancelled { cloudImportReconciliationTask = nil }
            }
            let appliedReset = await modelContainerManager.synchronizeRemoteDeleteAllFenceIfNeeded()
            guard !appliedReset, !Task.isCancelled else { return }
            // Preparing a single paused resume target only reads portable and
            // local state. Give it a chance before the bulk projection debounce.
            Task(priority: .userInitiated) { await Player.shared.followRemotePlaybackSessionIfNeeded() }
            do {
                // Coalesce projection work for a burst of UserState imports.
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard Task.isCancelled == false else { return }
            // The manager remembers this request while split stores are
            // settling and replays it after their local projection is
            // hydrated. Calling directly avoids losing an import event
            // behind an app-side readiness check.
            // The first import on a new device applies everything at once, before
            // any wait for podcast feeds. Another import event can cancel this
            // task but must not restart that pass.
            await Task { await modelContainerManager.reconcileInitialRestoreIfNeeded() }.value
            guard !Task.isCancelled else { return }
            await modelContainerManager.reconcileSplitRuntimePlaylists()
            guard !Task.isCancelled else { return }
            await modelContainerManager.importRemotePlaybackState()
            guard !Task.isCancelled else { return }
            if StoreDevelopmentConfiguration.userStateImportEnabled {
                await StoreSplitWorkCoordinator.shared.scheduleCloudImportReconcile()
            }
        }
    }
    
    
    func cleanUp() async {
        guard isAppActiveForForegroundWork,
              Player.hasActivePlaybackInProcess == false else { return }
        _ = await Task.detached(priority: .utility) {
            ExportedClipCleanup.removeStaleClips()
        }.value
        guard let container = modelContainerManager.preparedContainer else { return }
        if let lastCleanup = getLastForegroundDownloadCleanupDate(),
           Date().timeIntervalSince(lastCleanup) < BackgroundTaskConfiguration.foregroundDownloadCleanupMinimumInterval {
            return
        }

        await CleanUpActor(modelContainer: container).cleanUpOldDownloads()
        guard Task.isCancelled == false else { return }
        setLastForegroundDownloadCleanupDate()
    }

    private var isAppActiveForForegroundWork: Bool {
#if canImport(UIKit)
        UIApplication.shared.applicationState == .active
#else
        phase == .active
#endif
    }

    func setLastprocessDate(){
        UserDefaults.standard.setValue(Date().formatted(), forKey: "LastBackgroundProcess")
    }
    

    func scheduleFeedRefresh() async {
#if os(iOS) || os(visionOS)
        let container = modelContainerManager.preparedContainer
        _ = await FeedRefreshScheduler.schedule(using: container)
#endif
    }

    func schedulePredictedReleaseRefresh() async {
#if os(iOS) || os(visionOS)
        let container = await MainActor.run(body: { modelContainerManager.preparedContainer })
        await PredictedReleaseRefreshScheduler.schedule(using: container)
#endif
    }

    private func recordAppRefreshExportDrain(
        taskIdentifier: String,
        operation: String,
        startedAt: Date,
        settled: Bool,
        cancelled: Bool
    ) {
        let monitor = StoreCloudKitActivityMonitor.shared
        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
        let storeExportIdentifiers = StoreCloudKitActivityMonitor.StoreKind.allCases
            .map { kind in
                let identifiers = monitor.activeExportIdentifiers(for: kind)
                return "\(kind.rawValue):\(identifiers.isEmpty ? "none" : identifiers.joined(separator: "+"))"
            }
            .joined(separator: ";")
        let timedOut = settled == false && cancelled == false
        CrashBreadcrumbs.shared.record(
            "app_refresh_export_drain",
            details: "task=\(taskIdentifier),operation=\(operation),drain_ms=\(elapsedMilliseconds),settled=\(settled),timeout=\(timedOut),cancelled=\(cancelled),active_export_ids=\(storeExportIdentifiers)"
        )
    }

    func scheduleFeedProcessing() {
#if os(iOS) || os(visionOS)
        Task { await FeedProcessingScheduler.schedule() }
#endif
    }

    func scheduleStorageCleanup() {
#if os(iOS) || os(visionOS)
        CrashBreadcrumbs.shared.record("schedule_storage_cleanup_requested")
        AppDiagnostics.log("schedule storageCleanup")
        let request = BGAppRefreshTaskRequest(identifier: BackgroundTaskConfiguration.storageCleanupIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: BackgroundTaskConfiguration.nightlyStorageCleanupInterval)

        do {
            try BGTaskScheduler.shared.submit(request)
            CrashBreadcrumbs.shared.record("schedule_storage_cleanup_submitted")
        } catch {
            CrashBreadcrumbs.shared.record("schedule_storage_cleanup_failed", details: error.localizedDescription)
            AppDiagnostics.log(error.localizedDescription)
        }
#endif
    }

    static func runAutomaticTranscriptionSweep(reason: String) async {
        // An episode whose saved transcript hasn't been restored yet looks untranscribed.
        guard StoreRuntimeProjection.isLibraryBackfillPending == false else { return }
        let isPlaying = await MainActor.run {
            Player.shared.isPlaying || Player.shared.currentEpisode != nil
        }
        guard isPlaying == false else {
            CrashBreadcrumbs.shared.record(
                "automatic_transcription_sweep_skipped",
                details: "\(reason):player_active"
            )
            return
        }
        CrashBreadcrumbs.shared.record("automatic_transcription_sweep_started", details: reason)
        let startedEpisodeURL = await TranscriptionManager.shared
            .processNextAutomaticTranscriptionFromPlaylists()
        if let startedEpisodeURL {
            CrashBreadcrumbs.shared.record("automatic_transcription_sweep_started_episode", details: startedEpisodeURL.redactedPodcastURLString)
            AppDiagnostics.log("automatic transcription sweep (\(reason)) started for \(startedEpisodeURL.redactedPodcastURLString)")
        } else {
            CrashBreadcrumbs.shared.record("automatic_transcription_sweep_idle", details: reason)
            await TranscriptionManager.shared.retryPendingChapterGeneration()
        }
    }

    func setLastStorageCleanupDate(_ date: Date = Date()) {
        UserDefaults.standard.setValue(date.timeIntervalSince1970, forKey: BackgroundTaskConfiguration.lastStorageCleanupKey)
    }

    func getLastStorageCleanupDate() -> Date? {
        let timestamp = UserDefaults.standard.double(forKey: BackgroundTaskConfiguration.lastStorageCleanupKey)
        guard timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    func runScheduledStorageCleanupIfNeeded(minimumInterval: TimeInterval, reason: String) async {
        guard let container = modelContainerManager.preparedContainer else { return }
        guard Player.hasActivePlaybackInProcess == false else {
            CrashBreadcrumbs.shared.record(
                "storage_cleanup_skipped",
                details: "\(reason):playback_active"
            )
            return
        }
        CrashBreadcrumbs.shared.record("storage_cleanup_check_started", details: reason)
        if let lastCleanup = getLastStorageCleanupDate(),
           Date().timeIntervalSince(lastCleanup) < minimumInterval {
            CrashBreadcrumbs.shared.record("storage_cleanup_skipped_recent", details: reason)
            return
        }

        do {
            let result = try await StorageManagementService(modelContainer: container)
                .deleteFilesOutsideUpNext()
            let chapterImageResult = await EpisodeActor(modelContainer: container)
                .maintainChapterImageStorage()
            // An interrupted run is not recorded, so the next activation
            // finishes it.
            if chapterImageResult.wasCancelled == false {
                setLastStorageCleanupDate()
            }
            downloadedFilesManager.rescanDownloadedFiles()
            CrashBreadcrumbs.shared.record(
                "storage_cleanup_completed",
                details: "\(reason):deleted=\(result.deletedFileCount),kept=\(result.keptUpNextFileCount),chapter_images_optimized=\(chapterImageResult.optimizedImageCount)"
            )
            AppDiagnostics.log(
                "storage cleanup (\(reason)) deleted \(result.deletedFileCount) files, kept \(result.keptUpNextFileCount) Up Next files, optimized \(chapterImageResult.optimizedImageCount) chapter images saving \(chapterImageResult.optimizedBytesSaved) bytes, restored \(chapterImageResult.restoredImageCount) Up Next chapter images"
            )
        } catch {
            CrashBreadcrumbs.shared.record("storage_cleanup_failed", details: "\(reason):\(error.localizedDescription)")
            AppDiagnostics.log("storage cleanup failed (\(reason)): \(error.localizedDescription)")
        }
    }

    func setLastForegroundDownloadCleanupDate(_ date: Date = Date()) {
        UserDefaults.standard.setValue(date.timeIntervalSince1970, forKey: BackgroundTaskConfiguration.lastForegroundDownloadCleanupKey)
    }

    func getLastForegroundDownloadCleanupDate() -> Date? {
        let timestamp = UserDefaults.standard.double(forKey: BackgroundTaskConfiguration.lastForegroundDownloadCleanupKey)
        guard timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

}


/// Root window content.
///
/// The container-gating lives here — inside a real `View` that observes
/// `ModelContainerManager` — rather than directly in `RaulApp`'s
/// `WindowGroup` content closure. That closure was being classified by
/// SwiftUI as a `StaticBody` and re-evaluated on its off-main async-renderer
/// thread; reading `@MainActor` `ModelContainerManager` state there trapped on
/// the main-actor isolation check (EXC_BREAKPOINT /
/// swift_task_isCurrentExecutorWithFlagsImpl). Observing the object here makes
/// SwiftUI treat the read as a tracked dynamic dependency and update on the
/// main actor. On iOS, `make()` also keeps the `WindowGroup` callback itself
/// nonisolated so the async renderer can safely invoke it.
private struct RootWindowView: View {
    /// Every window goes through this view, so launch work and store loading
    /// also happen when visionOS restores only the player or queue window.
    enum Content: Sendable { case main, player, queue }

    /// Once per process, however many windows open.
    private static var didScheduleLaunchWork = false

#if (os(iOS) && !targetEnvironment(macCatalyst)) || os(visionOS)
    @StateObject private var modelContainerManager = ModelContainerManager.shared
    @State private var downloadedFilesManager = DownloadedFilesManager.shared
    @State private var settingsRequest = SettingsWindowRequest.global
    private let content: Content

    nonisolated init(content: Content = .main) {
        self.content = content
    }

    nonisolated static func make() -> RootWindowView {
        RootWindowView()
    }

#if os(visionOS)
    nonisolated static func makePlayer() -> RootWindowView {
        RootWindowView(content: .player)
    }

    nonisolated static func makeQueue() -> RootWindowView {
        RootWindowView(content: .queue)
    }
#endif
#else
    @ObservedObject var modelContainerManager: ModelContainerManager
    let downloadedFilesManager: DownloadedFilesManager
    @Binding var settingsRequest: SettingsWindowRequest
#endif

    var body: some View {
        Group {
            if modelContainerManager.runtimeStoreReadiness == .failed {
                ModelContainerLaunchView(
                    errorMessage: modelContainerManager.initializationError,
                    retry: {
                        Task {
                            await modelContainerManager.prepareContainer()
                        }
                    }
                )
            } else if let container = modelContainerManager.preparedContainer {
                windowContent
#if DEBUG
                .coverHeroHarnessOverride()
#endif
                .modelContainer(container)
                .environment(downloadedFilesManager)
                .accentColor(.accent)
                .withDeviceStyle()
                .hostsSettingsPresentation(
                    modelContainer: container,
                    settingsRequest: $settingsRequest
                )
#if os(iOS) || os(visionOS)
                .onReceive(NotificationCenter.default.publisher(for: .podcastFeedImportDidCommit)) { notification in
                    guard let feed = notification.object as? URL else { return }
                    Task(priority: .utility) {
                        await PredictedReleaseSlotStateStore.shared.clear(for: feed)
                        await PredictedReleaseRefreshScheduler.retargetAfterImport(
                            using: container,
                            fulfilledFeed: feed
                        )
                        await BackgroundRefreshScheduleSnapshotCoordinator.refreshIfSafe(using: container)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    Task(priority: .utility) {
                        await BackgroundRefreshScheduleSnapshotCoordinator.refreshIfSafe(using: container)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                    Task(priority: .utility) {
                        await BackgroundRefreshScheduleSnapshotCoordinator.refreshIfSafe(using: container)
                    }
                }
#endif

                .onAppear {
                    CrashBreadcrumbs.shared.record("root_view_on_appear")
                    guard Self.didScheduleLaunchWork == false else { return }
                    Self.didScheduleLaunchWork = true
                    let managerReference = DownloadedFilesManagerReference(manager: downloadedFilesManager)

#if canImport(UIKit)
                    UIDevice.current.isBatteryMonitoringEnabled = true
#endif

                    // Play-session recovery is self-throttling and schedules
                    // its own startup delay, so it must not queue behind the
                    // deferred service bootstrap (TipKit + CloudKit monitor).
                    Player.shared.startRecoveryIfNeeded()
#if canImport(UIKit)
                    Task(priority: .utility) {
                        guard await RaulApp.waitForOptionalLaunchSlot(
                            after: .seconds(6), manager: modelContainerManager
                        ),
                              UIApplication.shared.applicationState == .active else { return }
                        await BackgroundRefreshScheduleSnapshotCoordinator.refreshIfSafe(using: container)
                    }
#endif
                    Task(priority: .userInitiated) {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard await modelContainerManager.waitUntilApplicationQueriesReady() else { return }
                        guard Task.isCancelled == false else { return }
                        await DeferredLaunchServiceBootstrap.shared.start()
                    }
                    Task(priority: .utility) {
                        try? await Task.sleep(for: .milliseconds(500))
                        guard await modelContainerManager.waitUntilApplicationQueriesReady() else { return }
                        guard Task.isCancelled == false else { return }
                        await DownloadManager.shared.injectDownloadedFilesManager(managerReference)
                        await DownloadManager.shared.restorePendingDownloads()
                    }
                    Task(priority: .utility) {
                        try? await Task.sleep(for: .seconds(1))
                        guard await modelContainerManager.waitUntilApplicationQueriesReady() else { return }
                        guard Task.isCancelled == false else { return }
                        await AutoDownloadNetworkCoordinator.shared.startMonitoringIfNeeded(
                            modelContainer: container
                        )
                        let enabled = UserDefaults.standard.bool(
                            forKey: SideloadingConfiguration.enabledKey
                        )
                        do {
                            try await SideloadingCoordinator.shared.syncEnabledState(enabled)
                        } catch {
                            AppDiagnostics.log(
                                "Failed to restore sideloading state: \(error.localizedDescription)"
                            )
                        }
                    }
                    Task(priority: .utility) {
                        guard await RaulApp.waitForOptionalLaunchSlot(
                            after: .seconds(2), manager: modelContainerManager
                        ) else { return }
                        WatchSyncCoordinator.activate()
                        await CloudSyncProgressReferenceStore.publish(modelContainer: container)
                        await PlayNextWidgetSync.refresh(using: container)
                        WatchSyncCoordinator.refreshSoon()
                        UpNextAutoDownloadDefaultMigration.runIfNeeded(modelContainer: container)
                        PlaylistAutoDownloadCoordinator.scheduleAll(modelContainer: container)
                    }
                    Task(priority: .utility) {
                        guard await RaulApp.waitForOptionalLaunchSlot(
                            after: .seconds(3), manager: modelContainerManager
                        ) else { return }
                        _ = await SubscriptionManifestSync.restoreSubscriptionsAndBootstrap(
                            modelContainer: container
                        )
                    }
                    Task(priority: .utility) {
                        guard await RaulApp.waitForOptionalLaunchSlot(
                            after: .seconds(5), manager: modelContainerManager
                        ) else { return }
                        let actor = EpisodeActor(modelContainer: container)
                        await actor.migrateLegacyBackCatalogSuppressionIfNeeded()
                    }
                    TranscriptSearchLegacyStoreCleanup.removeObsoleteStore()
                    Task(priority: .background) {
                        guard await RaulApp.waitForOptionalLaunchSlot(
                            after: .seconds(8), manager: modelContainerManager
                        ) else { return }
                        await RaulApp.runAutomaticTranscriptionSweep(reason: "launch")
#if canImport(UIKit)
                        // Arm the background pass at launch instead of waiting
                        // for the first background transition. It leaves an
                        // already pending request alone.
                        await AppDelegate.scheduleAutomaticTranscriptionProcessingIfNeeded()
                        await AppDelegate.schedulePublisherTranscriptSynchronizationIfNeeded()
#endif
                    }
                }
                .task {
                    guard await RaulApp.waitForOptionalLaunchSlot(
                        after: .seconds(15), manager: modelContainerManager
                    ) else { return }
                    await modelContainerManager.runLaunchStoreMaintenance()
                }

#if canImport(UIKit)
                .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
                    CrashBreadcrumbs.shared.record("battery_state_changed")
                    Task {
                        await RaulApp.runAutomaticTranscriptionSweep(reason: "power state changed")
                    }
                }
#endif
                .upNextVisualDesignRoot()
                .alert("Could Not Save Playlist", isPresented: $modelContainerManager.playlistSaveFailed) {
                } message: {
                    Text("Playlist changes could not be saved. Please try again when storage is available.")
                }
            } else {
                ModelContainerLaunchView(
                    errorMessage: modelContainerManager.initializationError,
                    retry: {
                        Task {
                            await modelContainerManager.prepareContainer()
                        }
                    }
                )
            }
        }
        .task {
            await modelContainerManager.prepareContainer()
        }
#if os(iOS) || os(macOS) || os(visionOS)
        .modifier(PlaybackHandoffModifier(library: modelContainerManager.preparedContainer))
#endif
#if os(visionOS)
        .minimumWindowSize(minimumSize)
#endif
    }

#if os(visionOS)
    private var minimumSize: CGSize {
        switch content {
        case .main: VisionWindowMinimumSize.main
        case .player: VisionWindowMinimumSize.player
        case .queue: VisionWindowMinimumSize.queue
        }
    }
#endif

    @ViewBuilder
    private var windowContent: some View {
#if os(visionOS)
        switch content {
        case .main: ContentView()
        case .player: VisionPlayerWindowContent()
        case .queue: VisionQueueWindowContent()
        }
#else
        ContentView()
#endif
    }
}

private actor DeferredLaunchServiceBootstrap {
    static let shared = DeferredLaunchServiceBootstrap()

    private var didStart = false

    func start() async {
        guard didStart == false else { return }
        didStart = true

        async let tipConfiguration: Void = Task.detached(priority: .utility) {
            try? Tips.configure([
                .displayFrequency(.weekly),
                .datastoreLocation(.applicationDefault)
            ])
        }.value

        await MainActor.run {
            SyncMonitor.default.startMonitoring()
        }
        _ = await tipConfiguration
    }
}



extension DeviceUIStyle {
    var sfSymbolName: String {
        switch self {
        case .iphoneHomeButton: return "iphone.gen1"
        case .iphoneNotch: return "iphone.gen2"
        case .iphoneDynamicIsland: return "iphone.gen3"
        case .ipadHomeButton: return "ipad.gen1"
        case .ipadNoHomeButton: return "ipad.gen2"
        case .appleWatch: return "applewatch"
        case .visionPro: return "visionpro"
        case .macLaptop: return "macbook"
        case .macMini: return "macmini"
        case .macPro: return "macpro.gen3"
        case .macDesktop: return "desktopcomputer"
        @unknown default: return "questionmark.square.dashed"
        }
    }
    
    var currencySFSymbolName: String {
        let code = Locale.current.currency?.identifier  ?? ""
        
        // Map ISO currency codes to SF Symbol currency names
        let map: [String: String] = [
            "USD": "dollarsign",
            "EUR": "eurosign",
            "JPY": "yensign",
            "GBP": "sterlingsign",
            "KRW": "wonsign",
            "INR": "indianrupeesign",
            "RUB": "rublesign",
            "TRY": "turkishlirasign",
            "VND": "vietnamesedongsign",
            "ILS": "shekelsign",
            "THB": "bahtsign",
            "PLN": "zlotysign",
            "CZK": "czechkorunasign",
            "HUF": "forintsign",
            "NGN": "nairasign",
            "BRL": "brazilsign",
            "ZAR": "randsign",
            "PHP": "philippinepesosign",
            "MXN": "pesosign"
        ]
        
        let symbolBase = map[code] ?? "creditcard"
        return "\(symbolBase).circle"
    }
}

extension RaulApp {
    /// Optional launch work (widgets, Watch, manifest restore, migrations,
    /// transcription, store maintenance) waits for the library first and only
    /// then counts its stagger delay. Counting from the first frame let every
    /// delay expire during a slow open, so all of it started together the
    /// moment the library appeared, just as the listener pressed Play (#518).
    /// The pressure gate then holds it while the user is interacting or the
    /// device is hot or short on memory.
    @MainActor
    static func waitForOptionalLaunchSlot(
        after delay: Duration,
        manager: ModelContainerManager
    ) async -> Bool {
        guard await manager.waitUntilApplicationQueriesReady() else { return false }
        try? await Task.sleep(for: delay)
        guard Task.isCancelled == false else { return false }
        await SystemPressureGate.shared.waitUntilIdle()
        return Task.isCancelled == false
    }
}
