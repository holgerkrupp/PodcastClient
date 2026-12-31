#if os(tvOS)
import SwiftUI

/// A podcast from the library or the catalogue: its episodes, and subscribing.
struct TVPodcastView: View {
    @Environment(TVLibrary.self) private var library
    let feedURL: URL

    @FocusState private var focusedEpisode: TVEpisode.ID?
    @State private var isSaving = false
    @State private var saveFailed = false
    @State private var confirmsUnsubscribe = false

    var body: some View {
        let podcast = library.podcast(for: feedURL)
        let subscribed = library.isSubscribed(feedURL)
        TVDetailLayout(artworkURL: podcast?.artworkURL) {
            if let podcast, podcast.loadFailed == false {
                Text(podcast.title)
                    .font(.headline)
                    .lineLimit(2)
                if let summary = podcast.summary {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(6)
                }
                Button {
                    if subscribed {
                        confirmsUnsubscribe = true
                    } else {
                        save(true)
                    }
                } label: {
                    Label(subscribed ? "Unsubscribe" : "Add to Library",
                          systemImage: subscribed ? "minus.circle" : "plus.circle")
                        .frame(maxWidth: .infinity)
                }
                .disabled(isSaving)
                .padding(.top, 16)
                if saveFailed {
                    Text("Your change could not be saved. Please try again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } content: {
            if let podcast, podcast.loadFailed == false {
                Section("Episodes") {
                    ForEach(podcast.episodes) { episode in
                        TVEpisodeRow(episode: episode, isInPodcast: true)
                            .focused($focusedEpisode, equals: episode.id)
                    }
                }
            }
        }
        // The episodes, not Unsubscribe, are what most visits are for.
        .defaultFocus($focusedEpisode, podcast?.episodes.first?.id, priority: .userInitiated)
        .overlay {
            if podcast == nil {
                ProgressView("Loading…")
            } else if podcast?.loadFailed == true {
                ContentUnavailableView(
                    "Feed Unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text("This feed could not be loaded. Private feeds that need a sign-in are not supported on Apple TV yet.")
                )
            }
        }
        .confirmationDialog("Unsubscribe on all your devices?", isPresented: $confirmsUnsubscribe, titleVisibility: .visible) {
            Button("Unsubscribe", role: .destructive) { save(false) }
        }
        .task { await library.preview(feedURL) }
    }

    private func save(_ subscribed: Bool) {
        isSaving = true
        saveFailed = false
        Task {
            saveFailed = await library.setSubscribed(subscribed, feedURL: feedURL) == false
            isSaving = false
        }
    }
}

/// A broadcaster's show whose feed address is looked up before it can open.
struct TVDiscoveredView: View {
    let podcast: DiscoveredPodcast
    @State private var feedURL: URL?
    @State private var failed = false

    var body: some View {
        if let feedURL {
            TVPodcastView(feedURL: feedURL)
        } else if failed {
            ContentUnavailableView(
                "Feed Unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text("No public podcast feed was found for \(podcast.title).")
            )
            .focusable()
        } else {
            ProgressView("Loading…")
                .task {
                    do {
                        feedURL = try await PodcastDiscoveryService().resolveFeed(for: podcast)
                    } catch {
                        failed = Task.isCancelled == false
                    }
                }
        }
    }
}

/// Tiles for Apple Podcasts results.
struct TVFeedTiles: View {
    let feeds: [PodcastFeed]

    var body: some View {
        ForEach(feeds, id: \.self) { feed in
            if let url = feed.url {
                TVPodcastTile(route: .podcast(url), title: feed.title ?? url.absoluteString, artworkURL: feed.artworkURL)
            }
        }
    }
}

struct TVDiscoveredTiles: View {
    let podcasts: [DiscoveredPodcast]

    var body: some View {
        ForEach(podcasts, id: \.self) { podcast in
            TVPodcastTile(route: .discovered(podcast), title: podcast.title, artworkURL: podcast.artworkURL)
        }
    }
}

// MARK: - Browse

struct TVBrowseView: View {
    @AppStorage(TVStorefront.key) private var storefront = TVStorefront.automatic
    @State private var charts: [PodcastFeed] = []
    @State private var genres: [AppleGenre] = []
    @State private var isLoading = true
    @State private var attempt = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                if genres.isEmpty == false {
                    header("Categories")
                    TVGenreShelf(genres: genres)
                }
                let broadcasters = PodcastDiscoveryRegistry.shared.browsableBroadcasters
                if broadcasters.isEmpty == false {
                    header("Public Broadcasters")
                    ScrollView(.horizontal) {
                        HStack(spacing: 32) {
                            ForEach(broadcasters) { broadcaster in
                                NavigationLink(value: TVRoute.broadcaster(broadcaster.id)) {
                                    Text(verbatim: [broadcaster.flag, broadcaster.name].compactMap(\.self).joined(separator: " "))
                                }
                            }
                        }
                        .padding(.vertical, 16)
                    }
                    .scrollClipDisabled()
                }
                header("Top Podcasts")
                if isLoading {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity)
                } else if charts.isEmpty {
                    Button("Try Again", systemImage: "arrow.clockwise") { attempt += 1 }
                } else {
                    TVPodcastGrid { TVFeedTiles(feeds: charts) }
                }
            }
            .padding(.vertical, 40)
        }
        .task(id: "\(storefront):\(attempt)") {
            isLoading = true
            let actor = ITunesSearchActor(country: TVStorefront.resolved(storefront))
            genres = await actor.getGenres()
            charts = await actor.getTopPodcasts(limit: 50)
            isLoading = false
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.headline)
    }
}

struct TVGenreShelf: View {
    let genres: [AppleGenre]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 32) {
                ForEach(genres) { genre in
                    NavigationLink(value: TVRoute.genre(genre)) {
                        // Symbols differ in height, which would make some buttons taller.
                        Label {
                            Text(genre.name)
                        } icon: {
                            Image(systemName: genre.symbolName).frame(height: 36)
                        }
                    }
                }
            }
            .padding(.vertical, 16)
        }
        .scrollClipDisabled()
    }
}

struct TVGenreView: View {
    @AppStorage(TVStorefront.key) private var storefront = TVStorefront.automatic
    let genre: AppleGenre
    @State private var charts: [PodcastFeed]?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                Text(genre.name).font(.title3)
                if genre.hasSubgenres {
                    TVGenreShelf(genres: genre.subgenres)
                }
                if let charts {
                    if charts.isEmpty {
                        ContentUnavailableView("No Podcasts Found", systemImage: genre.symbolName)
                    } else {
                        TVPodcastGrid { TVFeedTiles(feeds: charts) }
                    }
                } else {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 40)
        }
        .task {
            charts = await ITunesSearchActor(country: TVStorefront.resolved(storefront))
                .getTopPodcasts(genreID: genre.id, limit: 50)
        }
    }
}

// MARK: - Public broadcasters

struct TVBroadcasterView: View {
    let broadcasterID: String

    @State private var mode: PodcastDiscoveryBrowseMode?
    @State private var podcasts: [DiscoveredPodcast] = []
    @State private var categories: [PodcastDiscoveryCategory] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var provider: (any PodcastDiscoveryProvider)? {
        PodcastDiscoveryRegistry.shared.provider(for: broadcasterID)
    }

    /// Search lives in the Search tab.
    private var modes: [PodcastDiscoveryBrowseMode] {
        provider?.capabilities.browseModes.filter { $0 != .search } ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                Text(verbatim: provider?.name ?? "").font(.title3)
                if modes.count > 1 {
                    Picker("Browse", selection: $mode) {
                        ForEach(modes) { mode in
                            Text(mode.title).tag(Optional(mode))
                        }
                    }
                    .pickerStyle(.segmented)
                }
                if isLoading {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity)
                } else if let errorMessage {
                    ContentUnavailableView("Unavailable", systemImage: "exclamationmark.triangle",
                                           description: Text(errorMessage))
                        .focusable()
                } else if mode == .categories {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 32)], spacing: 32) {
                        ForEach(categories) { category in
                            NavigationLink(value: TVRoute.category(broadcasterID: broadcasterID, category)) {
                                Text(category.title)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                } else {
                    TVPodcastGrid { TVDiscoveredTiles(podcasts: podcasts) }
                }
                if let attribution = provider?.attribution {
                    Text(attribution)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 40)
        }
        .task(id: mode) { await load() }
    }

    private func load() async {
        guard let provider else { return }
        guard let mode else {
            self.mode = modes.first
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            switch mode {
            case .featured: podcasts = try await provider.featured(refresh: false)
            case .categories: categories = try await provider.categories(refresh: false)
            case .allPodcasts, .publisherCatalog: podcasts = try await provider.allPodcasts(refresh: false)
            case .search: break
            }
        } catch {
            guard Task.isCancelled == false else { return }
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

struct TVCategoryView: View {
    let broadcasterID: String
    let category: PodcastDiscoveryCategory
    @State private var podcasts: [DiscoveredPodcast]?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                Text(category.title).font(.title3)
                if let podcasts {
                    if podcasts.isEmpty {
                        ContentUnavailableView("No Podcasts Found", systemImage: "square.grid.2x2")
                    } else {
                        TVPodcastGrid { TVDiscoveredTiles(podcasts: podcasts) }
                    }
                } else {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 40)
        }
        .task {
            let provider = PodcastDiscoveryRegistry.shared.provider(for: broadcasterID)
            podcasts = (try? await provider?.podcasts(in: category, refresh: false)) ?? []
        }
    }
}

// MARK: - Search

struct TVSearchView: View {
    @Environment(TVLibrary.self) private var library
    @AppStorage(TVStorefront.key) private var storefront = TVStorefront.automatic
    @State private var query = ""
    @State private var apple: [PodcastFeed] = []
    @State private var broadcasters: [DiscoveredPodcast] = []
    @State private var isSearching = false

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                if let url = PodcastSearchInputRecognizer.url(from: term) {
                    NavigationLink(value: TVRoute.podcast(url)) {
                        Label("Open Feed Address", systemImage: "link")
                    }
                } else if term.count > 1 {
                    results
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 40)
        }
        .searchable(text: $query, prompt: Text("Podcasts, episodes or feed address"))
        .task(id: "\(term)|\(storefront)") { await search() }
    }

    @ViewBuilder
    private var results: some View {
        let mine = library.podcasts.filter { $0.title.localizedStandardContains(term) }
        if mine.isEmpty == false {
            Text("In Your Library").font(.headline)
            TVPodcastGrid {
                ForEach(mine) {
                    TVPodcastTile(route: .podcast($0.feedURL), title: $0.title, artworkURL: $0.artworkURL)
                }
            }
        }
        let episodes = Array(library.podcasts.lazy.flatMap(\.episodes)
            .filter { $0.title.localizedStandardContains(term) }
            .prefix(10))
        if episodes.isEmpty == false {
            Text("Episodes").font(.headline)
            LazyVStack {
                ForEach(episodes) { TVEpisodeRow(episode: $0) }
            }
        }
        if apple.isEmpty == false {
            Text(verbatim: "Apple Podcasts").font(.headline)
            TVPodcastGrid { TVFeedTiles(feeds: apple) }
        }
        if broadcasters.isEmpty == false {
            Text("Public Broadcasters").font(.headline)
            TVPodcastGrid { TVDiscoveredTiles(podcasts: broadcasters) }
        }
        if isSearching {
            ProgressView("Searching…")
                .frame(maxWidth: .infinity)
        } else if apple.isEmpty, broadcasters.isEmpty, mine.isEmpty, episodes.isEmpty {
            ContentUnavailableView.search(text: term)
        }
    }

    private func search() async {
        apple = []
        broadcasters = []
        isSearching = false
        let term = term
        guard term.count > 1, PodcastSearchInputRecognizer.url(from: term) == nil else { return }
        isSearching = true
        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        let found = await ITunesSearchActor(country: TVStorefront.resolved(storefront))
            .search(for: term, limit: 40) ?? []
        guard Task.isCancelled == false else { return }
        apple = found
        let more = await PodcastDiscoveryService().search(term)
        guard Task.isCancelled == false else { return }
        broadcasters = Array(more.prefix(40))
        isSearching = false
    }
}
#endif
