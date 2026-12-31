#if os(tvOS)
import CoreImage
import ImageIO
import SwiftUI

/// Every screen that can be pushed, so all tabs share one set of destinations.
enum TVRoute: Hashable {
    case episode(TVEpisode)
    case podcast(URL)
    case playlist(TVPlaylist)
    case list(TVEpisodeList)
    case bookmarks
    case genre(AppleGenre)
    case broadcaster(String)
    case category(broadcasterID: String, PodcastDiscoveryCategory)
    case discovered(DiscoveredPodcast)
}

enum TVEpisodeList: Hashable {
    case latest, favorites, history
}

/// Equatable so that a new closure does not invalidate every row.
struct TVOpenAction: Equatable {
    let open: (TVRoute) -> Void
    func callAsFunction(_ route: TVRoute) { open(route) }
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    /// Pushes a screen from places that cannot hold a `NavigationLink`, such
    /// as a context menu.
    @Entry var tvOpen = TVOpenAction { _ in }
}

struct TVStack<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var path: [TVRoute] = []
#if DEBUG
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    @State private var didOpenSampleScreen = false
#endif

    var body: some View {
        NavigationStack(path: $path) {
            content
#if DEBUG
                .task {
                    guard TVSampleData.screen != nil, didOpenSampleScreen == false else { return }
                    didOpenSampleScreen = true
                    await TVSampleData.openScreen(library: library, player: player) { path.append($0) }
                }
#endif
                .navigationDestination(for: TVRoute.self) { route in
                    switch route {
                    case .episode(let episode): TVEpisodeDetailView(episode: episode)
                    case .podcast(let feedURL): TVPodcastView(feedURL: feedURL)
                    case .playlist(let playlist): TVPlaylistView(playlist: playlist)
                    case .list(let list): TVEpisodeListView(list: list)
                    case .bookmarks: TVBookmarksView()
                    case .genre(let genre): TVGenreView(genre: genre)
                    case .broadcaster(let id): TVBroadcasterView(broadcasterID: id)
                    case .category(let id, let category): TVCategoryView(broadcasterID: id, category: category)
                    case .discovered(let podcast): TVDiscoveredView(podcast: podcast)
                    }
                }
        }
        .environment(\.tvOpen, TVOpenAction { path.append($0) })
    }
}

private enum TVTab: Hashable {
    case upNext, library, browse, settings, search

    static var initial: TVTab {
#if DEBUG
        if ["library", "podcast", "episode"].contains(TVSampleData.screen) { return .library }
#endif
        return .upNext
    }
}

struct TVRootView: View {
    @Environment(TVPlayer.self) private var player
    @Environment(TVLibrary.self) private var library
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = TVTab.initial

    var body: some View {
        @Bindable var player = player
        TabView(selection: $selectedTab) {
            Tab("Up Next", systemImage: "list.bullet", value: TVTab.upNext) {
                TVStack { TVUpNextView() }
            }
            Tab("Library", systemImage: "square.grid.2x2", value: TVTab.library) {
                TVStack { TVLibraryView() }
            }
            Tab("Browse", systemImage: "sparkles", value: TVTab.browse) {
                TVStack { TVBrowseView() }
            }
            Tab("Settings", systemImage: "gearshape", value: TVTab.settings) {
                TVSettingsView()
            }
            Tab(value: TVTab.search, role: .search) {
                TVStack { TVSearchView() }
            }
        }
        .fullScreenCover(isPresented: $player.isPresented, onDismiss: player.dismissed) {
            TVPlayerScreen(player: player)
                .ignoresSafeArea()
        }
        .alert(
            "Cannot Play Episode",
            isPresented: Binding(
                get: { player.errorMessage != nil },
                set: { if $0 == false { player.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(player.errorMessage ?? "")
        }
        .onPlayPauseCommand { player.togglePlayback() }
        .onChange(of: scenePhase) { old, new in
            // Another device may have moved on while the app was away.
            if old == .background, new != .background {
                Task { await library.refresh() }
            }
        }
    }
}

// MARK: - Up Next

/// The current episode on a stage of its own, then what comes after it.
struct TVUpNextView: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player

    var body: some View {
        let current = player.activeEpisode ?? library.continueEpisode ?? library.upNext.first
        let queue = library.upNext.filter { $0.id != current?.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                if let current {
                    TVCurrentEpisode(episode: current)
                }
                if queue.isEmpty == false {
                    TVEpisodeShelf(title: "Up Next", episodes: queue)
                }
                if library.latest.isEmpty == false {
                    TVEpisodeShelf(title: "Latest Episodes", episodes: Array(library.latest.prefix(20)))
                }
            }
            .padding(.bottom, 60)
        }
        .scrollClipDisabled()
        .background { TVCoverBackground(url: current?.artworkURL) }
        .overlay {
            if current == nil, library.latest.isEmpty {
                if library.isRefreshing {
                    ProgressView("Loading…")
                } else {
                    ContentUnavailableView(
                        "Nothing Up Next",
                        systemImage: "list.bullet",
                        description: Text("Press and hold an episode to add it to Up Next.")
                    )
                }
            }
        }
    }
}

struct TVCurrentEpisode: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    let episode: TVEpisode

    var body: some View {
        let isActive = player.activeEpisode?.id == episode.id
        HStack(spacing: 64) {
            TVArtwork(url: episode.artworkURL, size: 360)
            VStack(alignment: .leading, spacing: 12) {
                Group {
                    if isActive {
                        Text(player.isPlaying ? "Now Playing" : "Paused")
                    } else if library.fractionPlayed(episode) != nil {
                        Text("Continue Listening")
                    } else {
                        Text("Up Next")
                    }
                }
                .font(.callout)
                .bold()
                .foregroundStyle(.secondary)
                Text(episode.title)
                    .font(.title2)
                    .bold()
                    .lineLimit(2)
                Text(episode.podcastTitle)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                TVEpisodeMetadata(episode: episode, barWidth: 360)
                    .padding(.top, 8)
                HStack(spacing: 32) {
                    Button {
                        player.play(episode)
                    } label: {
                        if isActive {
                            Label("Open Player", systemImage: "play.rectangle")
                        } else {
                            Label(library.fractionPlayed(episode) == nil ? "Play" : "Resume", systemImage: "play.fill")
                        }
                    }
                    if isActive {
                        Button(player.isPlaying ? "Pause" : "Play",
                               systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                            player.togglePlayback()
                        }
                    }
                    NavigationLink(value: TVRoute.episode(episode)) {
                        Label("Episode Details", systemImage: "info.circle")
                    }
                }
                .padding(.top, 24)
            }
            Spacer(minLength: 0)
        }
        .focusSection()
    }
}

struct TVEpisodeShelf: View {
    let title: LocalizedStringKey
    let episodes: [TVEpisode]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.headline)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 40) {
                    ForEach(episodes) { TVEpisodeCard(episode: $0) }
                }
                .padding(.vertical, 16)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

/// An episode in a shelf: select to play, hold for more actions.
struct TVEpisodeCard: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    let episode: TVEpisode

    private static let width: CGFloat = 260

    var body: some View {
        Button {
            player.play(episode)
        } label: {
            TVArtwork(url: episode.artworkURL, size: Self.width)
                // On the rounded cover; the automatic effect grows the picture inside its clipping.
                .hoverEffect(.highlight)
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title)
                    .font(.caption)
                    .bold()
                    .lineLimit(2, reservesSpace: true)
                Text(episode.podcastTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                TVEpisodeTime(episode: episode)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: Self.width, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .accessibilityElement(children: .combine)
        .contextMenu { TVEpisodeMenu(episode: episode) }
    }
}

// MARK: - Library

struct TVLibraryView: View {
    @Environment(TVLibrary.self) private var library

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 48) {
                ScrollView(.horizontal) {
                    HStack(spacing: 32) {
                        shortcut("Latest Episodes", "clock", .list(.latest))
                        shortcut("Favorites", "star", .list(.favorites))
                        shortcut("Recently Played", "clock.arrow.circlepath", .list(.history))
                        shortcut("Bookmarks", "bookmark", .bookmarks)
                        ForEach(library.playlists) { playlist in
                            NavigationLink(value: TVRoute.playlist(playlist)) {
                                Label(playlist.title, systemImage: playlist.symbolName)
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
                .scrollClipDisabled()

                if library.podcasts.isEmpty {
                    if library.isRefreshing {
                        ProgressView("Loading…")
                            .frame(maxWidth: .infinity)
                    } else {
                        ContentUnavailableView(
                            "No Subscriptions",
                            systemImage: "dot.radiowaves.left.and.right",
                            description: Text("Find podcasts in Browse or Search. Subscriptions from your other devices appear here once iCloud has synced.")
                        )
                    }
                } else {
                    TVPodcastGrid {
                        ForEach(library.podcasts) { podcast in
                            TVPodcastTile(
                                route: .podcast(podcast.feedURL),
                                title: podcast.title,
                                artworkURL: podcast.artworkURL
                            )
                        }
                    }
                }
            }
            .padding(.vertical, 40)
        }
    }

    private func shortcut(_ title: LocalizedStringKey, _ symbol: String, _ route: TVRoute) -> some View {
        NavigationLink(value: route) {
            Label(title, systemImage: symbol)
        }
    }
}

/// Six columns that begin and end at the edges of the page.
struct TVPodcastGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.fixed(TVPodcastTile.size), spacing: 40), count: 6),
            alignment: .leading,
            spacing: 56
        ) {
            content
        }
    }
}

struct TVPodcastTile: View {
    /// (1760 points of page width − 5 gaps of 40) / 6
    static let size: CGFloat = 260
    let route: TVRoute
    let title: String
    let artworkURL: URL?

    var body: some View {
        NavigationLink(value: route) {
            VStack(spacing: 28) {
                TVArtwork(url: artworkURL, size: Self.size)
                    // On the rounded cover; the automatic effect grows the picture inside its clipping.
                    .hoverEffect(.highlight)
                Text(title)
                    .font(.caption)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.center)
                    .frame(width: Self.size)
            }
        }
        .buttonStyle(.borderless)
    }
}

// MARK: - Episode lists

struct TVEpisodeListView: View {
    @Environment(TVLibrary.self) private var library
    let list: TVEpisodeList

    var body: some View {
        let (title, episodes): (LocalizedStringKey, [TVEpisode]) = switch list {
        case .latest: ("Latest Episodes", library.latest)
        case .favorites: ("Favorites", library.favorites)
        case .history: ("Recently Played", library.history)
        }
        List {
            Section(title) {
                ForEach(episodes) { TVEpisodeRow(episode: $0) }
            }
        }
        .overlay {
            if episodes.isEmpty {
                ContentUnavailableView("No Episodes", systemImage: "list.bullet")
                    // Something to focus, or Back leaves the app instead of this screen.
                    .focusable()
            }
        }
    }
}

struct TVPlaylistView: View {
    @Environment(TVLibrary.self) private var library
    let playlist: TVPlaylist

    var body: some View {
        let episodes = library.episodes(in: playlist)
        List {
            Section(playlist.title) {
                ForEach(episodes) { TVEpisodeRow(episode: $0, playlist: playlist) }
            }
        }
        .overlay {
            if episodes.isEmpty {
                ContentUnavailableView("No Episodes", systemImage: playlist.symbolName)
                    // Something to focus, or Back leaves the app instead of this screen.
                    .focusable()
            }
        }
    }
}

struct TVBookmarksView: View {
    @Environment(TVLibrary.self) private var library

    var body: some View {
        List {
            Section("Bookmarks") {
                ForEach(library.bookmarks) { bookmark in
                    if let episode = library.episode(for: bookmark) {
                        // Without a chapter the bookmark is named after the episode.
                        TVBookmarkRow(bookmark: bookmark, episode: episode,
                                      subtitle: bookmark.title == episode.title ? episode.podcastTitle : episode.title)
                    }
                }
            }
        }
        .overlay {
            if library.bookmarks.isEmpty {
                ContentUnavailableView(
                    "No Bookmarks",
                    systemImage: "bookmark",
                    description: Text("Add a bookmark from the player while an episode plays.")
                )
                .focusable()
            }
        }
    }
}

struct TVBookmarkRow: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    let bookmark: TVBookmark
    let episode: TVEpisode
    var subtitle: String?

    var body: some View {
        Button {
            player.play(episode, at: bookmark.time)
        } label: {
            HStack(spacing: 32) {
                Text(bookmark.time.tvTimestamp)
                    .monospacedDigit()
                VStack(alignment: .leading) {
                    Text(bookmark.title.isEmpty ? episode.title : bookmark.title)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .contextMenu {
            Button("Delete Bookmark", systemImage: "trash", role: .destructive) {
                Task { await library.removeBookmark(bookmark) }
            }
        }
    }
}

// MARK: - Episodes

/// Select to play; hold the clickpad for more actions.
struct TVEpisodeRow: View {
    @Environment(TVPlayer.self) private var player
    let episode: TVEpisode
    var playlist: TVPlaylist?
    /// On a podcast's own page its name and cover would repeat in every row.
    var isInPodcast = false

    var body: some View {
        Button {
            player.play(episode)
        } label: {
            HStack(spacing: 32) {
                if isInPodcast == false {
                    TVArtwork(url: episode.artworkURL, size: 140)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(episode.title)
                        .font(.headline)
                        .lineLimit(2)
                    if isInPodcast {
                        if let summary = episode.summary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    } else {
                        Text(episode.podcastTitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    TVEpisodeMetadata(episode: episode)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
        }
        .contextMenu { TVEpisodeMenu(episode: episode, playlist: playlist) }
    }
}

struct TVEpisodeMenu: View {
    @Environment(TVLibrary.self) private var library
    @Environment(\.tvOpen) private var open
    let episode: TVEpisode
    var playlist: TVPlaylist?

    var body: some View {
        Button("Episode Details", systemImage: "info.circle") { open(.episode(episode)) }
        if let playlist {
            Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) {
                Task { await library.remove(episode, from: playlist) }
            }
        }
        TVEpisodeActions(episode: episode)
    }
}

/// The length of an episode, or what is left of a started one.
struct TVEpisodeTime: View {
    @Environment(TVLibrary.self) private var library
    let episode: TVEpisode

    var body: some View {
        if let duration = episode.duration {
            if let played = library.fractionPlayed(episode) {
                Text("\(Self.text(duration * (1 - played))) left")
            } else {
                Text(Self.text(duration))
            }
        }
    }

    private static func text(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}

struct TVEpisodeMetadata: View {
    @Environment(TVLibrary.self) private var library
    let episode: TVEpisode
    var barWidth: CGFloat = 160

    var body: some View {
        HStack(spacing: 24) {
            if let date = episode.publishDate {
                Text(date, format: .dateTime.day().month().year())
            }
            if let played = library.fractionPlayed(episode) {
                ProgressView(value: played)
                    .frame(width: barWidth)
                    .accessibilityHidden(true)
            }
            TVEpisodeTime(episode: episode)
            if library.isPlayed(episode) {
                Label("Played", systemImage: "checkmark")
            }
            if library.isFavorite(episode) {
                Label("Favorite", systemImage: "star.fill")
                    .labelStyle(.iconOnly)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// Queue, playlist, played and favorite actions, shared by menus and details.
struct TVEpisodeActions: View {
    @Environment(TVLibrary.self) private var library
    let episode: TVEpisode

    var body: some View {
        if library.isQueued(episode) {
            Button("Remove from Up Next", systemImage: "minus.circle", role: .destructive) {
                Task { await library.removeFromUpNext(episode) }
            }
        } else {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                Task { await library.addToUpNext(episode, next: true) }
            }
            Button("Add to Up Next", systemImage: "text.line.last.and.arrowtriangle.forward") {
                Task { await library.addToUpNext(episode, next: false) }
            }
        }
        let available = library.playlists.filter { library.isInPlaylist(episode, $0) == false }
        if available.isEmpty == false {
            Menu("Add to Playlist", systemImage: "text.badge.plus") {
                ForEach(available) { playlist in
                    Button(playlist.title, systemImage: playlist.symbolName) {
                        Task { await library.add(episode, to: playlist) }
                    }
                }
            }
        }
        let played = library.isPlayed(episode)
        Button(played ? "Mark as Unplayed" : "Mark as Played",
               systemImage: played ? "circle" : "checkmark.circle") {
            Task { await library.setPlayed(played == false, for: episode) }
        }
        let favorite = library.isFavorite(episode)
        Button(favorite ? "Remove Favorite" : "Favorite",
               systemImage: favorite ? "star.slash" : "star") {
            Task { await library.setFavorite(favorite == false, for: episode) }
        }
    }
}

/// Cover and actions stay on the left; the right side scrolls.
struct TVDetailLayout<Side: View, Content: View>: View {
    let artworkURL: URL?
    @ViewBuilder let side: Side
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 80) {
            VStack(alignment: .leading, spacing: 16) {
                TVArtwork(url: artworkURL, size: 340)
                    .padding(.bottom, 12)
                side
                Spacer(minLength: 0)
            }
            .frame(width: 520, alignment: .leading)
            .focusSection()

            List { content }
                .focusSection()
        }
        .background { TVCoverBackground(url: artworkURL) }
        // The page needs the height, and Back is the way out of it.
        .toolbar(.hidden, for: .tabBar)
    }
}

struct TVEpisodeDetailView: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    @FocusState private var isPlayFocused: Bool
    let episode: TVEpisode

    var body: some View {
        let started = library.resumePosition(for: episode) > 1
        let isActive = player.activeEpisode?.id == episode.id
        TVDetailLayout(artworkURL: episode.artworkURL) {
            Text(episode.title)
                .font(.headline)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text(episode.podcastTitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            TVEpisodeMetadata(episode: episode, barWidth: 100)
            Button {
                player.play(episode)
            } label: {
                Group {
                    if isActive {
                        Label("Open Player", systemImage: "play.rectangle")
                    } else {
                        Label(started ? "Resume" : "Play", systemImage: "play.fill")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .focused($isPlayFocused)
            .padding(.top, 16)
            Menu {
                if started {
                    Button("Play from Start", systemImage: "backward.end") { player.play(episode, at: 0) }
                }
                TVEpisodeActions(episode: episode)
            } label: {
                Label("More", systemImage: "ellipsis")
                    .frame(maxWidth: .infinity)
            }
            NavigationLink(value: TVRoute.podcast(episode.feedURL)) {
                Label("Go to Podcast", systemImage: "square.grid.2x2")
                    .frame(maxWidth: .infinity)
            }
        } content: {
            if let summary = episode.summary {
                Section("Description") {
                    TVDescription(text: summary)
                }
            }

            if episode.chapters.isEmpty == false {
                let current = started ? episode.chapters.last { $0.start <= library.resumePosition(for: episode) } : nil
                Section("Chapters") {
                    ForEach(episode.chapters, id: \.self) { chapter in
                        Button {
                            player.play(episode, at: chapter.start)
                        } label: {
                            HStack(spacing: 32) {
                                Text(chapter.start.tvTimestamp)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(width: 130, alignment: .trailing)
                                Text(chapter.title)
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                                if chapter == current {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("Current chapter")
                                }
                            }
                        }
                    }
                }
            }

            let bookmarks = library.bookmarks(for: episode)
            if bookmarks.isEmpty == false {
                Section("Bookmarks") {
                    ForEach(bookmarks) { TVBookmarkRow(bookmark: $0, episode: episode) }
                }
            }
        }
        // Without this the list takes the focus, and a press would jump to a chapter.
        .defaultFocus($isPlayFocused, true, priority: .userInitiated)
    }
}

/// Focusable so the remote can scroll to long descriptions; it shows when it has the focus.
struct TVDescription: View {
    @FocusState private var isFocused: Bool
    let text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .padding(.vertical, 12)
            .focusable()
            .focused($isFocused)
            .listRowBackground(
                RoundedRectangle(cornerRadius: 16)
                    .fill(.white.opacity(isFocused ? 0.15 : 0))
            )
    }
}

/// Covers are often 3000 pixels wide. Decoded at that size, a screen full of
/// them takes hundreds of megabytes, so each is shrunk to what is shown.
enum TVImageLoader {
    // Safe to share: NSCache does its own locking.
    nonisolated(unsafe) private static let cache = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 120_000_000
        return cache
    }()

    static func cached(_ url: URL, size: CGFloat) -> UIImage? {
        cache.object(forKey: "\(Int(size))|\(url.absoluteString)" as NSString)
    }

    @concurrent
    static func load(_ url: URL, size: CGFloat, scale: CGFloat) async -> UIImage? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let image = await downsampled(data, to: size * scale) else { return nil }
        let cost = Int(image.size.width * image.size.height) * 4
        cache.setObject(image, forKey: "\(Int(size))|\(url.absoluteString)" as NSString, cost: cost)
        return image
    }

    @concurrent
    static func downsampled(_ data: Data, to pixels: CGFloat) async -> UIImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }
}

struct TVArtwork: View {
    @Environment(\.displayScale) private var displayScale
    let url: URL?
    let size: CGFloat
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image = image ?? url.flatMap({ TVImageLoader.cached($0, size: size) }) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.2)
                    Image(systemName: "waveform")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 16))
        .task(id: url) {
            guard let url else { return image = nil }
            image = TVImageLoader.cached(url, size: size)
            if image == nil {
                image = await TVImageLoader.load(url, size: size, scale: displayScale)
            }
        }
    }
}

/// The blurred cover behind a whole screen, as on iPhone.
struct TVCoverBackground: View {
    let url: URL?
    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .ignoresSafeArea()
            .task(id: url) {
                image = nil
                guard let url, let (data, _) = try? await URLSession.shared.data(from: url) else { return }
                image = await Self.blurred(data)
            }
    }

    /// Blurred once from a small copy: a live blur over the whole screen is
    /// too slow. Darkened so that white text stays readable.
    @concurrent
    static func blurred(_ data: Data) async -> UIImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 200
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let input = CIImage(cgImage: small)
        let context = CIContext()
        // A fixed share suits most covers; pale ones need more to keep text readable.
        var average = [Float](repeating: 0, count: 4)
        context.render(
            input.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: input.extent)]),
            toBitmap: &average, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)
        )
        let brightness = CGFloat(average[0] * 0.21 + average[1] * 0.72 + average[2] * 0.07)
        let share = min(0.35, 0.07 / max(brightness, 0.01))
        let output = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 14)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.2])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: share, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: share, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: share, w: 0)
            ])
        return context.createCGImage(output, from: input.extent).map { UIImage(cgImage: $0) }
    }
}

// MARK: - Settings

struct TVSettingsView: View {
    @Environment(TVLibrary.self) private var library
    @AppStorage(PodcastNetworkPrivacyPolicy.settingKey, store: UserDefaults(suiteName: PodcastNetworkPrivacyPolicy.appGroupID))
    private var trackingProtection = true
    @AppStorage(TVStorefront.key) private var storefront = TVStorefront.automatic

    var body: some View {
        @Bindable var library = library
        Form {
            Section("Playback") {
                Picker("Playback Speed", selection: $library.localPlaybackSpeed) {
                    Text("Synced Setting").tag(Double?.none)
                    ForEach([0.8, 1, 1.2, 1.5, 1.7, 2], id: \.self) { speed in
                        Text(verbatim: "\(speed.formatted())×").tag(Double?.some(speed))
                    }
                }
                Picker("Continuous Play", selection: $library.localContinuousPlay) {
                    Text("Synced Setting").tag(Bool?.none)
                    Text("On").tag(Bool?.some(true))
                    Text("Off").tag(Bool?.some(false))
                }
            }
            Section("Browse") {
                Picker("Country", selection: $storefront) {
                    Text("This Apple TV").tag(TVStorefront.automatic)
                    ForEach(PodcastRegion.all) { region in
                        Text(region.displayName).tag(region.code)
                    }
                }
            }
            Section("Privacy") {
                Toggle("Reduce tracking in network requests", isOn: $trackingProtection)
            }
            Section("iCloud") {
                LabeledContent("Podcasts", value: library.podcasts.count, format: .number)
                LabeledContent("Up Next", value: library.upNext.count, format: .number)
                if let lastSync = library.lastSync {
                    LabeledContent("Last Received") {
                        Text(lastSync, format: .dateTime.hour().minute())
                    }
                }
                Button("Refresh Feeds") {
                    Task { await library.refresh(force: true) }
                }
                .disabled(library.isRefreshing)
            }
        }
    }
}

/// The Apple Podcasts country used for charts, categories and search.
enum TVStorefront {
    static let key = "tv.storefront"
    static let automatic = ""

    static func resolved(_ stored: String) -> String {
        stored.isEmpty ? PodcastRegion.defaultRegionCode : stored
    }
}
#endif
