#if os(tvOS)
import SwiftData
import SwiftUI

@main
struct UpNextTVApp: App {
    @State private var library: TVLibrary?
    @State private var player: TVPlayer?

    init() {
        if let container = try? TVUserState.makeContainer() {
            let library = TVLibrary(container: container)
            _library = State(initialValue: library)
            _player = State(initialValue: TVPlayer(library: library))
        }
    }

    var body: some Scene {
        WindowGroup {
            if let library, let player {
                TVRootView()
                    .environment(library)
                    .environment(player)
                    .task { await library.start() }
            } else {
                ContentUnavailableView(
                    "Unable to Open Your Library",
                    systemImage: "exclamationmark.triangle",
                    description: Text("Restart Up Next. If this keeps happening, check the free space on this Apple TV.")
                )
            }
        }
    }
}
#endif
