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
            PlayerView(fullSize: true)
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
    }
}

/// Smallest window sizes. They belong to the root of a window: it reads them
/// once, before the library is open and its content appears.
enum VisionWindowMinimumSize {
    /// Room for the sidebar beside a page. Smaller needs have their own
    /// windows for the queue and the player.
    static let main = CGSize(width: 840, height: 520)
    static let player = CGSize(width: 400, height: 640)
    static let queue = CGSize(width: 460, height: 480)
}

extension View {
    func minimumWindowSize(_ size: CGSize) -> some View {
        frame(minWidth: size.width, maxWidth: .infinity, minHeight: size.height, maxHeight: .infinity)
    }
}

extension Scene {
    /// Opens beside the main window instead of in front of it. A window that
    /// was moved or snapped stays where it was left.
    func placedBesideMainWindow(leading: Bool = false) -> some Scene {
        defaultWindowPlacement { _, context in
            guard let main = context.windows.first(where: { $0.id == AppWindowID.main }) else {
                return WindowPlacement()
            }
            return WindowPlacement(leading ? .leading(main) : .trailing(main))
        }
    }
}
#endif
