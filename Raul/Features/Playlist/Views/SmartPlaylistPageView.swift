import SwiftUI
import SwiftData

private struct SmartPlaylistRefreshKey: Equatable {
    let playlistID: UUID
    let filter: SmartPlaylistFilter?
    let generation: Int
    let scenePhase: ScenePhase
    let collectionRevision: UInt64
}

/// Smart playlist membership is derived from library episodes and never
/// materialized as PlaylistEntry records.
struct SmartPlaylistPageView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var matchingEpisodes: [Episode] = []
    @State private var isLoadingMatches = true
    @State private var evaluationFailed = false
    @State private var refreshGeneration = 0
    @State private var filterState = QueueFilterState.all
    @Environment(DownloadedFilesManager.self) private var fileManager
    /// Cached value snapshot of the matching episodes (#498). Filtering runs
    /// over these values; the projection is rebuilt only when membership,
    /// the file inventory, the playing episode, play state or filters change.
    @State private var projection = QueueProjection(isSmartPlaylist: true, entries: [])
    @State private var episodesByIdentity: [String: Episode] = [:]
    /// Bumped whenever matches are re-read or hydration publishes, so the
    /// same episode IDs with changed episode data are re-snapshotted (#519).
    @State private var projectionGeneration = 0
    @State private var collectionWorkspace = PodcastCollectionWorkspace.shared

    let playlist: Playlist

    private var displayedEpisodes: [Episode] {
        matchingEpisodes.filter { $0.url != nil }
    }

    private var filteredEntries: [QueueEpisodeValue] {
        projection.filtered(using: filterState).entries
    }

    private struct ProjectionRebuildKey: Equatable {
        let playlistID: UUID
        let episodeIDs: [PersistentIdentifier]
        let downloadedFiles: Set<URL>
        let currentEpisodeURL: URL?
        let isPlaying: Bool
        let filterState: QueueFilterState
        let generation: Int
    }

    private var projectionRebuildKey: ProjectionRebuildKey {
        ProjectionRebuildKey(
            playlistID: playlist.id,
            episodeIDs: matchingEpisodes.map(\.persistentModelID),
            downloadedFiles: fileManager.downloadedFiles,
            currentEpisodeURL: Player.shared.currentEpisodeURL,
            isPlaying: Player.shared.isPlaying,
            filterState: filterState,
            generation: projectionGeneration
        )
    }

    private func rebuildProjection() {
        let displayed = displayedEpisodes
        projection = QueueProjection(
            playlistID: playlist.id,
            playlistTitle: playlist.displayTitle,
            isSmartPlaylist: true,
            episodes: displayed,
            downloadedFiles: fileManager.downloadedFiles
        )
        episodesByIdentity = Dictionary(
            displayed.map { ($0.stableEpisodeIdentityKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    var body: some View {
        QueuePageLayout(projection: projection, filterState: $filterState) {
            if displayedEpisodes.isEmpty {
                if isLoadingMatches {
                    List {
                        ProgressView("Finding episodes…")
                            .frame(maxWidth: .infinity, minHeight: 100)
                            .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
#if !os(visionOS)
                    .scrollEdgeEffectStyle(.automatic, for: .top)
#endif
                } else if evaluationFailed {
                    ContentUnavailableView {
                        Label("Couldn't Load Smart Playlist", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    } description: {
                        Text("The filters couldn't be checked. Try again, or open Settings to review them.")
                    } actions: {
                        Button("Retry") { refreshGeneration &+= 1 }
                    }
                } else if LibraryBootstrapMonitor.shared.phase.isRestoring {
                    LibraryRestoringView(content: .playlist)
                } else {
                    ContentUnavailableView(
                        "No Matching Episodes",
                        systemImage: playlist.displaySymbolName,
                        description: Text("No library episodes match these filters. Open Settings to edit the filters or wait for matching episodes to appear.")
                    )
                }
            } else if filteredEntries.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Episodes", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Clear filters to see every matching episode.")
                } actions: {
                    Button("Clear Filters") {
                        filterState.clear()
                    }
                }
            } else {
                EpisodeList(actionContext: .smartPlaylist(
                    includeArchived: playlist.smartFilter?.includeArchived == true
                )) {
                    if evaluationFailed {
                        Section {
                            Label("Couldn't refresh this smart playlist.", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                                .foregroundStyle(.secondary)
                            Button("Retry") { refreshGeneration &+= 1 }
                        }
                        .listRowSeparator(.hidden)
                    }

                    ForEach(Array(filteredEntries.enumerated()), id: \.element.id) { index, value in
                        if let episode = episodesByIdentity[value.stableIdentityKey] {
                            ZStack {
                                EpisodeRowView(
                                    episode: episode,
                                    actionContext: .smartPlaylist(
                                        includeArchived: playlist.smartFilter?.includeArchived == true
                                    ),
                                    usesLivePlaybackProgress: index == 0,
                                    groupPosition: EpisodeRowGroupPosition(index: index, count: filteredEntries.count)
                                )
#if !os(macOS)
                                NavigationLink(destination: EpisodeDetailView(episode: episode)) {
                                    EmptyView()
                                }
                                .opacity(0)
#endif
                            }
                            .buttonStyle(.plain)
                            .episodeRowSwipeActions(for: episode)
                            .accessibilityLabel("Open episode \(episode.title)")
                            .accessibilityHint("Opens this episode details screen")
                            .episodeListRow(episode)
                        }
                    }
                }
                .listStyle(.plain)
#if !os(visionOS)
                .scrollEdgeEffectStyle(.automatic, for: .top)
#endif
            }
        }
        .task(id: SmartPlaylistRefreshKey(
            playlistID: playlist.id,
            filter: playlist.smartFilter,
            generation: refreshGeneration,
            scenePhase: scenePhase,
            collectionRevision: collectionWorkspace.snapshot.revision
        )) {
            guard scenePhase == .active else { return }
            await refreshMatches()
        }
        .onReceive(NotificationCenter.default.publisher(for: .smartPlaylistMembershipCacheDidInvalidate)) { _ in
            refreshGeneration &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitRuntimeDidHydrate)) { _ in
            projectionGeneration &+= 1
        }
        .onChange(of: playlist.id) { _, _ in
            filterState.clear()
        }
        .onChange(of: projectionRebuildKey, initial: true) { _, _ in
            rebuildProjection()
        }
        .navigationTitle(playlist.displayTitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink {
                    PlaylistSettingsView(playlist: playlist)
                } label: {
                    Label("Edit Rules", systemImage: "slider.horizontal.3")
                }
                .accessibilityLabel("Edit Rules")
            }
        }
    }

    @MainActor
    private func refreshMatches() async {
        if let cachedIDs = SmartPlaylistMembershipCache.episodeIDs(
            for: playlist.id,
            filter: playlist.smartFilter,
            collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot(collectionWorkspace.snapshot)
        ) {
            matchingEpisodes = cachedIDs.compactMap { modelContext.model(for: $0) as? Episode }
            projectionGeneration &+= 1
            evaluationFailed = false
            isLoadingMatches = false
            return
        }

        isLoadingMatches = matchingEpisodes.isEmpty
        do {
            let episodeIDs = try await SmartPlaylistMembershipCache.matchingEpisodeIDs(
                for: playlist.id,
                filter: playlist.smartFilter,
                using: modelContext.container,
                collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot(collectionWorkspace.snapshot)
            )
            guard Task.isCancelled == false else { return }
            matchingEpisodes = episodeIDs.compactMap { modelContext.model(for: $0) as? Episode }
            projectionGeneration &+= 1
            evaluationFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard Task.isCancelled == false else { return }
            evaluationFailed = true
        }
        guard Task.isCancelled == false else { return }
        isLoadingMatches = false
    }

}
