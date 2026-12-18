#if os(visionOS)
//
//  The free-floating Now Playing and Queue windows.
//
import SwiftUI

extension EnvironmentValues {
    /// True inside the Queue window, which hides the button that opens it.
    @Entry var isStandaloneQueueWindow = false
}

struct VisionPlayerWindowContent: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationStack {
            // The single-column cover layout keeps the transport on screen in a
            // tall window; the two-pane iPad layout pushed it below the edge.
            PlayerView(fullSize: true, usesExpandedLayout: false)
                .toolbar {
                    ToolbarItemGroup(placement: .bottomOrnament) {
                        Button("Queue", systemImage: "list.bullet") {
                            openWindow(id: AppWindowID.queue)
                        }
                        Button("Library", systemImage: "books.vertical") {
                            openWindow(id: AppWindowID.main)
                        }
                    }
                }
        }
        .frame(minWidth: 480, minHeight: 560)
    }
}

struct VisionQueueWindowContent: View {
    @Environment(\.openWindow) private var openWindow
    @State private var requestedEpisodeURL: URL?
    @State private var requestedPlaylistID: String?

    var body: some View {
        NavigationStack {
            PlaylistView(
                requestedEpisodeURL: $requestedEpisodeURL,
                requestedPlaylistID: $requestedPlaylistID
            )
            .toolbar {
                ToolbarItemGroup(placement: .bottomOrnament) {
                    Button("Now Playing", systemImage: "play.circle") {
                        openWindow(id: AppWindowID.player)
                    }
                    Button("Library", systemImage: "books.vertical") {
                        openWindow(id: AppWindowID.main)
                    }
                }
            }
        }
        .environment(\.isStandaloneQueueWindow, true)
        .environment(\.openPlayer, OpenPlayerAction { openWindow(id: AppWindowID.player) })
        .frame(minWidth: 420, minHeight: 480)
    }
}
#endif
