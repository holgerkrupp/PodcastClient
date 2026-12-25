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
        .fullScreenCover(isPresented: $player.isPresented, onDismiss: player.stop) {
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
        .onChange(of: scenePhase) { old, new in
            // Another device may have moved on while the app was away.
            if old == .background, new != .background {
                Task { await library.refresh() }
            }
        }
    }
}

// MARK: - Up Next

struct TVUpNextView: View {
    @Environment(TVLibrary.self) private var library

    var body: some View {
        List {
            if let episode = library.continueEpisode {
                Section("Continue Listening") {
                    TVEpisodeRow(episode: episode)
                }
            }
            if library.upNext.isEmpty == false {
                Section("Up Next") {
                    ForEach(library.upNext) { episode in
                        TVEpisodeRow(episode: episode)
                    }
                }
            }
        }
        .overlay {
            if library.upNext.isEmpty, library.continueEpisode == nil {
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

struct TVPodcastGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 48)], spacing: 56) {
            content
        }
    }
}

struct TVPodcastTile: View {
    let route: TVRoute
    let title: String
    let artworkURL: URL?

    var body: some View {
        NavigationLink(value: route) {
            VStack(spacing: 16) {
                TVArtwork(url: artworkURL, size: 260)
                Text(title)
                    .font(.caption)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.center)
                    .frame(width: 260)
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
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    @Environment(\.tvOpen) private var open
    let episode: TVEpisode
    var playlist: TVPlaylist?

    var body: some View {
        Button {
            player.play(episode)
        } label: {
            HStack(spacing: 32) {
                TVArtwork(url: episode.artworkURL, size: 140)
                VStack(alignment: .leading, spacing: 8) {
                    Text(episode.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(episode.podcastTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    TVEpisodeMetadata(episode: episode)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
        }
        .contextMenu {
            Button("Episode Details", systemImage: "info.circle") { open(.episode(episode)) }
            if let playlist {
                Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) {
                    Task { await library.remove(episode, from: playlist) }
                }
            }
            TVEpisodeActions(episode: episode)
        }
    }
}

struct TVEpisodeMetadata: View {
    @Environment(TVLibrary.self) private var library
    let episode: TVEpisode

    var body: some View {
        HStack(spacing: 24) {
            if let date = episode.publishDate {
                Text(date, format: .dateTime.day().month().year())
            }
            if let duration = episode.duration {
                Text(Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
            }
            if library.isPlayed(episode) {
                Label("Played", systemImage: "checkmark")
            } else if library.resumePosition(for: episode) > 1 {
                Label("In Progress", systemImage: "play.circle")
            }
            if library.isFavorite(episode) {
                Label("Favorite", systemImage: "star.fill")
                    .labelStyle(.iconOnly)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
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

struct TVEpisodeDetailView: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    let episode: TVEpisode

    var body: some View {
        List {
            HStack(alignment: .top, spacing: 48) {
                TVArtwork(url: episode.artworkURL, size: 300)
                VStack(alignment: .leading, spacing: 16) {
                    Text(episode.title)
                        .font(.title3)
                    Text(episode.podcastTitle)
                        .foregroundStyle(.secondary)
                    TVEpisodeMetadata(episode: episode)
                }
            }

            Section {
                if library.resumePosition(for: episode) > 1 {
                    Button("Resume", systemImage: "play.fill") { player.play(episode) }
                    Button("Play from Start", systemImage: "backward.end") { player.play(episode, at: 0) }
                } else {
                    Button("Play", systemImage: "play.fill") { player.play(episode) }
                }
                TVEpisodeActions(episode: episode)
                NavigationLink(value: TVRoute.podcast(episode.feedURL)) {
                    Label("Go to Podcast", systemImage: "square.grid.2x2")
                }
            }

            if let summary = episode.summary {
                Section("Description") {
                    // Focusable so the remote can scroll to long descriptions.
                    Text(summary)
                        .focusable()
                }
            }

            if episode.chapters.isEmpty == false {
                Section("Chapters") {
                    ForEach(episode.chapters, id: \.self) { chapter in
                        Button {
                            player.play(episode, at: chapter.start)
                        } label: {
                            HStack(spacing: 32) {
                                Text(chapter.start.tvTimestamp)
                                    .monospacedDigit()
                                Text(chapter.title)
                                    .lineLimit(2)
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
        .background { TVCoverBackground(url: episode.artworkURL) }
    }
}

struct TVArtwork: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Color.secondary.opacity(0.2)
                Image(systemName: "waveform")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 16))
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
        let output = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 14)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.2])
            // Scaling darkens pale covers enough without crushing dark ones.
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.35, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.35, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.35, w: 0)
            ])
        return CIContext().createCGImage(output, from: input.extent).map { UIImage(cgImage: $0) }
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
