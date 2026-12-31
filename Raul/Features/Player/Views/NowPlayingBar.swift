import SwiftData
import SwiftUI

#if os(macOS) || os(iOS) || os(visionOS)

/// Playback controls floating over the current page on Mac and iPad, and below
/// the window on Vision Pro. On the Mac the position can be changed here;
/// elsewhere the bar only shows it, so a tap meant for the player never seeks.
struct NowPlayingBar: View {
    @Environment(\.openPlayer) private var openPlayer
    @State private var width: CGFloat = 0
    private var player: Player { .shared }

    var body: some View {
        if let episode = player.currentEpisode {
            HStack(spacing: Self.spacing) {
                TransportButtons()

                nowPlaying(episode)

                if let undo = player.skipProtectionUndo {
                    Button("Undo skip", systemImage: "arrow.uturn.backward") {
                        Task { await player.undoSkipProtection(undoID: undo.id) }
                    }
                    .help("Returns to the previous playback position")
                }

                if showsOptions {
                    HStack(spacing: Self.optionSpacing) {
                        PlaybackSpeedMenu()
                        SleepTimerMenu()
#if !os(visionOS)
                        AirPlayButtonView()
                            .frame(width: Self.airPlaySide, height: Self.airPlaySide)
                            .help("Choose where audio plays")
#endif
#if os(macOS)
                        Button("Open Player", systemImage: "rectangle.portrait.and.arrow.forward") { openPlayer() }
                            .help("Open Player")
#endif
                    }
#if os(iOS)
                    .tint(.primary)
#endif
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, Self.verticalPadding)
            .frame(maxWidth: 860)
            // Tinted, so the text stays readable over bright covers.
            .glassEffect(.regular.tint(Self.background.opacity(0.7)), in: .capsule)
#if !os(visionOS)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
#endif
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Now Playing")
        }
    }

#if os(macOS)
    private static let spacing: CGFloat = 14
    private static let optionSpacing: CGFloat = 10
    private static let airPlaySide: CGFloat = 22
    private static let verticalPadding: CGFloat = 8
    private static let background = Color(nsColor: .windowBackgroundColor)
    private let showsOptions = true

    private func nowPlaying(_ episode: Episode) -> some View {
        HStack(spacing: Self.spacing) {
            Button { openPlayer() } label: {
                CoverImageView(episode: episode, maxPixelSize: 160, cornerRadius: 6)
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)
            .help("Open Player")
            .accessibilityLabel("Open Player")

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(episode.title)
                        .fontWeight(.medium)
                    Text(episode.displayPodcastTitle ?? episode.author ?? "")
                        .foregroundStyle(.secondary)
                        .layoutPriority(-1)
                }
                .font(.callout)
                .lineLimit(1)

                NowPlayingScrubber()
            }
            .frame(maxWidth: .infinity)
        }
    }
#else
    private static let spacing: CGFloat = 8
    private static let optionSpacing: CGFloat = 4
    private static let airPlaySide: CGFloat = 44
    private static let verticalPadding: CGFloat = 6
    private static let background = Color(uiColor: .systemBackground)

    /// Beside a sidebar in a small window the title needs the room.
    private var showsOptions: Bool { width >= 620 }

    private func nowPlaying(_ episode: Episode) -> some View {
        Button { openPlayer() } label: {
            HStack(spacing: 12) {
                CoverImageView(episode: episode, maxPixelSize: 160, cornerRadius: 6)
                    .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(episode.title)
                        .font(.subheadline.weight(.medium))
                    Text(episode.displayPodcastTitle ?? episode.author ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    NowPlayingProgress()
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Open Player")
    }
#endif
}

#if !os(macOS)
/// Only this view follows the playback position.
private struct NowPlayingProgress: View {
    private var player: Player { .shared }

    var body: some View {
        if player.isLivePlayback {
            Label(player.livePlaybackState.label, systemImage: "dot.radiowaves.left.and.right")
                .labelStyle(.titleAndIcon)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ProgressView(value: min(max(player.progress, 0), 1))
                .accessibilityLabel("Playback position")
                .accessibilityValue(PlaybackTimeText.text(player.playPosition))
        }
    }
}
#endif

struct TransportButtons: View {
    private var player: Player { .shared }
    var isLarge = false

#if os(macOS)
    private static let spacing: CGFloat = 12
#else
    private static let spacing: CGFloat = 0
#endif

    var body: some View {
        HStack(spacing: isLarge ? 26 : Self.spacing) {
            Button { player.skipback() } label: {
                Image(systemName: player.skipBackStep.triangleBackString)
                    .font(isLarge ? .title2 : .body)
                    .touchTarget()
            }
            .help("Go back \(player.skipBackStep.rawValue) seconds")
            .accessibilityLabel("Skip back \(player.skipBackStep.rawValue) seconds")

            Button {
                if player.isPlaying { player.pause() } else { player.play() }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(isLarge ? .largeTitle : .title2)
                    .contentTransition(.symbolEffect(.replace))
                    // Both symbols keep one width, so the row does not shift.
                    .frame(width: isLarge ? 40 : 24)
                    .touchTarget()
            }
            .help(player.isPlaying ? "Pause" : "Play")
            .accessibilityLabel(player.isPlaying ? "Pause Playback" : "Start playback")

            Button { player.skipforward() } label: {
                Image(systemName: player.skipForwardStep.triangleForwardString)
                    .font(isLarge ? .title2 : .body)
                    .touchTarget()
            }
            .help("Go forward \(player.skipForwardStep.rawValue) seconds")
            .accessibilityLabel("Skip forward \(player.skipForwardStep.rawValue) seconds")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
    }
}

#if os(macOS)
/// Position, slider and remaining time on one line. Only this view follows
/// the playback position.
private struct NowPlayingScrubber: View {
    @Bindable private var player = Player.shared
    @Query(filter: #Predicate<PodcastSettings> { $0.title == "de.holgerkrupp.podbay.queue" })
    private var globalSettings: [PodcastSettings]

    var body: some View {
        if player.isLivePlayback {
            Label(player.livePlaybackState.label, systemImage: "dot.radiowaves.left.and.right")
                .labelStyle(.titleAndIcon)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 8) {
                Text(PlaybackTimeText.text(player.playPosition))
                Slider(value: $player.progress, in: 0...1) { isEditing in
                    if isEditing {
                        player.beginSkipProtectionSeek()
                    } else {
                        player.endSkipProtectionSeek(at: player.progress)
                    }
                }
                .controlSize(.mini)
                .disabled(globalSettings.first?.enableInAppSlider == false)
                .accessibilityLabel("Playback position")
                .accessibilityValue(PlaybackTimeText.text(player.playPosition))
                Text("-\(PlaybackTimeText.text(player.remaining ?? 0))")
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }
}
#endif

struct PlaybackSpeedMenu: View {
    @Bindable private var player = Player.shared

    var body: some View {
        Menu {
            Picker("Playback Speed", selection: $player.playbackRate) {
                ForEach(PlaybackSpeedPreset.all, id: \.self) { speed in
                    Text(PlaybackSpeedPreset.label(speed)).tag(speed)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(PlaybackSpeedPreset.label(player.playbackRate))
                .monospacedDigit()
                .touchTarget()
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change how fast episodes play")
        .accessibilityLabel("Playback Speed")
        .accessibilityValue(PlaybackSpeedPreset.label(player.playbackRate))
    }
}

struct SleepTimerMenu: View {
    @Bindable private var player = Player.shared

    private var isActive: Bool {
        player.endDate != nil || player.stopAfterEpisode || player.isStopAfterChapterEnabled
    }

    var body: some View {
        Menu {
            SleepTimerMenuItems(player: player, isActive: isActive)
        } label: {
            Label("Sleep Timer", systemImage: isActive ? "moon.zzz.fill" : "moon.zzz")
                .labelStyle(.iconOnly)
                .touchTarget()
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(isActive ? Color.accent : Color.primary)
        .help("Stop playback after a set time or at the end of the episode")
    }
}

extension View {
    /// Gives a bare symbol a finger-sized area on iPad, and one that is easy to
    /// look at on Vision Pro.
    func touchTarget() -> some View {
#if os(macOS)
        return self
#elseif os(visionOS)
        // The borderless button style adds its own padding to reach 60 points.
        return frame(minWidth: 36, minHeight: 44).contentShape(.rect)
#else
        return frame(minWidth: 44, minHeight: 44).contentShape(.rect)
#endif
    }
}
#endif

enum PlaybackTimeText {
    static func text(_ seconds: Double) -> String {
        let seconds = seconds.isFinite ? max(seconds, 0) : 0
        return Duration.seconds(seconds).formatted(
            .time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)
        )
    }
}
