//
//  AllEpisodesListView 2.swift
//  Raul
//
//  Created by Holger Krupp on 31.05.25.
//


import SwiftUI
import SwiftData

enum EpisodeListFilterMode: Equatable, Sendable {
    case all
    case onlyPlayed
}

struct AllEpisodesListView: View {
    private static let allEpisodesPageSize = 100
    private static let recentlyPlayedPageSize = 50

    @Environment(\.modelContext) private var modelContext
    @State private var episodes: [Episode] = []
    @State private var searchText: String = ""
    @State private var allEpisodesDisplayLimit = Self.allEpisodesPageSize
    @State private var allEpisodesHasMore = false
    @State private var recentlyPlayedDisplayLimit = Self.recentlyPlayedPageSize
    @State private var recentlyPlayedHasMore = false
    @State private var fetchGeneration = 0
    let filterMode: EpisodeListFilterMode
    
    init(filterMode: EpisodeListFilterMode = .all) {
        self.filterMode = filterMode
    }
    
    private var navigationTitleText: String {
        switch filterMode {
        case .all: return String(localized: "All Episodes")
        case .onlyPlayed: return String(localized: "Recently Played")
        }
    }
    
    var body: some View {
        EmbeddedNavigationStack {
            EpisodeList(actionContext: filterMode == .onlyPlayed ? .recentlyPlayed : .allEpisodes) {
                ForEach(Array(episodes.enumerated()), id: \.element.persistentModelID) { index, episode in
                    ZStack{
                        EpisodeRowView(
                            episode: episode,
                            actionContext: filterMode == .onlyPlayed ? .recentlyPlayed : .allEpisodes,
                            groupPosition: EpisodeRowGroupPosition(index: index, count: episodes.count)
                        )

#if !os(macOS)
                        NavigationLink(destination: EpisodeDetailView(episode: episode)) {
                            EmptyView()
                        }.opacity(0)
#endif
                    }
                    .episodeRowSwipeActions(for: episode)
                    .episodeListRow(episode, clearsBackground: false)
                    .onAppear {
                        loadMoreIfNeeded(currentEpisode: episode)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle(navigationTitleText)
            .searchable(text: $searchText)
            .task {
                await fetchEpisodes()
            }
            .onChange(of: searchText) { oldValue, newValue in
                allEpisodesDisplayLimit = Self.allEpisodesPageSize
                recentlyPlayedDisplayLimit = Self.recentlyPlayedPageSize
                debounceSearch(newValue)
            }
            .onReceive(NotificationCenter.default.publisher(for: .episodeArchiveStateDidChange)) { notification in
                guard let episodeURL = notification.object as? URL,
                      episodes.contains(where: { $0.url == episodeURL }) else { return }
                Task { await fetchEpisodes(searchText: searchText) }
            }
        }
    }

    // MARK: - Fetching Episodes
    
    private func fetchEpisodes(searchText: String = "") async {
        fetchGeneration += 1
        let generation = fetchGeneration
        let recentlyPlayedOnly = filterMode == .onlyPlayed
        let limit = recentlyPlayedOnly
            ? recentlyPlayedDisplayLimit
            : allEpisodesDisplayLimit
        let actor = EpisodeListQueryActor(modelContainer: modelContext.container)

        do {
            let result = try await actor.allEpisodes(
                searchText: searchText,
                limit: limit,
                recentlyPlayedOnly: recentlyPlayedOnly
            )
            guard Task.isCancelled == false, generation == fetchGeneration else {
                return
            }

            let episodesByID: [PersistentIdentifier: Episode] = modelContext.existingModels(
                for: result.episodeIDs
            )
            episodes = result.episodeIDs.compactMap { episodesByID[$0] }
            if recentlyPlayedOnly {
                recentlyPlayedHasMore = result.hasMore
            } else {
                allEpisodesHasMore = result.hasMore
            }
        } catch {
            guard generation == fetchGeneration else { return }
            episodes = []
        }
    }

    // MARK: - Debounced Search
    
    private func debounceSearch(_ text: String) {
        Debounce.shared.perform(key: "AllEpisodesListView.search") {
            Task { await fetchEpisodes(searchText: text) }
        }
    }

    private func loadMoreIfNeeded(currentEpisode: Episode) {
        guard episodes.last?.persistentModelID == currentEpisode.persistentModelID else { return }

        switch filterMode {
        case .all:
            guard allEpisodesHasMore else { return }
            allEpisodesDisplayLimit += Self.allEpisodesPageSize
        case .onlyPlayed:
            guard recentlyPlayedHasMore else { return }
            recentlyPlayedDisplayLimit += Self.recentlyPlayedPageSize
        }

        Task { await fetchEpisodes(searchText: searchText) }
    }
    
    
    func onlyPlayed() -> some View {
        Self(filterMode: .onlyPlayed)
    }
}

#Preview {
    AllEpisodesListView(filterMode: .all)
        .modelContainer(for: Episode.self, inMemory: true) // Preview-safe
}
