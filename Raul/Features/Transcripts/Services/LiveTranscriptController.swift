import AVFoundation
import Foundation
import Observation
import SwiftData
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@ModelActor
actor LiveTranscriptStoreActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "LiveTranscriptStoreActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func load(episodeURL: URL) throws -> LiveTranscriptState? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.url == episodeURL })
        descriptor.fetchLimit = 1
        guard let data = try modelContext.fetch(descriptor).first?.liveTranscriptData else { return nil }
        return try JSONDecoder().decode(LiveTranscriptState.self, from: data)
    }

    /// Saved partial captions plus not-yet-saved windows as start-sorted values.
    /// Fetch, decode and merge run on this actor, never in a SwiftUI body (#520).
    func partialSources(episodeURL: URL, pending: [LiveTranscriptState.Cue]) -> [TranscriptSegmentSource] {
        let saved = (try? load(episodeURL: episodeURL))?.cues ?? []
        guard !saved.isEmpty || !pending.isEmpty else { return [] }
        var byID: [UUID: LiveTranscriptState.Cue] = [:]
        for cue in saved { byID[cue.id] = cue }
        for cue in pending { byID[cue.id] = cue }
        return byID.values.sorted { $0.start < $1.start }.map(LiveTranscriptController.source(for:))
    }

    enum SessionStart: String, Sendable {
        case fresh, resumed
        /// Saved captions belonged to a different download (redownload, DAI).
        case retiredStale = "retired_stale"
        /// Saved captions could not be decoded.
        case retiredCorrupt = "retired_corrupt"
    }

    /// Loads the saved partial captions for this exact media, or atomically
    /// replaces obsolete/corrupt ones with an empty state for `fingerprint`.
    /// The replacement carries the new fingerprint, so a queued save from the
    /// old media is rejected as stale instead of overwriting it.
    func beginSession(episodeURL: URL, fingerprint: String) throws -> (state: LiveTranscriptState, outcome: SessionStart) {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.url == episodeURL })
        descriptor.fetchLimit = 1
        let fresh = LiveTranscriptState(mediaFingerprint: fingerprint)
        guard let episode = try modelContext.fetch(descriptor).first,
              let data = episode.liveTranscriptData else { return (fresh, .fresh) }
        let outcome: SessionStart
        if let saved = try? JSONDecoder().decode(LiveTranscriptState.self, from: data) {
            if saved.mediaFingerprint == fingerprint { return (saved, .resumed) }
            outcome = .retiredStale
        } else {
            outcome = .retiredCorrupt
        }
        episode.liveTranscriptData = try JSONEncoder().encode(fresh)
        try modelContext.save()
        episode.refresh.toggle()
        return (fresh, outcome)
    }

    enum AppendOutcome: Sendable, Equatable {
        case saved
        /// The episode was deleted or its media changed. Retrying can never
        /// succeed, so callers must retire the windows instead of requeueing.
        case stale
    }

    func append(episodeURL: URL, fingerprint: String, windows: [LiveTranscriptState.FinalWindow]) throws -> AppendOutcome {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.url == episodeURL })
        descriptor.fetchLimit = 1
        guard let episode = try modelContext.fetch(descriptor).first else { return .stale }
        var state: LiveTranscriptState
        if let data = episode.liveTranscriptData {
            state = try JSONDecoder().decode(LiveTranscriptState.self, from: data)
            guard state.mediaFingerprint == fingerprint else { return .stale }
        } else {
            state = LiveTranscriptState(mediaFingerprint: fingerprint)
        }
        for window in windows { state.append(cues: window.cues, coverage: window.coverage) }
        episode.liveTranscriptData = try JSONEncoder().encode(state)
        try modelContext.save()
        episode.refresh.toggle()
        return .saved
    }
}

/// A bounded local-file transcription session, started by the user from the
/// full Transcript view or automatically when the inline overlay is shown for
/// a playing, untranscribed episode (#494). The player keeps running;
/// recognition and disk writes happen outside the audio callback.
@MainActor
@Observable
final class LiveTranscriptController {
    static let shared = LiveTranscriptController()

    enum Phase: Equatable { case idle, preparing, catchingUp, following, unavailable }
    enum UnavailableReason: Equatable {
        case notDownloaded
        case notCurrentEpisode
        case unsupportedMedia
        case playbackMediaMismatch
        case fullTranscriptionInProgress
        case unsupportedLocale
        case speechModelUnavailable
        case invalidAudioFormat
        case mediaChanged
        case analysisFailed

        var message: LocalizedStringResource {
            switch self {
            case .notDownloaded:
                "Download this episode to transcribe as you listen."
            case .notCurrentEpisode:
                "Play this episode to transcribe as you listen."
            case .unsupportedMedia:
                "Live transcription is available for downloaded audio episodes."
            case .playbackMediaMismatch:
                "Playback is still using the streamed version. Restart from the downloaded copy to transcribe live."
            case .fullTranscriptionInProgress:
                "Full transcription is already in progress for this episode."
            case .unsupportedLocale:
                "Live transcription is not available for this episode language on this device."
            case .speechModelUnavailable:
                "The speech model is unavailable. Check the language model download and try again."
            case .invalidAudioFormat:
                "This downloaded media format cannot be transcribed."
            case .mediaChanged:
                "The downloaded media changed during transcription. Try again."
            case .analysisFailed:
                "Live transcription could not analyze this media. Try again."
            }
        }

        /// Privacy-safe diagnostics category.
        var category: String {
            switch self {
            case .notDownloaded: "not_downloaded"
            case .notCurrentEpisode: "not_current_episode"
            case .unsupportedMedia: "unsupported_media"
            case .playbackMediaMismatch: "playback_media_mismatch"
            case .fullTranscriptionInProgress: "full_transcription_running"
            case .unsupportedLocale: "unsupported_locale"
            case .speechModelUnavailable: "speech_model_unavailable"
            case .invalidAudioFormat: "invalid_audio_format"
            case .mediaChanged: "media_changed"
            case .analysisFailed: "analysis_failed"
            }
        }
    }
    private(set) var phase: Phase = .idle
    private(set) var unavailableReason: UnavailableReason?
    private(set) var episodeURL: URL?
    private(set) var cues: [LiveTranscriptState.Cue] = []
    private(set) var tentativeCues: [LiveTranscriptState.Cue] = []
    private(set) var coverage: [LiveTranscriptState.Coverage] = []
    private(set) var pendingSaveEpisodeURL: URL?

    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var drainingWorker: Task<Void, Never>?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var observedPlayer: AVPlayer?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lastTime: TimeInterval?
    @ObservationIgnored private var mediaURL: URL?
    @ObservationIgnored private var language: String?
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var fingerprint: String?
    @ObservationIgnored private var fingerprintSignature: FileSignature?
    @ObservationIgnored private var store: LiveTranscriptStoreActor?
    @ObservationIgnored private var storeContainerID: ObjectIdentifier?
    @ObservationIgnored private var cachedLines: [UUID: (LiveTranscriptState.Cue, TranscriptLineAndTime)] = [:]
    @ObservationIgnored private var cachedStateData: Data?
    @ObservationIgnored private var cachedState: LiveTranscriptState?
    private struct PendingSave {
        let id = UUID()
        let store: LiveTranscriptStoreActor
        let episodeURL: URL
        let fingerprint: String
        var windows: [LiveTranscriptState.FinalWindow]
    }
    private struct FileSignature: Equatable {
        let size: Int
        let modified: Date
    }
    @ObservationIgnored private var pendingSaves: [PendingSave] = []
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// True while the running session was started by the overlay rather than
    /// the user; automatic sessions yield to Low Power Mode and heat.
    @ObservationIgnored private var startedAutomatically = false
    /// Deduplicates overlapping automatic start requests.
    @ObservationIgnored private var automaticStartInFlight = false
    /// The episode whose live transcription the user stopped. The overlay does
    /// not restart it; a manual start from the full Transcript view does.
    @ObservationIgnored private var userStoppedEpisodeURL: URL?
    /// Coalesces skip-button bursts into one recognition restart.
    @ObservationIgnored private var seekRestartTask: Task<Void, Never>?

    private init() {
#if canImport(UIKit)
        let notification = UIApplication.willEnterForegroundNotification
#elseif canImport(AppKit)
        let notification = NSApplication.didBecomeActiveNotification
#else
        return
#endif
        foregroundObserver = NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.retryPendingSaves() }
        }
    }

    func isActive(for episode: Episode) -> Bool {
        isActive(episodeURL: episode.url)
    }

    func isActive(episodeURL url: URL?) -> Bool {
        url != nil && url == episodeURL && phase != .idle && phase != .unavailable
    }

    /// Value cues for painting the inline overlay while recognition runs for
    /// `episodeURL`; nil when it does not. No SwiftData models are created, and
    /// finalized cues (kept start-sorted by `LiveTranscriptState.append`) are
    /// merged with the few tentative cues in linear time instead of re-sorting.
    func liveCaptionSources(episodeURL url: URL) -> [TranscriptSegmentSource]? {
        guard isActive(episodeURL: url) else { return nil }
        return Self.mergedSources(final: cues, tentative: tentativeCues)
    }

    /// Finalized windows still waiting to be written for `episodeURL`.
    func pendingCues(episodeURL url: URL) -> [LiveTranscriptState.Cue] {
        pendingSaves.filter { $0.episodeURL == url }.flatMap(\.windows).flatMap(\.cues)
    }

    nonisolated static func source(for cue: LiveTranscriptState.Cue) -> TranscriptSegmentSource {
        TranscriptSegmentSource(
            id: cue.id,
            text: cue.text,
            startTime: cue.start,
            endTime: cue.end,
            sourceRawValue: CachedTranscriptSource.localAI.rawValue,
            timedSpans: cue.spans
        )
    }

    /// Merges start-sorted finalized cues with tentative cues. Ties keep the
    /// finalized cue first, matching a stable sort of `final + tentative`.
    nonisolated static func mergedSources(
        final: [LiveTranscriptState.Cue],
        tentative: [LiveTranscriptState.Cue]
    ) -> [TranscriptSegmentSource] {
        let pending = tentative.count > 1 ? tentative.sorted { $0.start < $1.start } : tentative
        var result: [TranscriptSegmentSource] = []
        result.reserveCapacity(final.count + pending.count)
        var next = 0
        for cue in final {
            while next < pending.count && pending[next].start < cue.start {
                result.append(source(for: pending[next]))
                next += 1
            }
            result.append(source(for: cue))
        }
        while next < pending.count {
            result.append(source(for: pending[next]))
            next += 1
        }
        return result
    }

    func displayLines(for episode: Episode) -> [TranscriptLineAndTime] {
        if let full = episode.transcriptLines, !full.isEmpty { return full }
        return displayLiveLines(for: episode)
    }

    private func displayLiveLines(for episode: Episode) -> [TranscriptLineAndTime] {
        displayLiveCues(for: episode).map { cue in
            if let cached = cachedLines[cue.id], cached.0 == cue { return cached.1 }
            let line = TranscriptLineAndTime(id: cue.id, text: cue.text, startTime: cue.start, endTime: cue.end,
                                             source: .localAI, timedSpans: cue.spans,
                                             generatedMediaFingerprint: cachedState?.mediaFingerprint ?? fingerprint)
            cachedLines[cue.id] = (cue, line)
            return line
        }
    }

    private func displayLiveCues(for episode: Episode) -> [LiveTranscriptState.Cue] {
        let saved: LiveTranscriptState?
        if isActive(for: episode) {
            saved = nil
        } else if episode.liveTranscriptData == cachedStateData {
            saved = cachedState
        } else {
            cachedStateData = episode.liveTranscriptData
            cachedState = episode.liveTranscriptData.flatMap { try? JSONDecoder().decode(LiveTranscriptState.self, from: $0) }
            saved = cachedState
        }
        let visible: [LiveTranscriptState.Cue]
        if isActive(for: episode) {
            visible = (cues + tentativeCues).sorted { $0.start < $1.start }
        } else {
            let pending = pendingSaves.filter { $0.episodeURL == episode.url }
                .flatMap(\.windows).flatMap(\.cues)
            var byID: [UUID: LiveTranscriptState.Cue] = [:]
            for cue in saved?.cues ?? [] { byID[cue.id] = cue }
            for cue in pending { byID[cue.id] = cue }
            visible = byID.values.sorted { $0.start < $1.start }
        }
        if cachedLines.count > visible.count * 2 + 100 {
            let activeIDs = Set(visible.map(\.id))
            cachedLines = cachedLines.filter { activeIDs.contains($0.key) }
        }
        return visible
    }

    /// Why an automatic start was skipped; logged as a privacy-safe category.
    enum AutomaticStartSkip: String, Equatable {
        case notCurrentEpisode, notPlaying, notInteractive, lowPower, thermal
        case alreadyActive, inFlight, stoppedByUser, notDownloaded
        case fullTranscriptionRunning, hasTranscript, unsupportedLocale
    }

    /// Conditions that keep optional, automatic Speech work from running.
    nonisolated static func automaticWorkBlocker(
        lowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) -> AutomaticStartSkip? {
        switch OptionalSpeechWorkPolicy.blocker(lowPower: lowPower, thermal: thermal) {
        case .lowPower: .lowPower
        case .thermal: .thermal
        case nil: nil
        }
    }

    private var appIsInteractive: Bool {
#if canImport(UIKit) && !os(watchOS)
        UIApplication.shared.applicationState == .active
#elseif canImport(AppKit)
        NSApplication.shared.isActive
#else
        true
#endif
    }

    /// Starts live transcription because the listener showed the inline
    /// transcript overlay for the episode that is playing (#494). Unlike
    /// ``start(episode:container:)`` it never downloads, never starts playback,
    /// never competes with a full transcription and yields to Low Power Mode,
    /// heat and an explicit stop. Cheap checks run first; the caller has already
    /// painted the overlay.
    @discardableResult
    func startAutomaticallyIfAppropriate(episode: Episode, container: ModelContainer) async -> AutomaticStartSkip? {
        let skip = await automaticStartSkip(episode: episode, container: container)
        if let skip {
            AppDiagnostics.log("live_transcript_auto_start skipped=\(skip.rawValue)")
            return skip
        }
        automaticStartInFlight = true
        defer { automaticStartInFlight = false }
        await start(episode: episode, container: container, automatic: true)
        AppDiagnostics.log("live_transcript_auto_start started phase=\(phase)")
        return nil
    }

    private func automaticStartSkip(episode: Episode, container: ModelContainer) async -> AutomaticStartSkip? {
        guard let episodeURL = episode.url, Player.shared.currentEpisodeURL == episodeURL else { return .notCurrentEpisode }
        guard Player.shared.isPlaying else { return .notPlaying }
        guard appIsInteractive else { return .notInteractive }
        if let blocker = Self.automaticWorkBlocker() { return blocker }
        guard !isActive(episodeURL: episodeURL) else { return .alreadyActive }
        guard !automaticStartInFlight else { return .inFlight }
        guard userStoppedEpisodeURL != episodeURL else { return .stoppedByUser }
        guard let media = episode.localFile, FileManager.default.fileExists(atPath: media.path) else { return .notDownloaded }
        guard !EpisodeAIGenerationCoordinator.shared.isRunning(for: episodeURL) else { return .fullTranscriptionRunning }
        let language = episode.podcast?.language
        automaticStartInFlight = true
        defer { automaticStartInFlight = false }
        if await EpisodeActor(modelContainer: container).hasTranscript(for: episodeURL) { return .hasTranscript }
        guard await AITranscripts.supportedSpeechLocale(for: language) != nil else { return .unsupportedLocale }
        // The listener may have paused, switched episodes or hidden the app
        // while the checks above ran.
        guard Player.shared.currentEpisodeURL == episodeURL, Player.shared.isPlaying, appIsInteractive else {
            return .notPlaying
        }
        guard !isActive(episodeURL: episodeURL) else { return .alreadyActive }
        return nil
    }

    /// Stop requested by the listener: the overlay will not restart it.
    func stopByUser() {
        userStoppedEpisodeURL = episodeURL
        stop()
    }

    func start(episode: Episode, container: ModelContainer) async {
        await start(episode: episode, container: container, automatic: false)
    }

    private func start(episode: Episode, container: ModelContainer, automatic: Bool) async {
        if !automatic, userStoppedEpisodeURL == episode.url { userStoppedEpisodeURL = nil }
        retryPendingSaves()
        // One generation per start: a newer start or a stop that lands while
        // this one awaits the player wins, and this one returns quietly.
        stop()
        let token = generation
        guard let episodeURL = episode.url else {
            fail(.notDownloaded)
            return
        }
        self.episodeURL = episodeURL
        guard let media = episode.localFile,
              FileManager.default.fileExists(atPath: media.path) else {
            fail(.notDownloaded)
            return
        }
        guard Player.shared.currentEpisodeURL == episodeURL else {
            fail(.notCurrentEpisode)
            return
        }
        // Player eligibility excludes video and alternate media; say so
        // instead of blaming a streamed copy.
        guard !episode.isVideo, !Player.shared.currentPlaybackIsVideo else {
            fail(.unsupportedMedia)
            return
        }
        if EpisodeAIGenerationCoordinator.shared.isRunning(for: episodeURL) {
            fail(.fullTranscriptionInProgress)
            return
        }
        phase = .preparing
        // A download can finish while the player is still using its streamed
        // item. Reuse the player's state-preserving replacement path so timed
        // captions always match the media the listener hears.
        await Player.shared.switchCurrentEpisodeToDownloadedCopyIfNeeded()
        guard generation == token else { return }
        guard Player.shared.isPlayingLocalTranscriptMedia(episodeURL: episodeURL, localMediaURL: media) else {
            fail(Player.shared.currentEpisodeURL == episodeURL ? .playbackMediaMismatch : .notCurrentEpisode)
            return
        }
        self.mediaURL = media
        self.language = episode.podcast?.language
        self.container = container
        if store == nil || storeContainerID != ObjectIdentifier(container) {
            store = LiveTranscriptStoreActor(modelContainer: container)
            storeContainerID = ObjectIdentifier(container)
        }
        let player = Player.shared.videoPlayer
        observedPlayer = player
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in self?.playbackChanged(time.seconds) }
        }
        startedAutomatically = automatic
        if !automatic, !Player.shared.isPlaying { Player.shared.play() }
        restart()
    }

    /// Reports a start that could not begin; no worker is running yet.
    private func fail(_ reason: UnavailableReason) {
        AppDiagnostics.log("live_transcript_unavailable stage=start reason=\(reason.category)")
        unavailableReason = reason
        phase = .unavailable
    }

    func stop() {
        generation = UUID()
        seekRestartTask?.cancel()
        seekRestartTask = nil
        startedAutomatically = false
        drainingWorker = worker ?? drainingWorker
        worker?.cancel()
        worker = nil
        if let observer, let observedPlayer { observedPlayer.removeTimeObserver(observer) }
        observer = nil
        observedPlayer = nil
        episodeURL = nil
        unavailableReason = nil
        mediaURL = nil
        container = nil
        fingerprint = nil
        fingerprintSignature = nil
        lastTime = nil
        cues = []
        tentativeCues = []
        coverage = []
        cachedLines.removeAll()
        cachedStateData = nil
        cachedState = nil
        phase = .idle
    }

    func stopAndWait() async {
        let previous = worker ?? drainingWorker
        stop()
        await previous?.value
        drainingWorker = nil
    }

    func discardPendingSaves(for episodeURL: URL?) async {
        let runningRetry = retryTask
        runningRetry?.cancel()
        await runningRetry?.value
        if let episodeURL { pendingSaves.removeAll { $0.episodeURL == episodeURL } }
        else { pendingSaves.removeAll() }
        pendingSaveEpisodeURL = pendingSaves.first?.episodeURL
        retryPendingSaves()
    }

    private func playbackChanged(_ time: TimeInterval) {
        guard phase != .idle, phase != .unavailable, let episodeURL, let mediaURL else { return }
        guard Player.shared.currentEpisodeURL == episodeURL else {
            // The listener moved on; this session simply ends.
            stop()
            return
        }
        guard Player.shared.isPlayingLocalTranscriptMedia(episodeURL: episodeURL, localMediaURL: mediaURL),
              observedPlayer === Player.shared.videoPlayer else {
            markUnavailable(token: generation, reason: .playbackMediaMismatch)
            return
        }
        guard time.isFinite else { return }
        if let lastTime, abs(time - lastTime) > 4 {
            scheduleSeekRestart()
        }
        lastTime = time
    }

    /// A seek or skip burst restarts recognition once the playhead settles;
    /// each further jump within the window pushes the restart back. The run
    /// loop skips windows already covered, so returning into analyzed audio
    /// costs no new Speech work.
    private func scheduleSeekRestart() {
        seekRestartTask?.cancel()
        let token = generation
        seekRestartTask = Task { [weak self] in
            try? await Task.sleep(for: OptionalSpeechWorkPolicy.seekSettleDelay)
            guard !Task.isCancelled, let self, self.generation == token,
                  self.phase != .idle, self.phase != .unavailable else { return }
            self.seekRestartTask = nil
            self.restart()
        }
    }

    private func restart() {
        let previous = worker ?? drainingWorker
        previous?.cancel()
        drainingWorker = nil
        tentativeCues = []
        let token = UUID()
        generation = token
        worker = Task {
            await previous?.value
            guard !Task.isCancelled, generation == token else { return }
            await run(token: token)
        }
    }

    /// Seconds of audio to analyze ahead of the playhead.
    nonisolated static func lookahead(playbackRate: Float) -> TimeInterval {
        let rate = playbackRate.isFinite ? Double(playbackRate) : 1
        return 14 * min(3, max(1, rate))
    }

    /// Ends the session owned by `token`: invalidates its generation so a
    /// worker suspended in Speech can no longer publish captions or phases,
    /// cancels it, and keeps already finalized windows (the worker saves them
    /// on its way out).
    private func markUnavailable(token: UUID, reason: UnavailableReason = .analysisFailed) {
        guard generation == token else { return }
        generation = UUID()
        seekRestartTask?.cancel()
        seekRestartTask = nil
        drainingWorker = worker ?? drainingWorker
        worker?.cancel()
        worker = nil
        if let observer, let observedPlayer { observedPlayer.removeTimeObserver(observer) }
        observer = nil
        observedPlayer = nil
        tentativeCues = []
        AppDiagnostics.log("live_transcript_unavailable stage=session reason=\(reason.category)")
        unavailableReason = reason
        phase = .unavailable
    }

    /// Phase updates from a worker that may have been superseded while it
    /// awaited Speech or the store.
    private func setPhase(_ newPhase: Phase, token: UUID) {
        guard generation == token, phase != newPhase else { return }
        phase = newPhase
    }

    func retryPendingSaves() {
        guard retryTask == nil, !pendingSaves.isEmpty else { return }
        retryTask = Task { @MainActor in
            defer { retryTask = nil }
            for delay in [0, 5, 15] {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled else { break }
                guard let first = pendingSaves.first else { break }
                do {
                    let outcome = try await first.store.append(episodeURL: first.episodeURL, fingerprint: first.fingerprint, windows: first.windows)
                    // `.stale` is terminal (deleted episode / changed media):
                    // retire it so it cannot block entries behind it (#539).
                    // Entries may have been merged or discarded while awaiting.
                    if let index = pendingSaves.firstIndex(where: { $0.id == first.id }) {
                        pendingSaves.remove(at: index)
                    }
                    if outcome == .stale {
                        AppDiagnostics.log("live_transcript_retry_retired reason=stale pending=\(pendingSaves.count)")
                    }
                    pendingSaveEpisodeURL = pendingSaves.first?.episodeURL
                    if !pendingSaves.isEmpty { continue }
                    break
                } catch {
                    AppDiagnostics.log("live_transcript_retry_failed phase=retry pending=\(pendingSaves.count)")
                    // Retryable I/O failure: let other episodes go first
                    // instead of head-of-line blocking behind this one.
                    if pendingSaves.count > 1, let index = pendingSaves.firstIndex(where: { $0.id == first.id }) {
                        pendingSaves.append(pendingSaves.remove(at: index))
                        pendingSaveEpisodeURL = pendingSaves.first?.episodeURL
                    }
                }
            }
        }
    }

    private func enqueueRetry(store: LiveTranscriptStoreActor, episodeURL: URL,
                              fingerprint: String, windows: [LiveTranscriptState.FinalWindow]) {
        guard !windows.isEmpty else { return }
        // Coalesce per episode/media so repeated failures cannot grow the
        // queue entry count; windows are kept, never dropped.
        if let index = pendingSaves.firstIndex(where: { $0.episodeURL == episodeURL && $0.fingerprint == fingerprint }) {
            pendingSaves[index].windows.append(contentsOf: windows)
        } else {
            pendingSaves.append(PendingSave(store: store, episodeURL: episodeURL, fingerprint: fingerprint, windows: windows))
        }
        pendingSaveEpisodeURL = pendingSaves.first?.episodeURL
        retryPendingSaves()
    }

    /// Consecutive windows that may fail (and be skipped without coverage)
    /// before the session reports a failure.
    nonisolated static let maximumConsecutiveWindowFailures = 3

    /// Privacy-safe per-session counters, logged once when the session ends.
    private struct SessionStats {
        var windows = 0
        var failedWindows = 0
        var blankResults = 0
        var rejectedResults = 0
        var fileInputFallbacks = 0
        var startOutcome = "none"
        var lastFailure = "none"
    }

    private func run(token: UUID) async {
        guard let episodeURL, let mediaURL, let container, let store else { return }
        let actor = EpisodeActor(modelContainer: container)
        var pending: [LiveTranscriptState.FinalWindow] = []
        var sessionFingerprint: String?
        var stats = SessionStats()
        var stage = "eligibility"
        // One reader per session: opens the file once, off the main actor,
        // and keeps its packet table across windows (#541).
        let reader = TranscriptAudioWindowReader(url: mediaURL)
        do {
            let initialSignature: FileSignature
            do {
                stage = "open_media"
                initialSignature = try Self.fileSignature(mediaURL)
                try await reader.open()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                stats.lastFailure = "open_media"
                markUnavailable(token: token, reason: .invalidAudioFormat)
                throw CancellationError()
            }
            let mediaFingerprint: String
            stage = "fingerprint"
            if let fingerprint, fingerprintSignature == initialSignature { mediaFingerprint = fingerprint } else {
                let hashTask = Task.detached(priority: .utility) { try TranscriptMediaFingerprint.make(for: mediaURL) }
                mediaFingerprint = try await withTaskCancellationHandler { try await hashTask.value } onCancel: { hashTask.cancel() }
                try Task.checkCancellation()
                guard generation == token else { return }
                fingerprint = mediaFingerprint
                fingerprintSignature = initialSignature
            }
            guard try Self.fileSignature(mediaURL) == initialSignature else {
                markUnavailable(token: token, reason: .mediaChanged)
                throw CancellationError()
            }
            sessionFingerprint = mediaFingerprint
            // Saved captions from an earlier download or an unreadable state
            // are retired here instead of locking the episode out (#460).
            stage = "load_partial"
            let begun = try await store.beginSession(episodeURL: episodeURL, fingerprint: mediaFingerprint)
            stats.startOutcome = begun.outcome.rawValue
            if begun.outcome == .retiredStale || begun.outcome == .retiredCorrupt {
                AppDiagnostics.log("live_transcript_partial_retired reason=\(begun.outcome.rawValue)")
                await discardPendingSaves(for: episodeURL)
            }
            guard generation == token else { return }
            var state = begun.state
            cues = state.cues
            coverage = state.coverage
            let isVideo = Player.shared.currentPlaybackIsVideo
            stage = "duration"
            let duration: TimeInterval
            if isVideo {
                duration = try await PreciseMediaAsset.make(url: mediaURL).load(.duration).seconds
            } else {
                duration = try await reader.duration()
            }
            try Task.checkCancellation()
            guard generation == token else { return }
            guard duration.isFinite, duration > 0 else { throw TranscriptAudioSnippetError.invalidFormat }
            let initialTime = Player.shared.videoPlayer.currentTime().seconds
            var cursor = initialTime.isFinite ? max(0, floor(initialTime / 7) * 7) : 0
            var consecutiveFailures = 0
            var retriedModelSetup = false
            // Live windows feed timestamped buffers first; once that route
            // fails and the plain file route works, the session sticks to it.
            var prefersTimeCodedInput = true
            var lastTranscriptCheck: ContinuousClock.Instant?
            while !Task.isCancelled && generation == token {
                guard Player.shared.isPlayingLocalTranscriptMedia(episodeURL: episodeURL, localMediaURL: mediaURL) else {
                    if Player.shared.currentEpisodeURL == episodeURL {
                        markUnavailable(token: token, reason: .playbackMediaMismatch)
                    } else if generation == token {
                        stop()
                    }
                    break
                }
                guard try Self.fileSignature(mediaURL) == initialSignature else {
                    markUnavailable(token: token, reason: .mediaChanged)
                    break
                }
                if pendingSaveEpisodeURL == episodeURL {
                    retryPendingSaves()
                    try await Task.sleep(for: .seconds(5))
                    continue
                }
                // A stored transcript ends the session; checking every few
                // seconds is enough and keeps the idle loop off SwiftData.
                if lastTranscriptCheck.map({ ContinuousClock.now - $0 >= .seconds(5) }) ?? true {
                    lastTranscriptCheck = .now
                    if await actor.hasTranscript(for: episodeURL) {
                        if generation == token { stop() }
                        break
                    }
                }
                let playhead = Player.shared.videoPlayer.currentTime().seconds
                guard playhead.isFinite else { try await Task.sleep(for: .milliseconds(300)); continue }
                if !Player.shared.isPlaying { try await Task.sleep(for: .milliseconds(300)); continue }
                // Automatic sessions are optional work: pause, don't fail,
                // while Low Power Mode is on or the device is hot.
                if startedAutomatically, Self.automaticWorkBlocker() != nil {
                    try await Task.sleep(for: .seconds(2))
                    continue
                }
                // Plan further ahead at higher speeds so fast listeners don't
                // outrun recognition.
                let lookahead = Self.lookahead(playbackRate: Player.shared.playbackRate)
                if cursor < playhead - 14 { cursor = max(0, floor(playhead / 7) * 7) }
                if cursor > playhead + lookahead || cursor >= duration {
                    setPhase(.following, token: token)
                    try await Task.sleep(for: .milliseconds(400))
                    continue
                }
                if let covered = state.coverage.first(where: { cursor >= $0.start && cursor < $0.end - 0.01 }) {
                    cursor = covered.end
                    continue
                }
                setPhase(.catchingUp, token: token)
                let center = min(cursor + 3.5, max(0, duration - 3.5))
                let snippet: TranscriptAudioSampler.Snippet
                do {
                    stage = "sampling"
                    if isVideo {
                        snippet = try await Self.extractVideoAudioWindow(mediaURL: mediaURL, start: max(0, center - min(7, duration) / 2), duration: min(7, duration))
                    } else {
                        // Structured await: cancelling this worker is seen by
                        // the reader's checks around each synchronous read.
                        snippet = try await reader.writeSnippet(centeredAt: center, duration: min(7, duration))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // One unreadable window is skipped; repeated ones mean the
                    // file itself cannot be decoded.
                    stats.failedWindows += 1
                    stats.lastFailure = "sampling"
                    consecutiveFailures += 1
                    AppDiagnostics.log("live_transcript_window_failed stage=sampling consecutive=\(consecutiveFailures)")
                    if consecutiveFailures >= Self.maximumConsecutiveWindowFailures {
                        markUnavailable(token: token, reason: .invalidAudioFormat)
                        break
                    }
                    cursor += 7
                    continue
                }
                defer { try? FileManager.default.removeItem(at: snippet.url.deletingLastPathComponent()) }
                // A window that finished after a stop or seek restart is stale:
                // drop it (the defer removes its file) before starting Speech.
                try Task.checkCancellation()
                guard generation == token else { break }
                let snippetStart = snippet.startTime
                let windowDuration = min(snippet.duration ?? 7, 7, max(0, duration - snippetStart))
                var normalized: WindowCues?
                var failure = "none"
                stage = "recognition"
                for timeCoded in prefersTimeCodedInput ? [true, false] : [false] {
                    do {
                        let results = try await TranscriptionManager.shared.transcribeClip(
                            audioURL: snippet.url, language: language,
                            tentativeHandler: { [weak self] result in
                                await self?.updateTentative(result, offset: snippetStart, token: token)
                            },
                            usesTimeCodedInput: timeCoded,
                            diagnosticPurpose: "live",
                            throwsSetupFailure: true
                        ) ?? []
                        try Task.checkCancellation()
                        guard generation == token else { break }
                        let candidate = Self.windowCues(from: results, windowStart: snippetStart, windowDuration: windowDuration)
                        stats.blankResults += candidate.blank
                        stats.rejectedResults += candidate.rejected
                        if candidate.cues.isEmpty, candidate.rejected > 0 {
                            // Speech heard something but every timing was unusable:
                            // try the other input route, never record coverage.
                            failure = "all_results_rejected"
                            continue
                        }
                        if !timeCoded, prefersTimeCodedInput {
                            prefersTimeCodedInput = false
                            stats.fileInputFallbacks += 1
                            AppDiagnostics.log("live_transcript_input_fallback adopted=file_sequence after=\(failure)")
                        }
                        normalized = candidate
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch AITranscripts.SetupFailure.modelUnavailable where !retriedModelSetup {
                        // Model setup can fail transiently (asset daemon busy,
                        // download hiccup): skip this window and try once more.
                        retriedModelSetup = true
                        failure = "model_setup"
                        break
                    } catch let setup as AITranscripts.SetupFailure {
                        throw setup
                    } catch {
                        let nsError = error as NSError
                        failure = "analyzer"
                        AppDiagnostics.log("live_transcript_window_attempt_failed stage=analyzer input=\(timeCoded ? "time_coded" : "file_sequence") error_domain=\(nsError.domain) error_code=\(nsError.code)")
                    }
                }
                try Task.checkCancellation()
                guard generation == token else { break }
                guard try Self.fileSignature(mediaURL) == initialSignature else {
                    markUnavailable(token: token, reason: .mediaChanged)
                    break
                }
                let end = snippetStart + windowDuration
                guard let normalized else {
                    // Skip this window without claiming coverage; a later seek
                    // back into it retries. Only repeated failures end the session.
                    tentativeCues.removeAll { $0.start < end && $0.end > snippetStart }
                    stats.failedWindows += 1
                    stats.lastFailure = failure
                    consecutiveFailures += 1
                    AppDiagnostics.log("live_transcript_window_failed stage=\(failure) consecutive=\(consecutiveFailures)")
                    if consecutiveFailures >= Self.maximumConsecutiveWindowFailures {
                        markUnavailable(token: token, reason: .analysisFailed)
                        break
                    }
                    cursor = max(cursor + 1, end)
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                consecutiveFailures = 0
                stats.windows += 1
                let window = LiveTranscriptState.FinalWindow(coverage: .init(start: snippetStart, end: end), cues: normalized.cues)
                tentativeCues.removeAll { $0.start < end && $0.end > snippetStart }
                state.append(cues: normalized.cues, coverage: window.coverage)
                pending.append(window)
                cues = state.cues
                coverage = state.coverage
                cursor = max(cursor + 1, end)
                if pending.count >= 3 {
                    stage = "save"
                    do {
                        guard try await store.append(episodeURL: episodeURL, fingerprint: mediaFingerprint, windows: pending) == .saved else {
                            // Stale: the episode or media is gone; nothing valid to keep.
                            pending.removeAll()
                            markUnavailable(token: token, reason: .mediaChanged)
                            break
                        }
                        pending.removeAll()
                    } catch {
                        enqueueRetry(store: store, episodeURL: episodeURL, fingerprint: mediaFingerprint, windows: pending)
                        pending.removeAll()
                    }
                }
            }
        } catch is CancellationError {
        } catch let setup as AITranscripts.SetupFailure {
            stats.lastFailure = setup.rawValue
            switch setup {
            case .unreadableAudio: markUnavailable(token: token, reason: .invalidAudioFormat)
            case .unsupportedLocale: markUnavailable(token: token, reason: .unsupportedLocale)
            case .modelUnavailable: markUnavailable(token: token, reason: .speechModelUnavailable)
            }
        } catch is TranscriptAudioSnippetError {
            stats.lastFailure = stage
            markUnavailable(token: token, reason: .invalidAudioFormat)
        } catch {
            let nsError = error as NSError
            stats.lastFailure = stage
            AppDiagnostics.log("live_transcript_failed stage=\(stage) error_domain=\(nsError.domain) error_code=\(nsError.code)")
            markUnavailable(token: token, reason: .analysisFailed)
        }
        let sampler = await reader.stats
        AppDiagnostics.log("live_transcript_session_ended start=\(stats.startOutcome) windows=\(stats.windows) failed_windows=\(stats.failedWindows) blank_results=\(stats.blankResults) rejected_results=\(stats.rejectedResults) file_fallbacks=\(stats.fileInputFallbacks) last_failure=\(stats.lastFailure) sampler_opens=\(sampler.opens) sampler_windows=\(sampler.windowsRead) sampler_seeks=\(sampler.seeks) sampler_cancellations=\(sampler.cancellations)")
        if !pending.isEmpty, let sessionFingerprint {
            do {
                // A stale outcome is terminal; requeueing it would only block the retry queue.
                _ = try await store.append(episodeURL: episodeURL, fingerprint: sessionFingerprint, windows: pending)
            } catch {
                AppDiagnostics.log("live_transcript_save_failed phase=finalize pending=\(pending.count)")
                enqueueRetry(store: store, episodeURL: episodeURL, fingerprint: sessionFingerprint, windows: pending)
            }
        }
    }

    struct WindowCues: Sendable, Equatable {
        var cues: [LiveTranscriptState.Cue] = []
        /// Final results with no visible text (silence, end of window).
        var blank = 0
        /// Results with text whose timing could not be placed in the window.
        var rejected = 0
    }

    /// Turns one window's final results into absolute cues. Blank results are
    /// ignored, small rounding at the window edges is clamped (the sampler
    /// rounds the start frame and the analyzer may pad its last result), and a
    /// result with unusable timing is dropped on its own instead of failing
    /// the whole window. Word timing that cannot be trusted falls back to the
    /// cue interval rather than being invented.
    nonisolated static func windowCues(
        from results: [AITranscripts.TimedResult],
        windowStart: TimeInterval,
        windowDuration: TimeInterval,
        tolerance: TimeInterval = 0.5
    ) -> WindowCues {
        var output = WindowCues()
        guard windowStart.isFinite, windowDuration.isFinite, windowDuration > 0 else {
            output.rejected = results.count
            return output
        }
        for result in results {
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                output.blank += 1
                continue
            }
            let rawStart = result.range.start.seconds
            let rawEnd = result.range.end.seconds
            guard rawStart.isFinite, rawEnd.isFinite,
                  rawStart >= -tolerance, rawEnd <= windowDuration + tolerance else {
                output.rejected += 1
                continue
            }
            let start = max(0, rawStart)
            let end = min(windowDuration, rawEnd)
            guard end > start else {
                output.rejected += 1
                continue
            }
            let spansAreValid = result.timedSpans.allSatisfy {
                $0.startTime.isFinite && $0.endTime.isFinite && $0.endTime >= $0.startTime
                    && $0.startTime >= rawStart - 0.05 && $0.endTime <= rawEnd + 0.05
            }
            let spans = spansAreValid ? result.timedSpans.map {
                TranscriptTimedSpan(location: $0.location, length: $0.length,
                    startTime: windowStart + min(max($0.startTime, start), end),
                    endTime: windowStart + min(max($0.endTime, start), end),
                    cueLevel: $0.cueLevel)
            } : []
            output.cues.append(LiveTranscriptState.Cue(id: UUID(), text: result.text,
                start: windowStart + start, end: windowStart + end, spans: spans))
        }
        return output
    }

    private static func fileSignature(_ url: URL) throws -> FileSignature {
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let size = values.fileSize, let modified = values.contentModificationDate else {
            throw TranscriptAudioSnippetError.invalidFormat
        }
        return FileSignature(size: size, modified: modified)
    }

    static func extractVideoAudioWindow(mediaURL: URL, start: TimeInterval, duration: TimeInterval) async throws -> TranscriptAudioSampler.Snippet {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent("window.m4a")
        do {
            guard let exporter = AVAssetExportSession(asset: PreciseMediaAsset.make(url: mediaURL), presetName: AVAssetExportPresetAppleM4A) else {
                throw TranscriptAudioSnippetError.invalidFormat
            }
            exporter.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                             duration: CMTime(seconds: duration, preferredTimescale: 600))
            try await exporter.export(to: output, as: .m4a)
            return TranscriptAudioSampler.Snippet(url: output, startTime: start)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func updateTentative(_ result: AITranscripts.TimedResult, offset: TimeInterval, token: UUID) {
        guard generation == token else { return }
        let start = offset + result.range.start.seconds
        let end = offset + result.range.end.seconds
        guard start.isFinite, end.isFinite, end > start, !result.text.isEmpty else { return }
        let overlapping = tentativeCues.first { $0.start < end && $0.end > start }
        let cue = LiveTranscriptState.Cue(id: overlapping?.id ?? UUID(), text: result.text, start: start, end: end,
            spans: result.timedSpans.map {
                TranscriptTimedSpan(location: $0.location, length: $0.length,
                    startTime: offset + $0.startTime, endTime: offset + $0.endTime, cueLevel: $0.cueLevel)
            })
        tentativeCues.removeAll { $0.start < end && $0.end > start }
        tentativeCues.append(cue)
    }
}
