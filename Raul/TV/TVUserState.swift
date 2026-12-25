#if os(tvOS)
import Foundation
import SwiftData

/// The Apple TV copy of the synced `UserState.sqlite`. It uses the same models
/// and CloudKit container as the iPhone, iPad and Mac apps.
enum TVUserState {
    static let cloudContainerIdentifier = "iCloud.de.holgerkrupp.PodcastClient"

    /// Screenshot and simulator runs without an iCloud account.
    static var usesSampleData: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["UPNEXT_TV_SAMPLE"] == "1"
#else
        false
#endif
    }

    static func makeContainer() throws -> ModelContainer {
        let schema = Schema(UserStateSchema.models)
        let configuration: ModelConfiguration
        if usesSampleData {
            configuration = ModelConfiguration(
                "UserState",
                schema: schema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        } else {
            // tvOS offers no durable app storage. If the system purges Caches,
            // the next launch downloads everything from iCloud again.
            configuration = ModelConfiguration(
                "UserState",
                schema: schema,
                url: URL.cachesDirectory.appending(path: "UserState.sqlite"),
                cloudKitDatabase: .private(cloudContainerIdentifier)
            )
        }
        let container = try ModelContainer(for: schema, configurations: configuration)
#if DEBUG
        if usesSampleData { TVSampleData.seed(into: container) }
#endif
        return container
    }
}

#if DEBUG
enum TVSampleData {
    private static let environment = ProcessInfo.processInfo.environment

    /// `.screenshots/capture.py` passes its own invented feeds.
    static let feeds = environment["UPNEXT_TV_SAMPLE_FEEDS"]?.split(separator: ",").map(String.init) ?? [
        "https://feeds.simplecast.com/BqbsxVfO",
        "https://feeds.megaphone.fm/vergecast"
    ]
    /// The screen to open, for screenshots.
    static let screen = TVUserState.usesSampleData ? environment["UPNEXT_TV_SCREEN"] : nil

    static func seed(into container: ModelContainer) {
        let context = ModelContext(container)
        for feed in feeds {
            context.insert(SubscriptionSync(feedURL: feed))
        }
        // "feed|guid" in Up Next order; the first one is the current episode.
        let queue = environment["UPNEXT_TV_SAMPLE_QUEUE"]?.split(separator: ",") ?? []
        for (index, entry) in queue.enumerated() {
            let parts = entry.split(separator: "|").map(String.init)
            guard parts.count == 2 else { continue }
            let identity = EpisodeStableIdentity.make(
                feedURL: URL(string: parts[0]), episodeGUID: parts[1], enclosureURL: nil, episodeURL: nil, linkURL: nil
            )
            context.insert(PlaylistEntrySync(
                playlistID: TVLibrary.upNextID, feedURL: identity.feedURL, episodeID: identity.episodeID, sortIndex: index
            ))
            guard index == 0, let position = environment["UPNEXT_TV_SAMPLE_POSITION"].flatMap(Double.init) else { continue }
            context.insert(EpisodeStateSync(
                feedURL: identity.feedURL, episodeID: identity.episodeID,
                playPosition: position, maxPlayPosition: position, lastPlayedAt: .now
            ))
            context.insert(PlaybackSessionSync(
                deviceID: "sample",
                snapshot: PlaybackSessionSnapshot(identity: identity, episodeURL: "", position: position, isPlaying: false),
                updatedAt: .now
            ))
        }
        try? context.save()
    }

    /// Waits for the sample feeds, then opens the requested screen.
    @MainActor
    static func openScreen(library: TVLibrary, player: TVPlayer, push: (TVRoute) -> Void) async {
        while library.upNext.count < (environment["UPNEXT_TV_SAMPLE_QUEUE"]?.split(separator: ",").count ?? 1) {
            guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
        }
        guard let episode = library.upNext.first else { return }
        switch screen {
        case "podcast": push(.podcast(episode.feedURL))
        case "episode": push(.episode(episode))
        case "player": player.play(episode)
        default: break
        }
    }
}
#endif
#endif
