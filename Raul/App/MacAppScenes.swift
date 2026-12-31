import SwiftData
import SwiftUI

enum AppWindowID {
    static let main = "main"
    static let player = "player"
    static let queue = "queue"
}

#if os(macOS) || targetEnvironment(macCatalyst)
#if os(macOS)
import AppKit

/// Removes windows restored by older builds before SwiftUI starts updating
/// their view graphs. Auxiliary windows remain available through app commands,
/// but every fresh launch starts with only the primary app window.
@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        ModelContainerManager.startEagerContainerPreparation()
        ListenTogetherController.shared.startListening()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidFinishRestoringWindows(_:)),
            name: NSApplication.didFinishRestoringWindowsNotification,
            object: nil
        )
    }

    /// Closing the primary window must not tear down the process while the
    /// player or status item is still useful. Explicit Quit remains the normal
    /// termination path through NSApplication.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @objc
    private func applicationDidFinishRestoringWindows(_ notification: Notification) {
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didFinishRestoringWindowsNotification,
            object: nil
        )

        let application = notification.object as? NSApplication ?? NSApplication.shared
        let auxiliaryWindowTitles = Set([
            String(localized: "Now Playing"),
            String(localized: "Settings")
        ])
        for window in application.windows where
            window.isVisible &&
            window.level == .normal &&
            auxiliaryWindowTitles.contains(window.title) {
            window.isRestorable = false
            window.close()
        }
    }
}
#endif

enum MacMenuBarPlayerPreferenceKeys {
    static let isEnabled = "MacMenuBarPlayer.isEnabled"
}

enum MacMenuBarPlayerSupport {
    /// The menu-bar scene is supported on every macOS version targeted by the
    /// app. Its content is deliberately kept value-oriented so macOS 27 does
    /// not observe the high-frequency player graph while updating the status
    /// item.
    static var isAvailable: Bool {
        true
    }
}

struct MacPlayerWindowContent: View {
    var body: some View {
        NavigationStack {
            PlayerView(fullSize: true)
                .navigationTitle("Now Playing")
        }
#if os(macOS)
        .frame(minWidth: 720, minHeight: 520)
#else
        .frame(minWidth: 520, minHeight: 560)
#endif
    }
}

struct MacMenuBarLabel: View {
    let isPlayerReady: Bool

    var body: some View {
        Image(systemName: "waveform")
            .accessibilityLabel(isPlayerReady ? "Up Next player" : "Up Next is starting")
    }
}

struct MacMenuBarPlayerView: View {
    let openSettings: () -> Void
    @AppStorage(MacMenuBarPlayerPreferenceKeys.isEnabled)
    private var isMenuBarPlayerEnabled = true
    @State private var hasLoadedPlayerContent = false

    var body: some View {
        Group {
            if hasLoadedPlayerContent {
                MacMenuBarPlayerContent(
                    openSettings: openSettings,
                    hideMenuBarPlayer: {
                        isMenuBarPlayerEnabled = false
                    }
                )
            } else {
                ProgressView()
                    .frame(width: 320, height: 180)
                    .accessibilityLabel("Loading player")
            }
        }
        .onAppear {
            // MenuBarExtra may construct its scene before the popover is
            // opened. Keep SwiftData queries, artwork and playback controls
            // out of that initial status-item update.
            hasLoadedPlayerContent = true
        }
    }
}

private struct MacMenuBarPlayerContent: View {
    @Environment(\.openWindow) private var openWindow
    @State private var playerSnapshot = MacMenuBarPlayerSnapshot.empty

    let openSettings: () -> Void
    let hideMenuBarPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            MacCompactPlayerView(
                snapshot: playerSnapshot,
                onSeek: { Player.shared.progress = $0 }
            ) {
                MacMenuBarActionsMenu(
                    openSettings: openSettings,
                    hideMenuBarPlayer: hideMenuBarPlayer,
                    snapshot: playerSnapshot
                )
            }
            .padding(16)

            Divider()

            MacSelectedPlaylistView(snapshot: playerSnapshot)
                .frame(maxHeight: .infinity)

            Divider()

            HStack {
                Button("Open Up Next") {
                    openWindow(id: AppWindowID.main)
                    NSApplication.shared.activate()
                }
                Spacer()
                Button("Open Player") {
                    openWindow(id: AppWindowID.player)
                    NSApplication.shared.activate()
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 360, height: 560)
        .fixedSize(horizontal: true, vertical: true)
        .task {
            while Task.isCancelled == false {
                playerSnapshot = .current()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
}

/// A compact value snapshot for the menu-bar surface. Keeping the model and
/// player out of this view's stored properties prevents playback ticks and
/// SwiftData faults from invalidating the MenuBarExtra scene itself.
private struct MacMenuBarPlayerSnapshot: Equatable, Sendable {
    let episode: EpisodeSummary?
    let isPlaying: Bool
    let progress: Double
    let playPosition: Double
    let remaining: Double?
    let playbackRate: Float
    let skipBackSystemName: String
    let skipForwardSystemName: String
    let remoteSkipBackUsesChapter: Bool
    let remoteSkipForwardUsesChapter: Bool
    let hasChapters: Bool

    static let empty = MacMenuBarPlayerSnapshot(
        episode: nil,
        isPlaying: false,
        progress: 0,
        playPosition: 0,
        remaining: nil,
        playbackRate: 1,
        skipBackSystemName: "gobackward.15",
        skipForwardSystemName: "goforward.30",
        remoteSkipBackUsesChapter: false,
        remoteSkipForwardUsesChapter: false,
        hasChapters: false
    )

    @MainActor
    static func current() -> MacMenuBarPlayerSnapshot {
        let player = Player.shared
        return MacMenuBarPlayerSnapshot(
            episode: player.currentEpisode?.summary,
            isPlaying: player.isPlaying,
            progress: player.progress,
            playPosition: player.playPosition,
            remaining: player.remaining,
            playbackRate: player.playbackRate,
            skipBackSystemName: player.remoteSkipBackUsesChapter
                ? "backward.end.fill"
                : player.skipBackStep.triangleBackString,
            skipForwardSystemName: player.remoteSkipForwardUsesChapter
                ? "forward.end.fill"
                : player.skipForwardStep.triangleForwardString,
            remoteSkipBackUsesChapter: player.remoteSkipBackUsesChapter,
            remoteSkipForwardUsesChapter: player.remoteSkipForwardUsesChapter,
            hasChapters: player.chapterTimeline.isEmpty == false
        )
    }
}

private struct MacMenuBarActionsMenu: View {
    @Environment(\.dismiss) private var dismiss
    @State private var bookmarkError: String?

    let openSettings: () -> Void
    let hideMenuBarPlayer: () -> Void
    let snapshot: MacMenuBarPlayerSnapshot

    var body: some View {
        Menu {
            Button("Add Bookmark", systemImage: "bookmark") {
                Task {
                    do { try await Player.shared.createBookmark() }
                    catch { bookmarkError = error.localizedDescription }
                }
            }
            .disabled(snapshot.episode == nil)

            Divider()

            Button("Restart Current Chapter", systemImage: "backward.end") {
                Task {
                    await Player.shared.skipToChapterStart()
                }
            }
            .disabled(snapshot.hasChapters == false)

            Button("Previous Chapter", systemImage: "backward.end.fill") {
                Task {
                    await Player.shared.skipToPreviousChapter()
                }
            }
            .disabled(snapshot.hasChapters == false)

            Button("Next Chapter", systemImage: "forward.end.fill") {
                Task {
                    await Player.shared.skipToNextChapter()
                }
            }
            .disabled(snapshot.hasChapters == false)

            Menu("Playback Speed", systemImage: "speedometer") {
                ForEach(PlaybackSpeedPreset.all, id: \.self) { speed in
                    Button {
                        Player.shared.playbackRate = speed
                    } label: {
                        if isSelected(speed) {
                            Label(PlaybackSpeedPreset.label(speed), systemImage: "checkmark")
                        } else {
                            Text(PlaybackSpeedPreset.label(speed))
                        }
                    }
                }
            }
            .disabled(snapshot.episode == nil)

            Divider()

            Button("Settings…", systemImage: "gearshape", action: openSettings)

            Button("Hide Menu Bar Player", systemImage: "menubar.dock.rectangle") {
                // Close the popover before changing MenuBarExtra insertion.
                // Mutating the scene binding while its content is being torn
                // down is one of the paths that can feed macOS 27's update
                // loop.
                dismiss()
                Task { @MainActor in
                    await Task.yield()
                    hideMenuBarPlayer()
                }
            }
        } label: {
            Label("Actions", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More playback actions")
        .alert("Couldn’t Save Bookmark", isPresented: Binding(
            get: { bookmarkError != nil },
            set: { if !$0 { bookmarkError = nil } }
        )) {
            Button("OK", role: .cancel) { bookmarkError = nil }
        } message: {
            Text(bookmarkError ?? "")
        }
    }

    private func isSelected(_ speed: Float) -> Bool {
        abs(snapshot.playbackRate - speed) < 0.01
    }
}

private struct MacCompactPlayerView<Actions: View>: View {
    let snapshot: MacMenuBarPlayerSnapshot
    let onSeek: (Double) -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        Group {
            if let episode = snapshot.episode {
                VStack(spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        MacEpisodeArtworkView(
                            summary: episode,
                            size: 64,
                            cornerRadius: 8
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(episode.title ?? String(localized: "Episode"))
                                .font(.headline)
                                .lineLimit(2)

                            Text(episode.podcast ?? "Podcast")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 0)

                        actions
                    }

                    VStack(spacing: 2) {
                        Slider(
                            value: Binding(
                                get: { snapshot.progress },
                                set: onSeek
                            ),
                            in: 0...1
                        )
                        .controlSize(.small)
                        .accessibilityLabel("Playback position")

                        HStack {
                            Text(formattedTime(snapshot.playPosition))
                            Spacer()
                            Text("-\(formattedTime(max(snapshot.remaining ?? 0, 0)))")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 28) {
                        Button {
                            Player.shared.remoteSkipBack()
                        } label: {
                            Image(systemName: snapshot.skipBackSystemName)
                        }
                        .help(snapshot.remoteSkipBackUsesChapter ? "Previous Chapter" : "Skip Back")

                        Button {
                            if snapshot.isPlaying {
                                Player.shared.pause()
                            } else {
                                Player.shared.play()
                            }
                        } label: {
                            Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title)
                                .contentTransition(.symbolEffect(.replace))
                                .frame(width: 28)
                        }
                        .help(snapshot.isPlaying ? "Pause" : "Play")

                        Button {
                            Player.shared.remoteSkipForward()
                        } label: {
                            Image(systemName: snapshot.skipForwardSystemName)
                        }
                        .help(snapshot.remoteSkipForwardUsesChapter ? "Next Chapter" : "Skip Forward")
                    }
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .buttonStyle(.borderless)
                }
            } else {
                ContentUnavailableView(
                    "Nothing Playing",
                    systemImage: "waveform",
                    description: Text("Choose an episode from the playlist below.")
                )
                .frame(maxWidth: .infinity, minHeight: 140)
            }
        }
    }

    private func formattedTime(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(Int(seconds.rounded()), 0)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainingSeconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%d:%02d", minutes, remainingSeconds)
    }
}

private struct MacSelectedPlaylistView: View {
    @Query(sort: [
        SortDescriptor(\Playlist.sortIndex, order: .forward),
        SortDescriptor(\Playlist.title, order: .forward)
    ])
    private var playlists: [Playlist]
    @Query(sort: \PlaylistEntry.order, order: .forward)
    private var playlistEntries: [PlaylistEntry]

    @AppStorage(PlaylistPreferenceKeys.selectedPlaylistID)
    private var storedPlaylistID = ""
    let snapshot: MacMenuBarPlayerSnapshot

    private var visiblePlaylists: [Playlist] {
        Playlist.manualVisibleSorted(playlists)
    }

    private var selectedPlaylist: Playlist? {
        if let selectedID = Playlist.resolvePlaylistID(from: storedPlaylistID),
           let selected = visiblePlaylists.first(where: { $0.id == selectedID }) {
            return selected
        }
        return visiblePlaylists.first(where: { $0.title == Playlist.defaultQueueTitle })
            ?? visiblePlaylists.first
    }

    private var upcomingEntries: [PlaylistEntry] {
        guard let selectedPlaylist else { return [] }
        let entries = playlistEntries.filter { $0.playlist?.id == selectedPlaylist.id }
        guard let currentURL = snapshot.episode?.url,
              let currentIndex = entries.firstIndex(where: { $0.episode?.url == currentURL }) else {
            return entries
        }
        return Array(entries.dropFirst(currentIndex + 1))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu {
                    ForEach(visiblePlaylists) { playlist in
                        Button {
                            storedPlaylistID = playlist.id.uuidString
                        } label: {
                            Label(playlist.displayTitle, systemImage: playlist.displaySymbolName)
                        }
                    }
                } label: {
                    Label(
                        selectedPlaylist?.displayTitle ?? Playlist.localizedQueueName,
                        systemImage: selectedPlaylist?.displaySymbolName
                            ?? Playlist.defaultQueueSymbolName
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()

                Spacer()

                Text("\(upcomingEntries.count) next")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)

            if upcomingEntries.isEmpty {
                ContentUnavailableView(
                    "Nothing Up Next",
                    systemImage: "text.line.last.and.arrowtriangle.forward",
                    description: Text("This playlist has no later episodes.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(upcomingEntries) { entry in
                    if let episode = entry.episode {
                        Button {
                            Task {
                                await Player.shared.playEpisode(episode.url)
                            }
                        } label: {
                            MacPlaylistEpisodeRow(episode: episode)
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                        .listRowInsets(.init(top: 0, leading: 8, bottom: 0, trailing: 8))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }
}

private struct MacPlaylistEpisodeRow: View {
    let episode: Episode
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            MacEpisodeArtworkView(
                episode: episode,
                size: 38,
                cornerRadius: 5
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title)
                    .lineLimit(1)

                Text(episode.displayPodcastTitle ?? episode.author ?? "Podcast")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isHovering {
                Image(systemName: "play.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isHovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .onHover { isHovering = $0 }
    }
}

struct MacEpisodeArtworkView: View {
    let artworkURL: URL?
    let size: CGFloat
    let cornerRadius: CGFloat
    var fallbackSystemImage = "photo"

    init(episode: Episode, size: CGFloat, cornerRadius: CGFloat, fallbackSystemImage: String = "photo") {
        self.artworkURL = episode.imageURL ?? episode.podcast?.imageURL
        self.size = size
        self.cornerRadius = cornerRadius
        self.fallbackSystemImage = fallbackSystemImage
    }

    init(summary: EpisodeSummary, size: CGFloat, cornerRadius: CGFloat, fallbackSystemImage: String = "photo") {
        self.artworkURL = summary.cover ?? summary.podcastCover
        self.size = size
        self.cornerRadius = cornerRadius
        self.fallbackSystemImage = fallbackSystemImage
    }

    @State private var artwork: UIImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.12)

            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .renderingMode(.original)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                Image(systemName: fallbackSystemImage)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
                    .padding(size * 0.22)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .fixedSize()
        .task(id: artworkURL) {
            guard let artworkURL else {
                artwork = nil
                return
            }
            artwork = await ImageLoaderAndCache.loadUIImage(from: artworkURL)
        }
    }

}
#endif
