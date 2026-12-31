#if os(macOS)
import AppKit
import SwiftData
import SwiftUI

/// Where a list's rows navigate to. Owned by the list, so the row's More menu
/// and the list's context menu open the same page.
@Observable
@MainActor
final class MacEpisodeListNavigation {
    var episode: Episode?
    var podcast: Podcast?
    /// Set by Inbox, whose own dismissal can be undone.
    @ObservationIgnored var dismissFromInbox: (([Episode]) -> Void)?
}

extension EnvironmentValues {
    @Entry var macEpisodeListNavigation: MacEpisodeListNavigation?
}

/// The commands for one or more episodes, shared by the row's More menu and
/// the context menu of the selection.
struct MacEpisodeActions: View {
    let episodes: [Episode]
    var actionContext: EpisodeRowActionContext = .none

    @Environment(\.modelContext) private var modelContext
    @Environment(\.episodeControlPlaylists) private var playlists
    @Environment(\.macEpisodeListNavigation) private var navigation
    @Environment(DownloadedFilesManager.self) private var fileManager

    var body: some View {
        let container = modelContext.container
        let single = episodes.count == 1 ? episodes.first : nil

        if let single {
            Button("Play", systemImage: "play.fill") {
                MacEpisodeCommands.play(single)
            }
            if let navigation {
                Button("Show Episode Details", systemImage: "info.circle") { navigation.episode = single }
                if let podcast = single.podcast {
                    Button("Show Podcast", systemImage: "books.vertical") { navigation.podcast = podcast }
                }
            }
            Divider()
        }

        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            MacEpisodeCommands.enqueue(episodes, position: .front, context: modelContext)
        }
        Button("Play Last", systemImage: "text.line.last.and.arrowtriangle.forward") {
            MacEpisodeCommands.enqueue(episodes, position: .end, context: modelContext)
        }
        if playlists.isEmpty == false {
            Menu("Add to Playlist", systemImage: "text.badge.plus") {
                ForEach(playlists) { playlist in
                    Button(playlist.title, systemImage: playlist.symbolName) {
                        MacEpisodeCommands.enqueue(
                            episodes, position: .end, playlistID: playlist.id, context: modelContext
                        )
                    }
                }
            }
        }

        Divider()

        let downloaded = episodes.filter(isDownloaded)
        if downloaded.count < episodes.count {
            Button("Download", systemImage: "arrow.down.circle") {
                for episode in episodes where isDownloaded(episode) == false {
                    EpisodeDownloadPresentationStore.shared.startDownload(for: episode)
                }
            }
        }
        if downloaded.contains(where: { $0.source != .sideLoaded }) {
            Button("Remove Download", systemImage: "trash") {
                for episode in downloaded where episode.source != .sideLoaded {
                    EpisodeDownloadPresentationStore.shared.removeDownload(for: episode)
                }
            }
        }

        let urls = episodes.compactMap(\.url)
        let allSaved = episodes.allSatisfy { $0.metaData?.isSavedForLater == true }
        Button(allSaved ? "Remove Saved" : "Save for Later", systemImage: allSaved ? "bookmark.slash" : "bookmark") {
            Task { await EpisodeActor(modelContainer: container).setTriageFlags(episodeURLs: urls, savedForLater: !allSaved) }
        }
        let allFavorite = episodes.allSatisfy { $0.metaData?.isFavorite == true }
        Button(allFavorite ? "Unfavorite" : "Favorite", systemImage: allFavorite ? "heart.slash" : "heart") {
            Task { await EpisodeActor(modelContainer: container).setTriageFlags(episodeURLs: urls, favorite: !allFavorite) }
        }
        Button("Mark Played", systemImage: "checkmark.circle") {
            Task { await EpisodeActor(modelContainer: container).markEpisodesAsPlayed(urls) }
        }

        if let link = single?.link {
            Divider()
            ShareLink(item: link)
            Button("Copy Link", systemImage: "link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.absoluteString, forType: .string)
            }
        }

        contextualActions(urls: urls, container: container)
    }

    @ViewBuilder
    private func contextualActions(urls: [URL], container: ModelContainer) -> some View {
        switch actionContext {
        case .inbox:
            Divider()
            Button("Dismiss from Inbox", systemImage: "tray.and.arrow.up") {
                if let dismiss = navigation?.dismissFromInbox { return dismiss(episodes) }
                Task { try? await EpisodeActor(modelContainer: container).removeEpisodesFromInbox(episodeURLs: urls) }
            }
        case .manualPlaylist(let playlistID):
            Divider()
            Button("Remove from Playlist", systemImage: "minus.circle") {
                MacEpisodeCommands.remove(urls, fromPlaylist: playlistID, container: container)
            }
        case .podcastDetail:
            let allArchived = episodes.allSatisfy { $0.metaData?.isArchived == true }
            Divider()
            Button(allArchived ? "Unarchive" : "Archive", systemImage: "archivebox") {
                Task {
                    let actor = EpisodeActor(modelContainer: container)
                    for url in urls {
                        _ = allArchived ? await actor.unarchiveEpisode(url) : await actor.archiveEpisode(url)
                    }
                }
            }
        default:
            EmptyView()
        }
    }

    private func isDownloaded(_ episode: Episode) -> Bool {
        guard episode.source != .sideLoaded else { return true }
        guard let localFile = episode.localFile?.standardizedFileURL else { return false }
        return fileManager.downloadedFiles.contains(localFile)
    }
}

@MainActor
enum MacEpisodeCommands {
    static func play(_ episode: Episode) {
        Task { await Player.shared.playEpisode(episode.url) }
    }

    static func togglePlayback(of episode: Episode) {
        let player = Player.shared
        guard player.currentEpisodeURL == episode.url else { return play(episode) }
        if player.isPlaying { player.pause() } else { player.play() }
    }

    static func toggleCurrentPlayback() -> KeyPress.Result {
        let player = Player.shared
        guard player.currentEpisode != nil else { return .ignored }
        if player.isPlaying { player.pause() } else { player.play() }
        return .handled
    }

    /// Adds the episodes in the given order. Without a playlist it uses the one that
    /// is selected in the sidebar, like Play Next everywhere else in the app.
    static func enqueue(
        _ episodes: [Episode],
        position: Playlist.Position,
        playlistID: UUID? = nil,
        context: ModelContext
    ) {
        let urls = episodes.compactMap(\.url)
        Task {
            do {
                let targetID = try playlistID ?? Playlist.resolvedSelectedManualPlaylistID(in: context)
                let actor = try PlaylistModelActor(modelContainer: context.container, playlistID: targetID)
                if position == .front {
                    // Each one lands directly after the playing episode.
                    for url in urls.reversed() {
                        try await actor.insert(episodeURL: url, after: Player.shared.currentEpisodeURL)
                    }
                } else {
                    for url in urls { try await actor.add(episodeURL: url, to: .end) }
                }
            } catch {
                report("queue", error)
            }
            EpisodePlaylistMembershipIndex.shared.invalidate()
        }
    }

    static func remove(_ urls: [URL], fromPlaylist playlistID: UUID, container: ModelContainer) {
        Task {
            do {
                let actor = try PlaylistModelActor(modelContainer: container, playlistID: playlistID)
                for url in urls { try await actor.remove(episodeURL: url) }
            } catch {
                report("playlist removal", error)
            }
        }
    }

    private static func report(_ action: String, _ error: Error) {
        AppDiagnostics.log("Mac episode \(action) failed (\(String(describing: type(of: error))))")
        NSSound.beep()
    }
}
#endif
