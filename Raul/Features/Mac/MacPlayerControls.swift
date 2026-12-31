#if os(macOS)
import SwiftData
import SwiftUI

/// The control column of the Mac's player window.
struct MacPlayerControls: View {
    let episode: Episode
    let contentAvailability: PlayerContentAvailability?
    let artworkSide: CGFloat

    @Environment(\.openPodcastSettings) private var openSettings
    @State private var bookmarkError: String?
    private var player: Player { .shared }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                PlayerMediaSurface(episodeURL: episode.url)
                    .aspectRatio(player.currentPlaybackIsVideo ? 16 / 9 : 1, contentMode: .fit)
                    .frame(maxWidth: artworkSide, maxHeight: artworkSide)
                    .clipShape(.rect(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
                    .padding(.bottom, 4)

                VStack(spacing: 3) {
                    Text(episode.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text(episode.displayPodcastTitle ?? episode.author ?? "")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .multilineTextAlignment(.center)

                PlayerPlaybackTimelineView()

                PlayerSkipProtectionUndoIsland()

                TransportButtons(isLarge: true)

                MacChapterControls(episode: episode, contentAvailability: contentAvailability)

                ChapterSkipSuggestionIsland(episode: episode) { podcast, suggestion in
                    openSettings(.suggestedChapterRule(for: podcast, suggestion: suggestion))
                }

                HStack(spacing: 18) {
                    PlaybackSpeedMenu()
                    SleepTimerMenu()
                    AirPlayButtonView()
                        .frame(width: 24, height: 24)
                        .help("Choose where audio plays")
                    Button("Add Bookmark", systemImage: "bookmark") {
                        Task {
                            do { try await player.createBookmark() }
                            catch { bookmarkError = error.localizedDescription }
                        }
                    }
                    .help("Save this moment to your bookmarks")
                    Button("Playback Settings", systemImage: "slider.horizontal.3") {
                        openSettings(.playback(for: episode.podcast))
                    }
                    .help("Playback Settings")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .font(.title3)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .background {
            // A soft wash of the cover, behind the controls only: transcript,
            // chapters and notes stay on a plain reading surface.
            BlurredCoverImageView(
                imageURL: episode.imageURL ?? episode.podcast?.imageURL,
                radius: 60,
                maxPixelSize: 512
            )
            .opacity(0.35)
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
        .alert("Couldn’t Save Bookmark", isPresented: Binding(
            get: { bookmarkError != nil },
            set: { if $0 == false { bookmarkError = nil } }
        )) {
        } message: {
            Text(bookmarkError ?? "")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback controls for \(episode.title)")
    }
}

/// Previous and next chapter around the title of the current one.
private struct MacChapterControls: View {
    @Environment(\.modelContext) private var modelContext
    let episode: Episode
    let contentAvailability: PlayerContentAvailability?
    private var player: Player { .shared }

    var body: some View {
        let hasPlaybackChapters = PlayerChapterRowPolicy.hasSelectablePlaybackChapters(
            for: episode.url,
            activeEpisodeURL: player.currentEpisodeURL,
            chapterCount: player.chapterTimeline.count,
            firstStart: player.chapterTimeline.first?.start
        )

        if PlayerChapterRowPolicy.hasChapterSelectionUI(
            availability: contentAvailability,
            episodeURL: episode.url,
            hasPlaybackChapters: hasPlaybackChapters
        ) {
            HStack(spacing: 8) {
                Button("Previous Chapter", systemImage: "backward.end.fill") {
                    Task { await player.skipToChapterStart() }
                }
                .help("Previous Chapter")

                VStack(spacing: 1) {
                    Text(title)
                        .lineLimit(1)
                        .help(title)
                    if let end = player.currentChapterSegment?.end {
                        Text("\(PlaybackTimeText.text(end - player.playPosition)) left in chapter")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)

                Button("Next Chapter", systemImage: "forward.end.fill") {
                    Task { await player.skipToNextChapter() }
                }
                .help("Next Chapter")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        } else {
            PlayerChapterRowGenerationSlot(
                episodeURL: episode.url,
                availability: contentAvailability,
                hasPlaybackChapters: hasPlaybackChapters,
                hidesChapterGeneration: false,
                modelContainer: modelContext.container
            )
        }

        PlayerSkipAdvertisementButton()
    }

    private var title: String {
        player.currentChapterSegment?.title
            ?? player.currentChapter?.displayTitle
            ?? String(localized: "Chapter")
    }
}
#endif
