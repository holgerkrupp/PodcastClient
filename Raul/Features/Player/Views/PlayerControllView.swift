//
//  PlayerControllView.swift
//  Raul
//
//  Created by Holger Krupp on 27.06.25.
//
import SwiftUI
import SwiftData
import AVFoundation
import AVKit
import TipKit

/// The player shell. It observes only the current episode identity and its own
/// presentation state; every frequently changing value (playback ticks, live
/// cues, sleep countdown, chapter-skip history, generation progress) is read by
/// a narrow island further down so it cannot rebuild this hierarchy (#520).
struct PlayerControllView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openPodcastSettings) private var openSettings

    @State private var showTranscripts: Bool = false

    @State private var showFullTranscripts: Bool = false
    @State private var openFullTranscriptFollowingPlayback: Bool = false
#if os(iOS)
    @State private var settingsRequest: SettingsWindowRequest?
#endif
    var showPrimaryTransportControls: Bool = true
    /// The enclosing player derives this from its live scene geometry. A nil
    /// value preserves the cover's natural square presentation for inline use.
    var mediaHeight: CGFloat?
    var showsMedia = true
    var showsInlineTranscript = true
    var showsTranscriptOverHero = false
    var showsPlaybackUtilities = true
    /// Prepared off-main by `PlayerContentAvailabilityModelActor`. Nil means
    /// unknown: transcript/chapter affordances wait for it instead of faulting
    /// relationships during body evaluation.
    var contentAvailability: PlayerContentAvailability?

    private var player: Player { .shared }

    var body: some View {
        if let episode = player.currentEpisode {
            VStack(spacing: 8) {
                if showsMedia, let mediaHeight {
                    VStack(spacing: 0) {
                        PlayerMediaSurface(episodeURL: episode.url)
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .frame(
                                height: showsInlineTranscript && showTranscripts
                                    ? mediaHeight * 0.6
                                    : mediaHeight,
                                alignment: .top
                            )

                        if showsInlineTranscript, showTranscripts {
                            transcriptCard(episode: episode)
                            .frame(maxWidth: .infinity, maxHeight: mediaHeight * 0.4, alignment: .topLeading)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .accessibilityHint("Scroll to read along. Tap a caption to open the full transcript.")
                            .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: mediaHeight, alignment: .top)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.85), value: showTranscripts)
                } else if showsMedia {
                    PlayerMediaSurface(episodeURL: episode.url)
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .aspectRatio(1, contentMode: .fit)
                } else if !showsTranscriptOverHero,
                          showsInlineTranscript,
                          showTranscripts {
                    transcriptCard(episode: episode)
                    .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120, alignment: .topLeading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                
                PlayerChapterControlSlot(
                    episode: episode,
                    showTranscripts: $showTranscripts,
                    showsInlineTranscript: showsInlineTranscript,
                    showsTranscriptOverHero: showsTranscriptOverHero,
                    contentAvailability: contentAvailability,
                    onOpenPlaybackSettings: openPlaybackSettings
                )

                ChapterSkipSuggestionIsland(episode: episode) { podcast, suggestion in
                    openSuggestedChapterRule(for: podcast, suggestion: suggestion)
                }
                
                Text("\(episode.title)")
                    .font(.body)
                    .lineLimit(2)
                    .esaForeground(.primary)
                
                
                PlayerPlaybackTimelineView()

                PlayerSkipProtectionUndoIsland()

                if showPrimaryTransportControls {
                    PlayerPrimaryTransportControlsView(includeBookmark: true)
                        .platformPrimaryTint()
                }

                if showsPlaybackUtilities {
                    PlayerPlaybackUtilitiesRow()
                }
            }
            .padding()
            .onAppear {
                if showPrimaryTransportControls {
                    PlayerOpeningPerformance.controlsResponsive()
                }
            }
            .overlay(alignment: .top) {
                if showsTranscriptOverHero,
                   showsInlineTranscript,
                   showTranscripts {
                    transcriptCard(episode: episode)
                    .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120, alignment: .topLeading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                    .offset(y: -132)
                    .accessibilityHint("Scroll to read along. Tap a caption to open the full transcript.")
                }
            }
            .sheet(isPresented: $showFullTranscripts, onDismiss: {
                openFullTranscriptFollowingPlayback = false
            }) {
                NavigationStack {
                    TranscriptPane(
                        episode: episode,
                        availability: contentAvailability,
                        startFollowingPlayback: openFullTranscriptFollowingPlayback
                    )
                    .navigationTitle("Captions & Transcript")
                    .platformInlineNavigationTitle()
                    .platformSheetDoneButton()
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .onAppear { PlayerOpeningPerformance.interactionVisible(.fullTranscript) }
            }
#if os(iOS)
            .sheet(item: $settingsRequest) { request in
                SettingsWindowContent(request: request)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .onAppear { PlayerOpeningPerformance.interactionVisible(.settingsSheet) }
            }
#endif
        }
    }

    private func transcriptCard(episode: Episode) -> some View {
        PlayerTranscriptOverlayHost(episode: episode) { followPlayback in
            PlayerOpeningPerformance.beginInteraction(.fullTranscript)
            openFullTranscriptFollowingPlayback = followPlayback
            showFullTranscripts = true
        }
        .onAppear { PlayerOpeningPerformance.interactionVisible(.transcriptShow) }
        .onDisappear { PlayerOpeningPerformance.interactionVisible(.transcriptHide) }
    }

    private func openPlaybackSettings() {
        let request = SettingsWindowRequest.playback(for: player.currentEpisode?.podcast)
#if os(iOS)
        settingsRequest = request
#else
        openSettings(request)
        PlayerOpeningPerformance.interactionVisible(.settingsSheet)
#endif
    }

    private func openSuggestedChapterRule(
        for podcast: Podcast,
        suggestion: ChapterSkipRuleSuggestion
    ) {
        let request = SettingsWindowRequest.suggestedChapterRule(
            for: podcast,
            suggestion: suggestion
        )
#if os(iOS)
        settingsRequest = request
#else
        openSettings(request)
#endif
    }

}

struct PlayerPlaybackTimelineView: View {
    @Environment(\.openURL) private var openURL
    @Bindable private var player = Player.shared
    @Query(filter: #Predicate<PodcastSettings> { $0.title == "de.holgerkrupp.podbay.queue" })
    private var globalSettings: [PodcastSettings]

    private static func timeText(_ seconds: Double) -> String {
#if os(macOS)
        PlaybackTimeText.text(seconds)
#else
        Duration.seconds(seconds).formatted(.units(width: .narrow))
#endif
    }

    var body: some View {
        Group {
        if player.isLivePlayback {
            VStack(spacing: 8) {
                Label(player.livePlaybackState.label, systemImage: "dot.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                Button {
                    Task { await player.endLivePlayback() }
                } label: {
                    Label("Return to Previous Episode", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Stops live playback and restores the previous episode and its position")

                if globalSettings.first?.showLivePodcasts != false,
                   let liveItem = player.currentLiveItem,
                   (liveItem.chat.isEmpty == false || liveItem.contentLinks.isEmpty == false) {
                    Menu {
                        ForEach(liveItem.chat) { chat in
                            Button {
                                openURL(chat.url)
                            } label: {
                                Label(chat.label, systemImage: "bubble.left.and.bubble.right")
                            }
                        }
                        ForEach(liveItem.contentLinks) { contentLink in
                            Button {
                                openURL(contentLink.url)
                            } label: {
                                Label(contentLink.label, systemImage: "link")
                            }
                        }
                    } label: {
                        Label("Companion Links", systemImage: "safari")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Opens publisher-provided chat and live companion pages")
                }
            }
        } else {
            VStack {
                PlayerProgressSliderView(
                    value: $player.progress,
                    markers: $player.chapters,
                    allowTouch: globalSettings.first?.enableInAppSlider ?? true,
                    chapterTimelineDuration: player.currentEpisode?.duration,
                    chapterTimeline: player.chapterTimeline,
                    onEditingChanged: { isEditing, progress in
                        if isEditing {
                            PlayerOpeningPerformance.noteInteraction()
                            player.beginSkipProtectionSeek()
                        } else {
                            player.endSkipProtectionSeek(at: progress)
                        }
                    },
                    sliderRange: 0...1
                )
                .frame(height: 30)

                HStack {
                    Text(Self.timeText(player.playPosition))
                        .monospacedDigit()
                        .font(.caption)
                        .esaForeground(.secondary)

                    Spacer()
                    Text(Self.timeText(player.remaining ?? player.currentEpisode?.duration ?? 0.0))
                        .monospacedDigit()
                        .font(.caption)
                        .esaForeground(.secondary)
                }
            }
        }
        }
        .onAppear {
            PlayerOpeningPerformance.event("Player timeline settings appeared")
        }
    }
}

/// Playback speed, AirPlay, furthest position and sleep timer. Each control is
/// its own island so the sleep countdown or a persisted play position updates
/// only the button that displays it.
struct PlayerPlaybackUtilitiesRow: View {
    var body: some View {
        ZStack {
            airPlayButton

            HStack(spacing: 10) {
                PlayerPlaybackSpeedControl()
                Spacer(minLength: 0)

                PlayerMaxPlayPositionButton()

                PlayerSleepTimerControl()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .zIndex(3)
    }

    private var airPlayButton: some View {
        AirPlayButtonView()
            .platformPrimaryTint()
            .esaForeground(.primary)
            .frame(width: 44, height: 44)
            .glassEffect(.regular, in: Circle())
            .accessibilityLabel("AirPlay")
            .accessibilityHint("Choose an audio output device")
            .help("Choose where audio plays")
    }
}

struct PlayerPlaybackSpeedControl: View {
    @Bindable private var player = Player.shared
    @State private var currentAudioSettings: PodcastSettings?

    var body: some View {
        playbackSpeedButton
            .sheet(item: $currentAudioSettings) { settings in
                audioSpeedSettingsSheet(settings: settings)
            }
    }

    private var playbackSpeedButton: some View {
        Button {
            PlayerOpeningPerformance.beginInteraction(.speedSheet)
            currentAudioSettings = player.audioSpeedSettingsModel()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "gauge.with.dots.needle.50percent")
                Text(playbackSpeedButtonTitle)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Playback Speed")
        .accessibilityValue(playbackSpeedButtonTitle)
        .accessibilityHint("Opens playback speed controls")
        .help("Change how fast episodes play")
        .accessibilityInputLabels([Text("Playback Speed"), Text("Speed")])
    }

    private var playbackSpeedButtonTitle: String {
        player.playbackRate.formatted(.number.precision(.fractionLength(0...1))) + "x"
    }

    private func audioSpeedSettingsSheet(settings: PodcastSettings) -> some View {
        NavigationStack {
            Form {
                AudioSpeedSettingsSection(
                    settings: settings,
                    scope: .currentPlayback,
                    onChange: { player.applyAudioSpeedSettings(settings) }
                )
            }
            .navigationTitle("Audio & Speed")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .platformSheetDoneButton()
        }
        .onAppear { PlayerOpeningPerformance.interactionVisible(.speedSheet) }
        .presentationDragIndicator(.visible)
        .presentationDetents([.medium, .large])
    }
}

struct PlayerMaxPlayPositionButton: View {
    private var player: Player { .shared }
    private let furthestPositionTip = FurthestPositionTip()

    var body: some View {
        if let maxPlay = player.currentEpisode?.metaData?.maxPlayposition,
           maxPlay - 5 > player.currentEpisode?.metaData?.playPosition ?? 0 {
            button(maxPlay: maxPlay)
        }
    }

    private func button(maxPlay: Double) -> some View {
        Button {
            furthestPositionTip.invalidate(reason: .actionPerformed)
            Task { await player.jumpTo(time: maxPlay) }
        } label: {
            Label("Max play position", systemImage: "forward.end.alt.fill")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Jump to max play position")
        .accessibilityHint("Jumps to the furthest point you have listened to in this episode")
        .help("Jump to the furthest point you've listened to")
        .popoverTip(furthestPositionTip)
    }
}

struct PlayerSleepTimerControl: View {
    private var player: Player { .shared }
    @State private var showSleepTimerSettings = false

    var body: some View {
        sleepTimerButton
            .sheet(isPresented: $showSleepTimerSettings) {
                PlayerSleepTimerSheet()
                    .platformSheetDoneButtonInStack(title: "Sleep Timer")
            }
    }

    private var sleepTimerButton: some View {
        Button {
            PlayerOpeningPerformance.beginInteraction(.sleepSheet)
            showSleepTimerSettings = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isTimerActive ? "moon.zzz.fill" : "zzz")
                    .tint(isTimerActive ? .accent : .primary)
                if let status = activeStatusText {
                    Text(status)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(.accent)
                }
            }
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Sleep Timer")
        .accessibilityValue(sleepTimerAccessibilityValue)
        .accessibilityHint("Opens sleep timer controls")
        .help("Stop playback after a set time or at the end of the episode")
        .accessibilityInputLabels([Text("Sleep Timer"), Text("Timer")])
    }

    private var isTimerActive: Bool {
        player.remainingTime != nil || player.stopAfterEpisode || player.isStopAfterChapterEnabled
    }

    /// Compact visible status next to the icon; nil when no timer runs.
    /// Chapter countdowns are media time (shown at the current speed, so
    /// real time is shorter); episode end has no invented countdown.
    private var activeStatusText: String? {
        if player.isStopAfterChapterEnabled {
            let media = player.remainingTime ?? 0
            let rate = max(Double(player.playbackRate), 0.1)
            let text = Duration.seconds(media / rate).formatted(.units(width: .narrow, maximumUnitCount: 2))
            return String(localized: "Chapter end \(text)")
        }
        if let remaining = player.remainingTime {
            return Duration.seconds(remaining).formatted(.units(width: .narrow, maximumUnitCount: 2))
        }
        if player.stopAfterEpisode {
            return String(localized: "Episode end")
        }
        return nil
    }

    private var sleepTimerAccessibilityValue: String {
        if player.isStopAfterChapterEnabled {
            let title = player.stopAfterChapterTitle ?? String(localized: "current chapter")
            let countdown = Duration.seconds(player.remainingTime ?? 0).formatted(.units(width: .wide))
            return String(localized: "Stop at end of \(title), in \(countdown)")
        }
        if let remaining = player.remainingTime {
            return Duration.seconds(remaining).formatted(.units(width: .wide))
        }

        if player.stopAfterEpisode {
            return String(localized: "Stop after this episode")
        }

        return String(localized: "Off")
    }
}

private struct PlayerSleepTimerSheet: View {
    @Bindable private var player = Player.shared
    /// Computed once per presentation: the options are expensive and must not
    /// be rebuilt on every countdown tick.
    @State private var chapterOptions: [ChapterSleepTimerOption] = []

    var body: some View {
        List {
            SleepTimerStatusSection()
            SleepTimerRestartSection()

            Section("Timed sleep") {
                SleepTimerView()

                Toggle("Stop after this episode", isOn: $player.stopAfterEpisode)
            }

            Section {
                Toggle("Restart After It Ends", isOn: $player.restartsSleepTimerAfterEnd)
            } footer: {
                Text("The timer waits while playback is paused. When it has ended, the same timer can start again the next time you play something.")
            }

            Section("Stop after chapter") {
                if chapterOptions.isEmpty {
                    Text("No current or upcoming chapter has a known end time.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(chapterOptions) { option in
                        SleepTimerChapterRow(option: option)
                    }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .task { chapterOptions = player.chapterSleepTimerOptions }
        .onAppear { PlayerOpeningPerformance.interactionVisible(.sleepSheet) }
#if os(iOS)
        .presentationDetents([.medium, .large])
#endif
    }
}

/// Own view so the per-second countdown only redraws this section.
private struct SleepTimerStatusSection: View {
    private var player: Player { .shared }

    var body: some View {
        let isActive = player.isStopAfterChapterEnabled || player.remainingTime != nil || player.stopAfterEpisode
        Section {
            if player.isStopAfterChapterEnabled {
                HStack {
                    Label("Stop at end of \(player.stopAfterChapterTitle ?? "chapter")", systemImage: "bookmark")
                    Spacer()
                    Text(Duration.seconds(player.remainingTime ?? 0).formatted(.units(width: .narrow)))
                        .monospacedDigit()
                        .accessibilityLabel("Time remaining")
                }
                .accessibilityElement(children: .combine)
            }
            if isActive {
                Button("Off / Cancel sleep timer", systemImage: "xmark.circle", role: .destructive) {
                    player.cancelSleepTimer()
                }
                .accessibilityHint("Turns off timed, chapter, and episode-end sleep modes")
            } else {
                Text("Choose a duration, chapter, or episode end. Selecting one replaces the active sleep mode.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SleepTimerRestartSection: View {
    private var player: Player { .shared }

    var body: some View {
        if player.isStopAfterChapterEnabled == false,
           player.remainingTime == nil,
           player.stopAfterEpisode == false,
           player.canRestartLastSleepTimer {
            Section("Recent timer") {
                Button("Restart Last Timer", systemImage: "arrow.clockwise.circle") {
                    _ = player.restartLastSleepTimer()
                }
                .accessibilityValue(player.lastSleepTimerSummary ?? "")
                .accessibilityHint("Restores the last sleep timer setting")
            }
        }
    }
}

private struct SleepTimerChapterRow: View {
    private var player: Player { .shared }
    let option: ChapterSleepTimerOption

    var body: some View {
        let isSelected = player.isSelectedChapter(option)
        Button {
            _ = player.stopAfterChapter(option)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(option.title)
                            .lineLimit(2)
                        if option.isCurrent {
                            Text("Current")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(Duration.seconds(option.start).formatted(.units(width: .narrow)))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.isCurrent ? String(localized: "\(option.title), current chapter") : option.title)
        .accessibilityValue(isSelected ? "Selected" : "Starts at \(Duration.seconds(option.start).formatted(.units(width: .wide)))")
        .accessibilityHint("Stops playback at the end of this chapter")
    }
}

struct PlayerMediaView: View {
    let player: AVPlayer
    let isVideo: Bool
    let artworkImage: UIImage?

    var body: some View {
        Group {
            if isVideo {
                NativeVideoPlayerView(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel(Text(verbatim: "Video player"))
            } else if let artworkImage {
                Image(uiImage: artworkImage)
                    .resizable()
                    .scaledToFit()
            } else {
                Rectangle()
                    .fill(Color.accent)
                    .overlay {
                        Image(systemName: "photo")
                            .font(.largeTitle)
                            .esaForeground(.secondary)
                    }
            }
        }
    }
}

private struct NativeVideoPlayerView: View {
    let player: AVPlayer

    var body: some View {
        VideoPlayer(player: player)
    }
}

#if os(iOS) || os(visionOS)
extension View {
    /// Clip export for the current episode. Attach it outside a row of icon
    /// buttons: the sheet inherits their button and label styles.
    func clipExportSheet(isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) {
            let player = Player.shared
            if let episode = player.currentEpisode, let audioURL = player.currentPlaybackURL {
                AudioClipExportView(
                    title: episode.title,
                    episodeURL: episode.url,
                    episodeLink: episode.link,
                    audioURL: audioURL,
                    isVideo: player.currentPlaybackIsVideo,
                    coverImageURL: episode.imageURL,
                    fallbackCoverImageURL: episode.podcast?.imageURL,
                    playPosition: player.playPosition,
                    duration: episode.duration ?? 60
                )
#if os(visionOS)
                // The default sheet height cuts off the trim controls.
                .frame(minWidth: 560, minHeight: 760)
#endif
            } else {
                EmptyView()
            }
        }
    }
}
#endif

struct PlayerPrimaryTransportControlsView: View {
    @Bindable private var player = Player.shared
    var includeBookmark: Bool = false
    /// `.vertical` stacks the same controls for the iPhone Duo vertical bar
    /// (clip, skip back, play/pause, skip forward, bookmark from top to bottom,
    /// matching their left-to-right order in the horizontal row).
    var axis: Axis = .horizontal
    @ScaledMetric(relativeTo: .body) private var centerControlsSpacing: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var verticalControlsSpacing: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var skipIconOpticalOffset: CGFloat = 2
    @ScaledMetric(relativeTo: .body) private var playIconOpticalOffset: CGFloat = 2
    @State private var showClipExport = false
    @State private var bookmarkError: String?

    var body: some View {
        Group {
            switch axis {
            case .horizontal: horizontalLayout
            case .vertical: verticalLayout
            }
        }
        .zIndex(3)
        .onChange(of: player.isPlaying) {
            PlayerOpeningPerformance.interactionVisible(.playPause)
        }
        .alert("Couldn’t Save Bookmark", isPresented: Binding(
            get: { bookmarkError != nil },
            set: { if !$0 { bookmarkError = nil } }
        )) {
        } message: {
            Text(bookmarkError ?? "")
        }
    }

    private var horizontalLayout: some View {
        ZStack {
            HStack(spacing: centerControlsSpacing) {
                skipBackButton.frame(width: 50)
                playPauseButton.frame(width: 80)
                skipForwardButton.frame(width: 50)
            }

            HStack {
#if os(iOS) || os(visionOS)
                clipButton.frame(height: 30)
#endif
                Spacer()
                if includeBookmark {
                    bookmarkButton.frame(height: 30)
                }
            }
        }
        .frame(height: 50)
    }

    private var verticalLayout: some View {
        VStack(spacing: verticalControlsSpacing) {
#if os(iOS) || os(visionOS)
            clipButton.frame(width: 30, height: 30)
#endif
            skipBackButton.frame(width: 44, height: 44)
            playPauseButton.frame(width: 60, height: 60)
            skipForwardButton.frame(width: 44, height: 44)
            if includeBookmark {
                bookmarkButton.frame(width: 30, height: 30)
            }
        }
    }

    private var skipBackButton: some View {
        Button(action: {
            PlayerOpeningPerformance.noteInteraction()
            player.skipback()
        }) {
            Label {
                Text("Skip Back")
            } icon: {
                Image(systemName: player.skipBackStep.triangleBackString)
                    .resizable()
                    .scaledToFit()
                    .offset(y: -skipIconOpticalOffset)
            }
            .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Skip back \(player.skipBackStep.rawValue) seconds")
        .accessibilityHint("Moves playback backward by \(player.skipBackStep.rawValue) seconds")
        .help("Go back \(player.skipBackStep.rawValue) seconds")
        .accessibilityInputLabels([Text("Skip Back"), Text("Back \(player.skipBackStep.rawValue) seconds")])
    }

    private var playPauseButton: some View {
        Button(action: {
            PlayerOpeningPerformance.beginInteraction(.playPause)
            if player.isPlaying {
                player.pause()
            } else {
                player.play()
            }
        }) {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .resizable()
                .scaledToFit()
                .padding(5)
                .offset(x: player.isPlaying ? 0 : playIconOpticalOffset )
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(player.isPlaying ? "Pause Playback" : "Start playback")
        .accessibilityHint(player.isPlaying ? "Pauses the current episode" : "Starts playing the current episode")
        .accessibilityInputLabels([Text("Play"), Text("Pause"), Text("Playback")])
    }

    private var skipForwardButton: some View {
        Button(action: {
            PlayerOpeningPerformance.noteInteraction()
            player.skipforward()
        }) {
            Label {
                Text("Skip Forward")
            } icon: {
                Image(systemName: player.skipForwardStep.triangleForwardString)
                    .resizable()
                    .scaledToFit()
                    .offset(y: -skipIconOpticalOffset)
            }
            .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Skip forward \(player.skipForwardStep.rawValue) seconds")
        .accessibilityHint("Moves playback forward by \(player.skipForwardStep.rawValue) seconds")
        .help("Go forward \(player.skipForwardStep.rawValue) seconds")
        .accessibilityInputLabels([Text("Skip Forward"), Text("Forward \(player.skipForwardStep.rawValue) seconds")])
    }

#if os(iOS) || os(visionOS)
    private var clipButton: some View {
        Button(action: { showClipExport = true }) {
            Label {
                Text("Create audio clip")
            } icon: {
                Image(systemName: "scissors")
                    .resizable()
                    .scaledToFit()
            }
            .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .help("Share audio clip")
        .accessibilityLabel("Create audio clip")
        .accessibilityHint("Opens clip export for the current episode")
        .clipExportSheet(isPresented: $showClipExport)
    }
#endif

    private var bookmarkButton: some View {
        Button {
            Task {
                do { try await player.createBookmark() }
                catch { bookmarkError = error.localizedDescription }
            }
        } label: {
            Label {
                Text("Bookmark")
            } icon: {
                Image(systemName: "bookmark.fill")
                    .resizable()
                    .scaledToFit()
            }
            .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Add bookmark")
        .accessibilityHint("Saves the current playback position as a bookmark")
        .help("Save this moment to your bookmarks")
        .accessibilityInputLabels([Text("Bookmark"), Text("Add bookmark")])
    }
}

#Preview {
    let previewFeedURL = URL(string: "https://www.apple.com/podcasts/feed/id1491111222")!
    let previewPodcast = Podcast(feed: previewFeedURL)
    let previewEpisode = Episode(
        title: "Preview Episode",
        url: previewFeedURL,
        podcast: previewPodcast
    )
    let _: () = Player.shared.currentEpisode = previewEpisode

    return PlayerControllView()
        .modelContainer(for: PodcastSettings.self, inMemory: true, isAutosaveEnabled: true)
}
