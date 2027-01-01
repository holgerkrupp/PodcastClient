import SwiftData
import SwiftUI

private enum SidebarItem: Hashable {
    case section(AppSection)
    case playlist(UUID)
}

/// Every library section and playlist, as shown in the sidebar on Mac, iPad,
/// a wide iPhone Duo and Vision Pro.
struct LibrarySidebar: View {
    @Bindable var navigation: AppNavigationModel
    let inboxCount: Int

    @Environment(\.modelContext) private var modelContext
    @Environment(\.usesSidebarPages) private var usesSidebarPages
    @Query(sort: [
        SortDescriptor(\Playlist.sortIndex, order: .forward),
        SortDescriptor(\Playlist.title, order: .forward)
    ])
    private var playlists: [Playlist]
    @AppStorage(PlaylistPreferenceKeys.selectedPlaylistID) private var storedPlaylistID = ""
    @State private var editedPlaylist: Playlist?
    @State private var playlistToDelete: Playlist?

    var body: some View {
        let visible = Playlist.visibleSorted(playlists)
        let queue = visible.first { $0.title == Playlist.defaultQueueTitle }
        let others = visible.filter { $0.id != queue?.id }

        List(selection: selection(visible: visible, queue: queue)) {
            Section("Listen") {
                Label(Playlist.localizedQueueName, systemImage: queue?.displaySymbolName ?? Playlist.defaultQueueSymbolName)
                    .tag(queue.map { SidebarItem.playlist($0.id) } ?? .section(.queue))
                row(.inbox)
            }

            Section("Library") {
                ForEach([AppSection.library, .allEpisodes, .downloads, .favorites, .bookmarks, .sideloaded]) {
                    row($0)
                }
            }

            Section(AppSection.historyGroupTitle) {
                ForEach([AppSection.recentlyPlayed, .history, .recentLinks]) {
                    row($0)
                }
            }

            Section("Discover") {
                row(.search)
            }

            Section {
                ForEach(others) { playlist in
                    Label(playlist.displayTitle, systemImage: playlist.displaySymbolName)
                        .tag(SidebarItem.playlist(playlist.id))
                        .contextMenu {
                            Button("Playlist Settings…", systemImage: "slider.horizontal.3") {
                                editedPlaylist = playlist
                            }
                            if playlist.deleteable {
                                Button("Delete Playlist…", systemImage: "trash", role: .destructive) {
                                    playlistToDelete = playlist
                                }
                            }
                        }
                }
            } header: {
                HStack {
                    Text("Playlists")
                    Spacer()
                    Button("New Playlist", systemImage: "plus") {
                        navigation.isCreatingPlaylist = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New Playlist")
                }
            }
        }
        .listStyle(.sidebar)
        .sheet(isPresented: $navigation.isCreatingPlaylist) {
            NewPlaylistSheet { draft in
                let playlist = try PlaylistLibrary.create(
                    name: draft.name,
                    symbolName: draft.symbolName,
                    kind: draft.kind,
                    smartFilter: draft.smartFilter,
                    in: modelContext
                )
                open(playlist.id)
            }
        }
        .sheet(item: $editedPlaylist) { playlist in
            NavigationStack {
                PlaylistSettingsView(playlist: playlist)
                    .platformSheetDoneButton()
            }
#if os(macOS)
            .frame(minWidth: 480, minHeight: 460)
#endif
        }
        .confirmationDialog(
            "Delete “\(playlistToDelete?.displayTitle ?? "")”?",
            isPresented: Binding(
                get: { playlistToDelete != nil },
                set: { if $0 == false { playlistToDelete = nil } }
            ),
            presenting: playlistToDelete
        ) { playlist in
            Button("Delete Playlist", role: .destructive) {
                PlaylistLibrary.perform { try PlaylistLibrary.delete(playlist, in: modelContext) }
            }
        } message: { _ in
            Text("The episodes stay in your library.")
        }
    }

    private func row(_ section: AppSection) -> some View {
        // Where the sidebar lists the other library pages, this one only has podcasts.
        Label(
            section == .library && usesSidebarPages ? String(localized: "Podcasts") : section.title,
            systemImage: section.symbolName
        )
            .badge(section == .inbox ? inboxCount : 0)
            // Outermost: a badge around the tag hides it from the selection.
            .tag(SidebarItem.section(section))
    }

    private func selection(visible: [Playlist], queue: Playlist?) -> Binding<SidebarItem?> {
        Binding(
            get: {
                guard navigation.selectedSection == .queue else {
                    return .section(navigation.selectedSection)
                }
                let stored = UUID(uuidString: storedPlaylistID)
                let shown = visible.first { $0.id == stored } ?? queue ?? visible.first
                return shown.map { .playlist($0.id) } ?? .section(.queue)
            },
            set: { item in
                switch item {
                case .section(let section): navigation.openFromSidebar(section)
                case .playlist(let id): open(id)
                case nil: break
                }
            }
        )
    }

    private func open(_ playlistID: UUID) {
        storedPlaylistID = playlistID.uuidString
        navigation.openFromSidebar(.queue)
    }
}
