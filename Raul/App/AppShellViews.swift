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

struct SidebarAppShell: View {
    @Bindable var navigation: AppNavigationModel
    let inboxCount: Int
    @Binding var search: String

    var body: some View {
        // `NavigationSplitView` intentionally owns column sizing and collapse.
        // A Duo is still an iPhone while it transitions between compact and
        // regular widths, and hard-coding a device width here would make the
        // intermediate and multitasking sizes fragile.
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: sidebarSelection) {
                    ForEach(AppSectionGroup.allCases) { group in
                        Section(group.title) {
                            ForEach(sections(in: group)) { section in
                                sidebarRow(for: section)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .frame(maxHeight: .infinity)

                PersistentMiniPlayer()
            }
            .navigationTitle(Text(verbatim: "Up Next"))
#if !os(macOS)
            // Reachable from every section. The Mac has it in the app menu.
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SettingsToolbarButton()
                }
            }
#endif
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
        }
        .environment(\.isSettingsButtonInSidebar, true)
        // Keep the browsing column compact enough to be a navigator on Duo,
        // iPad, and Mac. The system can still collapse it whenever the usable
        // region is too narrow (including around an active fold).
        .navigationSplitViewStyle(.balanced)
#if os(iOS)
        .toolbar {
            if navigation.selectedSection == .search {
                ToolbarItemGroup(placement: .keyboard) {
                    PodcastSearchPasteButton(search: $search)
                }
            }
        }
#endif
    }

    private func sections(in group: AppSectionGroup) -> [AppSection] {
        AppSection.allCases.filter { $0.sidebarGroup == group }
    }

    private var sidebarSelection: Binding<AppSection?> {
        Binding(
            get: { navigation.selectedSection },
            set: { newValue in
                if let newValue {
                    navigation.selectedSection = newValue
                }
            }
        )
    }

    private func sidebarRow(for section: AppSection) -> some View {
        Label(section.title, systemImage: section.symbolName)
            .badge(section == .inbox ? inboxCount : 0)
            .tag(section)
    }
}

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
