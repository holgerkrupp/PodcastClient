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

    private(set) var request: ScreenshotRequest?
    private(set) var library: ScreenshotStore.Library?
    private(set) var failure: String?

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
        case .player:
            navigation.select(.queue)
            await loadCurrentEpisode(library)
            navigation.isPlayerPresented = true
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
        WindowGroup {
            ScreenshotRootView()
        }
    }
}

private struct ScreenshotRootView: View {
    @State private var session = ScreenshotSession.shared
    @State private var downloadedFilesManager = DownloadedFilesManager.shared
    @State private var settingsRequest = SettingsWindowRequest.global

    var body: some View {
        Group {
            if let library = session.library {
                ContentView()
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

extension View {
    /// Publishes `screenshot.ready.<scenario>` once the requested screen shows its content.
    /// The value reports how many network requests were attempted.
    func screenshotReady(_ scenario: ScreenshotScenario, when ready: Bool = true) -> some View {
        overlay(alignment: .topLeading) {
            if ready, ScreenshotSession.shared.request?.scenario == scenario {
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
