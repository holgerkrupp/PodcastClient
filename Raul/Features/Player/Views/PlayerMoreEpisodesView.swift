import SwiftData
import SwiftUI

/// The player's Episodes tab: the other episodes of the playing podcast, newest first.
struct PlayerMoreEpisodesView: View {
    let episode: Episode
    /// How far the rows reach into the margins around the player's content.
    var rowOutset: CGFloat = 0

    @Environment(\.modelContext) private var modelContext
    @State private var episodeIDs: [PersistentIdentifier] = []
    @State private var episodeURLs: [URL?] = []
    @State private var episodes: [Episode] = []
    @State private var visibleLimit = Self.pageSize
    @State private var isLoading = true
    @State private var loadError = false
    @State private var reloadGeneration = 0
#if os(macOS)
    @State private var navigation = MacEpisodeListNavigation()
#else
    @State private var openedEpisode: Episode?
#endif

    private static let pageSize = 20

    private struct LoadKey: Equatable {
        let episodeID: PersistentIdentifier
        let generation: Int
    }

    var body: some View {
#if !os(macOS)
        // Without this read the view isn't updated when a row sets the episode,
        // and the episode page never appears: the binding below doesn't count.
        let _ = openedEpisode
#endif
        VStack(alignment: .leading, spacing: 12) {
            if let podcastTitle = episode.displayPodcastTitle, podcastTitle.isEmpty == false {
                Text("More from \(podcastTitle)")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }

            if episodes.isEmpty == false {
                // Lazy: a row and its artwork load when they scroll into view.
                LazyVStack(spacing: 0) {
                    ForEach(episodes.enumerated(), id: \.element.persistentModelID) { index, other in
                        PlayerMoreEpisodesRow(
                            episode: other,
                            groupPosition: EpisodeRowGroupPosition(index: index, count: episodes.count),
                            open: { open(other) }
                        )
#if os(macOS) || os(visionOS)
                        Divider()
#endif
                    }
                }
                .padding(.horizontal, -rowOutset)

                if episodeIDs.count > episodes.count {
                    Button("Show More Episodes", systemImage: "chevron.down") {
                        visibleLimit += Self.pageSize
                        showVisiblePage()
                    }
                    .buttonStyle(.borderless)
                }
            } else if isLoading {
                ProgressView("Loading episodes…")
                    .frame(maxWidth: .infinity, minHeight: 100)
            } else if loadError {
                ContentUnavailableView {
                    Label("Episodes Unavailable", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                } actions: {
                    Button("Retry") { reloadGeneration &+= 1 }
                }
            } else {
                ContentUnavailableView(
                    "No Other Episodes",
                    systemImage: "rectangle.stack",
                    description: Text("This is the only episode of this podcast in your library.")
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: LoadKey(episodeID: episode.persistentModelID, generation: reloadGeneration)) {
            await load()
        }
        .accessibilityElement(children: .contain)
#if os(macOS)
        .macEpisodeListDestinations(navigation)
#elseif os(visionOS)
        .navigationDestination(item: $openedEpisode) { EpisodeDetailView(episode: $0) }
#else
        // The player has no navigation stack on iPhone and iPad.
        .environment(\.openEpisodeDetails, open)
        .sheet(item: $openedEpisode) { opened in
            NavigationStack { EpisodeDetailView(episode: opened) }
                .presentationDragIndicator(.visible)
        }
#endif
    }

    private func open(_ other: Episode) {
#if os(macOS)
        navigation.episode = other
#else
        openedEpisode = other
#endif
    }

    private func load() async {
        isLoading = true
        loadError = false
        defer { isLoading = false }
        // Sideloaded files have no podcast.
        guard let podcastID = episode.podcast?.persistentModelID else {
            (episodeIDs, episodeURLs, episodes) = ([], [], [])
            return
        }
        let currentID = episode.persistentModelID
        do {
            let result = try await PodcastEpisodeFilterActor(modelContainer: modelContext.container).episodeIDs(
                podcastID: podcastID,
                request: PodcastEpisodeFilterRequest(
                    query: "",
                    searchInTitle: false,
                    searchInAuthor: false,
                    searchInDescription: false,
                    searchInTranscript: false,
                    hidePlayedAndArchived: false,
                    sort: .newestFirst
                )
            )
            guard Task.isCancelled == false else { return }
            let others = zip(result.episodeIDs, result.episodeURLs).filter { $0.0 != currentID }
            episodeIDs = others.map(\.0)
            episodeURLs = others.map(\.1)
            showVisiblePage()
        } catch {
            guard Task.isCancelled == false else { return }
            loadError = true
        }
    }

    private func showVisiblePage() {
        do {
            episodes = try modelContext.episodes(
                forPageIDs: Array(episodeIDs.prefix(visibleLimit)),
                urls: Array(episodeURLs.prefix(visibleLimit))
            )
        } catch {
            loadError = true
        }
    }
}

/// The app's standard row, in the style chosen in Settings → Appearance. The
/// player's content is not a List, so the row opens the episode page itself.
private struct PlayerMoreEpisodesRow: View {
    let episode: Episode
    let groupPosition: EpisodeRowGroupPosition
    let open: () -> Void

    private let rowStyle = EpisodeRowStylePreference()

    var body: some View {
        let row = EpisodeRowView(
            episode: episode,
            actionContext: .podcastDetail,
            groupPosition: groupPosition
        )
        .buttonStyle(.plain)
        .contentShape(.rect)

#if os(macOS)
        row
            .onTapGesture(count: 2, perform: open)
            .contextMenu { MacEpisodeActions(episodes: [episode], actionContext: .podcastDetail) }
#else
        if rowStyle.style == .buttonsOnTap {
            // The tap shows the buttons; one of them is Details.
            row.episodeRowSwipeActions(for: episode)
        } else {
            // Not a Button: the row contains buttons of its own.
            row
                .onTapGesture(perform: open)
                .accessibilityAction(named: "Details", open)
                .episodeRowSwipeActions(for: episode)
        }
#endif
    }
}
