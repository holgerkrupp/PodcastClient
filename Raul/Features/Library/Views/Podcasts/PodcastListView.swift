import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ESADesignKit

struct PodcastListView: View {
    enum LibraryScope: String, CaseIterable, Identifiable {
        case subscribed
        case unsubscribed
        case all

        var id: String { rawValue }

        var title: String {
            switch self {
            case .subscribed:
                return String(localized: "Subscribed")
            case .unsubscribed:
                return String(localized: "Not Subscribed")
            case .all:
                return String(localized: "All")
            }
        }
    }

    @StateObject private var viewModel: PodcastListViewModel
    @Environment(\.openPodcastSettings) private var openSettings
    @Environment(\.esaVisualStyle) private var visualStyle
    @Environment(\.esaArtworkBlurLevel) private var artworkBlurLevel
    private let modelContainer: ModelContainer
    @State private var selectedScope: LibraryScope = .subscribed
    @State private var pendingDeletionIDs = Set<PersistentIdentifier>()
    @State private var authenticationRepairPodcast: Podcast?
    /// Release-pattern feed health, evaluated off the main actor once per
    /// load/refresh. Rows only read this value; they never fetch episodes.
    @State private var likelyCancelledAssessments = PodcastFeedHealthCache.shared.likelyCancelledAssessments
    @State private var wasRefreshingAll = false
    @State private var collectionWorkspace = PodcastCollectionWorkspace.shared
    @State private var selectedCollectionID: UUID?
    @State private var showsImportExport = false
    @Environment(\.usesSidebarPages) private var usesSidebarPages
    @State private var podcastToDelete: Podcast?
    @State private var showsCollectionManagement = false

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        _viewModel = StateObject(wrappedValue: PodcastListViewModel(modelContainer: modelContainer))
    }

    var body: some View {
        libraryContent
        .navigationTitle(usesSidebarPages ? Text("Podcasts") : Text("Library"))
        .listStyle(.plain)
#if SCREENSHOT_MODE
        .modifier(ScreenshotScroll(screens: [.library], anchor: .top))
#endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                LibraryRefreshToolbarControl(modelContainer: modelContainer)
            }

            if usesSidebarPages {
                ToolbarItem(placement: .primaryAction) {
                    PodcastCollectionFilterMenu(
                        snapshot: collectionWorkspace.snapshot,
                        selection: $selectedCollectionID,
                        onManage: { showsCollectionManagement = true }
                    )
                }
            }

            ToolbarItem(placement: .primaryAction) {
                NavigationLink(destination: LibrarySearchView()) {
                    Label("Search Library", systemImage: "magnifyingglass")
                }
                .accessibilityLabel("Search Library")
                .accessibilityHint("Search podcasts, episodes, chapters, and transcripts")
                .accessibilityInputLabels([Text("Search Library"), Text("Library Search")])
            }

            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Podcast Filter", selection: $selectedScope) {
                        ForEach(LibraryScope.allCases) { scope in
                            Text(scope.title).tag(scope)
                        }
                    }
                    .pickerStyle(.inline)

                    Divider()

                    Button("Manage Collections", systemImage: "folder.badge.gearshape") {
                        showsCollectionManagement = true
                    }
                    Button("Import / Export Subscriptions", systemImage: "arrow.left.arrow.right") {
                        showsImportExport = true
                    }
                } label: {
                    Label("Library Options", systemImage: "ellipsis")
                }
                .accessibilityHint("Filter podcasts, or import and export subscriptions")
                .accessibilityInputLabels([Text("Library Options"), Text("Podcast Filter")])
            }
        }
        .navigationDestination(isPresented: $showsImportExport) {
            ImportExportView()
        }
        .navigationDestination(isPresented: $showsCollectionManagement) {
            PodcastCollectionManagementView()
        }
        .sheet(item: $authenticationRepairPodcast) { podcast in
            PodcastAccessEditorView(podcast: podcast) {
                authenticationRepairPodcast = nil
            }
        }
        .task {
            await refreshFeedHealth()
        }
        .task(id: rowBlurRadius) {
            await PodcastRowArtworkPreloader.preload(
                modelContainer: modelContainer,
                blurRadius: rowBlurRadius
            )
        }
        .onReceive(PodcastRefreshCoordinator.shared.progressPublisher) { progress in
            // Re-evaluate once when a Refresh All run finishes, not per feed.
            let finished = wasRefreshingAll && progress.isRefreshing == false
            wasRefreshingAll = progress.isRefreshing
            if finished {
                Task { await refreshFeedHealth() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .podcastFeedImportDidCommit)) { _ in
            // A Refresh All run is re-evaluated once when it finishes.
            guard wasRefreshingAll == false else { return }
            Task { await refreshFeedHealth() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .podcastCollectionOpenRequested)) { notification in
            guard let rawID = notification.userInfo?[PodcastCollectionNotificationKey.collectionID] as? String,
                  let id = UUID(uuidString: rawID),
                  collectionWorkspace.snapshot.definition(for: id) != nil else { return }
            selectedCollectionID = id
        }
        .onAppear {
            if let id = collectionWorkspace.consumePendingOpenCollectionID(),
               collectionWorkspace.snapshot.definition(for: id) != nil {
                selectedCollectionID = id
            }
        }
        .onChange(of: collectionWorkspace.snapshot.revision) { _, _ in
            if let selectedCollectionID,
               collectionWorkspace.snapshot.definition(for: selectedCollectionID) == nil {
                self.selectedCollectionID = nil
            }
        }
    }

    @ViewBuilder
    private var libraryContent: some View {
        if usesSidebarPages {
            gridLibrary
        } else {
            listLibrary
        }
    }

    private var listLibrary: some View {
        List {
            NavigationLink(destination: LibraryPlaylistsView()) {
                Label("Playlists", systemImage: "list.bullet")
                    .font(.headline)
            }

            NavigationLink(destination: DownloadedEpisodesView()) {
                Label("Downloads", systemImage: "arrow.down.circle")
                    .font(.headline)
            }

            NavigationLink(destination: FavoriteEpisodesView()) {
                Label("Favorites", systemImage: "heart")
                    .font(.headline)
            }

            NavigationLink(destination: BookmarkListView()) {
                Label("Bookmarks", systemImage: "bookmark")
                    .font(.headline)
            }

            NavigationLink(destination: AllEpisodesListView()) {
                Label("All Episodes", systemImage: "rectangle.stack")
                    .font(.headline)
            }

            NavigationLink(destination: LibraryHistoryView()) {
                Label(AppSection.historyGroupTitle, systemImage: "clock.arrow.circlepath")
                    .font(.headline)
            }
            .listRowSeparator(.hidden, edges: .bottom)

            // A row instead of a section header, which would stay pinned over
            // the podcasts' full-width artwork.
            HStack(spacing: 12) {
                Text("Podcasts")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                PodcastCollectionFilterMenu(
                    snapshot: collectionWorkspace.snapshot,
                    selection: $selectedCollectionID,
                    onManage: { showsCollectionManagement = true }
                )
            }
            .padding(.top, 12)
            .listRowSeparator(.hidden)

            PodcastScopeQueryView(
                scope: selectedScope,
                collectionMembershipKeys: selectedCollectionID.map {
                    collectionWorkspace.snapshot.membershipKeys(for: $0)
                }
            ) { podcasts in
                let visiblePodcasts = podcasts.filter {
                    pendingDeletionIDs.contains($0.persistentModelID) == false
                }
                if visiblePodcasts.isEmpty {
                    if selectedScope == .subscribed {
                        PodcastsEmptyView()
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .listRowInsets(.init(top: 16, leading: 0, bottom: 16, trailing: 0))
                    } else {
                        ContentUnavailableView(
                            selectedScope == .unsubscribed ? "No Unsubscribed Podcasts" : "No Podcasts",
                            systemImage: selectedScope == .unsubscribed ? "pause.circle" : "dot.radiowaves.left.and.right",
                            description: Text(selectedScope == .unsubscribed ? "Podcasts kept in the database but excluded from refresh will appear here." : "No podcasts are stored in the library yet.")
                        )
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(.init(top: 16, leading: 0, bottom: 16, trailing: 0))
                    }
                } else {
                    let firstID = visiblePodcasts.first?.persistentModelID
                    let lastID = visiblePodcasts.last?.persistentModelID
                    let isSingle = visiblePodcasts.count == 1
                    SubscriptionImportStatusView()
                        .listRowSeparator(.hidden)
#if SCREENSHOT_MODE
                    Color.clear.frame(height: 0).listRowSeparator(.hidden).listRowInsets(.init())
                        .screenshotReady(.library)
                        .id(ScreenshotSession.scrollTargetID)
#endif
                    ForEach(visiblePodcasts, id: \.persistentModelID) { podcast in
                        let podcastID = podcast.persistentModelID
                        ZStack {
                            PodcastRowView(
                                podcast: podcast,
                                groupPosition: isSingle ? .single
                                    : podcastID == firstID ? .first
                                    : podcastID == lastID ? .last
                                    : .middle,
                                likelyCancelledAssessment: likelyCancelledAssessments[podcastID]
                            )
                            NavigationLink(destination: PodcastDetailDestination(podcast: podcast)) {
                                EmptyView()
                            }
                            .opacity(0)
                        }
                        .listRowInsets(.init(top: 0,
                                             leading: 0,
                                             bottom: 0,
                                             trailing: 0))
                        .listRowSeparator(.hidden)
                        
                       
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open podcast \(podcast.title)")
                        .accessibilityHint("Opens this podcast details screen")
                        .contextMenu {
                            podcastActions(for: podcast)
                        }
                        .listRowBackground(Color.clear)
                    }
                    .onDelete { indexSet in
                        let podcastIDs = indexSet.compactMap { index in
                            visiblePodcasts.indices.contains(index)
                                ? visiblePodcasts[index].persistentModelID
                                : nil
                        }
                        delete(podcastIDs)
                    }
                }
            }
            .id(selectedScope)
        }
    }

    private var gridLibrary: some View {
        PodcastScopeQueryView(
            scope: selectedScope,
            collectionMembershipKeys: selectedCollectionID.map {
                collectionWorkspace.snapshot.membershipKeys(for: $0)
            }
        ) { podcasts in
            let visiblePodcasts = podcasts.filter {
                pendingDeletionIDs.contains($0.persistentModelID) == false
            }
            Group {
                if visiblePodcasts.isEmpty, selectedScope == .subscribed, selectedCollectionID == nil {
                    PodcastsEmptyView()
                } else if visiblePodcasts.isEmpty {
                    ContentUnavailableView("No Podcasts", systemImage: "books.vertical")
                } else {
                    PodcastGrid(podcasts: visiblePodcasts) { podcast in
                        PodcastDetailDestination(podcast: podcast)
                    } actions: { podcast in
                        podcastActions(for: podcast)
                        Divider()
                        Button("Delete Podcast…", systemImage: "trash", role: .destructive) {
                            podcastToDelete = podcast
                        }
                    }
#if SCREENSHOT_MODE
                    .screenshotReady(.library)
                    .onAppear { ScreenshotSession.shared.hasScrolled = true }
#endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if visiblePodcasts.isEmpty == false {
                    SubscriptionImportStatusView()
                        .frame(maxWidth: 420)
                        .padding()
                }
            }
            .platformNavigationSubtitle(String(localized: "\(visiblePodcasts.count) podcasts"))
        }
        .id(selectedScope)
        .confirmationDialog(
            "Delete “\(podcastToDelete?.title ?? "")”?",
            isPresented: Binding(
                get: { podcastToDelete != nil },
                set: { if $0 == false { podcastToDelete = nil } }
            ),
            presenting: podcastToDelete
        ) { podcast in
            Button("Delete Podcast", role: .destructive) { delete([podcast.persistentModelID]) }
        } message: { _ in
            Text("This removes the podcast and its episodes from your library.")
        }
    }

    @ViewBuilder
    private func podcastActions(for podcast: Podcast) -> some View {
        if let attention = PodcastAuthenticationAttention.resolve(
            credentialState: podcast.metaData?.credentialState ?? .available,
            accessProfileID: podcast.metaData?.accessProfileID,
            accessKindRawValue: podcast.metaData?.accessKindRawValue
        ) {
            Button {
                authenticationRepairPodcast = podcast
            } label: {
                Label(attention.actionTitle, systemImage: "key.fill")
            }
        }

        PodcastCollectionMembershipMenu(podcastKey: podcast.stablePodcastIdentityKey)

        Button {
            openSettings(.playback(for: podcast))
        } label: {
            Label("Quick Settings", systemImage: "slider.horizontal.3")
        }

        Button {
            openSettings(.podcast(podcast))
        } label: {
            Label("All Podcast Settings", systemImage: "gearshape")
        }
    }

    private func delete(_ podcastIDs: [PersistentIdentifier]) {
        // Hide the selected rows in this synchronous event
        // before the detached model actor can begin deleting
        // them. This prevents another SwiftUI pass from
        // reading metadata through a row whose model is being
        // invalidated by the background context.
        pendingDeletionIDs.formUnion(podcastIDs)
        Task {
            for podcastID in podcastIDs {
                if await viewModel.deletePodcast(podcastID) == false {
                    pendingDeletionIDs.remove(podcastID)
                }
            }
        }
    }

    /// Only the Artwork design draws blurred covers behind the rows; the grid has none.
    private var rowBlurRadius: CGFloat? {
        visualStyle == .artwork && usesSidebarPages == false ? artworkBlurLevel.rowBlurRadius : nil
    }

    /// Unchanged podcasts are skipped by revision, so repeated triggers are cheap.
    private func refreshFeedHealth() async {
        let updated = await PodcastFeedHealthCache.shared.refresh(modelContainer: modelContainer)
        if updated != likelyCancelledAssessments {
            likelyCancelledAssessments = updated
        }
    }

}

/// Render the selected podcast immediately, then refresh the selection from the
/// destination context so a concurrent library update is reflected in Detail.
private struct PodcastDetailDestination: View {
    @Environment(\.modelContext) private var modelContext
    @State private var podcast: Podcast

    init(podcast: Podcast) {
        self.podcastID = podcast.persistentModelID
        _podcast = State(initialValue: podcast)
    }

    private let podcastID: PersistentIdentifier

    var body: some View {
        PodcastDetailView(podcast: podcast)
        .task(id: podcastID) {
            let signpostID = PodcastDetailFetchSignposts.begin("Podcast detail navigation lookup")
            var descriptor = FetchDescriptor<Podcast>(
                predicate: #Predicate<Podcast> { $0.persistentModelID == podcastID }
            )
            descriptor.fetchLimit = 1
            do {
                if let resolved = try modelContext.fetch(descriptor).first {
                    podcast = resolved
                }
                PodcastDetailFetchSignposts.end(
                    "Podcast detail navigation lookup",
                    id: signpostID,
                    count: 1
                )
            } catch {
                AppDiagnostics.log("Podcast detail navigation lookup failed")
                PodcastDetailFetchSignposts.end("Podcast detail navigation lookup", id: signpostID, count: 0)
            }
        }
    }
}

private struct PodcastScopeQueryView<Content: View>: View {
    @Query private var podcasts: [Podcast]
    let content: ([Podcast]) -> Content

    init(
        scope: PodcastListView.LibraryScope,
        collectionMembershipKeys: Set<String>? = nil,
        @ViewBuilder content: @escaping ([Podcast]) -> Content
    ) {
        switch scope {
        case .subscribed:
            _podcasts = Query(
                filter: #Predicate<Podcast> { $0.metaData?.isSubscribed != false },
                sort: \Podcast.title
            )
        case .unsubscribed:
            _podcasts = Query(
                filter: #Predicate<Podcast> { $0.metaData?.isSubscribed == false },
                sort: \Podcast.title
            )
        case .all:
            _podcasts = Query(sort: \Podcast.title)
        }
        self.collectionMembershipKeys = collectionMembershipKeys
        self.content = content
    }

    private let collectionMembershipKeys: Set<String>?

    var body: some View {
        let visiblePodcasts = collectionMembershipKeys.map { keys in
            podcasts.filter {
                keys.contains($0.stablePodcastIdentityKey)
            }
        } ?? podcasts
        content(visiblePodcasts)
    }
}

private struct LibraryRefreshToolbarControl: View {
    let modelContainer: ModelContainer
    @State private var progress = PodcastRefreshCoordinator.shared.progress

    var body: some View {
        Button {
            Task {
                await PodcastRefreshCoordinator.shared.refreshAllPodcasts(modelContainer: modelContainer)
            }
        } label: {
            if progress.isRefreshing {
                if progress.total > 0 {
                    CircularProgressView(value: Double(progress.completed), total: Double(progress.total))
                } else {
                    ProgressView()
                }
            } else {
                Label("Refresh Podcasts", systemImage: "arrow.clockwise")
            }
        }
        .disabled(progress.isRefreshing)
        .accessibilityLabel(progress.isRefreshing ? "Refreshing podcasts" : "Refresh Podcasts")
        .accessibilityHint("Updates all podcast feeds in your library")
        .accessibilityInputLabels([Text("Refresh Podcasts"), Text("Refresh library")])
        .onReceive(PodcastRefreshCoordinator.shared.progressPublisher) { progress = $0 }
        .onAppear { progress = PodcastRefreshCoordinator.shared.progress }
    }
}

/// The pages about past listening, which the sidebar lists under History.
private struct LibraryHistoryView: View {
    var body: some View {
        List {
            NavigationLink(destination: AllEpisodesListView().onlyPlayed()) {
                Label("Recently Played", systemImage: AppSection.recentlyPlayed.symbolName)
                    .font(.headline)
            }

            NavigationLink(destination: StatisticsView()) {
                Label("Listening History", systemImage: AppSection.history.symbolName)
                    .font(.headline)
            }

            NavigationLink(destination: ShownoteLinkHistoryView()) {
                Label("Recent Links", systemImage: AppSection.recentLinks.symbolName)
                    .font(.headline)
            }
        }
        .listStyle(.plain)
        .navigationTitle(Text(AppSection.historyGroupTitle))
    }
}

private struct LibraryPlaylistsView: View {
    @Environment(\.modelContext) private var modelContext

    @Query(sort: [SortDescriptor(\Playlist.sortIndex, order: .forward), SortDescriptor(\Playlist.title, order: .forward)])
    private var playlists: [Playlist]

    @AppStorage(PlaylistPreferenceKeys.selectedPlaylistID) private var selectedPlaylistID: String = ""
    @State private var showCreatePlaylistSheet: Bool = false

    private var visiblePlaylists: [Playlist] {
        Playlist.visibleSorted(playlists)
    }

    var body: some View {
        return List {
            if visiblePlaylists.isEmpty {
                ContentUnavailableView(
                    "No playlists yet.",
                    systemImage: "list.bullet.rectangle.portrait"
                )
            } else {
                ForEach(visiblePlaylists) { playlist in
                    playlistRowContent(for: playlist)
                    .deleteDisabled(playlist.deleteable == false)
                }
                .onDelete(perform: deletePlaylists)
            }
        }
        .navigationTitle("Playlists")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showCreatePlaylistSheet = true
                } label: {
                    Label("New Playlist", systemImage: "plus")
                }
                .accessibilityLabel("Create playlist")
                .accessibilityHint("Adds a new playlist")
            }
        }
        .sheet(isPresented: $showCreatePlaylistSheet) {
            NewPlaylistSheet { draft in
                try createPlaylist(from: draft)
            }
        }
        .task { ensurePlaylistPreferencesValid() }
        .onChange(of: playlists.map(\.id)) { _, _ in ensurePlaylistPreferencesValid() }
    }

    private func deletePlaylists(at offsets: IndexSet) {
        let candidates = visiblePlaylists
        for index in offsets where index < candidates.count {
            PlaylistLibrary.perform { try PlaylistLibrary.delete(candidates[index], in: modelContext) }
        }
        ensurePlaylistPreferencesValid()
    }

    private func itemCount(for playlist: Playlist) -> Int {
        guard playlist.isSmartPlaylist == false else { return 0 }
        return playlist.ordered.reduce(into: 0) { partialResult, entry in
            if entry.episode != nil {
                partialResult += 1
            }
        }
    }

    private func ensurePlaylistPreferencesValid() {
        let defaultPlaylist = Playlist.existingDefaultQueue(in: modelContext)
        let allIDs = Set(playlists.map(\.id))

        if let selectedID = UUID(uuidString: selectedPlaylistID),
           allIDs.contains(selectedID) == false {
            selectedPlaylistID = defaultPlaylist?.id.uuidString ?? ""
        } else if selectedPlaylistID.isEmpty {
            selectedPlaylistID = defaultPlaylist?.id.uuidString ?? ""
        }

    }

    private func createPlaylist(from draft: PlaylistCreationDraft) throws {
        try PlaylistLibrary.create(
            name: draft.name,
            symbolName: draft.symbolName,
            kind: draft.kind,
            smartFilter: draft.smartFilter,
            in: modelContext
        )
    }

    private func playlistRowContent(for playlist: Playlist) -> some View {
        HStack(spacing: 12) {
            Label(
                playlist.displayTitle,
                systemImage: playlist.displaySymbolName
            )
            .font(.headline)

            Spacer()

            Text(playlist.isSmartPlaylist ? String(localized: "Smart") : String(itemCount(for: playlist)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            if playlist.deleteable == false {
                Text("Default")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct SideLoadedEpisodesView: View {
    let modelContainer: ModelContainer

    @Query(
        filter: #Predicate<Episode> {
            $0.sourceRawValue == "sideLoaded"
        },
        sort: \Episode.publishDate,
        order: .reverse
    ) private var sideLoadedEpisodes: [Episode]
    @State private var folderFileURLs: [URL] = []
    /// Empty is only "confirmed empty" after a scan has actually succeeded.
    @State private var scanState: SideLoadedScanState = .scanning
    @State private var isImportingFile = false
    @State private var isRefreshing = false
    @State private var importErrorMessage: String?

    private var episodeByURL: [URL: Episode] {
        sideLoadedEpisodes.reduce(into: [:]) { result, episode in
            guard let url = episode.url?.standardizedFileURL else { return }
            if result[url] == nil {
                result[url] = episode
            }
        }
    }

    private var newFileURLs: [URL] {
        folderFileURLs
            .filter { episodeByURL[$0.standardizedFileURL] == nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private var importedEpisodes: [Episode] {
        folderFileURLs
            .compactMap { episodeByURL[$0.standardizedFileURL] }
            .sorted { lhs, rhs in
                switch (lhs.publishDate, rhs.publishDate) {
                case let (lhs?, rhs?):
                    return lhs > rhs
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                }
            }
    }

    private var hasAnyFiles: Bool {
        folderFileURLs.isEmpty == false
    }

    var body: some View {
        EmbeddedNavigationStack {
            Group {
                if hasAnyFiles == false {
                    SideLoadedEmptyStateView(
                        modelContainer: modelContainer,
                        scanState: scanState,
                        importFromFiles: { isImportingFile = true }
                    )
                } else {
                    EpisodeList(actionContext: .imported) {
                        Section("New Files") {
                            if newFileURLs.isEmpty {
                                Text("No new files.")
                                    .foregroundStyle(.secondary)
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .listRowInsets(.init(top: 8, leading: 16, bottom: 8, trailing: 16))
                            } else {
                                ForEach(newFileURLs, id: \.standardizedFileURL) { fileURL in
                                    SideLoadedFolderFileRow(fileURL: fileURL)
                                        .listRowSeparator(.hidden)
                                        .listRowBackground(Color.clear)
                                        .listRowInsets(.init(top: 0,
                                                             leading: 0,
                                                             bottom: 0,
                                                             trailing: 0))
                                }
                            }
                        }

                        Section("Already Imported") {
                            if importedEpisodes.isEmpty {
                                Text("No imported files yet.")
                                    .foregroundStyle(.secondary)
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .listRowInsets(.init(top: 8, leading: 16, bottom: 8, trailing: 16))
                            } else {
                                ForEach(Array(importedEpisodes.enumerated()), id: \.element.persistentModelID) { index, episode in
                                    ZStack {
                                        EpisodeRowView(
                                            episode: episode,
                                            actionContext: .imported,
                                            groupPosition: EpisodeRowGroupPosition(index: index, count: importedEpisodes.count)
                                        )
#if !os(macOS)
                                        NavigationLink(destination: EpisodeDetailView(episode: episode)) {
                                            EmptyView()
                                        }
                                        .opacity(0)
#endif
                                    }
                                    .episodeRowSwipeActions(for: episode)
                                    .episodeListRow(episode, clearsBackground: false)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Sideloading")
            .task {
                await reloadFolderSnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: .sideLoadedDidChange)) { _ in
                Task {
                    await reloadFolderSnapshot()
                }
            }
            .refreshable {
                await refreshSideLoadedContent()
                await reloadFolderSnapshot()
            }
            .fileImporter(
                isPresented: $isImportingFile,
                allowedContentTypes: [.audio, .movie]
            ) { result in
                Task {
                    switch result {
                    case .success(let fileURL):
                        await importSideLoadedFile(from: fileURL)
                    case .failure(let error):
                        await MainActor.run {
                            importErrorMessage = error.localizedDescription
                        }
                    }
                }
            }
            .overlay {
                if isRefreshing {
                    ProgressView()
                }
            }
            .alert("Import Error", isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if $0 == false { importErrorMessage = nil } }
            )) {
                Button("OK") {
                    importErrorMessage = nil
                }
            } message: {
                Text(importErrorMessage ?? String(localized: "The file could not be imported."))
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: {
                        isImportingFile = true
                    }) {
                        Label("Import from Files", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("Import sideloading file")
                    .accessibilityHint("Opens a file picker and copies the selected audio file into the sideloading folder")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: {
                        Task {
                            await refreshSideLoadedContent()
                            await reloadFolderSnapshot()
                        }
                    }) {
                        if isRefreshing {
                            ProgressView()
                        } else {
                            Label("Refresh Sideloading", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(isRefreshing)
                    .accessibilityLabel(isRefreshing ? "Refreshing sideloading folder" : "Refresh sideloading folder")
                    .accessibilityHint("Reloads your sideloading folder")
                    .accessibilityInputLabels([Text("Refresh Sideloading"), Text("Update sideloading")])
                }
            }
        }
    }

    private func reloadFolderSnapshot() async {
        guard let folderURL = SideloadingCoordinator.shared.folderURL else {
            // Not running (disabled or iCloud unavailable): keep what is shown
            // and report that there is nothing to scan.
            scanState = SideloadingCoordinator.shared.enableFailed ? .unavailable : .scanning
            return
        }

        let snapshot: [URL]? = await Task.detached(priority: .utility) { () -> [URL]? in
            let fileManager = FileManager.default
            let keys: [URLResourceKey] = [
                .isRegularFileKey,
                .isDirectoryKey
            ]
            let standardizedFolderURL = folderURL.standardizedFileURL
            let folderPath = standardizedFolderURL.path.hasSuffix("/")
                ? standardizedFolderURL.path
                : standardizedFolderURL.path + "/"

            var fileURLs: [URL] = []

            guard let enumerator = fileManager.enumerator(
                at: standardizedFolderURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                return nil
            }
            while let url = enumerator.nextObject() as? URL {
                let standardizedURL = url.standardizedFileURL
                guard standardizedURL.path.hasPrefix(folderPath) else { continue }
                guard isSupportedSideLoadedFile(standardizedURL) else { continue }
                guard let isRegularFile = try? standardizedURL.resourceValues(forKeys: Set(keys)).isRegularFile,
                      isRegularFile == true else {
                    continue
                }

                fileURLs.append(standardizedURL)
            }

            return Array(Set(fileURLs))
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }.value

        await MainActor.run {
            // A failed scan never replaces files that were already found.
            if let snapshot {
                folderFileURLs = snapshot
                scanState = .ready
            } else {
                scanState = .failed
            }
        }
    }

    private func refreshSideLoadedContent() async {
        guard isRefreshing == false else { return }
        isRefreshing = true

        defer {
            isRefreshing = false
        }

        await SideloadingCoordinator.shared.refreshNow()
    }

    private func importSideLoadedFile(from selectedURL: URL) async {
        guard let folderURL = SideloadingCoordinator.shared.userVisibleFolderURL else {
            await MainActor.run {
                importErrorMessage = String(localized: "Enable sideloading in Settings before importing files.")
            }
            return
        }

        let didStartAccessing = selectedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                selectedURL.stopAccessingSecurityScopedResource()
            }
        }

        let destinationURL = uniqueDestinationURL(
            for: selectedURL,
            in: folderURL.standardizedFileURL
        )

        do {
            if selectedURL.standardizedFileURL != destinationURL {
                try FileManager.default.copyItem(at: selectedURL, to: destinationURL)
            }

            await refreshSideLoadedContent()
            await reloadFolderSnapshot()
        } catch {
            await MainActor.run {
                importErrorMessage = error.localizedDescription
            }
        }
    }

    private func uniqueDestinationURL(for sourceURL: URL, in folderURL: URL) -> URL {
        let fileManager = FileManager.default
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let fileExtension = sourceURL.pathExtension
        var attempt = 0

        while true {
            let candidateName: String
            if attempt == 0 {
                candidateName = sourceURL.lastPathComponent
            } else if fileExtension.isEmpty {
                candidateName = "\(baseName)-\(attempt)"
            } else {
                candidateName = "\(baseName)-\(attempt).\(fileExtension)"
            }

            let candidateURL = folderURL.appendingPathComponent(candidateName)
            if fileManager.fileExists(atPath: candidateURL.path) == false {
                return candidateURL
            }

            if candidateURL.standardizedFileURL == sourceURL.standardizedFileURL {
                return candidateURL
            }

            attempt += 1
        }
    }
}

private struct SideLoadedFolderFileRow: View {
    let fileURL: URL

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "doc.fill")
                .font(.title3)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Text(fileURL.lastPathComponent)
                    .font(.headline)
                    .lineLimit(2)

                Text("Waiting to be imported")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}

private func isSupportedSideLoadedFile(_ url: URL) -> Bool {
    let extensionName = url.pathExtension.lowercased()
    guard extensionName.isEmpty == false else { return false }

    if SideloadingConfiguration.supportedExtensions.contains(extensionName) {
        return true
    }

    return UTType(filenameExtension: extensionName)?.conforms(to: .audio) == true
}

enum SideLoadedScanState: Equatable {
    /// A scan has not finished yet.
    case scanning
    /// The folder was read successfully.
    case ready
    /// Sideloading is off or iCloud Drive could not be used.
    case unavailable
    /// The folder exists but could not be read.
    case failed
}

private struct SideLoadedEmptyStateView: View {
    let modelContainer: ModelContainer
    let scanState: SideLoadedScanState
    let importFromFiles: () -> Void
    @Environment(\.openPodcastSettings) private var openSettings
    @AppStorage(SideloadingConfiguration.enabledKey) private var sideloadingEnabled = false

    private var title: LocalizedStringKey {
        guard sideloadingEnabled else { return "Sideloading is off" }
        switch scanState {
        case .scanning: return "Looking for audio files…"
        case .ready: return "No audio files found"
        case .unavailable: return "iCloud Drive isn’t available"
        case .failed: return "The folder couldn’t be read"
        }
    }

    private var instructionText: LocalizedStringKey {
        guard sideloadingEnabled else {
            return "Turn on Sideloading in Settings to watch the iCloud Drive > Up Next folder for audio files."
        }
        switch scanState {
        case .scanning:
            return "Checking the Up Next folder in iCloud Drive. Files that are still downloading from iCloud appear once they are available."
        case .ready:
            return "Put MP3, M4A and other audio files in the iCloud Drive > Up Next folder that Up Next creates (a folder you create yourself with the same name isn’t watched), then pull down to scan again. For files anywhere else, use Import from Files."
        case .unavailable:
            return "Sign in to iCloud and turn on iCloud Drive for Up Next, then open this view again. You can still use Import from Files."
        case .failed:
            return "Pull down to try again. If it keeps happening, check that iCloud Drive is turned on, or use Import from Files."
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 12) {
                    Text(title)
                        .font(.headline)

                    if sideloadingEnabled, scanState == .scanning {
                        ProgressView()
                    }

                    Divider()

                    Text(instructionText)

                    if sideloadingEnabled == false {
                        Button {
                            openSettings()
                        } label: {
                            Label("Open settings", systemImage: "gearshape")
                        }
                        .buttonStyle(.borderedProminent)
                    } else if scanState != .scanning {
                        Button {
                            importFromFiles()
                        } label: {
                            Label("Import from Files", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding()
                .frame(minHeight: geometry.size.height, alignment: .leading)
            }
        }
    }
}

#Preview {
    SideLoadedEpisodesView(modelContainer: try! ModelContainer(for: Podcast.self, Episode.self))
}
