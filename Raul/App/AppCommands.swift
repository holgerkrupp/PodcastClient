//
//  The menu bar on Mac and iPad. Both platforms share the same menus, so a
//  command and its shortcut mean the same thing on either one.
//
#if os(macOS) || os(iOS) || targetEnvironment(macCatalyst)
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct AppCommands: Commands {
    @FocusedValue(\.appNavigationModel) private var navigation
#if os(iOS) && !targetEnvironment(macCatalyst)
    // Settings and the player belong to the scene that has the focus.
    @FocusedValue(\.openPodcastSettingsAction) private var openSettings
#else
    @Environment(\.openWindow) private var openWindow
    @Binding var settingsRequest: SettingsWindowRequest
#endif

    var body: some Commands {
        // iPhone has no menu bar; skip the commands instead of building them.
        if PlatformSupport.isPhone == false {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", systemImage: "gearshape") { showSettings(.global) }
                    .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(after: .newItem) {
#if os(macOS)
                Button("New Playlist…", systemImage: "text.badge.plus") { navigation?.isCreatingPlaylist = true }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(navigation == nil)
#endif
                RefreshAllPodcastsCommand()
            }

            SidebarCommands()

            CommandMenu("Go") {
                sectionButton(.queue, key: "1")
                sectionButton(.inbox, key: "2")
                sectionButton(.library, key: "3")
                sectionButton(.search, key: "4")

                Divider()

                sectionButton(.downloads, key: "5")
                sectionButton(.bookmarks, key: "6")
                sectionButton(.history, key: "7")

#if os(macOS)
                Divider()

                ForEach([AppSection.allEpisodes, .savedForLater, .favorites, .sideloaded, .recentlyPlayed, .recentLinks]) {
                    sectionButton($0)
                }
#endif
            }

            CommandMenu("Playback") {
                PlaybackCommands(
                    navigation: navigation,
                    canOpenPlayer: canOpenPlayer,
                    openPlayer: openPlayer
                )
            }

            CommandGroup(replacing: .help) {
                Button("Up Next Help", systemImage: "questionmark.circle") { showSettings(.help) }
                    .keyboardShortcut("?", modifiers: .command)
            }
        }
    }

    private func sectionButton(_ section: AppSection, key: KeyEquivalent? = nil) -> some View {
        Button(section.title, systemImage: section.symbolName) {
            navigation?.select(section)
            navigation?.isPlayerPresented = false
        }
        .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: .command) })
        .disabled(navigation == nil)
    }

    private func showSettings(_ request: SettingsWindowRequest) {
#if os(iOS) && !targetEnvironment(macCatalyst)
        openSettings?(request)
#else
        settingsRequest = request
        openWindow(id: SettingsWindowRequest.sceneID)
#endif
    }

    private var canOpenPlayer: Bool {
#if os(iOS) && !targetEnvironment(macCatalyst)
        navigation != nil
#else
        true
#endif
    }

    private func openPlayer() {
#if os(iOS) && !targetEnvironment(macCatalyst)
        navigation?.isPlayerPresented = true
#else
        openWindow(id: AppWindowID.player)
#endif
    }
}

private struct RefreshAllPodcastsCommand: View {
    @ObservedObject private var containerManager = ModelContainerManager.shared

    var body: some View {
        Button("Refresh All Podcasts", systemImage: "arrow.clockwise") {
            guard let container = containerManager.preparedContainer else { return }
            Task {
                await PodcastRefreshCoordinator.shared.refreshAllPodcasts(modelContainer: container)
            }
        }
        .keyboardShortcut("r", modifiers: .command)
        .disabled(containerManager.preparedContainer == nil)
    }
}

/// Touches `Player.shared` only once the library is open, so building the menu
/// bar never starts the player during launch.
private struct PlaybackCommands: View {
    @ObservedObject private var containerManager = ModelContainerManager.shared
    let navigation: AppNavigationModel?
    let canOpenPlayer: Bool
    let openPlayer: () -> Void

    var body: some View {
        if containerManager.preparedContainer != nil {
            ReadyPlaybackCommands(navigation: navigation)
            Divider()
        }

        Button("Open Player", systemImage: "play.circle", action: openPlayer)
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(containerManager.preparedContainer == nil || canOpenPlayer == false)
    }
}

private struct ReadyPlaybackCommands: View {
    // Read no per-tick values such as `playPosition` or `remainingTime` here:
    // they would rebuild the menu bar every second.
    @Bindable private var player = Player.shared
    let navigation: AppNavigationModel?

    var body: some View {
        let hasEpisode = player.currentEpisode != nil
        let hasChapters = hasEpisode && player.chapterTimeline.isEmpty == false

        // Bare Space stays with text fields and search.
        Button(
            player.isPlaying ? "Pause" : "Play",
            systemImage: player.isPlaying ? "pause.fill" : "play.fill"
        ) {
            if player.isPlaying {
                player.pause()
            } else {
                player.play()
            }
        }
        .keyboardShortcut("p", modifiers: .command)
        .disabled(hasEpisode == false)

        Button("Skip Back", systemImage: "gobackward") { player.skipback() }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(hasEpisode == false)

        Button("Skip Forward", systemImage: "goforward") { player.skipforward() }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(hasEpisode == false)

        Divider()

        Button("Previous Chapter", systemImage: "backward.end") {
            Task { await player.skipToPreviousChapter() }
        }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
        .disabled(hasChapters == false)

        Button("Next Chapter", systemImage: "forward.end") {
            Task { await player.skipToNextChapter() }
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
        .disabled(hasChapters == false)

        Divider()

        Picker("Playback Speed", systemImage: "speedometer", selection: $player.playbackRate) {
            ForEach(PlaybackSpeedPreset.all, id: \.self) { speed in
                Text(PlaybackSpeedPreset.label(speed)).tag(speed)
            }
        }
        .pickerStyle(.menu)
        .disabled(hasEpisode == false)

        Menu("Sleep Timer", systemImage: "moon.zzz") {
            SleepTimerMenuItems(player: player, isActive: isSleepTimerActive)
        }
        .disabled(hasEpisode == false)

        Divider()

        Button("Add Bookmark", systemImage: "bookmark") {
            Task {
                do { try await player.createBookmark() }
                catch { report(error) }
            }
        }
        .keyboardShortcut("d", modifiers: .command)
        .disabled(hasEpisode == false)
    }

    private var isSleepTimerActive: Bool {
        player.endDate != nil || player.stopAfterEpisode || player.isStopAfterChapterEnabled
    }

    private func report(_ error: Error) {
#if os(macOS)
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn’t Save Bookmark")
        alert.informativeText = error.localizedDescription
        alert.runModal()
#else
        navigation?.bookmarkCommandError = error.localizedDescription
#endif
    }
}

/// Sleep timer choices of the Playback menu and the Mac's playback controls.
struct SleepTimerMenuItems: View {
    @Bindable var player: Player
    let isActive: Bool

    var body: some View {
        ForEach([15, 30, 45, 60], id: \.self) { minutes in
            Button(Duration.seconds(minutes * 60).formatted(.units(allowed: [.minutes], width: .wide))) {
                player.setSleepTimer(minutes: minutes)
            }
        }
        Toggle("End of Episode", isOn: $player.stopAfterEpisode)

        Divider()

        Button("Turn Off Sleep Timer") { player.cancelSleepTimer() }
            .disabled(isActive == false)
    }
}

extension View {
    /// Shows why the menu's Add Bookmark failed. Attached to the main content
    /// and to the player covering it; only the visible one presents.
    func bookmarkCommandErrorAlert(_ navigation: AppNavigationModel, inPlayer: Bool) -> some View {
        alert("Couldn’t Save Bookmark", isPresented: Binding(
            get: { navigation.bookmarkCommandError != nil && navigation.isPlayerPresented == inPlayer },
            set: { if $0 == false { navigation.bookmarkCommandError = nil } }
        )) {
        } message: {
            Text(navigation.bookmarkCommandError ?? "")
        }
    }
}

/// Speeds offered by the menu bar and the Mac menu bar player.
enum PlaybackSpeedPreset {
    static let all: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    static func label(_ speed: Float) -> String {
        speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}
#endif
