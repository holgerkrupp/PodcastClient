#if SCREENSHOT_MODE
import Observation
import SwiftData
import SwiftUI

/// The screenshot build's entry point. The normal app, including its app delegate, background
/// tasks, feed refresh and sync, is never started: this build has none of the entitlements it needs.
@main
enum UpNextEntryPoint {
    @MainActor
    static func main() {
        if ScreenshotMode.isRequested {
            ScreenshotNetworkBlocker.install()
            ScreenshotApp.main()
        } else {
            ScreenshotIdleApp.main()
        }
    }
}

/// Launched without `-screenshot-mode`, which is also how the app hosts unit tests.
struct ScreenshotIdleApp: App {
    var body: some Scene {
        WindowGroup {
            Text(verbatim: "Screenshot build. Launch it in a simulator with -screenshot-mode.")
                .padding()
        }
    }
}

@MainActor
@Observable
final class ScreenshotSession {
    static let shared = ScreenshotSession()
    static let scrollTargetID = "screenshot.scrollTarget"

    private(set) var request: ScreenshotRequest?
    private(set) var library: ScreenshotStore.Library?
    private(set) var failure: String?
    var hasScrolled = false
    /// Blurred artwork backgrounds that still show their placeholder colour.
    var pendingArtwork = 0

    private init() {}

    func start() {
        guard library == nil, failure == nil else { return }
        do {
            let request = try ScreenshotRequest(environment: ProcessInfo.processInfo.environment)
            try resetDefaults()
            let fixture = try ScreenshotFixture.load(from: request.fixtureDirectory, locale: request.locale)
            let library = try ScreenshotStore.build(fixture: fixture, directory: request.fixtureDirectory)

            UserDefaults.standard.set(true, forKey: OnboardingPreferenceKeys.didCompleteOnboarding)
            UserDefaults.standard.set(true, forKey: UpNextVisualDesignPreference.whatsNewAcknowledgementKey)
            UserDefaults.standard.set(library.defaultPlaylistID.uuidString, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
            ModelContainerManager.shared.installScreenshotStores(runtime: library.runtime, userState: library.userState)

            self.request = request
            self.library = library
        } catch {
            failure = "\(error)"
        }
    }

    /// Cloned simulators keep app data between test runs. Only ever wipe the screenshot build's own
    /// container, which has its own bundle identifier.
    private func resetDefaults() throws {
        guard let identifier = Bundle.main.bundleIdentifier, identifier.hasSuffix(".screenshots") else {
            throw ScreenshotError.invalidFixture("screenshot mode requires the .screenshots bundle identifier")
        }
        UserDefaults.standard.removePersistentDomain(forName: identifier)
        UserDefaults.standard.removePersistentDomain(forName: ModelContainerManager.appGroupID)
    }

    /// Drives the app's real navigation state to the requested screen.
    func route(_ navigation: AppNavigationModel) async {
        guard let request, let library else { return }
        switch request.scenario {
        case .inbox:
            await loadCurrentEpisode(library)
            navigation.select(.inbox)
        case .queue:
            await loadCurrentEpisode(library)
            navigation.select(.queue)
        case .library:
            await loadCurrentEpisode(library)
            navigation.select(.library)
        case .player, .playerChapters, .playerTranscript:
            navigation.select(.queue)
            await loadCurrentEpisode(library)
#if os(macOS) || os(visionOS)
            Player.shared.isPlayerSheetPresented = true
#else
            navigation.isPlayerPresented = true
#endif
        }
    }

    private func loadCurrentEpisode(_ library: ScreenshotStore.Library) async {
        await Player.shared.playEpisode(
            library.currentEpisodeURL,
            playDirectly: false,
            playbackOrigin: .restoration,
            skipProtectionBehavior: .ignore
        )
    }
}

struct ScreenshotApp: App {
    var body: some Scene {
        // Mac and Vision use the same windows and sizes as `RaulApp`.
#if os(macOS)
        Window("Up Next", id: AppWindowID.main) {
            ScreenshotRootView { ContentView() }
        }
        .defaultSize(width: 1280, height: 800)
        .defaultLaunchBehavior(.presented)

        Window("Now Playing", id: AppWindowID.player) {
            ScreenshotRootView { MacPlayerWindowContent() }
        }
        .defaultSize(width: 760, height: 820)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
#elseif os(visionOS)
        Window("Up Next", id: AppWindowID.main) {
            ScreenshotRootView { ContentView() }
                .minimumWindowSize(VisionWindowMinimumSize.main)
        }
        .windowResizability(.contentMinSize)

        Window("Now Playing", id: AppWindowID.player) {
            ScreenshotRootView { VisionPlayerWindowContent() }
                .minimumWindowSize(VisionWindowMinimumSize.player)
        }
        // In front of the main window, unlike in the app, so one picture shows
        // all of it.
        .defaultSize(width: 1040, height: 760)
        .windowResizability(.contentMinSize)

        Window("Queue", id: AppWindowID.queue) {
            ScreenshotRootView { VisionQueueWindowContent() }
                .minimumWindowSize(VisionWindowMinimumSize.queue)
        }
        .defaultSize(width: 620, height: 860)
        .windowResizability(.contentMinSize)
        .placedBesideMainWindow(leading: true)
#else
        WindowGroup {
            ScreenshotRootView { ContentView() }
        }
#endif
    }
}

private struct ScreenshotRootView<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var session = ScreenshotSession.shared
    @State private var downloadedFilesManager = DownloadedFilesManager.shared
    @State private var settingsRequest = SettingsWindowRequest.global

    var body: some View {
        Group {
            if let library = session.library {
                content
                    .modelContainer(library.runtime)
                    .environment(downloadedFilesManager)
                    .accentColor(.accent)
                    .withDeviceStyle()
                    .hostsSettingsPresentation(modelContainer: library.runtime, settingsRequest: $settingsRequest)
                    .upNextVisualDesignRoot()
            } else if let failure = session.failure {
                Text(failure)
                    .padding()
                    .accessibilityIdentifier("screenshot.error")
            } else {
                Color.clear
            }
        }
        .task { session.start() }
    }
}

/// Brings content that sits further down, such as the player's chapter list, into view.
struct ScreenshotScroll: ViewModifier {
    let screens: Set<ScreenshotScenario>
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.task {
                guard let screen = ScreenshotSession.shared.request?.scenario, screens.contains(screen) else { return }
                // The content has to exist first. Readiness is only published after the scroll,
                // so the capture cannot run ahead of it.
                try? await Task.sleep(for: .seconds(2))
                proxy.scrollTo(ScreenshotSession.scrollTargetID, anchor: anchor)
                ScreenshotSession.shared.hasScrolled = true
            }
        }
    }
}

extension View {
    /// Publishes `screenshot.ready.<scenario>` once the requested screen shows its content.
    /// The value reports how many network requests were attempted.
    func screenshotReady(_ scenario: ScreenshotScenario, when ready: Bool = true) -> some View {
        overlay(alignment: .topLeading) {
            if ready, ScreenshotSession.shared.pendingArtwork == 0,
               ScreenshotSession.shared.request?.scenario == scenario,
               scenario.needsScroll == false || ScreenshotSession.shared.hasScrolled {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityIdentifier("screenshot.ready.\(scenario.rawValue)")
                        .accessibilityValue("network=\(ScreenshotNetworkBlocker.blockedRequestCount)")
                }
            }
        }
    }
}
#endif
