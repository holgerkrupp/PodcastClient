import SwiftUI
import os

enum AppSection: String, CaseIterable, Identifiable, Codable, Hashable {
    case queue
    case inbox
    case library
    case search
    case downloads
    case bookmarks
    case history
    // The sidebar has room for the pages that Library lists in the compact layout.
    case allEpisodes
    case favorites
    case sideloaded
    case recentlyPlayed
    case recentLinks

    var id: String { rawValue }

    /// Separate key: "History" is also a podcast category, which other
    /// languages translate with a different word.
    static let historyGroupTitle = LocalizedStringResource("library.history", defaultValue: "History")

    /// Sections with a tab of their own in the compact layout.
    static let compactSections: [AppSection] = [.queue, .inbox, .library, .search]

    var title: String {
        switch self {
        case .queue: String(localized: "Queue")
        case .inbox: String(localized: "Inbox")
#if os(macOS)
        case .library: String(localized: "Podcasts")
#else
        case .library: String(localized: "Library")
#endif
        case .search: String(localized: "Search")
        case .downloads: String(localized: "Downloads")
        case .bookmarks: String(localized: "Bookmarks")
        case .history: String(localized: "Listening History")
        case .allEpisodes: String(localized: "All Episodes")
        case .favorites: String(localized: "Favorites")
        case .sideloaded: String(localized: "Sideloading")
        case .recentlyPlayed: String(localized: "Recently Played")
        case .recentLinks: String(localized: "Recent Links")
        }
    }

    var symbolName: String {
        switch self {
        case .queue: "calendar.day.timeline.leading"
        case .inbox: "tray.fill"
        case .library: "books.vertical"
        case .search: "magnifyingglass"
        case .downloads: "arrow.down.circle"
        case .bookmarks: "bookmark"
        case .history: "waveform"
        case .allEpisodes: "rectangle.stack"
        case .favorites: "heart"
        case .sideloaded: "square.and.arrow.down.on.square"
        case .recentlyPlayed: "clock.arrow.circlepath"
        case .recentLinks: "link"
        }
    }
}

/// Shared geometry contract for the app shell and the iOS player host.
/// Keeping this decision value-based lets a live resize move between compact
/// and regular presentations without recreating navigation or playback state.
struct AdaptiveAppLayout: Equatable {
    enum NavigationStyle: Equatable {
        case compactTabs
        case sidebar
    }

    enum PlayerPresentation: Equatable {
        case sheet
        case contextPanel
    }

    static let contextPanelMinimumWidth: CGFloat = 600
    static let wideContextPanelBreakpoint: CGFloat = 800
    static let phoneSidebarMinimumWidth: CGFloat = 520
    /// The sidebar with a readable page and the bottom player beside it. iPad
    /// windows below this width use the tabs of the iPhone layout.
    static let sidebarMinimumWidth: CGFloat = 700
    /// Below this width iPadOS lays the sidebar over the page.
    static let tiledSidebarMinimumWidth: CGFloat = 800

    let navigationStyle: NavigationStyle
    let playerPresentation: PlayerPresentation
    let playerPanelFraction: CGFloat

    var usesSidebar: Bool {
        navigationStyle == .sidebar
    }

    static func resolve(
        width: CGFloat,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isDesktop: Bool,
        isPhone: Bool
    ) -> AdaptiveAppLayout {
        let hasRegularGeometry = horizontalSizeClass == .regular
            || (horizontalSizeClass == nil && width >= contextPanelMinimumWidth)
        let minimumWidth = isPhone ? phoneSidebarMinimumWidth : sidebarMinimumWidth
        // A regular size class can still describe a narrow Stage Manager or
        // external-display scene. Let the compact shell own genuinely narrow
        // windows while retaining the split view at ordinary iPad widths.
        let usesSidebar = isDesktop || (hasRegularGeometry && width >= minimumWidth)
        let canShowContextPanel = usesSidebar
            && isDesktop == false
            && width >= contextPanelMinimumWidth

        return AdaptiveAppLayout(
            navigationStyle: usesSidebar ? .sidebar : .compactTabs,
            playerPresentation: canShowContextPanel ? .contextPanel : .sheet,
            playerPanelFraction: width < wideContextPanelBreakpoint ? 0.6 : 0.5
        )
    }
}

enum AppRoute: Hashable {
    case episode(URL)
    case podcast(URL)
    /// A sidebar section that the compact layout shows inside Library.
    case section(AppSection)
    case importSubscriptions
    case topCharts
}

@Observable
@MainActor
final class AppNavigationModel {
    static let defaultSection: AppSection = .queue

    var selectedSection: AppSection
    var requestedPlaylistEpisodeURL: URL?
    /// A link's playlist, applied by this scene's Queue only, so other windows
    /// keep the filter they are showing.
    var requestedPlaylistID: String?
    var isPlayerPresented = false
    var bookmarkCommandError: String?
    var isCreatingPlaylist = false
    /// Changes with every choice in the sidebar, which always leads to the top
    /// of a page and never to a detail that was open on it before.
    private var sidebarVisit = 0

    struct SidebarPage: Hashable {
        let section: AppSection
        let visit: Int
    }

    /// Identity of the page beside the sidebar. Pages push their details
    /// themselves, so each visit needs a stack of its own to start at the top.
    var sidebarPage: SidebarPage {
        SidebarPage(section: selectedSection, visit: sidebarVisit)
    }

    func openFromSidebar(_ section: AppSection) {
        resetPath(for: section)
        sidebarVisit += 1
        select(section)
    }

    private var paths: [AppSection: NavigationPath] = [:]

    init(selectedSection: AppSection = AppNavigationModel.defaultSection) {
        self.selectedSection = selectedSection
    }

    func pathBinding(for section: AppSection) -> Binding<NavigationPath> {
        Binding(
            get: { self.paths[section] ?? NavigationPath() },
            set: {
                SystemPressureGate.shared.noteUserInteraction()
                self.paths[section] = $0
            }
        )
    }

    func select(_ section: AppSection) {
        SystemPressureGate.shared.noteUserInteraction()
        selectedSection = section
    }

    func addFirstPodcasts(from source: FirstPodcastSource) {
        switch source {
        case .importFile:
            select(.library)
            paths[.library] = NavigationPath([AppRoute.importSubscriptions])
        case .search:
            resetPath(for: .search)
            select(.search)
        case .topCharts:
            select(.search)
            paths[.search] = NavigationPath([AppRoute.topCharts])
        }
    }

    func selectQueue(playlistID: String?) {
        select(.queue)
        if let playlistID { requestedPlaylistID = playlistID }
    }

    func openPlaylistEpisode(_ url: URL, playlistID: String? = nil) {
        selectQueue(playlistID: playlistID)
        requestedPlaylistEpisodeURL = url
    }

    /// The compact tab bar has no tab for pages such as Downloads or Bookmarks.
    /// Show them in Library instead of leaving no tab selected.
    func moveSelectionIntoCompactTabs() {
        let section = selectedSection
        guard AppSection.compactSections.contains(section) == false else { return }
        selectedSection = .library
        paths[.library, default: NavigationPath()].append(AppRoute.section(section))
    }

    func resetPath(for section: AppSection) {
        paths[section] = NavigationPath()
    }

    static func restoredSection(from rawValue: String?) -> AppSection {
        rawValue.flatMap(AppSection.init(rawValue:)) ?? defaultSection
    }
}

enum AppLink: Equatable {
    case playEpisode(URL)
    case showEpisode(URL, playlistID: String?)
    case importSharedEpisode(URL)
    case selectQueue(playlistID: String?)
    case incomingSubscription(URL)
    case podcastYear(URL)
    case showPodcast(URL)
    case listeningHistory

    @MainActor
    static func parse(_ url: URL) -> AppLink? {
        guard url.scheme?.lowercased() == "upnext" else {
            return IncomingPodcastSubscriptionController.canHandle(url)
                ? .incomingSubscription(url)
                : nil
        }

        if PodcastYearShareCoordinator.isPodcastYearURL(url) {
            return .podcastYear(url)
        }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        let episodeURL = queryItems
            .first(where: { $0.name == "url" })?
            .value
            .flatMap(URL.init(string:))
        let playlistID = queryItems
            .first(where: { $0.name == "playlistID" })?
            .value
            .flatMap { UUID(uuidString: $0) == nil ? nil : $0 }

        switch url.host()?.lowercased() {
        case "playepisode":
            return episodeURL.map(AppLink.playEpisode)
        case "episode":
            return episodeURL.map { .showEpisode($0, playlistID: playlistID) }
        case "podcast":
            return queryItems.first(where: { $0.name == "feed" })?.value
                .flatMap(URL.init(string:))
                .map(AppLink.showPodcast)
        case "shareepisode":
            return episodeURL.map(AppLink.importSharedEpisode)
        case "queue", "playlist":
            return .selectQueue(playlistID: playlistID)
        case "history":
            return .listeningHistory
        default:
            // Do not turn unsupported or malformed custom routes into a
            // surprising queue navigation. Only routes emitted by the app
            // should be accepted here.
            return nil
        }
    }
}

struct OpenPlayerAction {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @MainActor
    func callAsFunction() {
        handler()
    }
}

enum PlayerOpeningPerformance {
    static let log = OSLog(subsystem: "de.holgerkrupp.PodcastClient", category: "PlayerOpening")

    @MainActor private static var activeID: OSSignpostID?

    @MainActor
    static func beginOpen() {
        let id = OSSignpostID(log: log)
        activeID = id
        os_signpost(.begin, log: log, name: "Mini player open", signpostID: id)
        event("Mini player tap")
    }

    @MainActor
    static func presentationStateChanged(_ isPresented: Bool) {
        event(isPresented ? "Player presentation requested" : "Player presentation dismissed")
    }

    @MainActor
    static func firstMeaningfulFrame(artworkReady: Bool) {
        event("Player first meaningful frame")
        event(artworkReady ? "Artwork hero prepared" : "Artwork hero awaiting image")
    }

    @MainActor
    static func controlsResponsive() {
        event("Player transport controls responsive")
        if let activeID {
            os_signpost(.end, log: log, name: "Mini player open", signpostID: activeID)
            self.activeID = nil
        }
    }

    @MainActor
    static func event(_ name: StaticString) {
        os_signpost(.event, log: log, name: name)
    }
}

private struct OpenPlayerActionKey: EnvironmentKey {
    static let defaultValue = OpenPlayerAction {
        Player.shared.isPlayerSheetPresented = true
    }
}

extension EnvironmentValues {
    var openPlayer: OpenPlayerAction {
        get { self[OpenPlayerActionKey.self] }
        set { self[OpenPlayerActionKey.self] = newValue }
    }
}

extension View {
    func hostsPlayerPresentation(navigation: AppNavigationModel) -> some View {
#if os(macOS) || targetEnvironment(macCatalyst) || os(visionOS)
        return modifier(MacPlayerPresentationHost(navigation: navigation))
#else
        return modifier(IOSPlayerPresentationHost(navigation: navigation))
#endif
    }
}

#if os(macOS) || targetEnvironment(macCatalyst) || os(visionOS)
/// Opens the player in its own window.
private struct MacPlayerPresentationHost: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    @Bindable var navigation: AppNavigationModel

    func body(content: Content) -> some View {
        content
            .environment(
                \.openPlayer,
                OpenPlayerAction {
                    openWindow(id: AppWindowID.player)
                }
            )
            .onChange(of: Player.shared.isPlayerSheetPresented) { _, isPresented in
                guard isPresented else { return }
                Player.shared.isPlayerSheetPresented = false
                openWindow(id: AppWindowID.player)
            }
    }
}
#else
private struct IOSPlayerPresentationHost: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Bindable var navigation: AppNavigationModel

    func body(content: Content) -> some View {
        let playerActionContent = content
            .environment(
                \.openPlayer,
                OpenPlayerAction {
                    PlayerOpeningPerformance.beginOpen()
                    navigation.isPlayerPresented = true
                }
            )

        GeometryReader { proxy in
            let layout = AdaptiveAppLayout.resolve(
                width: proxy.size.width,
                horizontalSizeClass: horizontalSizeClass,
                isDesktop: false,
                isPhone: PlatformSupport.isPhone
            )

            if PlatformSupport.isPhone == false {
                // iPad: the player owns the whole window, so its content and
                // controls fit next to each other.
                playerActionContent
                    .bookmarkCommandErrorAlert(navigation, inPlayer: false)
                    .fullScreenCover(isPresented: $navigation.isPlayerPresented) {
                        PlayerView(
                            fullSize: true,
                            onDismiss: { navigation.isPlayerPresented = false }
                        )
                        .environment(\.userGuideNavigation, navigation)
                        .bookmarkCommandErrorAlert(navigation, inPlayer: true)
                    }
            } else if layout.playerPresentation == .contextPanel {
                // Regular in both directions is the open iPhone Duo: the player
                // uses both halves of the display. A large iPhone in landscape
                // keeps the panel beside the list.
                let fillsDisplay = verticalSizeClass == .regular
                playerActionContent
                    .overlay(alignment: .trailing) {
                        if navigation.isPlayerPresented {
                            PlayerView(
                                fullSize: true,
                                usesExpandedLayout: fillsDisplay,
                                onDismiss: { navigation.isPlayerPresented = false }
                            )
                            .environment(\.userGuideNavigation, navigation)
                            .frame(
                                width: proxy.size.width * (fillsDisplay ? 1 : layout.playerPanelFraction),
                                height: proxy.size.height
                            )
                            // The player's own background is translucent.
                            .background(Color(uiColor: .systemBackground), ignoresSafeAreaEdges: .all)
                            .accessibilityAddTraits(fillsDisplay ? .isModal : [])
                            .transition(.move(edge: .trailing))
                        }
                    }
            } else {
                playerActionContent
                    .sheet(isPresented: $navigation.isPlayerPresented) {
                        PlayerView(fullSize: true)
                            .environment(\.userGuideNavigation, navigation)
                            .presentationBackground(.clear)
                            .presentationDragIndicator(.visible)
                    }
            }
        }
        .animation(.smooth, value: navigation.isPlayerPresented)
        .onChange(of: navigation.isPlayerPresented) { _, isPresented in
            PlayerOpeningPerformance.presentationStateChanged(isPresented)
        }
        .onChange(of: Player.shared.isPlayerSheetPresented) { _, isPresented in
                guard isPresented else { return }
                Player.shared.isPlayerSheetPresented = false
                PlayerOpeningPerformance.beginOpen()
                navigation.isPlayerPresented = true
        }
    }
}
#endif

#if os(macOS) || os(iOS) || targetEnvironment(macCatalyst)
struct AppNavigationFocusedValueKey: FocusedValueKey {
    typealias Value = AppNavigationModel
}

extension FocusedValues {
    var appNavigationModel: AppNavigationModel? {
        get { self[AppNavigationFocusedValueKey.self] }
        set { self[AppNavigationFocusedValueKey.self] = newValue }
    }
}
#endif
