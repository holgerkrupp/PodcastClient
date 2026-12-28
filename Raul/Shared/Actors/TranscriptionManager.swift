import Foundation
import CoreMedia
import SwiftData
#if canImport(UIKit)
import UIKit
#endif

enum TranscriptionStartOrigin: Sendable {
    case manual
    case automatic
}

struct TranscriptionQueueEntry: Identifiable, Sendable {
    enum QueueState: Sendable {
        case active
        /// The transcript is saved and the job is generating its chapters.
        case generatingChapters
        case queued(position: Int)
    }

    let episodeURL: URL
    let episodeTitle: String
    let podcastTitle: String?
    let state: QueueState

    var id: URL { episodeURL }
}

actor TranscriptionTurnQueue {
    private struct Waiter {
        let episodeURL: URL
        let continuation: CheckedContinuation<Void, Never>
    }

    private var activeEpisodeURL: URL?
    private var waiters: [Waiter] = []
    private var cancelledClipTickets: Set<URL> = []

    func wait(for episodeURL: URL) async {
        if activeEpisodeURL == nil {
            activeEpisodeURL = episodeURL
            return
        }

        await withCheckedContinuation { continuation in
            waiters.append(Waiter(episodeURL: episodeURL, continuation: continuation))
        }
    }

    func finish(_ episodeURL: URL) {
        cancelledClipTickets.remove(episodeURL)
        guard activeEpisodeURL == episodeURL else { return }
        guard waiters.isEmpty == false else {
            activeEpisodeURL = nil
            return
        }

        let next = waiters.removeFirst()
        activeEpisodeURL = next.episodeURL
        next.continuation.resume()
    }

    func waitForClip(_ ticket: URL) async {
        guard cancelledClipTickets.remove(ticket) == nil else { return }
        await wait(for: ticket)
    }

    func cancelClip(_ ticket: URL) {
        guard activeEpisodeURL != ticket else { return }
        if waiters.contains(where: { $0.episodeURL == ticket }) {
            cancel(ticket)
        } else {
            cancelledClipTickets.insert(ticket)
        }
    }

    func promote(_ episodeURL: URL) {
        guard let index = waiters.firstIndex(where: { $0.episodeURL == episodeURL }), index > 0 else {
            return
        }
        let waiter = waiters.remove(at: index)
        waiters.insert(waiter, at: 0)
    }

    func cancel(_ episodeURL: URL) {
        guard let index = waiters.firstIndex(where: { $0.episodeURL == episodeURL }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume()
    }

    func snapshot() -> (active: URL?, queued: [URL]) {
        (activeEpisodeURL, waiters.map(\.episodeURL))
    }
}

actor TranscriptionManager {
    // The singleton can be requested while the app is still opening its stores.
    // Resolve the container when work starts instead of during static init.
    static let shared = TranscriptionManager()

    // Track jobs by episode URL
    private var items: [URL: TranscriptionItem] = [:]
    private var tasks: [URL: Task<Void, Never>] = [:]
    private var taskOrigins: [URL: TranscriptionStartOrigin] = [:]
    private var episodeSnapshots: [URL: TranscriptionEpisodeSnapshot] = [:]
    private var lastAutomaticSweepAt: Date?
    /// Episodes an automatic attempt could not start, with the time they may be
    /// tried again. Without it a single broken episode swallows every sweep.
    private var automaticRetryBlockedUntil: [URL: Date] = [:]
    private let automaticScanLimit = AutomaticTranscriptionCandidateProvider.defaultLimit
    private let automaticSweepCooldown: TimeInterval = 30
    private let automaticRetryCooldown: TimeInterval = 60 * 60 * 6
    /// A deferred episode resumes from its checkpoint once this has passed.
    private let automaticDeferralCooldown: TimeInterval = 60 * 10
    /// Sweeps fire on every app activation. When the last one found nothing, the
    /// playlists are unlikely to have changed, and a finished download starts its
    /// own transcription anyway.
    private let automaticEmptySweepCooldown: TimeInterval = 60 * 15
    private var lastEmptySweep: (at: Date, allowsAnalyzer: Bool)?

    // Serializes the heavy transcription work so at most one Speech analyzer runs at a
    // time. Two concurrent analyzers double the e-core pressure, memory, and the odds of
    // tripping the background CPU monitor.
    private let transcriptionQueue = TranscriptionTurnQueue()

    // Dependency, resolved only after the model container has been prepared.
    private var container: ModelContainer?

    private init() {}

    /// Clip-only recognition shares the existing analyzer turn and never saves
    /// its results as an episode transcript.
    /// - Parameter throwsSetupFailure: Throw ``AITranscripts/SetupFailure``
    ///   instead of returning nil, so callers can tell unreadable audio from a
    ///   missing language model.
    func transcribeClip(audioURL: URL, language: String?, tentativeHandler: (@Sendable (AITranscripts.TimedResult) async -> Void)? = nil, usesTimeCodedInput: Bool = false, diagnosticPurpose: String = "clip", throwsSetupFailure: Bool = false, usesCheckpoint: Bool = false) async throws -> [AITranscripts.TimedResult]? {
        let ticket = URL(string: "upnext-clip-transcription://\(UUID().uuidString)")!
        let queue = transcriptionQueue
        return try await withTaskCancellationHandler {
            await queue.waitForClip(ticket)
            defer { Task { await queue.finish(ticket) } }
            try Task.checkCancellation()
            let transcriber = await AITranscripts(url: audioURL, language: language, diagnosticPurpose: diagnosticPurpose, usesCheckpoint: usesCheckpoint, tentativeHandler: tentativeHandler, usesTimeCodedInput: usesTimeCodedInput)
            let results = try await transcriber.transcribe()
            if results == nil, throwsSetupFailure {
                throw transcriber.setupFailure ?? .modelUnavailable
            }
            return results
        } onCancel: {
            Task { await queue.cancelClip(ticket) }
        }
    }

    private func preparedModelContainer() async -> ModelContainer? {
        if let container {
            return container
        }

        guard let container = await ModelContainerManager.shared
            .prepareContainerForExternalEntryPoint() else {
            return nil
        }
        self.container = container
        return container
    }

    func item(for episodeURL: URL) -> TranscriptionItem? {
        items[episodeURL]
    }

    func enqueueTranscription(
        episodeURL: URL,
        origin: TranscriptionStartOrigin = .manual
    ) async -> TranscriptionItem? {
        if origin == .automatic,
           await MainActor.run(body: { Player.hasActivePlaybackInProcess })
            || Self.systemDefersAutomaticAnalysis {
            return nil
        }
        guard let container = await preparedModelContainer() else {
            return nil
        }
        print("enqueueTranscription")
        if tasks[episodeURL] != nil, let existingItem = items[episodeURL] {
            return existingItem
        }

        // Keep terminal items around long enough for the UI to show their result,
        // but never let one suppress a later user retry. `cleanUp` removes the task
        // while retaining its item, so the old unconditional item check could return
        // a failed/finished/cancelled job here without scheduling any new work.
        if tasks[episodeURL] == nil, items[episodeURL] != nil {
            AppDiagnostics.log("transcription_stale_item_replaced origin=\(origin == .manual ? "manual" : "automatic")")
            items[episodeURL] = nil
            episodeSnapshots[episodeURL] = nil
        }

        let episodeActor = EpisodeActor(modelContainer: container)
        guard let snapshot = await episodeActor.transcriptionSnapshot(for: episodeURL) else {
            await finish(episodeURL: episodeURL, error: String(localized: "Missing local file."))
            return nil
        }
        episodeSnapshots[episodeURL] = snapshot

        let uiItem = await MainActor.run { () -> TranscriptionItem in
            let item = TranscriptionItem(episodeURL: episodeURL, sourceURL: snapshot.localFile)
            item.setState(.queued, progress: 0.0, status: String(localized: "Queued"))
            return item
        }

        store(item: uiItem, for: episodeURL)
        await episodeActor.attachTranscriptionItem(uiItem, to: episodeURL)

        if tasks[episodeURL] != nil {
            return uiItem
        }

        // User-requested transcriptions run at userInitiated so the Speech XPC lands on
        // performance cores and finishes quickly (and isn't subject to the background
        // 50%/180s CPU monitor). Automatic ones stay at background priority.
        let jobPriority: TaskPriority = origin == .manual ? .userInitiated : .background

        // Kick off orchestration in a Task, but never carry @Model instances out of EpisodeActor.
        let job = Task(priority: jobPriority) { [weak self] in
            guard let self else { return }

            let startedAt = Date()
            print("episode lang: \(snapshot.language ?? "nil")")

#if canImport(UIKit)
            // Background task is MainActor-only; keep its lifetime there.
            let bgTaskID: UIBackgroundTaskIdentifier = await MainActor.run { () -> UIBackgroundTaskIdentifier in
                guard origin == .manual else { return .invalid }
                return UIApplication.shared.beginBackgroundTask(
                    withName: "Transcription",
                    expirationHandler: {
                        Task {
                            await TranscriptionManager.shared.cancel(episodeURL: episodeURL)
                        }
                    }
                )
            }

            // Make sure we end it on MainActor at the end
            defer {
                Task { @MainActor in
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                    }
                }
            }
#endif

            // Only one transcription runs at a time; others wait here.
            let transcriptionQueue = self.transcriptionQueue
            AppDiagnostics.log("transcription_waiting_for_turn origin=\(origin == .manual ? "manual" : "automatic")")
            await transcriptionQueue.wait(for: episodeURL)
            AppDiagnostics.log("transcription_turn_started origin=\(origin == .manual ? "manual" : "automatic")")
            defer { Task { await transcriptionQueue.finish(episodeURL) } }

            do {
                try Task.checkCancellation()
                if origin == .automatic,
                   await MainActor.run(body: { Player.hasActivePlaybackInProcess }) {
                    throw CancellationError()
                }
                await MainActor.run {
                    uiItem.setState(.preparingModel, progress: 0.02, status: String(localized: "Preparing model…"))
                }

                let settingsActor = PodcastSettingsModelActor(modelContainer: container)
                let maxSnippetDurationSeconds = await settingsActor.getTranscriptionMaxSnippetDurationSeconds()

                // Build transcriber (pure value types: URL + language string).
                // Manual runs race to completion on performance cores; automatic runs
                // duty-cycle on efficiency cores to stay under the background CPU monitor.
                let transcriber = await AITranscripts(
                    url: snapshot.localFile,
                    language: snapshot.language,
                    maxSnippetDurationSeconds: maxSnippetDurationSeconds,
                    analyzerPriority: origin == .manual ? .userInitiated : .background,
                    throttle: origin == .manual ? .none : .backgroundFriendly,
                    diagnosticPurpose: origin == .manual ? "manual" : "automatic",
                    usesCheckpoint: true,
                    progressHandler: { progress, status in
                        await MainActor.run {
                            let nextState: TranscriptionItem.State
                            if status.localizedCaseInsensitiveContains("download") {
                                nextState = .downloadingModel(progress: progress)
                            } else if status.localizedCaseInsensitiveContains("saving")
                                || status.localizedCaseInsensitiveContains("finalizing") {
                                nextState = .saving
                            } else {
                                nextState = .analyzing
                            }
                            uiItem.setState(nextState, progress: progress, status: status)
                        }
                    }
                )

                let mediaURL = URL(fileURLWithPath: snapshot.localFile.path)
                let initialMediaValues = try? mediaURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let results = try await transcriber.transcribe()

                await MainActor.run {
                    uiItem.setState(.saving, progress: 0.95, status: String(localized: "Saving transcript…"))
                }

                guard let results, results.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw NSError(
                        domain: "TranscriptionManager",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "The transcription finished without transcript data.")]
                    )
                }
                try Task.checkCancellation()

                // Associate generated timing with the actual bytes used for recognition.
                // Older transcripts without this value remain readable but cannot be
                // assumed to match a later replacement download during clip export.
                let fingerprintTask = Task.detached(priority: .utility) {
                    try TranscriptMediaFingerprint.make(for: mediaURL)
                }
                let fingerprint = await withTaskCancellationHandler {
                    try? await fingerprintTask.value
                } onCancel: {
                    fingerprintTask.cancel()
                }
                try Task.checkCancellation()
                let finalMediaValues = try? URL(fileURLWithPath: mediaURL.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let sameMedia = initialMediaValues?.fileSize != nil
                    && initialMediaValues?.contentModificationDate != nil
                    && initialMediaValues?.fileSize == finalMediaValues?.fileSize
                    && initialMediaValues?.contentModificationDate == finalMediaValues?.contentModificationDate
                if initialMediaValues?.fileSize != nil, initialMediaValues?.contentModificationDate != nil,
                   finalMediaValues?.fileSize != nil, finalMediaValues?.contentModificationDate != nil,
                   !sameMedia {
                    throw NSError(domain: "TranscriptionManager", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: String(localized: "The downloaded audio changed during transcription.")])
                }

                // Persist the transcript first. Chapter generation is optional enrichment
                // and can involve several on-device language-model calls; keeping it out
                // of this critical path makes the transcript available as soon as it is
                // written instead of leaving the UI stuck at "Saving transcript…".
                await MainActor.run {
                    uiItem.setState(.saving, progress: 0.96, status: String(localized: "Writing transcript…"))
                }
                try Task.checkCancellation()
                let lines = results.compactMap { result -> TranscriptLineSnapshot? in
                    let start = CMTimeGetSeconds(result.range.start)
                    let end = CMTimeGetSeconds(result.range.end)
                    guard start.isFinite, end.isFinite, start >= 0, end > start,
                          !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return TranscriptLineSnapshot(
                        speaker: nil, text: result.text,
                        startTime: start,
                        endTime: end,
                        timedSpans: result.timedSpans,
                        generatedMediaFingerprint: sameMedia ? fingerprint : nil
                    )
                }
                // A single unusable result is dropped. It must not cost the whole transcript.
                guard !lines.isEmpty else {
                    throw NSError(domain: "TranscriptionManager", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: String(localized: "The transcription finished without transcript data.")])
                }
                try await episodeActor.setGeneratedTranscript(for: episodeURL, lines: lines)
                await episodeActor.clearLiveTranscriptDataAfterFullTranscript(for: episodeURL)
                let finishedAt = Date()
                await MainActor.run {
                    uiItem.setState(.saving, progress: 0.98, status: String(localized: "Saving transcription history…"))
                }
                try Task.checkCancellation()
                await episodeActor.saveTranscriptionRecord(
                    for: snapshot,
                    localeIdentifier: transcriber.language.identifier(.bcp47),
                    startedAt: startedAt,
                    finishedAt: finishedAt
                )

                await MainActor.run {
                    uiItem.setState(.finished, progress: 1.0, status: String(localized: "Finished"))
                }

                // The transcript is committed and the item reports finished, so this
                // delays nothing the user sees. It stays inside the job so the model
                // and the next analyzer never run at once, and so a cancelled
                // background pass stops it too.
                await episodeActor.finalizeTranscriptChapters(for: episodeURL)
                await self.cleanUp(episodeURL: episodeURL)
                // Outside the job's slot in the queue: finding ads may itself need
                // a recognition turn when the saved transcript doesn't match the file.
                if let container = await self.preparedModelContainer() {
                    await EpisodeAdDetection.shared.run(episodeURL: episodeURL, modelContainer: container)
                }
            } catch is CancellationError {
                await MainActor.run {
                    uiItem.setState(.cancelled, status: String(localized: "Cancelled"))
                }
                await self.cleanUp(episodeURL: episodeURL)
            } catch {
                await self.finish(episodeURL: episodeURL, error: error.localizedDescription)
            }
        }

        // Register the task in actor state
        tasks[episodeURL] = job
        taskOrigins[episodeURL] = origin
        AppDiagnostics.log("transcription_job_scheduled origin=\(origin == .manual ? "manual" : "automatic")")
        return uiItem
    }

    func cancel(episodeURL: URL) async {
        if tasks[episodeURL] != nil {
            await GeneratedChapterRetryQueue.shared.dismiss(episodeURL)
        }
        tasks[episodeURL]?.cancel()
        await transcriptionQueue.cancel(episodeURL)
        tasks[episodeURL] = nil
        taskOrigins[episodeURL] = nil
    }

    func clearTranscriptionState(for episodeURL: URL) async {
        tasks[episodeURL]?.cancel()
        await transcriptionQueue.cancel(episodeURL)
        tasks[episodeURL] = nil
        taskOrigins[episodeURL] = nil
        items[episodeURL] = nil
        episodeSnapshots[episodeURL] = nil
    }

    func queueEntries() async -> [TranscriptionQueueEntry] {
        let snapshot = await transcriptionQueue.snapshot()
        var entries: [TranscriptionQueueEntry] = []

        if let active = snapshot.active,
           let episode = episodeSnapshots[active],
           tasks[active] != nil {
            var hasFinishedTranscript = false
            if let item = items[active] {
                hasFinishedTranscript = await MainActor.run { item.state == .finished }
            }
            entries.append(
                TranscriptionQueueEntry(
                    episodeURL: active,
                    episodeTitle: episode.episodeTitle,
                    podcastTitle: episode.podcastTitle,
                    state: hasFinishedTranscript ? .generatingChapters : .active
                )
            )
        }

        for (index, episodeURL) in snapshot.queued.enumerated() {
            guard let episode = episodeSnapshots[episodeURL], tasks[episodeURL] != nil else { continue }
            entries.append(
                TranscriptionQueueEntry(
                    episodeURL: episodeURL,
                    episodeTitle: episode.episodeTitle,
                    podcastTitle: episode.podcastTitle,
                    state: .queued(position: index + 1)
                )
            )
        }
        return entries
    }

    func moveToFrontOfQueue(episodeURL: URL) async {
        await transcriptionQueue.promote(episodeURL)
    }

    func cancelAutomaticTranscriptionsForBackground() async {
        await cancelAutomaticTranscriptions(
            status: String(localized: "Deferred until app is active"),
            includingChapterGeneration: true
        )
    }

    func cancelAutomaticTranscriptionsForPlayback() async {
        await cancelAutomaticTranscriptions(status: String(localized: "Deferred during playback"))
    }

    func cancelAutomaticTranscriptionsForCloudKitExport() async {
        await cancelAutomaticTranscriptions(status: String(localized: "Deferred while cloud sync catches up"))
    }

    private func cancelAutomaticTranscriptions(
        status: String,
        includingChapterGeneration: Bool = false
    ) async {
        let automaticEpisodeURLs = taskOrigins.compactMap { (episodeURL, origin) in
            origin == .automatic ? episodeURL : nil
        }

        guard automaticEpisodeURLs.isEmpty == false else { return }

        for episodeURL in automaticEpisodeURLs {
            let item = items[episodeURL]
            let isAnalyzing: Bool
            if let item {
                isAnalyzing = await MainActor.run { item.isTranscribing }
            } else {
                isAnalyzing = false
            }
            // A finished transcript only has the model pass left. That runs out of
            // process and its result would otherwise be lost for good, because the
            // episode no longer counts as a candidate.
            guard isAnalyzing || includingChapterGeneration else { continue }

            tasks[episodeURL]?.cancel()
            await transcriptionQueue.cancel(episodeURL)
            if let item, isAnalyzing {
                await MainActor.run {
                    item.setState(.cancelled, status: status)
                }
            }
            tasks[episodeURL] = nil
            taskOrigins[episodeURL] = nil
            guard isAnalyzing else { continue }
            // Forget the item so a later sweep can pick the episode up again. The
            // item used to stay here and excluded it until the next launch.
            items[episodeURL] = nil
            episodeSnapshots[episodeURL] = nil
            automaticRetryBlockedUntil[episodeURL] = Date().addingTimeInterval(automaticDeferralCooldown)
        }
    }

    /// Runs chapter passes that stopped earlier, one at a time and only while no
    /// analyzer is working. Holding the turn keeps a new analyzer from overlapping.
    @discardableResult
    func retryPendingChapterGeneration(limit: Int = 2) async -> Int {
        guard tasks.isEmpty,
              Self.systemDefersAutomaticAnalysis == false,
              await MainActor.run(body: { Player.hasActivePlaybackInProcess }) == false,
              let container = await preparedModelContainer(),
              await PodcastSettingsModelActor(modelContainer: container)
                .getAutomaticChapterGenerationEnabled() else { return 0 }

        let retryQueue = GeneratedChapterRetryQueue.shared
        let episodeActor = EpisodeActor(modelContainer: container)
        var attempted = Set<URL>()
        while attempted.count < limit,
              Task.isCancelled == false,
              tasks.isEmpty,
              let episodeURL = await retryQueue.nextDue(excluding: attempted) {
            attempted.insert(episodeURL)
            await transcriptionQueue.wait(for: episodeURL)
            await retryQueue.clearDismissal(episodeURL)
            await episodeActor.retryGeneratedChapters(for: episodeURL)
            await transcriptionQueue.finish(episodeURL)
        }
        return attempted.count
    }

    /// Starts the next automatic transcription picked from the user's playlists.
    ///
    /// - Parameters:
    ///   - allowOnDeviceFallback: When `false`, only feed-provided transcripts
    ///     are imported and the analyzer is never started.
    ///   - respectSweepCooldown: Foreground sweeps fire on app activation and on
    ///     every power-state change, so they throttle each other. A background
    ///     pass is a rare, deliberate opportunity and passes `false`.
    ///   - deadline: Stops the search for a startable episode. Skipping a
    ///     candidate can mean a failed transcript download, so a long candidate
    ///     list must not be allowed to outlive the caller's window.
    /// - Returns: The episode that was handled, or `nil` when nothing was left
    ///   to do.
    func processNextAutomaticTranscriptionFromPlaylists(
        allowOnDeviceFallback: Bool = true,
        respectSweepCooldown: Bool = true,
        deadline: Date? = nil
    ) async -> URL? {
        let runtimeState = await MainActor.run {
            (
                playbackActive: Player.hasActivePlaybackInProcess,
                exportActive: ModelContainerManager.shared.isCloudKitExportInProgress
            )
        }
        guard let scanPermit = StoreMaintenanceResourceBudget.shared.acquire(
            operation: "automatic_transcription_candidate_scan",
            playbackActive: runtimeState.playbackActive,
            cloudKitExportActive: runtimeState.exportActive
        ) else {
            return nil
        }
        defer { scanPermit.release() }
        guard let container = await preparedModelContainer() else {
            return nil
        }
        guard tasks.isEmpty else { return nil }
        let now = Date()
        if respectSweepCooldown,
           let lastAutomaticSweepAt,
           now.timeIntervalSince(lastAutomaticSweepAt) < automaticSweepCooldown {
            return nil
        }
        lastAutomaticSweepAt = now

        let settingsActor = PodcastSettingsModelActor(modelContainer: container)
        guard await settingsActor.getTranscriptionsEnabled() else {
            return nil
        }

        // Importing a published transcript is a small download and stays allowed
        // even when the user switched the on-device analyzer off or is off power.
        var allowsAnalyzer = allowOnDeviceFallback
        if allowsAnalyzer {
            allowsAnalyzer = await settingsActor.getAutomaticOnDeviceTranscriptionsEnabled()
        }
        if allowsAnalyzer, await settingsActor.getAutomaticOnDeviceTranscriptionsRequiresCharging() {
            allowsAnalyzer = await isDeviceConnectedToPower()
        }
        if Self.systemDefersAutomaticAnalysis {
            allowsAnalyzer = false
        }

        if respectSweepCooldown,
           let lastEmptySweep,
           lastEmptySweep.allowsAnalyzer == allowsAnalyzer,
           now.timeIntervalSince(lastEmptySweep.at) < automaticEmptySweepCooldown {
            return nil
        }

        automaticRetryBlockedUntil = automaticRetryBlockedUntil.filter { $0.value > now }

        let provider = AutomaticTranscriptionCandidateProvider(modelContainer: container)
        let candidates = await provider.candidates(
            limit: automaticScanLimit,
            allowOnDeviceFallback: allowsAnalyzer,
            excluding: Set(items.keys).union(automaticRetryBlockedUntil.keys)
        )
        guard Task.isCancelled == false else { return nil }
        guard scanPermit.yieldReason(
            playbackActive: await MainActor.run(body: { Player.hasActivePlaybackInProcess }),
            cloudKitExportActive: await MainActor.run(body: {
                ModelContainerManager.shared.isCloudKitExportInProgress
            })
        ) == nil else { return nil }
        lastEmptySweep = candidates.isEmpty ? (now, allowsAnalyzer) : nil
        guard candidates.isEmpty == false else { return nil }

        let episodeActor = EpisodeActor(modelContainer: container)

        for candidate in candidates {
            if Task.isCancelled { return nil }
            if let deadline, Date() >= deadline { return nil }
            if await MainActor.run(body: {
                Player.hasActivePlaybackInProcess
                    || ModelContainerManager.shared.isCloudKitExportInProgress
            }) { return nil }
            let episodeURL = candidate.episodeURL

            try? await episodeActor.transcribe(
                episodeURL,
                allowOnDeviceFallback: candidate.source == .onDevice,
                origin: .automatic
            )

            if tasks[episodeURL] != nil {
                return episodeURL
            }

            // No analyzer job means the episode either got its transcript from
            // the feed just now, or the attempt produced nothing. Re-read it in a
            // fresh context: a stale one would still report the pre-import state.
            let verifier = AutomaticTranscriptionCandidateProvider(modelContainer: container)
            let remainingSource = await verifier.transcriptionSource(
                for: episodeURL,
                allowOnDeviceFallback: allowsAnalyzer
            )
            if remainingSource == nil {
                return episodeURL
            }

            // Still waiting. Park it so the next sweep spends its window on the
            // following episode instead of retrying this one immediately.
            automaticRetryBlockedUntil[episodeURL] = now.addingTimeInterval(automaticRetryCooldown)
        }

        return nil
    }

    /// Works through the playlists until the budget is spent, the episode limit
    /// is reached, or nothing is left to transcribe.
    ///
    /// The budget is only checked before starting another episode: a running
    /// analyzer is left alone so its transcript still gets written, and the
    /// background task's expiration handler cancels it if iOS reclaims the time.
    ///
    /// - Returns: How many episodes were handled.
    @discardableResult
    func runAutomaticTranscriptionsFromPlaylists(
        allowOnDeviceFallback: Bool = true,
        episodeLimit: Int = 1,
        budget: TimeInterval? = nil
    ) async -> Int {
        guard episodeLimit > 0 else { return 0 }
        let deadline = budget.map { Date(timeIntervalSinceNow: $0) }
        var processedCount = 0

        while processedCount < episodeLimit {
            if Task.isCancelled { break }
            if let deadline, Date() >= deadline { break }
            // An analyzer is optional work. Playback can start after a
            // background sweep begins, so check between episodes as well as
            // at the BGProcessing entry point.
            if await MainActor.run(body: {
                Player.hasActivePlaybackInProcess
                    || ModelContainerManager.shared.isCloudKitExportInProgress
            }) { break }
            // Back-to-back analyzer runs heat the device up. Stop handing out
            // more work once the system says it is under pressure; the next
            // background pass picks up where this one stopped.
            if processedCount > 0, SystemPressureGate.shared.isUnderPressure { break }

            guard let episodeURL = await processNextAutomaticTranscriptionFromPlaylists(
                allowOnDeviceFallback: allowOnDeviceFallback,
                respectSweepCooldown: false,
                deadline: deadline
            ) else { break }

            processedCount += 1

            // Wait for the analyzer to finish before picking the next episode:
            // two of them at once double e-core pressure and memory.
            // The job is an unstructured task, so cancelling this pass does not
            // reach it. Without the handler it kept running past a background
            // task's expiration, which is when iOS's CPU limits apply.
            if let runningTask = tasks[episodeURL] {
                await withTaskCancellationHandler {
                    await runningTask.value
                } onCancel: {
                    Task { await self.cancelAutomaticTranscriptionsForBackground() }
                }
            }
        }

        if allowOnDeviceFallback,
           Task.isCancelled == false,
           deadline.map({ Date() < $0 }) ?? true {
            await retryPendingChapterGeneration()
        }

        return processedCount
    }

    /// Low Power Mode and thermal pressure are the system asking for less work.
    /// Automatic analysis waits for them to clear; a request from the user does not.
    private static var systemDefersAutomaticAnalysis: Bool {
        let thermalState = ProcessInfo.processInfo.thermalState
        return ProcessInfo.processInfo.isLowPowerModeEnabled
            || thermalState == .serious
            || thermalState == .critical
    }

    private func finish(episodeURL: URL, error: String) async {
        if let item = items[episodeURL] {
            await MainActor.run {
                item.setState(.failed(error: error), status: "Failed: \(error)")
            }
        }
        await cleanUp(episodeURL: episodeURL)
    }

    private func cleanUp(episodeURL: URL) async {
        tasks[episodeURL]?.cancel()
        tasks[episodeURL] = nil
        taskOrigins[episodeURL] = nil
        // keep item around for UI to show finished/failed state
    }

    // MARK: - Actor-isolated helpers

    private func store(item: TranscriptionItem, for episodeURL: URL) {
        items[episodeURL] = item
    }

    private func isDeviceConnectedToPower() async -> Bool {
#if canImport(UIKit)
        await MainActor.run {
            let device = UIDevice.current
            let wasBatteryMonitoringEnabled = device.isBatteryMonitoringEnabled
            if wasBatteryMonitoringEnabled == false {
                device.isBatteryMonitoringEnabled = true
            }

            let isConnectedToPower: Bool
            switch device.batteryState {
            case .charging, .full:
                isConnectedToPower = true
            case .unknown, .unplugged:
                isConnectedToPower = false
            @unknown default:
                isConnectedToPower = false
            }

            if wasBatteryMonitoringEnabled == false {
                device.isBatteryMonitoringEnabled = false
            }

            return isConnectedToPower
        }
#else
        true
#endif
    }
}
