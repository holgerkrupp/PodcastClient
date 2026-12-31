import SwiftData
import SwiftUI

/// The list around `EpisodeRowView`s. iPhone and iPad get a plain `List` whose
/// rows open on tap. The Mac selects on click, opens on double-click or Return,
/// plays and pauses with Space, and offers its commands for the whole selection.
struct EpisodeList<Content: View>: View {
    let actionContext: EpisodeRowActionContext
    let content: Content

    init(actionContext: EpisodeRowActionContext = .none, @ViewBuilder content: () -> Content) {
        self.actionContext = actionContext
        self.content = content()
    }

#if os(macOS)
    @Environment(\.modelContext) private var modelContext
    @State private var selection: Set<PersistentIdentifier> = []
    @State private var navigation = MacEpisodeListNavigation()

    var body: some View {
        List(selection: $selection) {
            content
        }
        .contextMenu(forSelectionType: PersistentIdentifier.self) { ids in
            let episodes = episodes(for: ids)
            if episodes.isEmpty == false {
                MacEpisodeActions(episodes: episodes, actionContext: actionContext)
            }
        } primaryAction: { ids in
            navigation.episode = episodes(for: ids).first
        }
        .onKeyPress(.return) {
            guard let episode = episodes(for: selection).first else { return .ignored }
            navigation.episode = episode
            return .handled
        }
        .onKeyPress(.space) { MacEpisodeCommands.toggleCurrentPlayback() }
        .onDeleteCommand(perform: deleteAction)
        .macEpisodeListDestinations(navigation)
    }

    private var deleteAction: (() -> Void)? {
        guard case .manualPlaylist(let playlistID) = actionContext, selection.isEmpty == false else { return nil }
        return {
            let urls = episodes(for: selection).compactMap(\.url)
            MacEpisodeCommands.remove(urls, fromPlaylist: playlistID, container: modelContext.container)
            selection.removeAll()
        }
    }

    private func episodes(for ids: Set<PersistentIdentifier>) -> [Episode] {
        let byID: [PersistentIdentifier: Episode] = modelContext.existingModels(for: Array(ids))
        // A selection has no order. Oldest first is the order to queue them in.
        return byID.values.sorted { ($0.publishDate ?? .distantPast) < ($1.publishDate ?? .distantPast) }
    }
#else
    var body: some View {
        List {
            content
        }
    }
#endif
}

extension View {
    /// Row chrome around an `EpisodeRowView`. Touch rows draw their own
    /// edge-to-edge card; Mac rows use the system's separators and selection.
    func episodeListRow(_ episode: Episode, clearsBackground: Bool = true) -> some View {
#if os(macOS)
        return tag(episode.persistentModelID)
            .listRowInsets(.init(top: 0, leading: 8, bottom: 0, trailing: 8))
#elseif os(visionOS)
        // Rows sit on the window's glass, with the system's separators.
        return listRowBackground(Color.clear)
            .listRowInsets(.init(top: 0, leading: 20, bottom: 0, trailing: 20))
#else
        return listRowSeparator(.hidden)
            .listRowBackground(clearsBackground ? Color.clear : nil)
            .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
#endif
    }
}

#if os(macOS)
extension View {
    func macEpisodeListDestinations(_ navigation: MacEpisodeListNavigation) -> some View {
        modifier(MacEpisodeListDestinations(navigation: navigation))
    }
}

private struct MacEpisodeListDestinations: ViewModifier {
    @Bindable var navigation: MacEpisodeListNavigation

    func body(content: Content) -> some View {
        content
            .environment(\.macEpisodeListNavigation, navigation)
            .navigationDestination(item: $navigation.episode) { EpisodeDetailView(episode: $0) }
            .navigationDestination(item: $navigation.podcast) { PodcastDetailView(podcast: $0) }
    }
}
#endif

/// A stack for pages that bring their own navigation when pushed from Library.
/// Opened from the sidebar they already sit in the window's stack; a second one
/// would hide its back button and title.
struct EmbeddedNavigationStack<Content: View>: View {
    @Environment(\.isSettingsButtonInSidebar) private var isSidebarLayout
    @ViewBuilder let content: Content

    var body: some View {
#if os(macOS)
        content
#else
        if isSidebarLayout {
            content
        } else {
            NavigationStack { content }
        }
#endif
    }
}
