#if os(tvOS)
import SwiftUI

struct TVRootView: View {
    @Environment(TVPlayer.self) private var player
    @Environment(TVLibrary.self) private var library
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var player = player
        TabView {
            Tab("Up Next", systemImage: "list.bullet") {
                NavigationStack { TVUpNextView() }
            }
            Tab("Podcasts", systemImage: "square.grid.2x2") {
                NavigationStack { TVPodcastGridView() }
            }
            Tab("Settings", systemImage: "gearshape") {
                TVSettingsView()
            }
        }
        .fullScreenCover(isPresented: $player.isPresented, onDismiss: player.stop) {
            TVPlayerScreen(player: player.player, artwork: player.artwork)
                .ignoresSafeArea()
        }
        .onChange(of: scenePhase) { old, new in
            // Another device may have moved on while the app was away.
            if old == .background, new != .background {
                Task { await library.refresh() }
            }
        }
    }
}

struct TVUpNextView: View {
    @Environment(TVLibrary.self) private var library

    var body: some View {
        List {
            if let episode = library.continueEpisode {
                Section("Continue Listening") {
                    TVEpisodeRow(episode: episode)
                }
            }
            if library.upNext.isEmpty == false {
                Section("Up Next") {
                    ForEach(library.upNext) { episode in
                        TVEpisodeRow(episode: episode)
                    }
                }
            }
        }
        .overlay {
            if library.upNext.isEmpty, library.continueEpisode == nil {
                if library.isRefreshing {
                    ProgressView("Loading…")
                } else {
                    ContentUnavailableView(
                        "Nothing Up Next",
                        systemImage: "list.bullet",
                        description: Text("Episodes you add to Up Next on any of your devices appear here.")
                    )
                }
            }
        }
    }
}

struct TVPodcastGridView: View {
    @Environment(TVLibrary.self) private var library

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 48)], spacing: 56) {
                ForEach(library.podcasts) { podcast in
                    NavigationLink(value: podcast.feedURL) {
                        VStack(spacing: 16) {
                            TVArtwork(url: podcast.artworkURL, size: 300)
                            Text(podcast.title)
                                .font(.caption)
                                .lineLimit(2, reservesSpace: true)
                                .multilineTextAlignment(.center)
                                .frame(width: 300)
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.vertical, 40)
        }
        .navigationDestination(for: URL.self) { TVPodcastView(feedURL: $0) }
        .overlay {
            if library.podcasts.isEmpty {
                if library.isRefreshing {
                    ProgressView("Loading…")
                } else {
                    ContentUnavailableView(
                        "No Subscriptions",
                        systemImage: "dot.radiowaves.left.and.right",
                        description: Text("Subscribe on your iPhone, iPad or Mac. Podcasts appear here once iCloud has synced.")
                    )
                }
            }
        }
    }
}

struct TVPodcastView: View {
    @Environment(TVLibrary.self) private var library
    let feedURL: URL

    var body: some View {
        let podcast = library.podcasts.first { $0.feedURL == feedURL }
        List {
            Section(podcast?.title ?? "") {
                ForEach(podcast?.episodes ?? []) { episode in
                    TVEpisodeRow(episode: episode)
                }
            }
        }
        .overlay {
            if podcast?.loadFailed == true {
                ContentUnavailableView(
                    "Feed Unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text("This feed could not be loaded. Private feeds that need a sign-in are not supported on Apple TV yet.")
                )
            }
        }
    }
}

/// Select to play; hold the clickpad for Up Next actions.
struct TVEpisodeRow: View {
    @Environment(TVLibrary.self) private var library
    @Environment(TVPlayer.self) private var player
    let episode: TVEpisode

    var body: some View {
        Button {
            player.play(episode)
        } label: {
            HStack(spacing: 32) {
                TVArtwork(url: episode.artworkURL, size: 140)
                VStack(alignment: .leading, spacing: 8) {
                    Text(episode.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(episode.podcastTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 24) {
                        if let date = episode.publishDate {
                            Text(date, format: .dateTime.day().month().year())
                        }
                        if let duration = episode.duration {
                            Text(Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                        }
                        if library.isPlayed(episode) {
                            Label("Played", systemImage: "checkmark")
                        } else if library.resumePosition(for: episode) > 1 {
                            Label("In Progress", systemImage: "play.circle")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
        }
        .contextMenu {
            if library.isQueued(episode) {
                Button("Remove from Up Next", systemImage: "minus.circle", role: .destructive) {
                    Task { await library.removeFromUpNext(episode) }
                }
            } else {
                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    Task { await library.addToUpNext(episode, next: true) }
                }
                Button("Add to Up Next", systemImage: "text.line.last.and.arrowtriangle.forward") {
                    Task { await library.addToUpNext(episode, next: false) }
                }
            }
        }
    }
}

struct TVArtwork: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Color.secondary.opacity(0.2)
                Image(systemName: "waveform")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 16))
    }
}

struct TVSettingsView: View {
    @Environment(TVLibrary.self) private var library

    var body: some View {
        Form {
            Section("iCloud") {
                LabeledContent("Podcasts", value: library.podcasts.count, format: .number)
                LabeledContent("Up Next", value: library.upNext.count, format: .number)
                if let lastSync = library.lastSync {
                    LabeledContent("Last Received") {
                        Text(lastSync, format: .dateTime.hour().minute())
                    }
                }
                Button("Refresh Feeds") {
                    Task { await library.refresh(force: true) }
                }
                .disabled(library.isRefreshing)
            }
            Section {
                Text("Apple TV uses the iCloud account of the current user. Subscribe to podcasts on your iPhone, iPad or Mac.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
#endif
