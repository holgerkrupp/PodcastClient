#if os(macOS)
import SwiftData
import SwiftUI

/// The episode row of every Mac list: one compact, selectable line with small
/// artwork instead of the touch-sized card that iPhone and iPad use. Commands
/// live in the row's More menu and in the list's context menu.
struct MacEpisodeRow: View {
    let episode: Episode
    let actionContext: EpisodeRowActionContext
    let usesLivePlaybackProgress: Bool

    @Environment(DownloadedFilesManager.self) private var fileManager
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Query(filter: PodcastSettingsView.defaultSettingsFilter) private var defaultSettings: [PodcastSettings]
    @State private var isHovering = false

    private var isCurrent: Bool {
        episode.url != nil && Player.shared.currentEpisodeURL == episode.url
    }

    private var isDownloaded: Bool {
        guard episode.source != .sideLoaded else { return true }
        guard let localFile = episode.localFile?.standardizedFileURL else { return false }
        return fileManager.downloadedFiles.contains(localFile)
    }

    var body: some View {
        HStack(spacing: 12) {
            MacEpisodeRowArtwork(episode: episode, isCurrent: isCurrent, isHovering: isHovering)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(episode.title)
                        .fontWeight(.medium)
                        .foregroundStyle(isCurrent && backgroundProminence != .increased ? Color.accent : Color.primary)
                        .lineLimit(1)
                        .help(episode.title)

                    if let typeBadge {
                        Text(typeBadge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: .rect(cornerRadius: 4))
                    }
                }

                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            MacEpisodeRowStatus(episode: episode, isDownloaded: isDownloaded)

            MacEpisodeRowTime(
                episode: episode,
                settings: defaultSettings.first,
                usesLivePlaybackProgress: usesLivePlaybackProgress || isCurrent
            )

            Menu {
                MacEpisodeActions(episodes: [episode], actionContext: actionContext)
            } label: {
                Label("More", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .accessibilityLabel("More episode actions")
        }
        .padding(.vertical, 6)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
        .modifier(EpisodeReferenceLoader(episode: episode))
    }

    private var subtitle: String {
        [
            episode.displayPodcastTitle,
            episode.publishDate.map(Self.dateText)
        ]
        .compactMap { $0 }
        .filter { $0.isEmpty == false }
        .joined(separator: " · ")
    }

    /// "2 days ago" helps for a week. After that the date itself says more.
    private static func dateText(_ date: Date) -> String {
        abs(date.timeIntervalSinceNow) < 7 * 86_400
            ? date.formatted(.relative(presentation: .named))
            : date.formatted(date: .abbreviated, time: .omitted)
    }

    private var typeBadge: String? {
        switch episode.type {
        case .trailer: String(localized: "Trailer")
        case .bonus: String(localized: "Bonus")
        case .full, .unknown, nil: nil
        }
    }
}

/// Artwork that turns into the play button under the pointer and shows the
/// playing state otherwise.
private struct MacEpisodeRowArtwork: View {
    let episode: Episode
    let isCurrent: Bool
    let isHovering: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let isPlaying = isCurrent && Player.shared.isPlaying

        Button {
            MacEpisodeCommands.togglePlayback(of: episode)
        } label: {
            CoverImageView(
                episode: episode,
                maxPixelSize: 160,
                loadDelay: EpisodeRowArtworkPolicy.foregroundLoadDelay,
                cornerRadius: 6
            )
            .frame(width: 44, height: 44)
            .overlay {
                if isHovering || isCurrent {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(.black.opacity(0.45))
                        if isHovering {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        } else {
                            Image(systemName: isPlaying ? "waveform" : "waveform.low")
                                .symbolEffect(
                                    .variableColor.iterative,
                                    options: reduceMotion ? .nonRepeating : .repeat(.continuous),
                                    isActive: isPlaying && scenePhase == .active
                                )
                        }
                    }
                    .font(.title3)
                    .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .help(isPlaying ? "Pause" : "Play")
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }
}

/// What the episode offers and where its audio is. A running download shows
/// its progress and controls here.
private struct MacEpisodeRowStatus: View {
    @Environment(\.deviceUIStyle) private var deviceStyle
    let episode: Episode
    let isDownloaded: Bool

    var body: some View {
        let entry = episode.url.map { EpisodeReferenceAvailabilityStore.shared.entry(for: $0) }
        let availability = entry?.availability ?? EpisodeReferenceAvailability()
        let download = episode.url.map { EpisodeDownloadPresentationStore.shared.entry(for: $0) }

        HStack(spacing: 8) {
            if availability.hasBookmarks {
                Image(systemName: "bookmark.fill")
                    .help("Has bookmarks")
                    .accessibilityLabel("Has bookmarks")
            }
            if availability.hasTranscript {
                Image(systemName: "quote.bubble")
                    .help("Has transcript")
                    .accessibilityLabel("Has transcript")
            }
            if availability.hasChapters {
                Image(systemName: "list.bullet")
                    .help("Has chapters")
                    .accessibilityLabel("Has chapters")
            }
            if download?.isStarting == true || download?.isRemoving == true || download?.item != nil {
                DownloadControllView(episode: episode, showDelete: false, presentation: .rowInline)
            } else if isDownloaded {
                Image(systemName: deviceStyle.sfSymbolName)
                    .help("Downloaded")
                    .accessibilityLabel("Downloaded")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

private struct MacEpisodeRowTime: View {
    let episode: Episode
    let settings: PodcastSettings?
    let usesLivePlaybackProgress: Bool

    var body: some View {
        let projection = settings.flatMap { episode.playbackTimeProjection(settings: $0) }
        let remaining = projection?.remaining ?? episode.displayRemainingTime
        let total = projection?.total ?? episode.duration ?? 0
        let progress = min(max(displayedProgress, 0), 1)

        VStack(alignment: .trailing, spacing: 4) {
            if episode.metaData?.completionDate != nil {
                Label("Played", systemImage: "checkmark")
            } else if let remaining, remaining > 0, remaining != total {
                Text("\(Self.text(remaining)) remaining")
            } else if total > 0 {
                Text(Self.text(total))
            }

            if progress > 0.005, episode.metaData?.completionDate == nil {
                Capsule()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(.tint)
                            .frame(width: 72 * progress)
                    }
                    .frame(width: 72, height: 3)
                    .accessibilityHidden(true)
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(width: 128, alignment: .trailing)
    }

    private var displayedProgress: Double {
        let progress = usesLivePlaybackProgress && Player.shared.currentEpisodeURL == episode.url
            ? Player.shared.progress
            : episode.displayProgress
        return progress.isFinite ? progress : 0
    }

    private static func text(_ seconds: Double) -> String {
        // Seconds only matter for episodes shorter than a minute.
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .narrow))
    }
}

private struct EpisodeReferenceLoader: ViewModifier {
    let episode: Episode

    func body(content: Content) -> some View {
        content.task(id: episode.url) {
            guard let url = episode.url, let container = episode.modelContext?.container else { return }
            let store = EpisodeReferenceAvailabilityStore.shared
            store.loadIfNeeded(store.entry(for: url), episodeID: episode.persistentModelID, container: container)
        }
    }
}
#endif
