//
//  LibraryEntities.swift
//  PlayerIntentsExtension
//
//  App entities for library content, and the intents that act on them.
//

import AppIntents
import Foundation
import SwiftData

// MARK: - Episode

struct EpisodeEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Episode")
    static let defaultQuery = EpisodeEntityQuery()

    /// The episode's audio URL. Every device keys the episode by this URL,
    /// so the identifier is the same across the user's devices.
    let id: String
    let title: String
    let podcastTitle: String?
    let imageURL: URL?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            subtitle: podcastTitle.map { "\($0)" },
            image: imageURL.map { DisplayRepresentation.Image(url: $0) }
        )
    }

    init?(episode: Episode) {
        guard let url = episode.url else { return nil }
        id = url.absoluteString
        title = episode.title
        podcastTitle = episode.podcast?.title
        imageURL = episode.imageURL ?? episode.podcast?.imageURL
    }

    init(snapshot: IntentEpisodeSnapshot) {
        id = snapshot.id
        title = snapshot.title
        podcastTitle = snapshot.podcastTitle
        imageURL = snapshot.imageURL
    }
}

@available(iOS 27.0, macOS 27.0, *)
extension EpisodeEntity: SyncableEntity {}

struct EpisodeEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [EpisodeEntity.ID]) async throws -> [EpisodeEntity] {
        try await LibraryEntityLookup.episodes(withURLStrings: identifiers).map(EpisodeEntity.init(snapshot:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [EpisodeEntity] {
        try await LibraryEntityLookup.episodes(matching: string).map(EpisodeEntity.init(snapshot:))
    }

    @MainActor
    func suggestedEntities() async throws -> [EpisodeEntity] {
        try await LibraryEntityLookup.upNextEpisodes().map(EpisodeEntity.init(snapshot:))
    }
}

// MARK: - Podcast

struct PodcastEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Podcast")
    static let defaultQuery = PodcastEntityQuery()

    /// The podcast's feed URL, which is the same on every device.
    let id: String
    let title: String
    let author: String?
    let imageURL: URL?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            subtitle: author.map { "\($0)" },
            image: imageURL.map { DisplayRepresentation.Image(url: $0) }
        )
    }

    init?(podcast: Podcast) {
        guard let feed = podcast.feed else { return nil }
        id = feed.absoluteString
        title = podcast.title
        author = podcast.author
        imageURL = podcast.imageURL
    }

    init(snapshot: IntentPodcastSnapshot) {
        id = snapshot.id
        title = snapshot.title
        author = snapshot.author
        imageURL = snapshot.imageURL
    }
}

@available(iOS 27.0, macOS 27.0, *)
extension PodcastEntity: SyncableEntity {}

struct PodcastEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [PodcastEntity.ID]) async throws -> [PodcastEntity] {
        try await LibraryEntityLookup.podcasts(withFeedStrings: identifiers).map(PodcastEntity.init(snapshot:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [PodcastEntity] {
        try await LibraryEntityLookup.subscribedPodcasts(matching: string).map(PodcastEntity.init(snapshot:))
    }

    @MainActor
    func suggestedEntities() async throws -> [PodcastEntity] {
        try await LibraryEntityLookup.subscribedPodcasts().map(PodcastEntity.init(snapshot:))
    }
}

// MARK: - Personal collections

struct PodcastCollectionEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Podcast Collection")
    static let defaultQuery = PodcastCollectionEntityQuery()

    /// The collection's portable UUID string, not a SwiftData persistent ID.
    let id: String
    let title: String
    let symbolName: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }

    init(snapshot: PodcastCollectionDefinition) {
        id = snapshot.id.uuidString
        title = snapshot.name
        symbolName = snapshot.symbolName
    }
}

struct PodcastCollectionEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [PodcastCollectionEntity.ID]) async throws -> [PodcastCollectionEntity] {
        let snapshot = try await PodcastCollectionIntentSupport.snapshot()
        return snapshot.activeDefinitions
            .filter { identifiers.contains($0.id.uuidString) }
            .map(PodcastCollectionEntity.init(snapshot:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [PodcastCollectionEntity] {
        let snapshot = try await PodcastCollectionIntentSupport.snapshot()
        return snapshot.activeDefinitions
            .filter { $0.name.localizedCaseInsensitiveContains(string) }
            .prefix(25)
            .map(PodcastCollectionEntity.init(snapshot:))
    }

    @MainActor
    func suggestedEntities() async throws -> [PodcastCollectionEntity] {
        let snapshot = try await PodcastCollectionIntentSupport.snapshot()
        return snapshot.activeDefinitions
            .prefix(25)
            .map(PodcastCollectionEntity.init(snapshot:))
    }
}

@MainActor
enum PodcastCollectionIntentSupport {
    static func workspace() async throws -> PodcastCollectionWorkspace {
        let workspace = PodcastCollectionWorkspace.shared
        if workspace.isConfigured == false {
            await workspace.configure(userStateContainer: try await preparedIntentModelContainer())
        } else {
            await workspace.refresh()
        }
        return workspace
    }

    static func snapshot() async throws -> PodcastCollectionsSnapshot {
        let workspace = try await workspace()
        return workspace.snapshot
    }

    static func collectionID(for entity: PodcastCollectionEntity) throws -> UUID {
        guard let id = UUID(uuidString: entity.id) else {
            throw PodcastIntentError("That collection is no longer available.")
        }
        return id
    }

    static func podcastKeys(for podcasts: [PodcastEntity]) throws -> Set<String> {
        let keys = podcasts.compactMap { entity in
            URL(string: entity.id).map(PodcastFeedIdentity.normalizedFeedURLString)
        }
        guard keys.count == podcasts.count else {
            throw PodcastIntentError("One or more selected podcasts are no longer available.")
        }
        return Set(keys)
    }
}

struct AddPodcastsToCollectionIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Podcasts to Collection"
    static let description = IntentDescription("Add selected podcasts to a personal collection without changing subscriptions or episodes.")

    @Parameter(title: "Podcasts") var podcasts: [PodcastEntity]
    @Parameter(title: "Collection") var collection: PodcastCollectionEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$podcasts) to \(\.$collection)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let workspace = try await PodcastCollectionIntentSupport.workspace()
        let collectionID = try PodcastCollectionIntentSupport.collectionID(for: collection)
        guard workspace.snapshot.definition(for: collectionID) != nil else {
            throw PodcastIntentError("That collection is no longer available.")
        }
        let keys = try PodcastCollectionIntentSupport.podcastKeys(for: podcasts)
        await workspace.addMembership(collectionID: collectionID, podcastKeys: keys)
        NotificationCenter.default.post(name: .podcastCollectionsDidChange, object: nil)
        return .result(dialog: "Added \(keys.count) podcasts to \(collection.title).")
    }
}

struct RemovePodcastsFromCollectionIntent: AppIntent {
    static let title: LocalizedStringResource = "Remove Podcasts from Collection"
    static let description = IntentDescription("Remove selected podcasts from a personal collection without unsubscribing.")

    @Parameter(title: "Podcasts") var podcasts: [PodcastEntity]
    @Parameter(title: "Collection") var collection: PodcastCollectionEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Remove \(\.$podcasts) from \(\.$collection)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let workspace = try await PodcastCollectionIntentSupport.workspace()
        let collectionID = try PodcastCollectionIntentSupport.collectionID(for: collection)
        guard workspace.snapshot.definition(for: collectionID) != nil else {
            throw PodcastIntentError("That collection is no longer available.")
        }
        let keys = try PodcastCollectionIntentSupport.podcastKeys(for: podcasts)
        await workspace.removeMembership(collectionID: collectionID, podcastKeys: keys)
        NotificationCenter.default.post(name: .podcastCollectionsDidChange, object: nil)
        return .result(dialog: "Removed \(keys.count) podcasts from \(collection.title).")
    }
}

struct OpenPodcastCollectionIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Podcast Collection"
    static let description = IntentDescription("Open a personal podcast collection in Library.")
    static let openAppWhenRun = true

    @Parameter(title: "Collection") var collection: PodcastCollectionEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$collection)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let workspace = try await PodcastCollectionIntentSupport.workspace()
        let collectionID = try PodcastCollectionIntentSupport.collectionID(for: collection)
        guard workspace.snapshot.definition(for: collectionID) != nil else {
            throw PodcastIntentError("That collection is no longer available.")
        }
        workspace.requestOpen(collectionID: collectionID)
        NotificationCenter.default.post(
            name: .podcastCollectionOpenRequested,
            object: nil,
            userInfo: [PodcastCollectionNotificationKey.collectionID: collectionID.uuidString]
        )
        return .result(dialog: "Opening \(collection.title) in Library.")
    }
}

// MARK: - Lookup

/// Value data extracted inside `AppIntentLibraryQueryActor`. App Intents must
/// never carry SwiftData models beyond the context that fetched them.
struct IntentEpisodeSnapshot: Sendable, Hashable {
    let id: String
    let title: String
    let podcastTitle: String?
    let podcastFeedID: String?
    let podcastDescription: String?
    let imageURL: URL?
    let publishDate: Date?
    let duration: Double?
    let isDownloadable: Bool
}

struct IntentPodcastSnapshot: Sendable, Hashable {
    let id: String
    let title: String
    let author: String?
    let description: String?
    let imageURL: URL?
}

/// The persistence boundary for App Entity discovery. Every method extracts
/// the property values it needs before returning, which avoids faulting a live
/// SwiftData relationship from App Intents after a concurrent store update.
@ModelActor
actor AppIntentLibraryQueryActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "AppIntentLibraryQueryActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func upNextEpisodes(limit: Int) throws -> [IntentEpisodeSnapshot] {
        guard limit > 0,
              let queue = Playlist.existingDefaultQueue(in: modelContext)
        else {
            return []
        }

        return try playlistEpisodes(playlistID: queue.id, limit: limit)
    }

    func playlistEpisodes(playlistID: UUID, limit: Int) throws -> [IntentEpisodeSnapshot] {
        guard limit > 0 else { return [] }
        var descriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.playlist?.id == playlistID
            },
            sortBy: [
                SortDescriptor(\PlaylistEntry.order, order: .forward),
                SortDescriptor(\PlaylistEntry.dateAdded, order: .forward)
            ]
        )
        descriptor.fetchLimit = limit

        return try modelContext.fetch(descriptor).compactMap { entry in
            guard let episode = entry.episode else { return nil }
            return makeEpisodeSnapshot(from: episode)
        }
    }

    func playlistEpisodes(playlistEntityID: String, limit: Int) throws -> [IntentEpisodeSnapshot] {
        guard let playlistID = try playlistID(forEntityID: playlistEntityID) else { return [] }
        return try playlistEpisodes(playlistID: playlistID, limit: limit)
    }

    func episodes(withURLStrings identifiers: [String]) throws -> [IntentEpisodeSnapshot] {
        identifiers.compactMap { identifier in
            guard let url = URL(string: identifier) else { return nil }
            var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.url == url })
            descriptor.fetchLimit = 1
            guard let episode = try? modelContext.fetch(descriptor).first else { return nil }
            return makeEpisodeSnapshot(from: episode)
        }
    }

    func episodeURL(forSiriMediaIdentifier identifier: String) throws -> String? {
        let episodes = try modelContext.fetch(FetchDescriptor<Episode>())
        return episodes.first {
            SiriMediaIdentifier.episode(forStableIdentityKey: $0.stableEpisodeIdentityKey) == identifier
        }?.url?.absoluteString
    }

    func episodeURL(forSiriPodcastIdentifier identifier: String) throws -> String? {
        let podcasts = try modelContext.fetch(FetchDescriptor<Podcast>())
        guard let podcast = podcasts.first(where: {
            SiriMediaIdentifier.podcast(forStableIdentityKey: $0.stablePodcastIdentityKey) == identifier
        }) else {
            return nil
        }

        let episodes = podcast.episodes ?? []
        let inProgress = episodes
            .filter { ($0.metaData?.playPosition ?? 0) > 1 && $0.metaData?.completionDate == nil }
            .sorted {
                ($0.metaData?.lastPlayed ?? .distantPast) > ($1.metaData?.lastPlayed ?? .distantPast)
            }
        let latest = episodes.sorted {
            ($0.publishDate ?? .distantPast) > ($1.publishDate ?? .distantPast)
        }
        return (inProgress + latest).first(where: { $0.url != nil })?.url?.absoluteString
    }

    func episodes(matching string: String, limit: Int) throws -> [IntentEpisodeSnapshot] {
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { episode in
                episode.title.localizedStandardContains(string)
                    || episode.podcast?.title.localizedStandardContains(string) == true
            },
            sortBy: [SortDescriptor(\.publishDate, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return try modelContext.fetch(descriptor).compactMap(makeEpisodeSnapshot)
    }

    func latestEpisode(ofFeedString feedString: String) throws -> IntentEpisodeSnapshot? {
        guard let feed = URL(string: feedString) else { return nil }
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.feed == feed },
            sortBy: [SortDescriptor(\.publishDate, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first.flatMap(makeEpisodeSnapshot)
    }

    func podcasts(withFeedStrings identifiers: [String]) throws -> [IntentPodcastSnapshot] {
        identifiers.compactMap { identifier in
            guard let feed = URL(string: identifier) else { return nil }
            var descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.feed == feed })
            descriptor.fetchLimit = 1
            guard let podcast = try? modelContext.fetch(descriptor).first else { return nil }
            return makePodcastSnapshot(from: podcast)
        }
    }

    func subscribedPodcasts(matching string: String?, limit: Int) throws -> [IntentPodcastSnapshot] {
        var descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate { $0.metaData?.isSubscribed != false },
            sortBy: [SortDescriptor(\.title)]
        )
        descriptor.fetchLimit = limit
        let podcasts = try modelContext.fetch(descriptor)
        return podcasts.compactMap { podcast in
            guard string.map({ podcast.title.localizedStandardContains($0) }) ?? true else { return nil }
            return makePodcastSnapshot(from: podcast)
        }
    }

    private func makeEpisodeSnapshot(from episode: Episode) -> IntentEpisodeSnapshot? {
        guard let url = episode.url else { return nil }
        let podcast = episode.podcast
        return IntentEpisodeSnapshot(
            id: url.absoluteString,
            title: episode.title,
            podcastTitle: podcast?.title,
            podcastFeedID: podcast?.feed?.absoluteString,
            podcastDescription: podcast?.desc,
            imageURL: episode.imageURL ?? podcast?.imageURL,
            publishDate: episode.publishDate,
            duration: episode.duration,
            isDownloadable: episode.source != .sideLoaded
        )
    }

    private func makePodcastSnapshot(from podcast: Podcast) -> IntentPodcastSnapshot? {
        guard let feed = podcast.feed else { return nil }
        return IntentPodcastSnapshot(
            id: feed.absoluteString,
            title: podcast.title,
            author: podcast.author,
            description: podcast.desc,
            imageURL: podcast.imageURL
        )
    }

    private func playlistID(forEntityID entityID: String) throws -> UUID? {
        if entityID == Playlist.defaultQueueSyncID {
            return Playlist.existingDefaultQueue(in: modelContext)?.id
        }

        let syncID: String? = entityID
        var syncIDDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { playlist in
                playlist.syncID == syncID
            }
        )
        syncIDDescriptor.fetchLimit = 1
        if let playlist = try modelContext.fetch(syncIDDescriptor).first {
            return playlist.id
        }

        guard let localID = UUID(uuidString: entityID) else { return nil }
        var localIDDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { playlist in
                playlist.id == localID
            }
        )
        localIDDescriptor.fetchLimit = 1
        return try modelContext.fetch(localIDDescriptor).first?.id
    }
}

/// Library fetches shared by the entity queries here and the iOS 27 schema
/// entity queries in PodcastSchemaEntities.swift.
@MainActor
enum LibraryEntityLookup {
    private static let resultLimit = 25
    private static let maximumQueueResultLimit = 50

    static func episodes(withURLStrings identifiers: [String]) async throws -> [IntentEpisodeSnapshot] {
        try await queryActor().episodes(withURLStrings: identifiers)
    }

    static func episodeURL(forSiriMediaIdentifier identifier: String) async throws -> String? {
        try await queryActor().episodeURL(forSiriMediaIdentifier: identifier)
    }

    static func episodeURL(forSiriPodcastIdentifier identifier: String) async throws -> String? {
        try await queryActor().episodeURL(forSiriPodcastIdentifier: identifier)
    }

    static func episodes(matching string: String) async throws -> [IntentEpisodeSnapshot] {
        try await queryActor().episodes(matching: string, limit: resultLimit)
    }

    /// The Up Next queue, which is what people act on most.
    static func upNextEpisodes(limit: Int = resultLimit) async throws -> [IntentEpisodeSnapshot] {
        try await queryActor().upNextEpisodes(limit: min(max(limit, 0), maximumQueueResultLimit))
    }

    static func playlistEpisodes(playlistEntityID: String, limit: Int = maximumQueueResultLimit) async throws -> [IntentEpisodeSnapshot] {
        try await queryActor().playlistEpisodes(
            playlistEntityID: playlistEntityID,
            limit: min(max(limit, 0), maximumQueueResultLimit)
        )
    }

    static func latestEpisode(ofFeedString feedString: String) async throws -> IntentEpisodeSnapshot? {
        try await queryActor().latestEpisode(ofFeedString: feedString)
    }

    static func podcasts(withFeedStrings identifiers: [String]) async throws -> [IntentPodcastSnapshot] {
        try await queryActor().podcasts(withFeedStrings: identifiers)
    }

    static func subscribedPodcasts(matching string: String? = nil) async throws -> [IntentPodcastSnapshot] {
        try await queryActor().subscribedPodcasts(matching: string, limit: resultLimit)
    }

    private static func queryActor() async throws -> AppIntentLibraryQueryActor {
        AppIntentLibraryQueryActor(modelContainer: try await preparedIntentModelContainer())
    }
}

// MARK: - Intents

struct PlayEpisodeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Episode"
    static let description = IntentDescription("Play an episode from your library.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Episode")
    var episode: EpisodeEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$episode)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let url = URL(string: episode.id) else {
            throw PlayPodcastEpisodeError.episodeNotFound
        }
        let player = try await preparedIntentPlayer()
        await player.playEpisode(url, playDirectly: true, playbackOrigin: .siri)
        return .result()
    }
}

struct PlayLatestEpisodeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Latest Episode"
    static let description = IntentDescription("Play the newest episode of a podcast.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Podcast", requestValueDialog: "Which podcast?")
    var podcast: PodcastEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play the latest episode of \(\.$podcast)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = try await preparedIntentPlayer()
        guard let episode = try await LibraryEntityLookup.latestEpisode(ofFeedString: podcast.id),
              let episodeURL = URL(string: episode.id)
        else {
            throw PlayPodcastEpisodeError.episodeNotFound
        }

        await player.playEpisode(episodeURL, playDirectly: true, playbackOrigin: .siri)
        return .result(dialog: "Playing \(episode.title).")
    }
}

enum UpNextQueuePosition: String, AppEnum {
    case front
    case end

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Queue Position")
    static let caseDisplayRepresentations: [UpNextQueuePosition: DisplayRepresentation] = [
        .front: "Play Next",
        .end: "Play Last"
    ]

    var playlistPosition: Playlist.Position {
        switch self {
        case .front:
            return .front
        case .end:
            return .end
        }
    }
}

/// Takes an `EntityCollection`, so picking a whole podcast's back catalogue
/// passes identifiers only; nothing is resolved until the intent runs.
@available(iOS 27.0, macOS 27.0, *)
struct AddEpisodesToUpNextIntent: UndoableIntent {
    static let title: LocalizedStringResource = "Add Episodes to Up Next"
    static let description = IntentDescription("Add one or more episodes to your Up Next queue.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Episodes")
    var episodes: EntityCollection<EpisodeEntity>

    @Parameter(title: "Position", default: .end)
    var position: UpNextQueuePosition

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$episodes) to Up Next") {
            \.$position
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = try await preparedIntentPlayer()
        guard let playlistActor = await player.playlistActor else {
            throw AppIntentError(description: "Up Next is unavailable.")
        }

        let urls = episodes.compactMap { URL(string: $0) }
        let alreadyQueued = Set(try await playlistActor.orderedEpisodeURLs())
        // Each front insertion lands ahead of the previous one, so insert in
        // reverse to keep the order the episodes were given in.
        let insertionOrder = position == .front ? Array(urls.reversed()) : urls
        for url in insertionOrder {
            try await playlistActor.add(episodeURL: url, to: position.playlistPosition)
        }

        // Undo only removes what this run added; episodes that were already
        // queued stay where they now are.
        let newlyQueued = urls.filter { alreadyQueued.contains($0) == false }
        undoManager?.registerUndo(withTarget: player) { _ in
            Task {
                for url in newlyQueued {
                    try? await playlistActor.remove(episodeURL: url)
                }
            }
        }

        return .result(dialog: "Added \(urls.count) episodes to Up Next.")
    }
}
