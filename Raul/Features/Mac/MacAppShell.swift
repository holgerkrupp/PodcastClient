#if os(macOS)
import SwiftUI

/// The Mac's main window: every library section and playlist in the sidebar,
/// the selected page beside it, and playback controls floating over that page.
struct MacAppShell: View {
    @Bindable var navigation: AppNavigationModel
    let inboxCount: Int
    @Binding var search: String

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(navigation: navigation, inboxCount: inboxCount)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            AppSectionHost(
                section: navigation.selectedSection,
                navigation: navigation,
                search: $search
            )
            .id(navigation.sidebarPage)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                NowPlayingBar()
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .environment(\.isSettingsButtonInSidebar, true)
    }
}
#endif
