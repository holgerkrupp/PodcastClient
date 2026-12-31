#if os(macOS) || os(visionOS)
import SwiftData
import SwiftUI

/// Artwork and controls in the player window on Mac and Vision Pro.
struct PlayerControlColumn: View {
    let episode: Episode
    let contentAvailability: PlayerContentAvailability?
    let artworkSide: CGFloat

    @Environment(\.openPodcastSettings) private var openSettings
    @State private var bookmarkError: String?
    @State private var showsClipExport = false
    private var player: Player { .shared }

#if os(visionOS)
    private static let titleFont = Font.title2.weight(.semibold)
#else
    private static let titleFont = Font.title3.weight(.semibold)
#endif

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
                        .font(Self.titleFont)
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

                ColumnChapterControls(episode: episode, contentAvailability: contentAvailability)

                ChapterSkipSuggestionIsland(episode: episode) { podcast, suggestion in
                    openSettings(.suggestedChapterRule(for: podcast, suggestion: suggestion))
                }

                options
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
#if os(macOS)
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
#else
        .clipExportSheet(isPresented: $showsClipExport)
#endif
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

#if os(visionOS)
    /// Speed and sleep timer open their full sheets, so the icon styles stay
    /// on the other buttons.
    private var options: some View {
        HStack(spacing: 14) {
            PlayerPlaybackSpeedControl()
            PlayerMaxPlayPositionButton()
            PlayerSleepTimerControl()
            Group {
                Button("Create audio clip", systemImage: "scissors") { showsClipExport = true }
                    .disabled(player.currentPlaybackURL == nil)
                    .help("Share audio clip")
                bookmarkButton
                settingsButton
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
        }
    }
#else
    private var options: some View {
        HStack(spacing: 18) {
            PlaybackSpeedMenu()
            SleepTimerMenu()
            AirPlayButtonView()
                .frame(width: 24, height: 24)
                .help("Choose where audio plays")
            bookmarkButton
            settingsButton
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .font(.title3)
    }
#endif

    private var bookmarkButton: some View {
        Button("Add Bookmark", systemImage: "bookmark") {
            Task {
                do { try await player.createBookmark() }
                catch { bookmarkError = error.localizedDescription }
            }
        }
        .help("Save this moment to your bookmarks")
    }

    private var settingsButton: some View {
        Button("Playback Settings", systemImage: "slider.horizontal.3") {
            openSettings(.playback(for: episode.podcast))
        }
        .help("Playback Settings")
    }
}

/// Previous and next chapter around the title of the current one.
private struct ColumnChapterControls: View {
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
                Button {
                    Task { await player.skipToChapterStart() }
                } label: {
                    Label("Previous Chapter", systemImage: "backward.end.fill")
                        .touchTarget()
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

                Button {
                    Task { await player.skipToNextChapter() }
                } label: {
                    Label("Next Chapter", systemImage: "forward.end.fill")
                        .touchTarget()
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
