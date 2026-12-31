#if os(visionOS)
import SwiftData
import SwiftUI

/// The episode row on Vision Pro: artwork and text directly on the window's
/// glass, and the same buttons as the touch row beside the artwork instead of
/// below it.
struct VisionEpisodeRow: View {
    let episode: Episode
    let actionContext: EpisodeRowActionContext
    let showsControls: Bool
    let availability: EpisodeReferenceAvailability

    @Environment(\.deviceUIStyle) private var deviceStyle
    @Environment(DownloadedFilesManager.self) private var fileManager
    @Query(filter: PodcastSettingsView.defaultSettingsFilter) private var defaultSettings: [PodcastSettings]
    @ScaledMetric(relativeTo: .body) private var artworkSide: CGFloat = 116
    @ScaledMetric(relativeTo: .body) private var compactArtworkSide: CGFloat = 76

    private var isCurrent: Bool {
        episode.url != nil && Player.shared.currentEpisodeURL == episode.url
    }

    private var isDownloaded: Bool {
        guard episode.source != .sideLoaded else { return true }
        guard let localFile = episode.localFile?.standardizedFileURL else { return false }
        return fileManager.downloadedFiles.contains(localFile)
    }

    var body: some View {
        let side = showsControls ? artworkSide : compactArtworkSide
        HStack(alignment: .top, spacing: 20) {
            CoverImageView(
                episode: episode,
                maxPixelSize: CoverImageView.episodeRowMaxPixelSize,
                loadDelay: EpisodeRowArtworkPolicy.foregroundLoadDelay,
                cornerRadius: 12
            )
            .frame(width: side, height: side)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(episode.displayPodcastTitle ?? "")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let date = episode.publishDate {
                        Text(date.formatted(.relative(presentation: .named)))
                            .layoutPriority(1)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Text(episode.title)
                    .font(.headline)
                    .lineLimit(showsControls ? 2 : 1)

                HStack(spacing: 12) {
                    if isCurrent { VisionNowPlayingLabel() }
                    if let typeBadge { Text(typeBadge) }
                    // A narrow queue window keeps the time and drops the icons.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            time
                            status
                        }
                        time
                    }
                    // Not at the trailing edge, where it would sit too close
                    // to the button below it.
                    if showsControls {
                        DownloadControllView(
                            episode: episode,
                            showDelete: actionContext == .downloads,
                            presentation: .rowInline
                        )
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)

                if showsControls {
                    EpisodeRowControlsSlot(
                        episode: episode,
                        actionContext: actionContext,
                        controlsHeight: 44
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .padding(.vertical, 14)
        .contentShape(.rect)
    }

    private var time: some View {
        VisionEpisodeRowTime(episode: episode, settings: defaultSettings.first, isCurrent: isCurrent)
    }

    @ViewBuilder
    private var status: some View {
        if episode.metaData?.completionDate != nil {
            Image("custom.play.circle.badge.checkmark").accessibilityLabel("Played")
        } else if isDownloaded {
            Image(systemName: deviceStyle.sfSymbolName).accessibilityLabel("Downloaded")
        } else {
            Image(systemName: "cloud").accessibilityLabel("Not downloaded")
        }
        if availability.hasChapters {
            Image(systemName: "list.bullet").accessibilityLabel("Has chapters")
        }
        if availability.hasTranscript {
            Image(systemName: "quote.bubble").accessibilityLabel("Has transcript")
        }
        if availability.hasBookmarks {
            Image(systemName: "bookmark.fill").accessibilityLabel("Has bookmarks")
        }
    }

    private var typeBadge: String? {
        switch episode.type {
        case .trailer: String(localized: "Trailer")
        case .bonus: String(localized: "Bonus")
        case .full, .unknown, nil: nil
        }
    }
}

private struct VisionNowPlayingLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: Player.shared.isPlaying ? "waveform" : "waveform.low")
                .accessibilityHidden(true)
            Text(Player.shared.isPlaying ? "Now Playing" : "Paused")
        }
        .fontWeight(.semibold)
        .foregroundStyle(.primary)
        .fixedSize()
    }
}

/// Duration or remaining time, with a bar once the episode was started. Only
/// the current episode's row follows the playback position.
private struct VisionEpisodeRowTime: View {
    @Bindable var episode: Episode
    let settings: PodcastSettings?
    let isCurrent: Bool

    var body: some View {
        let projection = settings.flatMap { episode.playbackTimeProjection(settings: $0) }
        let total = projection?.total ?? episode.duration ?? 0
        let remaining = projection?.remaining ?? episode.displayRemainingTime ?? 0
        let showsRemaining = remaining > 0 && remaining != total
        let time = Duration.seconds(showsRemaining ? remaining : total).formatted(.units(width: .narrow))
        let progress = isCurrent ? Player.shared.progress : episode.displayProgress

        HStack(spacing: 12) {
            if progress.isFinite, progress > 0, progress < 1 {
                ProgressView(value: progress)
                    .frame(minWidth: 30, idealWidth: 90, maxWidth: 90)
                    .accessibilityHidden(true)
            }
            Text(showsRemaining ? String(localized: "\(time) remaining") : time)
                .monospacedDigit()
                .lineLimit(1)
                .layoutPriority(1)
        }
    }
}
#endif
