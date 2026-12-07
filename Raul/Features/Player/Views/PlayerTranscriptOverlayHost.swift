//
//  PlayerTranscriptOverlayHost.swift
//  Raul
//
//  Inline transcript overlay shown over/below the player artwork. It owns all
//  transcript observation so live-cue updates invalidate only this view, not
//  the whole PlayerControllView (#520).
//
//  The overlay is display-only (#477): generation, download, retry and cancel
//  controls live in the full Transcript view, reached through the
//  "Open full transcript" button in the bottom-right corner.
//
//  Showing it is two-phase (#495, #520): the first frame paints the surface and
//  a lightweight status with zero transcript work. The prepared transcript
//  snapshot or the live value cues arrive asynchronously and update only this
//  host. Hiding unmounts it and never waits for Speech, cancellation or saves.
//
//  When the episode is playing and has no stored transcript, the overlay asks
//  LiveTranscriptController to start live transcription (#494), only after the
//  first frame and only once per show or episode. Hiding the overlay does not
//  stop it; the Stop control lives in the full Transcript view.
//

import SwiftUI
import SwiftData
import os

struct PlayerTranscriptOverlayHost: View {
    let episode: Episode
    /// Called with `true` when the full transcript should open following
    /// playback, `false` when it opens at the top.
    let onOpenFullTranscript: (_ followPlayback: Bool) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var presenter = InlineTranscriptPresenter()
    @Bindable private var player = Player.shared

    init(episode: Episode, onOpenFullTranscript: @escaping (_ followPlayback: Bool) -> Void) {
        self.episode = episode
        self.onOpenFullTranscript = onOpenFullTranscript
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .bottomTrailing) {
                openFullTranscriptButton
            }
            .onAppear {
                PlayerOpeningPerformance.event("Transcript overlay surface visible")
                SystemPressureGate.shared.noteUserInteraction()
            }
            .task(id: episode.url) {
                let container = modelContext.container
                presenter.show(
                    episodeURL: episode.url,
                    container: container,
                    timingIdentity: .init(episodeID: episode.stableEpisodeIdentity.key,
                                          localMediaURL: episode.localFile)
                ) { [episode] in
                    await LiveTranscriptController.shared.startAutomaticallyIfAppropriate(
                        episode: episode, container: container
                    )
                }
            }
            .onDisappear { presenter.stop() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                presenter.setSceneActive(phase == .active)
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .episodeReferencesDidChange)
                    .receive(on: DispatchQueue.main)
            ) { notification in
                presenter.referencesChanged(
                    episodeURL: notification.userInfo?[EpisodeReferenceNotificationKey.episodeURL] as? URL
                )
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .publisherTranscriptTimingDidChange)
                    .receive(on: DispatchQueue.main)
            ) { notification in
                presenter.timing.timingDidChange(
                    episodeURL: notification.userInfo?[PublisherTimingEvidenceLoader.episodeURLKey] as? URL
                )
            }
            .onChange(of: player.currentEpisodeURL) {
                // The document may have loaded before playback publishes its
                // episode identity. Re-run the existing timing eligibility
                // check so a paused initial overlay can request its first
                // verified window without waiting for a position tick.
                presenter.playheadMoved(to: player.playPosition)
                presenter.liveEligibilityMayHaveChanged()
            }
            .onChange(of: player.isPlaying) { _, isPlaying in
                // An overlay opened while paused skipped its automatic start;
                // starting playback is the usual moment it becomes eligible.
                if isPlaying { presenter.liveEligibilityMayHaveChanged() }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch presenter.state {
        case .caption(let snapshot):
            TranscriptView(
                snapshot: snapshot,
                currentTime: $player.playPosition,
                onOpenFullTranscript: { onOpenFullTranscript(true) },
                reservesBottomTrailingAccessory: true,
                enhancedWords: snapshot.kind == .document ? presenter.timing.words : .empty,
                onPlaybackTimeChange: { presenter.playheadMoved(to: $0) }
            )
            .onAppear { presenter.noteContentVisible() }
        case .preparing:
            statusView {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading transcript…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        case .status(.liveStarting):
            statusView {
                Label("Transcribing as you listen", systemImage: "waveform")
                    .font(.subheadline.weight(.semibold))
            }
            .onAppear { presenter.noteContentVisible() }
        case .status(.noTranscript):
            statusView {
                InlineMissingTranscriptStatus(episodeURL: episode.url)
            }
            .accessibilityElement(children: .combine)
            .onAppear { presenter.noteContentVisible() }
        }
    }

    private func statusView<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            // Keep the text clear of the bottom-right Open full transcript button.
            .padding(.trailing, 44)
    }

    private var openFullTranscriptButton: some View {
        Button {
            onOpenFullTranscript(false)
        } label: {
            Image("custom.quote.bubble.rectangle.portrait")
        }
        .buttonStyle(.glass(.clear))
        .frame(width: 44, height: 44)
        .padding(6)
        .accessibilityLabel("Open full transcript")
        .accessibilityHint("Opens the full transcript in a sheet")
        .help("Read the whole episode as text")
        .accessibilityInputLabels([Text("Open captions"), Text("Open transcript")])
    }
}

/// Non-interactive missing-transcript status. Only this view observes the
/// shared generation job, so a full transcription started from the Transcript
/// view or the chapter row reads as in progress here instead of "No
/// Transcript". Progress and Cancel stay in the full Transcript view (#477).
private struct InlineMissingTranscriptStatus: View {
    let episodeURL: URL?

    private var isFullTranscriptionRunning: Bool {
        guard let episodeURL,
              case .running = EpisodeAIGenerationCoordinator.shared.state(for: episodeURL) else { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isFullTranscriptionRunning {
                Label("Creating transcript…", systemImage: "quote.bubble")
                    .font(.subheadline.weight(.semibold))
                Text("Open the full transcript to follow progress.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("No Transcript", systemImage: "quote.bubble")
                    .font(.subheadline.weight(.semibold))
                Text("Open the full transcript to create one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Overlay state

enum InlineTranscriptStatus: Equatable, Sendable {
    /// No stored transcript and no saved or running live transcription.
    case noTranscript
    /// Live recognition is running for this episode but has no cue yet.
    case liveStarting
}

/// The only value the overlay host observes. Captions are prepared values;
/// no SwiftData transcript model is read to paint the overlay.
enum InlineTranscriptState: Equatable, Sendable {
    case preparing
    case caption(InlineCaptionSnapshot)
    case status(InlineTranscriptStatus)

    /// Derives the overlay state from the chosen content source.
    ///
    /// - Parameters:
    ///   - kind: The content source, or nil when there is none.
    ///   - usesPublisherAlignment: Prepared-snapshot provenance; only meaningful
    ///     for a stored document.
    static func make(
        kind: InlineCaptionSnapshot.Kind?,
        episodeURL: URL,
        revision: Int,
        accumulator: InlineSegmentAccumulator,
        usesPublisherAlignment: Bool
    ) -> Self {
        guard let kind else { return .status(.noTranscript) }
        guard !accumulator.segments.isEmpty else {
            return .status(kind == .live ? .liveStarting : .noTranscript)
        }
        return .caption(InlineCaptionSnapshot(
            episodeURL: episodeURL,
            kind: kind,
            revision: revision,
            segments: accumulator.segments,
            speakers: accumulator.speakers,
            usesPublisherAlignment: kind == .document && usesPublisherAlignment,
            // A saved partial transcript is readable but cannot follow audio
            // that has not been analyzed yet.
            canFollowPlayback: kind != .savedPartial
        ))
    }
}

// MARK: - Presenter

/// Loads and incrementally updates the inline overlay's caption state.
///
/// Priority matches the previous `displayLines(for:)` contract: a stored
/// transcript (cached ``TranscriptPreparedSnapshot``) wins, then running live
/// recognition (value cues straight from ``LiveTranscriptController``), then a
/// saved partial live transcript (decoded on a model actor).
@MainActor
@Observable
final class InlineTranscriptPresenter {
    private(set) var state: InlineTranscriptState = .preparing
    /// Verified publisher word timing for document captions (#492). Observed
    /// separately so a timing-only update never bumps the caption snapshot.
    @ObservationIgnored let timing: PublisherTimingUpgradeLoader

    /// What the episode contributes to a verified-timing lookup, captured on show.
    struct TimingIdentity: Sendable {
        let episodeID: String
        let localMediaURL: URL?
    }

    @ObservationIgnored private let live: LiveTranscriptController
    @ObservationIgnored private var episodeURL: URL?
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var kind: InlineCaptionSnapshot.Kind?
    @ObservationIgnored private var accumulator = InlineSegmentAccumulator()
    @ObservationIgnored private var publisherAlignment = false
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var session = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var contentSignpost: OSSignpostID?
    @ObservationIgnored private var requestLiveStart: (@MainActor () async -> LiveTranscriptController.AutomaticStartSkip?)?
    @ObservationIgnored private var liveStartTask: Task<Void, Never>?
    @ObservationIgnored private var timingIdentity: TimingIdentity?
    /// The canonical document behind `.document` captions; nil for live/partial.
    @ObservationIgnored private var timingDocument: TranscriptDocumentSnapshot?
    @ObservationIgnored private var timingCheckedCurrentEpisodeURL: URL?
    /// While the scene is not active (#541) live changes and finished loads are
    /// remembered instead of published; activation applies them once.
    @ObservationIgnored private var isSceneActive = true
    @ObservationIgnored private var hasPendingLiveChange = false
    @ObservationIgnored private var hasPendingPublish = false

    init(
        live: LiveTranscriptController = .shared,
        timing: PublisherTimingUpgradeLoader = PublisherTimingUpgradeLoader()
    ) {
        self.live = live
        self.timing = timing
    }

    /// Phase A is the caller's frame: state is `.preparing` and nothing else
    /// runs synchronously. Phase B (loading) starts after a yield.
    /// - Parameter requestLiveStart: Called after the first load finds no
    ///   stored transcript and no running live session, and again when
    ///   eligibility may have changed (playback started), until it starts or
    ///   returns a skip that cannot change while this overlay is shown.
    func show(
        episodeURL: URL?,
        container: ModelContainer,
        timingIdentity: TimingIdentity? = nil,
        requestLiveStart: (@MainActor () async -> LiveTranscriptController.AutomaticStartSkip?)? = nil
    ) {
        stop()
        self.episodeURL = episodeURL
        self.container = container
        self.timingIdentity = timingIdentity
        self.requestLiveStart = requestLiveStart
        guard episodeURL != nil else {
            state = .status(.noTranscript)
            return
        }
        let signpost = OSSignpostID(log: PlayerOpeningPerformance.log)
        contentSignpost = signpost
        os_signpost(.begin, log: PlayerOpeningPerformance.log, name: "Transcript overlay content", signpostID: signpost)
        if let episodeURL, let cached = InlineCaptionDocumentCache.shared.entry(for: episodeURL) {
            // Reopening an unchanged overlay: the grouped captions are already
            // prepared values, so paint them now. The background reload below
            // reuses them as the previous state and republishes only on change.
            os_signpost(.event, log: PlayerOpeningPerformance.log, name: "Transcript overlay cache hit")
            kind = .document
            accumulator = cached.accumulator
            publisherAlignment = cached.usesPublisherAlignment
            publish()
        } else {
            state = .preparing
        }
        observeLive(session: session)
        reload(after: nil)
    }

    func stop() {
        session += 1
        loadTask?.cancel()
        loadTask = nil
        // An in-flight start finishes on its own; the session it creates is
        // owned by LiveTranscriptController, not by this overlay.
        liveStartTask = nil
        requestLiveStart = nil
        kind = nil
        hasLoaded = false
        accumulator = InlineSegmentAccumulator()
        publisherAlignment = false
        episodeURL = nil
        timingIdentity = nil
        timingDocument = nil
        timingCheckedCurrentEpisodeURL = nil
        hasPendingLiveChange = false
        hasPendingPublish = false
        timing.configure(nil, playhead: 0)
        if let contentSignpost {
            os_signpost(.end, log: PlayerOpeningPerformance.log, name: "Transcript overlay content",
                        signpostID: contentSignpost, "outcome=%{public}s", "hidden")
            self.contentSignpost = nil
        }
    }

    /// Pauses caption publication while the scene is inactive, in the
    /// background or tearing down, so recognition updates cause no overlay
    /// layout during the transition. Activation restores once from the
    /// controller's current values; cues themselves are never dropped.
    func setSceneActive(_ active: Bool) {
        guard active != isSceneActive else { return }
        isSceneActive = active
        guard active else { return }
        if hasPendingLiveChange {
            hasPendingLiveChange = false
            liveDidChange(session: session)
        }
        if hasPendingPublish { publish() }
    }

    /// Ends the show → first caption/status interval once SwiftUI mounted it.
    func noteContentVisible() {
        guard let contentSignpost else { return }
        self.contentSignpost = nil
        let outcome: String
        let segments: Int
        switch state {
        case .caption(let snapshot):
            switch snapshot.kind {
            case .document: outcome = snapshot.usesPublisherAlignment ? "publisher" : "document"
            case .live: outcome = "live"
            case .savedPartial: outcome = "partial"
            }
            segments = snapshot.segments.count
        case .status(.liveStarting): outcome = "liveStarting"; segments = 0
        case .status(.noTranscript): outcome = "missing"; segments = 0
        case .preparing: outcome = "preparing"; segments = 0
        }
        let bucket = segments == 0 ? "0" : segments < 100 ? "<100" : segments < 1000 ? "<1000" : ">=1000"
        os_signpost(.end, log: PlayerOpeningPerformance.log, name: "Transcript overlay content",
                    signpostID: contentSignpost, "outcome=%{public}s segments=%{public}s", outcome, bucket)
    }

    /// A stored transcript may have been added or replaced. Live captions are
    /// already in memory, and periodic live saves also post this notification.
    func referencesChanged(episodeURL changedURL: URL?) {
        guard let episodeURL, hasLoaded, kind != .live else { return }
        guard changedURL == nil || changedURL == episodeURL else { return }
        InlineCaptionDocumentCache.shared.invalidate(episodeURL: episodeURL)
        // Debounced so the player's own cache invalidation for the same
        // notification runs first and bursts of reference updates coalesce.
        reload(after: .milliseconds(500))
    }

    // MARK: Loading

    private func reload(after delay: Duration?) {
        loadTask?.cancel()
        let session = session
        loadTask = Task { [weak self] in
            if let delay {
                try? await Task.sleep(for: delay)
            } else {
                // Let the overlay surface commit before any transcript work.
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            await self?.load(session: session)
        }
    }

    private func load(session: Int) async {
        guard session == self.session, let episodeURL, let container else { return }

        if let sources = live.liveCaptionSources(episodeURL: episodeURL) {
            applyLive(sources)
            return
        }

        let previousDocument = kind == .document ? accumulator : nil
        let document = await Self.prepareDocument(
            episodeURL: episodeURL, container: container, previous: previousDocument
        )
        guard !Task.isCancelled, session == self.session else { return }
        if document == nil {
            InlineCaptionDocumentCache.shared.invalidate(episodeURL: episodeURL)
        }
        if let document {
            let isNewKind = kind != .document
            kind = .document
            accumulator = document.accumulator
            publisherAlignment = document.usesPublisherAlignment
            timingDocument = document.document
            configureTiming()
            InlineCaptionDocumentCache.shared.store(
                document.accumulator,
                usesPublisherAlignment: document.usesPublisherAlignment,
                for: episodeURL
            )
            if isNewKind || document.changed || !hasLoaded { publish() }
            return
        }

        if let sources = live.liveCaptionSources(episodeURL: episodeURL) {
            applyLive(sources)
            return
        }

        let previousPartial = kind == .live || kind == .savedPartial ? accumulator : nil
        let partial = await Self.preparePartial(
            episodeURL: episodeURL,
            container: container,
            pending: live.pendingCues(episodeURL: episodeURL),
            previous: previousPartial
        )
        guard !Task.isCancelled, session == self.session else { return }
        // Live recognition may have started while the saved state loaded.
        if let sources = live.liveCaptionSources(episodeURL: episodeURL) {
            applyLive(sources)
            return
        }
        timingDocument = nil
        configureTiming()
        if let partial, !partial.segments.isEmpty {
            kind = .savedPartial
            accumulator = partial
        } else {
            kind = nil
            accumulator = InlineSegmentAccumulator()
        }
        publisherAlignment = false
        publish()
        requestLiveStartIfNeeded(session: session)
    }

    private struct PreparedDocument: Sendable {
        let accumulator: InlineSegmentAccumulator
        let changed: Bool
        let usesPublisherAlignment: Bool
        let document: TranscriptDocumentSnapshot
    }

    /// Reuses the player's cached prepared snapshot (#484/#487) and groups the
    /// compact segments off the main actor.
    nonisolated private static func prepareDocument(
        episodeURL: URL,
        container: ModelContainer,
        previous: InlineSegmentAccumulator?
    ) async -> PreparedDocument? {
        await Task.detached(priority: .userInitiated) {
            let worker = PlayerTranscriptModelActor(modelContainer: container)
            guard let snapshot = try? await worker.preparedSnapshot(for: episodeURL),
                  let document = snapshot.presentation.document else { return nil }
            let lines = document.lines
            guard !lines.isEmpty else { return nil }
            var accumulator = previous ?? InlineSegmentAccumulator()
            let update = accumulator.update(with: lines)
            return PreparedDocument(
                accumulator: accumulator,
                changed: update.changed,
                usesPublisherAlignment: snapshot.sourceMetadata.usesPublisherAlignment,
                document: document
            )
        }.value
    }

    nonisolated private static func preparePartial(
        episodeURL: URL,
        container: ModelContainer,
        pending: [LiveTranscriptState.Cue],
        previous: InlineSegmentAccumulator?
    ) async -> InlineSegmentAccumulator? {
        await Task.detached(priority: .userInitiated) {
            let store = LiveTranscriptStoreActor(modelContainer: container)
            let sources = await store.partialSources(episodeURL: episodeURL, pending: pending)
            guard !sources.isEmpty else { return nil }
            var accumulator = previous ?? InlineSegmentAccumulator()
            accumulator.update(with: sources)
            return accumulator
        }.value
    }

    /// The status above is already published, so the start never delays the
    /// overlay; the controller re-checks eligibility and deduplicates.
    private func requestLiveStartIfNeeded(session: Int) {
        guard let request = requestLiveStart, liveStartTask == nil else { return }
        liveStartTask = Task { @MainActor [weak self] in
            guard let self, session == self.session else { return }
            PlayerOpeningPerformance.event("Transcript overlay live auto-start requested")
            let skip = await request()
            guard session == self.session else { return }
            self.liveStartTask = nil
            if Self.isFinal(skip) { self.requestLiveStart = nil }
        }
    }

    /// Skips that a play/resume or finished download can turn into a start
    /// keep the request; the rest end it for this overlay.
    private static func isFinal(_ skip: LiveTranscriptController.AutomaticStartSkip?) -> Bool {
        switch skip {
        case nil, .stoppedByUser, .hasTranscript, .unsupportedLocale, .alreadyActive: true
        case .notCurrentEpisode, .notPlaying, .notInteractive, .lowPower, .thermal,
             .inFlight, .notDownloaded, .fullTranscriptionRunning: false
        }
    }

    /// Re-requests the automatic start after a keyed eligibility change, only
    /// while this overlay still shows no stored transcript or live captions.
    func liveEligibilityMayHaveChanged() {
        guard hasLoaded, kind != .document, kind != .live, let episodeURL,
              !live.isActive(episodeURL: episodeURL) else { return }
        requestLiveStartIfNeeded(session: session)
    }

    // MARK: Live

    private func observeLive(session: Int) {
        withObservationTracking {
            _ = live.phase
            _ = live.episodeURL
            _ = live.cues
            _ = live.tentativeCues
        } onChange: { [weak self] in
            // Fires before the mutation lands; read the new values next turn.
            // Several cue changes in one turn coalesce into one update.
            Task { @MainActor [weak self] in self?.liveDidChange(session: session) }
        }
    }

    private func liveDidChange(session: Int) {
        guard session == self.session, let episodeURL else { return }
        guard isSceneActive else {
            // Not re-armed while suspended: further changes cost nothing until
            // activation re-reads the current values once.
            hasPendingLiveChange = true
            return
        }
        observeLive(session: session)
        guard hasLoaded || kind == .live else {
            // The initial load is still running and re-checks live state itself,
            // unless recognition already started for this episode.
            if let sources = live.liveCaptionSources(episodeURL: episodeURL) { applyLive(sources) }
            return
        }
        switch kind {
        case .document:
            // A stored transcript wins; live recognition stops itself once one exists.
            return
        case .live:
            if let sources = live.liveCaptionSources(episodeURL: episodeURL) {
                applyLive(sources)
            } else {
                // Recognition stopped: show the saved partial transcript or a
                // stored transcript that replaced it.
                reload(after: nil)
            }
        case .savedPartial, nil:
            if let sources = live.liveCaptionSources(episodeURL: episodeURL) { applyLive(sources) }
        }
    }

    /// Regroups only the changed trailing sources (see ``InlineSegmentAccumulator``).
    private func applyLive(_ sources: [TranscriptSegmentSource]) {
        let wasLive = kind == .live && hasLoaded
        if kind != .live && kind != .savedPartial { accumulator = InlineSegmentAccumulator() }
        kind = .live
        publisherAlignment = false
        if timingDocument != nil {
            timingDocument = nil
            configureTiming()
        }
        let update = accumulator.update(with: sources)
        if update.changed || !wasLive { publish() }
    }

    // MARK: Verified word timing (#492)

    /// Called on every playback tick; re-evaluates eligibility only when the
    /// playing episode changed, otherwise just checks the loaded window.
    func playheadMoved(to playhead: TimeInterval) {
        if Player.shared.currentEpisodeURL != timingCheckedCurrentEpisodeURL { configureTiming() }
        timing.playheadMoved(to: playhead)
    }

    /// Publisher document captions of the episode playing from a downloaded file
    /// get verified word timing; everything else keeps its cue timing.
    private func configureTiming() {
        let current = Player.shared.currentEpisodeURL
        timingCheckedCurrentEpisodeURL = current
        let source = kind == .document && current != nil && current == episodeURL
            ? PublisherTimingUpgradeLoader.Source.make(
                episodeURL: episodeURL,
                episodeID: timingIdentity?.episodeID,
                localMediaURL: timingIdentity?.localMediaURL,
                document: timingDocument,
                options: accumulator.options)
            : nil
        timing.configure(source, playhead: Player.shared.playPosition)
    }

    private func publish() {
        guard let episodeURL else { return }
        hasLoaded = true
        guard isSceneActive else {
            hasPendingPublish = true
            return
        }
        hasPendingPublish = false
        revision += 1
        state = InlineTranscriptState.make(
            kind: kind,
            episodeURL: episodeURL,
            revision: revision,
            accumulator: accumulator,
            usesPublisherAlignment: publisherAlignment
        )
    }
}

// MARK: - Reopen cache

/// Grouped document captions for the last few overlays, so closing and
/// reopening the same unchanged overlay paints its caption on the first frame
/// (#495). It sits on top of the player's ``TranscriptPreparedSnapshot`` cache
/// rather than competing with it: entries are only a reuse hint, and every
/// show still reloads in the background and corrects stale content.
@MainActor
final class InlineCaptionDocumentCache {
    static let shared = InlineCaptionDocumentCache()

    struct Entry {
        let accumulator: InlineSegmentAccumulator
        let usesPublisherAlignment: Bool
    }

    private var entries: [URL: Entry] = [:]
    private var order: [URL] = []
    private let limit = 2
    private var observer: NSObjectProtocol?

    init() {
        // Drop entries for transcripts replaced while the overlay was hidden.
        observer = NotificationCenter.default.addObserver(
            forName: .episodeReferencesDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            let url = notification.userInfo?[EpisodeReferenceNotificationKey.episodeURL] as? URL
            MainActor.assumeIsolated {
                if let url { self?.invalidate(episodeURL: url) } else { self?.removeAll() }
            }
        }
    }

    func entry(for episodeURL: URL) -> Entry? { entries[episodeURL] }

    func store(_ accumulator: InlineSegmentAccumulator, usesPublisherAlignment: Bool, for episodeURL: URL) {
        entries[episodeURL] = Entry(accumulator: accumulator, usesPublisherAlignment: usesPublisherAlignment)
        order.removeAll { $0 == episodeURL }
        order.append(episodeURL)
        if order.count > limit {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    func invalidate(episodeURL: URL) {
        entries.removeValue(forKey: episodeURL)
        order.removeAll { $0 == episodeURL }
    }

    func removeAll() {
        entries.removeAll()
        order.removeAll()
    }
}
