import SwiftUI
import ESADesignKit

struct WatchRootView: View {
    private enum WatchPage: Hashable {
        case nowPlaying
        case upNext
        case inbox
    }

    @EnvironmentObject private var store: WatchSyncStore
    @EnvironmentObject private var playback: WatchPlaybackController
    @State private var isShowingSettings = false
    @State private var selectedPage: WatchPage = .nowPlaying
    @State private var selectedPlayerSource: WatchPlaybackMode?

    private var alertMessage: String? {
        playback.errorMessage ?? store.errorMessage
    }

    private var pageTitle: String {
        switch selectedPage {
        case .nowPlaying:
            if let selectedPlayerSource {
                return selectedPlayerSource.displayName
            }
            return String(localized: "Now Playing")
        case .upNext:
            return store.selectedPlaylistTitle
        case .inbox:
            return String(localized: "Inbox")
        }
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $selectedPage) {
                WatchNowPlayingPage(selectedSource: $selectedPlayerSource)
                    .tag(WatchPage.nowPlaying)

                WatchPlaylistPage {
                    selectedPage = .nowPlaying
                }
                    .tag(WatchPage.upNext)

                WatchInboxPage()
                    .tag(WatchPage.inbox)
            }
            .tabViewStyle(.page(indexDisplayMode: .automatic))
            .navigationTitle(pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selectedPage == .upNext {
                    ToolbarItem(placement: .topBarLeading) {
                        WatchPlaylistMenu()
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            isShowingSettings = true
                        } label: {
                            Label("Settings", systemImage: "gearshape.fill")
                                .foregroundStyle(.white)
                        }
                        .accessibilityLabel("Settings")
                        .accessibilityHint("Open watch storage and download settings")
                    }
                }

                if selectedPage == .nowPlaying, selectedPlayerSource != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            selectedPlayerSource = nil
                        } label: {
                            Label("Sources", systemImage: "rectangle.stack")
                        }
                        .foregroundStyle(.white)
                        .accessibilityHint("Returns to the playback source cards")
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            playback.presentAudioOutputGuidance()
                        } label: {
                            Label("Audio Output", systemImage: "airplayaudio")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .accessibilityLabel("Audio Output")
                        .accessibilityValue(playback.audioOutputName)
                        .accessibilityHint("Choose an audio destination from the system controls")
                        .disabled(selectedPlayerSource == .remotePhone && !playback.remotePlaybackAvailable)
                    }
                }

                if selectedPage == .inbox {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            store.refreshInbox()
                        } label: {
                            if store.isRefreshingInbox {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Label("Refresh Inbox", systemImage: "arrow.clockwise")
                                    .foregroundStyle(.white)
                            }
                        }
                        .disabled(store.isRefreshingInbox)
                        .accessibilityLabel(store.isRefreshingInbox ? "Refreshing inbox" : "Refresh Inbox")
                        .accessibilityHint("Loads the latest inbox episodes from your phone")
                    }
                }
            }
        }
#if SCREENSHOT_MODE
        .task {
            // The screen `.screenshots/capture.py` asked for.
            guard let screen = ProcessInfo.processInfo.environment["UPNEXT_WATCH_SCREEN"],
                  let episode = store.playlist.first else { return }
            playback.showForScreenshot(episode)
            switch screen {
            case "player": selectedPlayerSource = .local
            case "playlist": selectedPage = .upNext
            case "inbox": selectedPage = .inbox
            default: break
            }
        }
#endif
        .onOpenURL { url in
            // Complication taps only navigate; they never start playback or change the source.
            guard url.scheme == "upnext" else { return }
            switch url.host() {
            case "player":
                selectedPage = .nowPlaying
            case "playlist":
                selectedPage = .upNext
            case "watch-sync":
                selectedPage = .upNext
                isShowingSettings = true
            default:
                break
            }
        }
        .sheet(isPresented: $isShowingSettings) {
            NavigationStack {
                WatchStorageSettingsView()
                    .environmentObject(store)
            }
        }
        .alert(
            "Up Next Watch",
            isPresented: Binding(
                get: { alertMessage != nil },
                set: { isPresented in
                    if isPresented == false {
                        store.errorMessage = nil
                        playback.errorMessage = nil
                    }
                }
            )
        ) {
            Button("OK") {
                store.errorMessage = nil
                playback.errorMessage = nil
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }
}

private extension WatchPlaybackMode {
    var displayName: String {
        switch self {
        case .local: String(localized: "Apple Watch")
        case .remotePhone: "iPhone"
        }
    }
}

private struct WatchNowPlayingPage: View {
    @EnvironmentObject private var store: WatchSyncStore
    @EnvironmentObject private var playback: WatchPlaybackController
    @Binding var selectedSource: WatchPlaybackMode?

    var body: some View {
        Group {
            if let selectedSource {
                WatchSourcePlayerView(source: selectedSource)
            } else {
                WatchNowPlayingSourcesView { source in
                    store.setPlaybackMode(source)
                    selectedSource = source
                }
            }
        }
        .id(selectedSource?.rawValue ?? "sources")
    }
}

private struct WatchSourcePlayerView: View {
    @EnvironmentObject private var store: WatchSyncStore
    @EnvironmentObject private var playback: WatchPlaybackController
    let source: WatchPlaybackMode

    private var episodeID: String? {
        switch source {
        case .local:
            playback.localCurrentEpisode?.id
        case .remotePhone:
            store.phonePlaybackState?.currentEpisodeURL
        }
    }

    var body: some View {
        if let episodeID {
            WatchPlayerView(episodeID: episodeID, presentationStyle: .page)
        } else {
            WatchSourceIdleView(source: source)
        }
    }
}

private struct WatchNowPlayingSourcesView: View {
    @EnvironmentObject private var store: WatchSyncStore
    @EnvironmentObject private var playback: WatchPlaybackController
    let selectSource: (WatchPlaybackMode) -> Void

    var body: some View {
        ZStack {
            WatchAppBackground()

            ScrollView {
                VStack(spacing: 12) {
                    Text("Choose a playback source")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(maxWidth: .infinity, alignment: .leading)

                    WatchPlaybackSourceCard(
                        source: .local,
                        episode: playback.localCurrentEpisode,
                        status: playback.localCurrentEpisode == nil
                            ? String(localized: "Idle")
                            : (playback.localIsPlaying ? String(localized: "Playing") : String(localized: "Paused")),
                        position: playback.localDisplayedPlayPosition,
                        selectSource: selectSource
                    )

                    WatchPlaybackSourceCard(
                        source: .remotePhone,
                        episode: store.phonePlaybackState?.currentEpisodeURL.flatMap(store.episode(withID:)),
                        status: phoneStatus,
                        position: store.phonePlaybackState?.playPosition ?? 0,
                        selectSource: selectSource
                    )
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var phoneStatus: String {
        guard store.isPhoneReachable, store.hasRecentPhonePlaybackState else {
            return store.phonePlaybackState?.currentEpisodeURL == nil ? String(localized: "Unavailable") : String(localized: "Last known")
        }
        guard let state = store.phonePlaybackState else { return String(localized: "Unavailable") }
        guard state.currentEpisodeURL != nil else { return String(localized: "Idle") }
        return state.isPlaying ? String(localized: "Playing") : String(localized: "Paused")
    }
}

private struct WatchPlaybackSourceCard: View {
    let source: WatchPlaybackMode
    let episode: WatchSyncEpisode?
    let status: String
    let position: Double
    let selectSource: (WatchPlaybackMode) -> Void

    var body: some View {
        Button {
            selectSource(source)
        } label: {
            WatchPanel {
                HStack(spacing: 10) {
                    WatchArtworkView(url: episode?.artworkURL(at: position), title: source.displayName)
                        .frame(width: 62, height: 62)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label(source.displayName, systemImage: source == .local ? "applewatch" : "iphone")
                                .font(.headline)
                            Spacer()
                            Text(status)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(status == String(localized: "Unavailable") ? .orange : .white.opacity(0.78))
                        }

                        Text(episode?.title ?? (status == String(localized: "Unavailable") ? String(localized: "Playback state is unavailable") : String(localized: "No episode selected")))
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let podcastTitle = episode?.podcastTitle, podcastTitle.isEmpty == false {
                            Text(podcastTitle)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.64))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(source.displayName) playback")
        .accessibilityValue("\(status), \(episode?.title ?? "no episode")")
        .accessibilityHint("Opens this playback source")
    }
}

private struct WatchSourceIdleView: View {
    let source: WatchPlaybackMode

    var body: some View {
        ZStack {
            WatchAppBackground()
            WatchEmptyState(
                systemName: source == .local ? "applewatch" : "iphone",
                title: String(localized: "\(source.displayName) is idle"),
                detail: source == .local
                    ? String(localized: "Choose an episode from Up Next to start playback on Apple Watch.")
                    : String(localized: "Start playback on the iPhone to control it from this watch.")
            ) {}
        }
    }
}

private struct WatchPlaylistMenu: View {
    @EnvironmentObject private var store: WatchSyncStore
    @State private var isShowingPicker = false

    var body: some View {
        Button {
            isShowingPicker = true
        } label: {
            Image(systemName: "list.bullet")
                .foregroundStyle(.white)
        }
        .disabled(store.playlists.isEmpty)
        .confirmationDialog("Playlist", isPresented: $isShowingPicker, titleVisibility: .visible) {
            ForEach(store.playlists) { playlist in
                Button(playlist.isSelected ? "\(playlist.title) (Selected)" : playlist.title) {
                    store.selectPlaylist(playlist)
                }
            }
            Button(role: .cancel) {}
        }
        .accessibilityLabel("Playlist")
        .accessibilityValue(store.selectedPlaylistTitle)
        .accessibilityHint("Choose which playlist appears on the watch")
    }
}

private struct WatchPlaylistPage: View {
    @EnvironmentObject private var store: WatchSyncStore
    @EnvironmentObject private var playback: WatchPlaybackController
    let showNowPlaying: () -> Void

    var body: some View {
        ZStack {
            WatchAppBackground()

            ScrollView {
                VStack(spacing: 12) {
                    if let currentEpisode = playback.currentEpisode {
                        Button(action: showNowPlaying) {
                            WatchNowPlayingHero(episode: currentEpisode)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Now playing \(currentEpisode.title)")
                        .accessibilityHint("Opens the full now playing screen")
                    }

                    if store.isRemoteControlEnabled {
                        WatchRemoteStatusCard()
                    } else {
                        WatchOfflineSummaryCard()
                    }

                    if store.playlist.isEmpty {
                        WatchEmptyState(
                            systemName: "text.line.first.and.arrowtriangle.forward",
                            title: String(localized: "\(store.selectedPlaylistTitle) is empty"),
                            detail: String(localized: "Refresh from the phone to pull in the latest playlist.")
                        ) {
                            store.requestSnapshot()
                        }
                    } else if store.visiblePlaylist.isEmpty {
                        WatchEmptyState(
                            systemName: "arrow.down.circle",
                            title: String(localized: "Nothing downloaded"),
                            detail: String(localized: "No episode in \(store.selectedPlaylistTitle) is on the watch yet.")
                        ) {
                            store.showDownloadedOnly = false
                        }
                    } else {
                        ForEach(store.visiblePlaylist) { episode in
                            WatchPlaylistCard(episode: episode, showNowPlaying: showNowPlaying)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .scrollIndicators(.hidden)
        }
    }
}

private struct WatchRemoteStatusCard: View {
    @EnvironmentObject private var store: WatchSyncStore

    var body: some View {
        WatchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("iPhone Remote")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.84))
                    Spacer()
                    Text(statusText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(statusColor)
                }

                if store.isPhoneReachable == false && store.hasRecentPhonePlaybackState == false {
                    Text("Open the iPhone app once so the watch can control playback.")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.78))
                }
            }
        }
    }

    private var statusText: String {
        if store.isPhoneReachable { return String(localized: "Live") }
        if store.hasRecentPhonePlaybackState { return String(localized: "Snapshot") }
        return String(localized: "Unavailable")
    }

    private var statusColor: Color {
        if store.isPhoneReachable { return .upNextAccent }
        if store.hasRecentPhonePlaybackState { return .orange }
        return .red
    }
}

/// At-a-glance offline readiness for the selected playlist.
private struct WatchOfflineSummaryCard: View {
    @EnvironmentObject private var store: WatchSyncStore

    var body: some View {
        let readiness = store.offlineReadiness
        WatchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Ready offline")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.84))
                    Spacer()
                    Text("\(readiness.ready) of \(readiness.total)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white)
                }

                if let seconds = readiness.remainingSeconds {
                    Text("\(watchPlaybackTime(seconds)) left on the watch")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.78))
                }

                WatchProgressBar(progress: store.usedStorageBytes == 0 || store.storageSettings.maxStorageBytes == 0 ? 0 : Double(store.usedStorageBytes) / Double(store.storageSettings.maxStorageBytes))
                    .accessibilityHidden(true)

                Text("Storage \(store.usedStorageDescription) of \(store.storageLimitDescription)")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.78))

                Toggle("Downloaded only", isOn: $store.showDownloadedOnly)
                    .font(.caption2)
            }
            .accessibilityElement(children: .contain)
        }
    }
}

private struct WatchStorageStatusCard: View {
    @EnvironmentObject private var store: WatchSyncStore

    var body: some View {
        WatchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Watch Storage")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.84))
                    Spacer()
                    Text(store.usedStorageDescription)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white)
                }

                WatchProgressBar(progress: storageProgress)
/*
                Text("Downloads prefer Wi-Fi and stay within your watch storage limit.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.78))
 */
            }
        }
    }

    private var storageProgress: Double {
        guard store.storageSettings.maxStorageBytes > 0 else { return 0 }
        return Double(store.usedStorageBytes) / Double(store.storageSettings.maxStorageBytes)
    }
}

private struct WatchRemotePlaylistControls: View {
    @EnvironmentObject private var store: WatchSyncStore
    @State private var isShowingActions = false
    let episode: WatchSyncEpisode

    private var episodeIndex: Int? {
        store.playlist.firstIndex(where: { $0.episodeURL == episode.episodeURL })
    }

    private var canMoveUp: Bool {
        (episodeIndex ?? 0) > 0
    }

    private var canMoveDown: Bool {
        guard let episodeIndex else { return false }
        return episodeIndex < store.playlist.count - 1
    }

    var body: some View {
        Button("Manage") {
            isShowingActions = true
        }
        .buttonStyle(WatchCapsuleButtonStyle(accent: .upNextAccent))
        .disabled(store.isRemoteControlAvailable == false)
        .confirmationDialog("Manage Episode", isPresented: $isShowingActions, titleVisibility: .visible) {
            if canMoveUp {
                Button("Move Up") {
                    store.remoteMovePlaylistEpisode(episode, offset: -1)
                }
            }

            if canMoveDown {
                Button("Move Down") {
                    store.remoteMovePlaylistEpisode(episode, offset: 1)
                }
            }

            Button("Remove", role: .destructive) {
                store.remoteRemoveFromPlaylist(episode)
            }

            Button(role: .cancel) {}
        }
    }
}

private struct WatchNowPlayingHero: View {
    @EnvironmentObject private var playback: WatchPlaybackController
    let episode: WatchSyncEpisode

    var body: some View {
        WatchPanel {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    WatchArtworkView(
                        url: playback.artworkURL(for: episode),
                        title: episode.title
                    )
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Now Playing")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.upNextAccent)

                        Text(episode.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let chapterTitle = playback.currentChapter?.title {
                            Text(chapterTitle)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                    }
                }

                WatchProgressBar(progress: playback.progress)

                HStack {
                    Text(watchPlaybackTime(playback.displayedPlayPosition))
                    Spacer()
                    Text(watchPlaybackTime(playback.currentDuration ?? 0))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.84))
            }
        }
    }
}

private struct WatchPlaylistCard: View {
    @EnvironmentObject private var store: WatchSyncStore
    @EnvironmentObject private var playback: WatchPlaybackController
    @Environment(\.deviceUIStyle) var style

    let episode: WatchSyncEpisode
    let showNowPlaying: () -> Void

    var body: some View {
        WatchPanel {
            VStack(alignment: .leading, spacing: 10) {
                if playback.isCurrentEpisode(episode) {
                    Button(action: showNowPlaying) {
                        episodeHeader
                            
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Now playing \(episode.title)")
                    .accessibilityHint("Opens full playback controls")
                } else {
                    NavigationLink {
                        WatchPlayerView(episodeID: episode.id)
                    } label: {
                        episodeHeader
                    }
                    .buttonStyle(.plain)
                }

                if let progress = playback.displayedProgress(for: episode) {
                    VStack(spacing: 6) {
                        WatchProgressBar(progress: progress)
                        HStack {
                            Text(watchPlaybackTime(playback.displayedPosition(for: episode)))
                            Spacer()
                            Text(watchPlaybackTime(episode.duration ?? 0))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.78))
                    }
                }

                if store.isRemoteControlEnabled == false,
                   let syncProgress = store.syncProgress(for: episode),
                   store.isDownloaded(episode) == false {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Syncing")
                            Spacer()
                            Text(syncProgress, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.upNextAccent)

                        WatchProgressBar(progress: syncProgress)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Syncing \(episode.title)")
                    .accessibilityValue(Text(syncProgress.formatted(.percent.precision(.fractionLength(0)))))
                }

                HStack(spacing: 8) {
                    Button(playback.isActivelyPlaying(episode) ? "Pause" : "Play") {
                        playback.togglePlayback(for: episode)
                    }
                    .buttonStyle(WatchCapsuleButtonStyle(accent: .upNextAccent))
                    .disabled(store.isRemoteControlEnabled && store.isRemoteControlAvailable == false)

                    if store.isRemoteControlEnabled {
                        WatchRemotePlaylistControls(episode: episode)
                    } else {
                        if store.isDownloaded(episode) {
                            Button("Remove") {
                                store.removeDownload(episode)
                            }
                            .buttonStyle(WatchCapsuleButtonStyle(accent: .red))
                        } else {
                            Button(store.isDownloading(episode) ? "Loading…" : "Download") {
                                store.downloadEpisode(episode)
                            }
                            .disabled(store.isDownloading(episode))
                            .buttonStyle(WatchCapsuleButtonStyle(accent: .upNextAccent))
                        }
                    }
                }

                if store.isRemoteControlEnabled == false,
                   let message = offlineMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.74))
                }
            }
        }
    }

    private var offlineMessage: LocalizedStringKey? {
        switch store.offlineState(for: episode) {
        case .ready, .syncing: nil
        case .waitingForPhone: "Waiting for the iPhone to send it"
        case .waitingForNetwork: "Waiting for a permitted network"
        case .failed: "Download failed. Tap Download to retry."
        case .storageFull: "Not enough watch storage"
        case .notAvailable: "Streaming only. Not available offline."
        }
    }

    private var currentChapter: WatchSyncChapter? {
        if playback.isCurrentEpisode(episode) {
            return playback.currentChapter
        }

        return episode.chapter(at: episode.playPosition)
    }

    private var episodeHeader: some View {
        HStack(spacing: 10) {
            WatchArtworkView(
                url: playback.artworkURL(for: episode),
                title: episode.title
            )
            .frame(width: 54, height: 54)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: 6) {
                    Text(episode.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if playback.isActivelyPlaying(episode) {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.upNextAccent)
                            .accessibilityHidden(true)
                    }
                }

                if let podcastTitle = episode.podcastTitle, podcastTitle.isEmpty == false {
                    Text(podcastTitle)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    
                    if store.isRemoteControlEnabled {
                        Image(systemName: "iphone")
                            .accessibilityLabel("iPhone Remote")
                    } else if store.isDownloaded(episode) {
                        Image(systemName: style.sfSymbolName)
                            .accessibilityLabel("Downloaded")
                    } else {
                        Image(systemName: "cloud")
                            .accessibilityLabel("Not downloaded")
                    }
                    /*
                    WatchInfoPill(
                        text: store.isDownloaded(episode) ? String(localized: "On Watch") : (episode.phoneHasLocalFile ? String(localized: "Sync Ready") : String(localized: "Stream")),
                        accent: store.isDownloaded(episode) ? .teal : .orange
                    )

                    if let chapter = currentChapter {
                        WatchInfoPill(text: chapter.title, accent: .white.opacity(0.22))
                    }
 */
                }
            }
        }
    }
}

private struct WatchInboxPage: View {
    @EnvironmentObject private var store: WatchSyncStore

    var body: some View {
        ZStack {
            WatchAppBackground()

            ScrollView {
                VStack(spacing: 12) {
                    WatchPanel {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Inbox")
                                .font(.headline)
                                .foregroundStyle(.white)

                            Text("Pull new episodes from the phone, then send the ones you want into \(store.selectedPlaylistTitle).")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.78))

                            Button(store.isRefreshingInbox ? "Refreshing…" : "Refresh Inbox") {
                                store.refreshInbox()
                            }
                            .buttonStyle(WatchCapsuleButtonStyle(accent: .upNextAccent))
                            .disabled(store.isRefreshingInbox)
                        }
                    }

                    if store.inbox.isEmpty {
                        WatchEmptyState(
                            systemName: "tray",
                            title: String(localized: "Inbox is empty"),
                            detail: String(localized: "Refresh from the watch whenever you want the latest feed updates.")
                        ) {
                            store.refreshInbox()
                        }
                    } else {
                        ForEach(store.inbox) { episode in
                            WatchInboxCard(episode: episode)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .scrollIndicators(.hidden)
        }
    }
}

private struct WatchInboxCard: View {
    @EnvironmentObject private var store: WatchSyncStore
    let episode: WatchSyncEpisode

    var body: some View {
        WatchPanel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    WatchArtworkView(
                        url: episode.resolvedImageURL,
                        title: episode.title
                    )
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(episode.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let podcastTitle = episode.podcastTitle, podcastTitle.isEmpty == false {
                            Text(podcastTitle)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                    }
                }

                Button {
                    store.queueEpisode(episode, downloadAfterQueue: episode.resolvedAudioURL != nil)
                } label: {
                    Text(episode.resolvedAudioURL == nil ? "Add to \(store.selectedPlaylistTitle)" : "Queue + Download")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(WatchCapsuleButtonStyle(accent: .upNextAccent))
                .accessibilityHint("Adds this episode to \(store.selectedPlaylistTitle) and downloads it when available")
            }
        }
    }
}

private struct WatchEmptyState: View {
    let systemName: String
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        WatchPanel {
            VStack(spacing: 10) {
                Image(systemName: systemName)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.82))
                    .accessibilityHidden(true)

                Text(title)
                    .font(.headline)
                    .foregroundStyle(.white)

                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)

                Button("Sync Now", action: action)
                    .buttonStyle(WatchCapsuleButtonStyle(accent: .upNextAccent))
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct WatchInfoPill: View {
    let text: String
    let accent: Color

    var body: some View {
        Text(text)
            .font(.caption2)
            .scaledToFit()
            .minimumScaleFactor(0.01)
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(accent)
            )
            
    }
    
    
}

extension DeviceUIStyle {
    var sfSymbolName: String {
        switch self {
        case .iphoneHomeButton: return "iphone.gen1"
        case .iphoneNotch: return "iphone.gen2"
        case .iphoneDynamicIsland: return "iphone.gen3"
        case .ipadHomeButton: return "ipad.gen1"
        case .ipadNoHomeButton: return "ipad.gen2"
        case .appleWatch: return "applewatch"
        case .visionPro: return "visionpro"
        case .macLaptop: return "macbook"
        case .macMini: return "macmini"
        case .macPro: return "macpro.gen3"
        case .macDesktop: return "desktopcomputer"
        @unknown default: return "questionmark.square.dashed"
        }
    }
}

#if DEBUG
#Preview("Watch Root") {
    let store = WatchSyncStore.preview()
    let playback = WatchPlaybackController()
    playback.attach(store: store)

    return WatchRootView()
        .environmentObject(store)
        .environmentObject(playback)
}

#Preview("Watch Root Empty") {
    let store = WatchSyncStore.preview(
        snapshot: WatchSyncSnapshot(
            generatedAt: .now,
            playlist: [],
            inbox: [],
            playlists: WatchPreviewData.playlists
        ),
        downloadedEpisodes: [],
        usedStorageBytes: 0
    )
    let playback = WatchPlaybackController()
    playback.attach(store: store)

    return WatchRootView()
        .environmentObject(store)
        .environmentObject(playback)
}
#endif
