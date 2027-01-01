import SwiftData
import SwiftUI

struct CompactAppShell: View {
    @Bindable var navigation: AppNavigationModel
    @Bindable private var player = Player.shared
    let inboxCount: Int
    let playlistTitle: String
    let playlistSymbolName: String
    @Binding var search: String

    var body: some View {
        compactTabView
            .platformPlayerAccessory(isVisible: player.currentEpisode != nil)
            .onChange(of: navigation.selectedSection, initial: true) {
                navigation.moveSelectionIntoCompactTabs()
            }
    }

    private var compactTabView: some View {
        TabView(selection: $navigation.selectedSection) {
            Tab(LocalizedStringKey(playlistTitle), systemImage: playlistSymbolName, value: AppSection.queue) {
                AppSectionHost(section: .queue, navigation: navigation, search: $search)
            }

            Tab("Inbox", systemImage: AppSection.inbox.symbolName, value: AppSection.inbox) {
                AppSectionHost(section: .inbox, navigation: navigation, search: $search)
            }
            .badge(inboxCount)

            Tab("Library", systemImage: AppSection.library.symbolName, value: AppSection.library) {
                AppSectionHost(section: .library, navigation: navigation, search: $search)
            }

            // No custom label: the system draws the search role's own glyph and
            // splits it off at the trailing end of the tab bar (HIG tab bars).
            Tab(value: AppSection.search, role: .search) {
                AppSectionHost(section: .search, navigation: navigation, search: $search)
            }
        }
        // Selecting the search tab turns it into the search field instead of
        // just switching to the Add page with a collapsed field.
#if !os(visionOS)
        .tabViewSearchActivation(.searchTabSelection)
#endif
#if os(iOS)
        // The compact layout's visible search field is owned by TabView's
        // search role, so its keyboard toolbar must be attached here too.
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                PodcastSearchPasteButton(search: $search)
            }
        }
#endif
    }
}

extension EnvironmentValues {
    /// True in the sidebar layout, where Queue must not repeat the button.
    @Entry var isSettingsButtonInSidebar = false

    /// True beside the sidebar on iPad, Mac and Vision Pro. Pages then leave out
    /// what the sidebar already offers, and playback controls float below them.
#if os(macOS)
    @Entry var usesSidebarPages = true
#else
    @Entry var usesSidebarPages = false
#endif
}

struct SettingsToolbarButton: View {
    @Environment(\.openPodcastSettings) private var openSettings

    var body: some View {
        Button("Settings", systemImage: "gearshape") {
            openSettings()
        }
        .accessibilityHint("Open settings")
        .accessibilityInputLabels([Text("Settings"), Text("Open settings")])
    }
}

/// The sidebar layout of iPad, wide iPhones and Vision Pro. The Mac has `MacAppShell`.
struct SidebarAppShell: View {
    @Bindable var navigation: AppNavigationModel
    let inboxCount: Int
    @Binding var search: String
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @State private var isSidebarOverPage = false

    var body: some View {
        // `NavigationSplitView` intentionally owns column sizing and collapse.
        // A Duo is still an iPhone while it transitions between compact and
        // regular widths, and hard-coding a device width here would make the
        // intermediate and multitasking sizes fragile.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                LibrarySidebar(navigation: navigation, inboxCount: inboxCount)
                    .frame(maxHeight: .infinity)

                if usesSidebarPages == false {
                    PersistentMiniPlayer()
                }
            }
            .navigationTitle(Text(verbatim: "Up Next"))
            // The window controls leave no room for the title on iPad.
            .toolbar(removing: usesSidebarPages ? .title : nil)
            // Reachable from every section.
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SettingsToolbarButton()
                }
            }
            .navigationSplitViewColumnWidth(
                min: 180,
                ideal: 230,
                max: 320
            )
        } detail: {
            AppSectionHost(
                section: navigation.selectedSection,
                navigation: navigation,
                search: $search
            )
            .id(navigation.sidebarPage)
#if os(iOS)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if usesSidebarPages { NowPlayingBar() }
            }
#endif
        }
#if os(visionOS)
        .modifier(PlaybackBarOrnament())
#endif
        .environment(\.isSettingsButtonInSidebar, true)
        .environment(\.usesSidebarPages, usesSidebarPages)
        // Keep the browsing column compact enough to be a navigator on Duo,
        // iPad, and Mac. The system can still collapse it whenever the usable
        // region is too narrow (including around an active fold).
        .navigationSplitViewStyle(.balanced)
#if os(iOS)
        // In a narrow iPad window the sidebar covers the page, so it leaves
        // once a page was chosen.
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < AdaptiveAppLayout.tiledSidebarMinimumWidth
        } action: { isNarrow in
            isSidebarOverPage = isNarrow && usesSidebarPages
            if isNarrow == false, columnVisibility == .detailOnly { columnVisibility = .all }
        }
        .onChange(of: navigation.sidebarPage) {
            if isSidebarOverPage { columnVisibility = .detailOnly }
        }
        .toolbar {
            if navigation.selectedSection == .search {
                ToolbarItemGroup(placement: .keyboard) {
                    PodcastSearchPasteButton(search: $search)
                }
            }
        }
#endif
    }

    /// A wide iPhone Duo keeps its own pages and mini player.
    private var usesSidebarPages: Bool {
        PlatformSupport.isPhone == false
    }
}

#if os(visionOS)
/// Playback controls below the main window, like the ones in Music.
private struct PlaybackBarOrnament: ViewModifier {
    @State private var window = CGSize(width: 1280, height: 720)

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { window = $0 }
            // Overlaps the window's edge a little, so both read as one.
            .ornament(
                attachmentAnchor: .scene(UnitPoint(x: 0.5, y: 1 - 20 / max(window.height, 100))),
                contentAlignment: .top
            ) {
                NowPlayingBar()
                    // Narrower than the window, as ornaments should be.
                    .frame(width: min(760, max(320, window.width - 120)))
            }
    }
}
#endif

struct AppSectionHost: View {
    let section: AppSection
    @Bindable var navigation: AppNavigationModel
    @Binding var search: String

    var body: some View {
        NavigationStack(path: navigation.pathBinding(for: section)) {
            AppSectionDestinationView(
                section: section,
                requestedPlaylistEpisodeURL: $navigation.requestedPlaylistEpisodeURL,
                requestedPlaylistID: $navigation.requestedPlaylistID,
                search: $search
            )
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .episode(let url):
                        RequestedEpisodeDestination(url: url)
                    case .podcast(let feedURL):
                        RequestedPodcastDestination(feedURL: feedURL)
                    case .section(let section):
                        AppSectionDestinationView(
                            section: section,
                            requestedPlaylistEpisodeURL: $navigation.requestedPlaylistEpisodeURL,
                            requestedPlaylistID: $navigation.requestedPlaylistID,
                            search: $search
                        )
                    case .importSubscriptions:
                        ImportExportView()
                    case .topCharts:
                        HotPodcastView()
                    }
                }
        }
    }
}

private struct AppSectionDestinationView: View {
    let section: AppSection
    @Binding var requestedPlaylistEpisodeURL: URL?
    @Binding var requestedPlaylistID: String?
    @Binding var search: String

    var body: some View {
        switch section {
        case .queue:
            PlaylistView(
                requestedEpisodeURL: $requestedPlaylistEpisodeURL,
                requestedPlaylistID: $requestedPlaylistID
            )
        case .inbox:
            InboxView()
        case .library:
            LibraryView()
        case .search:
            // Keep .searchable scoped to the search-role tab's own stack. On
            // the TabView it propagates into every tab's NavigationStack, and
            // the Add tab stops morphing into the tab bar's search field.
            AddPodcastView(search: $search)
                .searchable(text: $search, prompt: "URL or Search")
        case .downloads:
            DownloadedEpisodesView()
        case .bookmarks:
            BookmarkListView()
        case .history:
            StatisticsView()
        case .allEpisodes:
            AllEpisodesListView()
        case .favorites:
            FavoriteEpisodesView()
        case .sideloaded:
            SideLoadedEpisodesView(modelContainer: ModelContainerManager.shared.container)
        case .recentlyPlayed:
            AllEpisodesListView(filterMode: .onlyPlayed)
        case .recentLinks:
            ShownoteLinkHistoryView()
        }
    }
}

#if os(iOS)
private struct PodcastSearchPasteButton: View {
    @Binding var search: String

    var body: some View {
        PasteButton(payloadType: String.self) { pastedStrings in
            guard pastedStrings.isEmpty == false else { return }
            search = pastedStrings.joined(separator: "\n")
        }
        .accessibilityLabel("Paste into podcast search")
    }
}
#endif

struct RequestedEpisodeDestination: View {
    let url: URL
    @Environment(\.modelContext) private var modelContext
    @State private var episode: Episode?

    var body: some View {
        Group {
            if let episode {
                EpisodeDetailView(episode: episode)
            } else {
                ContentUnavailableView(
                    "Episode Not Found",
                    systemImage: "exclamationmark.magnifyingglass"
                )
            }
        }
        .task(id: url) {
            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.url == url }
            )
            episode = try? modelContext.fetch(descriptor).first
        }
    }
}

private struct RequestedPodcastDestination: View {
    let feedURL: URL
    @Environment(\.modelContext) private var modelContext
    @State private var podcast: Podcast?

    var body: some View {
        Group {
            if let podcast {
                PodcastDetailView(podcast: podcast)
            } else {
                ContentUnavailableView("Podcast Not Found", systemImage: "magnifyingglass")
            }
        }
        .task(id: feedURL) {
            guard feedURL.user == nil, feedURL.password == nil, feedURL.query == nil else { return }
            let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.feed == feedURL })
            podcast = try? modelContext.fetch(descriptor).first
        }
    }
}

private struct PersistentMiniPlayer: View {
    @Bindable private var player = Player.shared

    var body: some View {
        if player.currentEpisode != nil {
            VStack(spacing: 0) {
                Divider()
                PlayerTabBarView()
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .clipped()
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(.bar)
        }
    }
}
