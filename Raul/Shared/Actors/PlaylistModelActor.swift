//
//  PlaylistModelActor.swift
//  Raul
//
//  Created by Holger Krupp on 23.04.25.
//
import SwiftData

enum PlaylistCompletionError: LocalizedError {
    case playbackPlaylistUnavailable
    case userStateUnavailable

    var errorDescription: String? {
        switch self {
        case .playbackPlaylistUnavailable:
            return "The playback playlist is unavailable."
        case .userStateUnavailable:
            return "The synchronized playlist store is unavailable."
        }
    }
}
import Foundation

enum SmartShuffleResult: Sendable, Equatable {
    case reordered(entryCount: Int)
    case alreadyBalanced
    case unavailable
}

actor PlaylistModelActor {
    private var episodeURLsBeingAppended: Set<URL> = []
    enum RemovalOrigin: Sendable {
        case user
        case policyMaintenance
    }

    /// Who asked for an episode to enter a playlist.
    ///
    /// Only `.user` may queue an episode that has already been played. Every
    /// automatic path (playback bookkeeping, auto-download policy, feed intake)
    /// must stay out of the way of a finished episode, otherwise a re-queue
    /// racing the finish handler puts the episode back at the top of Up Next.
    enum InsertionOrigin: Sendable {
        case user
        case automatic
    }

    // Nonisolated so you can read them without await (types are value types)
    public nonisolated let modelContainer: ModelContainer
    public nonisolated let modelExecutor: any ModelExecutor
    private nonisolated let storeManager: ModelContainerManager

    // Actor-isolated context (do not cross actors with it)
    private let modelContext: ModelContext

    // We never store model instances; only the stable ID.
    public nonisolated let playlistID: UUID

    // MARK: - Inits

    /// Initialize by known playlist ID. Throws if playlist can't be found.
    init(
        modelContainer: ModelContainer? = nil,
        storeManager: ModelContainerManager = .shared,
        playlistID: UUID
    ) throws {
        guard let container = modelContainer else {
            fatalError("PlaylistModelActor requires a modelContainer to be passed in from the main actor.")
        }
        self.modelContainer = container
        self.storeManager = storeManager
        self.modelContext = ModelContext(container)
        self.modelExecutor = DefaultSerialModelExecutor(modelContext: modelContext)
        self.playlistID = playlistID

        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == playlistID }
        )
        guard try modelContext.fetch(descriptor).first != nil else {
            throw NSError(
                domain: "PlaylistModelActor",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Playlist not found for id \(playlistID)"]
            )
        }
    }

    public init(activePlaybackPlaylistIn modelContainer: ModelContainer? = nil) throws {
        guard let container = modelContainer else {
            fatalError("PlaylistModelActor requires a modelContainer to be passed in from the main actor.")
        }

        let selectionContext = ModelContext(container)
        let selectedPlaylistID = try Playlist.resolvedSelectedManualPlaylistID(
            in: selectionContext
        )

        self.modelContainer = container
        self.storeManager = .shared
        self.modelContext = ModelContext(container)
        self.modelExecutor = DefaultSerialModelExecutor(modelContext: modelContext)
        self.playlistID = selectedPlaylistID

        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == selectedPlaylistID }
        )
        guard try modelContext.fetch(descriptor).first != nil else {
            throw NSError(
                domain: "PlaylistModelActor",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Selected playlist not found for id \(selectedPlaylistID)"]
            )
        }
    }

    /// Initialize by title; creates the playlist if it doesn't exist.
    init(
        modelContainer: ModelContainer? = nil,
        storeManager: ModelContainerManager = .shared,
        playlistTitle: String = Playlist.defaultQueueTitle
    ) throws {
        guard let container = modelContainer else {
            fatalError("PlaylistModelActor requires a modelContainer to be passed in from the main actor.")
        }
        self.modelContainer = container
        self.storeManager = storeManager
        self.modelContext = ModelContext(container)
        self.modelExecutor = DefaultSerialModelExecutor(modelContext: modelContext)

        // Fetch once (no predicate) then filter in-memory to avoid early predicate path
        let all = try modelContext.fetch(FetchDescriptor<Playlist>())
        if let existing = all.first(where: { $0.title == playlistTitle }) {
            self.playlistID = existing.id
        } else {
            let newPlaylist = Playlist()
            newPlaylist.title = playlistTitle
            if playlistTitle == Playlist.defaultQueueTitle {
                newPlaylist.deleteable = false
                newPlaylist.sortIndex = 0
                newPlaylist.kind = .manual
            }
            modelContext.insert(newPlaylist)
            do {
                try modelContext.save()
            } catch {
                modelContext.rollback()
                throw error
            }
            self.playlistID = newPlaylist.id
        }
        
    }

    // MARK: - Private helpers

    private func logAutoDownload(_ message: String) {
        Task { @MainActor in
            AppDiagnostics.log("[AutoDL] \(message)")
        }
    }

    /// Always fetch the current playlist in this actor’s context.
    private func fetchPlaylist() throws -> Playlist? {

        let predicate = #Predicate<Playlist> { $0.id == playlistID }
        let descriptor = FetchDescriptor<Playlist>(predicate: predicate)
        return try modelContext.fetch(descriptor).first
    }

    private func fetchEpisode(byURL fileURL: URL) throws -> Episode? {
        let predicate = #Predicate<Episode> { $0.url == fileURL }
        return try modelContext.fetch(FetchDescriptor<Episode>(predicate: predicate)).first
    }

    private func fetchEpisodes(byURL fileURL: URL) throws -> [Episode] {
        let predicate = #Predicate<Episode> { $0.url == fileURL }
        return try modelContext.fetch(FetchDescriptor<Episode>(predicate: predicate))
    }

    /// Fetch entries in storage order instead of sorting the relationship
    /// collection in memory. SwiftData can invalidate a relationship object
    /// while another context is updating the playlist; reading `order` from
    /// that invalidated object traps inside the generated property getter.
    private func fetchOrderedEntries() throws -> [PlaylistEntry] {
        try fetchOrderedEntries(in: playlistID)
    }

    /// Same fetch for an arbitrary playlist. Callers that touch several playlists
    /// in one turn must pass the playlist they are reindexing; reusing the
    /// actor's own `playlistID` there silently leaves the other playlists with
    /// gaps in `order`, which a later append then collides with.
    private func fetchOrderedEntries(in playlistID: UUID) throws -> [PlaylistEntry] {
        let predicate = #Predicate<PlaylistEntry> { entry in
            entry.playlist?.id == playlistID
        }
        let descriptor = FetchDescriptor<PlaylistEntry>(
            predicate: predicate,
            sortBy: [
                SortDescriptor(\PlaylistEntry.order, order: .forward),
                SortDescriptor(\PlaylistEntry.dateAdded, order: .forward)
            ]
        )
        return try modelContext.fetch(descriptor)
    }

    // MARK: - Public API (safe)

    /// Re-fetches and returns the up-to-date playlist. Useful if callers want to verify presence.
    @discardableResult
    func refresh() throws -> Playlist {
        guard let p = try fetchPlaylist() else {
            throw NSError(domain: "PlaylistModelActor", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "Playlist not found during refresh"])
        }
        return p
    }

    private func orderedEpisodes(
        for playlist: Playlist,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) throws -> [Episode] {
        if playlist.isSmartPlaylist {
            let candidates = try SmartPlaylistEngine.candidateEpisodes(
                in: modelContext,
                for: playlist.smartFilter
            )
            return SmartPlaylistEngine.episodes(
                from: candidates,
                for: playlist,
                collectionSnapshot: collectionSnapshot
            )
        }

        return try fetchOrderedEntries().compactMap { $0.episode }
    }

    func orderedEpisodes(
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) throws -> [Episode] {
        guard let playlist = try fetchPlaylist() else { return [] }
        return try orderedEpisodes(for: playlist, collectionSnapshot: collectionSnapshot)
    }

    public func orderedEpisodeURLs() throws -> [URL] {
        try orderedEpisodes().compactMap(\.url)
    }

    public func firstEpisodeURL() throws -> URL? {
        guard let playlist = try fetchPlaylist() else { return nil }
        return try firstEpisodeURL(in: playlist)
    }

    private func firstEpisodeURL(in playlist: Playlist) throws -> URL? {
        if playlist.isSmartPlaylist {
            return try orderedEpisodes(for: playlist).lazy.compactMap(\.url).first
        }
        // Lazily, so only the first entry's episode is faulted in instead of
        // the whole queue.
        return try fetchOrderedEntries().lazy.compactMap { $0.episode?.url }.first
    }

    /// Episode playback should resume with at launch, resolved in one actor turn.
    ///
    /// `preferredURL` (the last played episode) wins when it is still queued.
    /// For a manual playlist that membership test is a bounded entry fetch, so
    /// the launch path never has to materialize the full queue just to decide.
    func launchEpisodeURL(preferring preferredURL: URL?) throws -> URL? {
        guard let playlist = try fetchPlaylist() else { return nil }

        if playlist.isSmartPlaylist {
            let urls = try orderedEpisodes(for: playlist).compactMap(\.url)
            if let preferredURL, urls.contains(preferredURL) { return preferredURL }
            return urls.first
        }

        if let preferredURL, try containsEntry(for: preferredURL) {
            return preferredURL
        }
        return try firstEpisodeURL(in: playlist)
    }

    private func containsEntry(for episodeURL: URL) throws -> Bool {
        let playlistID = playlistID
        var descriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.playlist?.id == playlistID && entry.episode?.url == episodeURL
            }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).isEmpty == false
    }

    func nextEpisodeURL() throws -> URL? {
        try orderedEpisodes().dropFirst().compactMap(\.url).first
    }

    func nextEpisodeURL(after episodeURL: URL) throws -> URL? {
        let urls = try orderedEpisodeURLs()
        guard urls.isEmpty == false else { return nil }

        guard let currentIndex = urls.firstIndex(of: episodeURL) else {
            return urls.first
        }

        let nextIndex = urls.index(after: currentIndex)
        guard nextIndex < urls.endIndex else { return nil }
        return urls[nextIndex]
    }

    /// Removes a finished episode from every manual playlist and returns the playback
    /// playlist's successor.
    ///
    /// Successor selection and removal deliberately happen in the same actor turn and are
    /// committed before this method returns. This prevents playback from selecting from one
    /// queue snapshot while completion bookkeeping removes from a newer one later on.
    func dequeueFinishedEpisodeAndReturnNext(after episodeURL: URL) async throws -> URL? {
        guard let playlist = try fetchPlaylist() else {
            throw PlaylistCompletionError.playbackPlaylistUnavailable
        }
        try markEpisodeFinished(episodeURL)
        guard playlist.isSmartPlaylist == false else {
            if modelContext.hasChanges {
                try modelContext.save()
            }
            return try nextEpisodeURL(after: episodeURL)
        }

        let orderedEntries = try fetchOrderedEntries()
        let firstFinishedIndex = orderedEntries.firstIndex {
            $0.episode?.url == episodeURL
        }
        let remainingEntries = orderedEntries.filter {
            $0.episode?.url != episodeURL
        }

        let nextEpisodeURL: URL?
        if let firstFinishedIndex {
            nextEpisodeURL = orderedEntries
                .dropFirst(firstFinishedIndex + 1)
                .first(where: { $0.episode?.url != episodeURL })?
                .episode?.url
        } else {
            // Completion may be retried after another path already dequeued the episode.
            // Continuing with the first queued item keeps the operation idempotent.
            nextEpisodeURL = remainingEntries.first?.episode?.url
        }

        // Finishing an episode always dequeues it from the playlist it was
        // played in. Every *other* playlist decides for itself whether a play
        // that happened elsewhere also drops its own copy.
        let completionDate = try fetchEpisodes(byURL: episodeURL)
            .compactMap { $0.metaData?.completionDate }
            .max()
        let matchingEntries = try modelContext.fetch(FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.episode?.url == episodeURL
            }
        )).filter { entry in
            // A user re-queue created after this completion is deliberate. A
            // retry must not consume that newer entry.
            if let completionDate,
               let addedAt = entry.dateAdded,
               addedAt > completionDate {
                return false
            }
            guard let entryPlaylist = entry.playlist else { return true }
            guard entryPlaylist.id != playlistID else { return true }
            return entryPlaylist.removesEpisodesPlayedElsewhere
        }
        guard matchingEntries.isEmpty == false else {
            if modelContext.hasChanges {
                try modelContext.save()
            }
            // Local deletion may have committed just before suspension while
            // the UserState tombstone did not. Recreate the playback playlist
            // tombstone from stable episode identity on retry.
            try await tombstoneSplitStoreEntries(recoveryRemovals(
                episodeURL: episodeURL,
                playlist: playlist
            ), at: completionDate ?? .now)
            return nextEpisodeURL
        }

        let affectedPlaylistIDs = Set(matchingEntries.compactMap { $0.playlist?.id })

        let removals = matchingEntries.compactMap { entry -> StoreSplitPlaylistRemoval? in
            guard let entryPlaylist = entry.playlist,
                  let identity = entry.episode?.stableEpisodeIdentity else { return nil }
            return StoreSplitPlaylistRemoval(
                playlistID: entryPlaylist.storeSplitSyncID,
                isDefaultQueue: entryPlaylist.title == Playlist.defaultQueueTitle,
                identity: identity
            )
        }

        for entry in matchingEntries {
            entry.episode?.refresh.toggle()
            modelContext.delete(entry)
        }
        for affectedPlaylistID in affectedPlaylistIDs {
            let entries = try fetchOrderedEntries(in: affectedPlaylistID)
                .filter { $0.episode?.url != episodeURL }
            for (index, entry) in entries.enumerated() {
                entry.order = index
            }
        }

        // Unlike saveIfNeeded(), propagate a failed commit. The player must not assume the
        // queue advanced when the finished entry is still persisted.
        if modelContext.hasChanges {
            try modelContext.save()
        }

        for affectedPlaylistID in affectedPlaylistIDs {
            scheduleAutoDownloadPolicy(for: affectedPlaylistID)
        }

        // Keep the pending completion marker until both the local deletion and
        // the synchronized tombstone have durable saves. This targeted write is
        // part of the completion transaction; widgets remain follow-up work.
        try await tombstoneSplitStoreEntries(removals, at: completionDate ?? .now)
        Task { [modelContainer] in
            await PlayNextWidgetSync.refresh(
                using: modelContainer,
                playlistIDs: affectedPlaylistIDs
            )
            WatchSyncCoordinator.refreshSoon(force: true)
        }

        return nextEpisodeURL
    }

    func nextEpisode() throws -> URL? {
        try nextEpisodeURL()
    }

    private func currentPlayingEpisodeURL() async -> URL? {
        await MainActor.run {
            Player.shared.currentEpisodeURL
        }
    }

    private func frontInsertionIndex(
        for episodeURL: URL,
        sortedEntries: [PlaylistEntry],
        pinnedEpisodeURL: URL?
    ) -> Int {
        guard pinnedEpisodeURL != nil else { return 0 }
        if pinnedEpisodeURL == episodeURL { return 0 }
        return min(1, sortedEntries.count)
    }

    private func existingEntries(for episodeURL: URL, in playlistID: UUID) throws -> [PlaylistEntry] {
        try modelContext.fetch(FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.playlist?.id == playlistID && entry.episode?.url == episodeURL
            },
            sortBy: [
                SortDescriptor(\PlaylistEntry.order, order: .forward),
                SortDescriptor(\PlaylistEntry.dateAdded, order: .forward)
            ]
        ))
    }

    /// Whether an automatic caller must leave this episode out of the playlist.
    private func rejectsAutomaticInsertion(
        _ episode: Episode,
        origin: InsertionOrigin,
        episodeURL: URL,
        playlist: Playlist
    ) -> Bool {
        guard origin == .automatic, episode.isPlayed else { return false }
        logAutoDownload(
            "trigger/auto-add skipped playlist=\(playlist.displayTitle) episode=\(episodeURL.redactedPodcastURLString) reason=played"
        )
        return true
    }

    /// Stamps the finished episode as completed inside the caller's transaction.
    ///
    /// The player commits the full episode state before entering this queue phase.
    /// This completion stamp remains here as an idempotent guard for automatic
    /// insertions racing the dequeue transaction.
    private func markEpisodeFinished(_ episodeURL: URL) throws {
        for episode in try fetchEpisodes(byURL: episodeURL) {
            ensureMetadata(for: episode)
            if episode.metaData?.completionDate == nil {
                episode.metaData?.completionDate = Date()
            }
        }
    }

    private func ensureMetadata(for episode: Episode) {
        guard episode.metaData == nil else { return }
        let metadata = EpisodeMetaData()
        metadata.episode = episode
        episode.metaData = metadata
    }

    private func prepareEpisodesForPlaylistInsertion(_ episodes: [Episode]) {
        for episode in episodes {
            ensureMetadata(for: episode)
            episode.metaData?.setInboxMembership(false)
            episode.metaData?.systemSuppressionReason = nil
            episode.refresh.toggle()
        }
    }

    private func notifyInboxDidChange() async {
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
        }
    }

    /// Re-run the playlist's own auto-download policy after its contents moved.
    ///
    /// Throttled inside the service, so every insert, removal and reorder can
    /// call it without turning a bulk edit into a download storm.
    private func scheduleAutoDownloadPolicy(for playlistID: UUID? = nil) {
        PlaylistAutoDownloadCoordinator.schedule(
            playlistID: playlistID ?? self.playlistID,
            modelContainer: modelContainer
        )
    }

    /// Run the playlist's auto-download policy for a committed membership change.
    private func drainAutoDownloadPolicy(origin: InsertionOrigin) async {
        if origin == .automatic {
            await PlaylistAutoDownloadCoordinator.reconcileNow(
                playlistID: playlistID,
                modelContainer: modelContainer,
                force: true
            )
        } else {
            scheduleAutoDownloadPolicy()
        }
    }

    private func startDownloadIfNeeded(episodeURL: URL) async {
        guard let episode = try? fetchEpisode(byURL: episodeURL),
              episode.source != .sideLoaded,
              episode.metaData?.calculatedIsAvailableLocally != true else { return }
        let episodeActor = EpisodeActor(modelContainer: modelContainer)
        _ = await episodeActor.download(episodeURL: episodeURL)
    }

    private func restoreQueuedChapterImages(for episodeURL: URL) async {
        let episodeActor = EpisodeActor(modelContainer: modelContainer)
        await episodeActor.restoreFullSizeChapterImages(for: episodeURL)
    }

    private func insertEntry(
        for episode: Episode,
        existingEntry: PlaylistEntry?,
        into playlist: Playlist,
        sortedEntries: inout [PlaylistEntry],
        at targetIndex: Int
    ) {
        if let existingEntry {
            existingEntry.episode = episode
            existingEntry.playlist = playlist
            sortedEntries.insert(existingEntry, at: targetIndex)
        } else {
            let newEntry = PlaylistEntry(episode: episode, order: 0)
            modelContext.insert(newEntry)
            newEntry.playlist = playlist
            sortedEntries.insert(newEntry, at: targetIndex)
        }
    }

    private func detachExistingEntries(
        for episodeURL: URL,
        in playlist: Playlist,
        sortedEntries: inout [PlaylistEntry]
    ) throws -> PlaylistEntry? {
        let matchingEntries = try existingEntries(for: episodeURL, in: playlistID)
        let reusableEntry = matchingEntries.first

        for duplicateEntry in matchingEntries.dropFirst() {
            modelContext.delete(duplicateEntry)
        }

        sortedEntries.removeAll { $0.episode?.url == episodeURL }
        return reusableEntry
    }

    func orderedEpisodeSummaries(limit: Int? = nil) throws -> [EpisodeSummary] {
        guard let playlist = try fetchPlaylist() else { return [] }

        let episodes: [Episode]
        if playlist.isSmartPlaylist {
            let ordered = try orderedEpisodes(for: playlist)
            episodes = limit.map { Array(ordered.prefix($0)) } ?? ordered
        } else {
            let orderedEntries = try fetchOrderedEntries()
            let limitedEntries = limit.map { Array(orderedEntries.prefix($0)) } ?? orderedEntries
            episodes = limitedEntries.compactMap { $0.episode }
        }

        return episodes.map { episode in
            EpisodeSummary(
                url: episode.url,
                title: episode.title,
                desc: episode.subtitle ?? episode.desc ?? episode.displayPodcastTitle,
                podcast: episode.displayPodcastTitle,
                cover: episode.imageURL,
                podcastCover: episode.podcast?.imageURL,
                file: episode.url,
                localfile: episode.localFile,
                playProgress: episode.playProgress,
                maxPlayProgress: episode.maxPlayProgress,
                duration: episode.duration
            )
        }
    }

    /// Returns the authoritative ordered queue as immutable values. The
    /// SwiftData graph never leaves this actor, which lets the playlist UI and
    /// player preview share one projection without creating a second queue.
    func orderedQueueProjection() throws -> QueueProjection {
        guard let playlist = try fetchPlaylist() else {
            return QueueProjection(
                playlistID: playlistID,
                playlistTitle: Playlist.defaultQueueDisplayName,
                isSmartPlaylist: false,
                entries: []
            )
        }

        return QueueProjection(
            playlistID: playlist.id,
            playlistTitle: playlist.displayTitle,
            isSmartPlaylist: playlist.isSmartPlaylist,
            episodes: try orderedEpisodes(for: playlist)
        )
    }

    func containsEpisodeURL(_ episodeURL: URL) throws -> Bool {
        guard let playlist = try fetchPlaylist() else { return false }
        guard playlist.isSmartPlaylist == false else { return false }
        return try existingEntries(for: episodeURL, in: playlistID).isEmpty == false
    }

    /// Appends an episode only when it is not already in this playlist. The
    /// in-flight guard keeps rapid row swipes from racing across the async
    /// playback-state lookup in `add` and moving an existing entry to the end.
    func appendIfAbsent(episodeURL: URL) async throws -> Bool {
        guard episodeURLsBeingAppended.insert(episodeURL).inserted else { return false }
        defer { episodeURLsBeingAppended.remove(episodeURL) }
        guard try fetchEpisode(byURL: episodeURL) != nil else {
            throw NSError(
                domain: "PlaylistModelActor",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Episode is no longer available"]
            )
        }
        guard try containsEpisodeURL(episodeURL) == false else { return false }
        try await add(episodeURL: episodeURL, to: .end)
        return true
    }
    
    func insert(
        episodeURL: URL,
        after anchorEpisodeURL: URL?,
        startDownload: Bool = false,
        origin: InsertionOrigin = .user
    ) async throws {
        guard let playlist = try fetchPlaylist() else { return }
        guard playlist.isSmartPlaylist == false else { return }
        let matchingEpisodes = try fetchEpisodes(byURL: episodeURL)
        guard let episode = matchingEpisodes.first else { return }
        guard rejectsAutomaticInsertion(
            episode,
            origin: origin,
            episodeURL: episodeURL,
            playlist: playlist
        ) == false else { return }

        var sortedEntries = try fetchOrderedEntries()
        let reusableEntry = try detachExistingEntries(
            for: episodeURL,
            in: playlist,
            sortedEntries: &sortedEntries
        )
        
        // 2. Find the anchor's new position after the removal
        if let anchorEpisodeURL,
           let anchorIndex = sortedEntries.firstIndex(where: { $0.episode?.url == anchorEpisodeURL }) {
            // Insert at the position immediately following the anchor
            let targetIndex = anchorIndex + 1
            insertEntry(
                for: episode,
                existingEntry: reusableEntry,
                into: playlist,
                sortedEntries: &sortedEntries,
                at: targetIndex
            )
        } else {
            // Fallback: If no anchor is found, put it at the front (index 0)
            insertEntry(
                for: episode,
                existingEntry: reusableEntry,
                into: playlist,
                sortedEntries: &sortedEntries,
                at: 0
            )
        }
        
        // 3. Re-index and save
        for (i, entry) in sortedEntries.enumerated() {
            entry.order = i
        }
        
        prepareEpisodesForPlaylistInsertion(matchingEpisodes)
        // Record the handoff before the membership transaction. If the process
        // ends after the store commit but before the asynchronous scheduler runs,
        // launch recovery still has the playlist ID to reconcile.
        PlaylistAutoDownloadCoordinator.recordPending(playlistID: playlistID)
        if modelContext.hasChanges { try modelContext.save() }
        // Hand off to the auto-download policy right after the local commit so a
        // later sync-publication error or cancellation cannot orphan audio work.
        await drainAutoDownloadPolicy(origin: origin)
        let committedSnapshot = try StoreSplitPlaylistSnapshotBuilder.build(
            playlistID: playlistID,
            in: modelContext
        )
        if let committedSnapshot { try await publishSplitStorePlaylist(committedSnapshot) }
        await notifyInboxDidChange()
        if startDownload {
            await startDownloadIfNeeded(episodeURL: episodeURL)
        }
        await restoreQueuedChapterImages(for: episodeURL)
        await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: Set([playlistID]))
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    /// Add/move an episode within the playlist.
    func add(
        episodeURL: URL,
        to position: Playlist.Position = .end,
        startDownload: Bool = false,
        origin: InsertionOrigin = .user
    ) async throws {
        let pinnedEpisodeURL = await currentPlayingEpisodeURL()
        guard let playlist = try fetchPlaylist() else { return }
        guard playlist.isSmartPlaylist == false else { return }
        let matchingEpisodes = try fetchEpisodes(byURL: episodeURL)
        guard let episode = matchingEpisodes.first else { return }
        guard rejectsAutomaticInsertion(
            episode,
            origin: origin,
            episodeURL: episodeURL,
            playlist: playlist
        ) == false else { return }

        // Create a working copy of the ordered entries
        var sortedEntries = try fetchOrderedEntries()
        let reusableEntry = try detachExistingEntries(
            for: episodeURL,
            in: playlist,
            sortedEntries: &sortedEntries
        )

        // Determine target insertion index similar to PlaylistViewModel.addEpisode logic
        let targetIndex: Int
        switch position {
        case .front:
            targetIndex = frontInsertionIndex(
                for: episodeURL,
                sortedEntries: sortedEntries,
                pinnedEpisodeURL: pinnedEpisodeURL
            )
        case .end:
            targetIndex = sortedEntries.count
        case .none:
            targetIndex = sortedEntries.count
        }

        insertEntry(
            for: episode,
            existingEntry: reusableEntry,
            into: playlist,
            sortedEntries: &sortedEntries,
            at: targetIndex
        )

        // Reindex to contiguous order values
        for (i, entry) in sortedEntries.enumerated() {
            entry.order = i
        }

        // Update episode metadata
        prepareEpisodesForPlaylistInsertion(matchingEpisodes)

        PlaylistAutoDownloadCoordinator.recordPending(playlistID: playlistID)
        if modelContext.hasChanges { try modelContext.save() }
        // Hand off to the auto-download policy right after the local commit so a
        // later sync-publication error or cancellation cannot orphan audio work.
        await drainAutoDownloadPolicy(origin: origin)
        let committedSnapshot = try StoreSplitPlaylistSnapshotBuilder.build(
            playlistID: playlistID,
            in: modelContext
        )
        if let committedSnapshot { try await publishSplitStorePlaylist(committedSnapshot) }
        await notifyInboxDidChange()

        if startDownload {
            await startDownloadIfNeeded(episodeURL: episodeURL)
        }
        await restoreQueuedChapterImages(for: episodeURL)

        await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: Set([playlistID]))
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    /// Add/move an episode with explicit index control within the visual order.
    func add(
        episodeURL: URL,
        to position: Playlist.Position = .end,
        index explicitIndex: Int?,
        startDownload: Bool = false,
        origin: InsertionOrigin = .user
    ) async throws {
        let pinnedEpisodeURL = await currentPlayingEpisodeURL()
        guard let playlist = try fetchPlaylist() else { return }
        guard playlist.isSmartPlaylist == false else { return }
        let matchingEpisodes = try fetchEpisodes(byURL: episodeURL)
        guard let episode = matchingEpisodes.first else { return }
        guard rejectsAutomaticInsertion(
            episode,
            origin: origin,
            episodeURL: episodeURL,
            playlist: playlist
        ) == false else { return }

        var sortedEntries = try fetchOrderedEntries()
        let reusableEntry = try detachExistingEntries(
            for: episodeURL,
            in: playlist,
            sortedEntries: &sortedEntries
        )

        let defaultIndex: Int
        switch position {
        case .front:
            defaultIndex = frontInsertionIndex(
                for: episodeURL,
                sortedEntries: sortedEntries,
                pinnedEpisodeURL: pinnedEpisodeURL
            )
        case .end:
            defaultIndex = sortedEntries.count
        case .none:
            defaultIndex = sortedEntries.count
        }

        let targetIndex = max(0, min(explicitIndex ?? defaultIndex, sortedEntries.count))

        insertEntry(
            for: episode,
            existingEntry: reusableEntry,
            into: playlist,
            sortedEntries: &sortedEntries,
            at: targetIndex
        )

        for (i, entry) in sortedEntries.enumerated() {
            entry.order = i
        }

        prepareEpisodesForPlaylistInsertion(matchingEpisodes)

        PlaylistAutoDownloadCoordinator.recordPending(playlistID: playlistID)
        if modelContext.hasChanges { try modelContext.save() }
        // Hand off to the auto-download policy right after the local commit so a
        // later sync-publication error or cancellation cannot orphan audio work.
        await drainAutoDownloadPolicy(origin: origin)
        let committedSnapshot = try StoreSplitPlaylistSnapshotBuilder.build(
            playlistID: playlistID,
            in: modelContext
        )
        if let committedSnapshot { try await publishSplitStorePlaylist(committedSnapshot) }
        await notifyInboxDidChange()

        if startDownload {
            await startDownloadIfNeeded(episodeURL: episodeURL)
        }
        await restoreQueuedChapterImages(for: episodeURL)

        await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: Set([playlistID]))
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    func remove(
        episodeURL: URL,
        origin: RemovalOrigin = .user
    ) async throws {
        guard let playlist = try fetchPlaylist() else { return }
        guard playlist.isSmartPlaylist == false else { return }

        let matchingEntries = try existingEntries(for: episodeURL, in: playlistID)
        let removals = matchingEntries.compactMap { entry -> StoreSplitPlaylistRemoval? in
            guard let identity = entry.episode?.stableEpisodeIdentity else { return nil }
            return StoreSplitPlaylistRemoval(
                playlistID: playlist.storeSplitSyncID,
                isDefaultQueue: playlist.title == Playlist.defaultQueueTitle,
                identity: identity
            )
        }
        logAutoDownload(
            "trigger/manual-remove playlist=\(playlist.displayTitle) episode=\(episodeURL.redactedPodcastURLString) entries=\(matchingEntries.count) origin=\(String(describing: origin))"
        )

        if matchingEntries.isEmpty == false {
            if origin == .user {
                for episode in matchingEntries.compactMap(\.episode) {
                    ensureMetadata(for: episode)
                    episode.metaData?.systemSuppressionReason = .manualPlaylistRemoval
                }
            }
            for entry in matchingEntries {
                modelContext.delete(entry)
                entry.episode?.refresh.toggle()
            }
            for (index, entry) in try fetchOrderedEntries().filter({ !matchingEntries.contains($0) }).enumerated() {
                entry.order = index
            }
            try modelContext.commitChangesIfNeeded()
            try await tombstoneSplitStoreEntries(removals)
            scheduleAutoDownloadPolicy()
            Task {
                await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: Set([playlistID]))
                WatchSyncCoordinator.refreshSoon(force: true)
            }

            // print("✅ PlaylistEntry deleted and context saved")
        }else{
            logAutoDownload(
                "trigger/manual-remove no-op playlist=\(playlist.displayTitle) episode=\(episodeURL.redactedPodcastURLString) reason=no-matching-entry"
            )
            // print("No such episode")
        }
    }

    /// Reorders entries in store order to contiguous 0...n and saves.
    func normalizeOrder()  {
        do{
            guard let playlist = try? fetchPlaylist() else { return }
            guard playlist.isSmartPlaylist == false else { return }
            for (i, entry) in try fetchOrderedEntries().enumerated() {
                entry.order = i
            }
            modelContext.saveIfNeeded()
        }catch{
            
        }
    }

    /// Move an entry by source/destination indices as seen in sorted order.
    func moveEntry(from sourceIndex: Int, to destinationIndex: Int) async throws {
        guard let playlist = try fetchPlaylist() else { return }
        guard playlist.isSmartPlaylist == false else { return }
        let sorted = try fetchOrderedEntries()
        guard sourceIndex < sorted.count, destinationIndex <= sorted.count else { return }

        var reordered = sorted
        let moved = reordered.remove(at: sourceIndex)
        let adjustedDestination = sourceIndex < destinationIndex ? destinationIndex - 1 : destinationIndex
        let safeDestination = max(0, min(adjustedDestination, reordered.count))
        reordered.insert(moved, at: safeDestination)

        for (i, entry) in reordered.enumerated() {
            entry.order = i
        }
        if modelContext.hasChanges { try modelContext.save() }
        let committedSnapshot = try StoreSplitPlaylistSnapshotBuilder.build(
            playlistID: playlistID,
            in: modelContext
        )
        if let committedSnapshot { try await publishSplitStorePlaylist(committedSnapshot) }
        scheduleAutoDownloadPolicy()
        Task {
            await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: Set([playlistID]))
            WatchSyncCoordinator.refreshSoon(force: true)
        }
    }

    /// Balances a manual playlist across podcasts while keeping each show's
    /// existing relative episode order. The currently playing entry stays at
    /// its current position, and ungrouped episodes each form their own group.
    func smartShuffle() async throws -> SmartShuffleResult {
        let nowPlayingURL = await currentPlayingEpisodeURL()
        guard let playlist = try fetchPlaylist(), playlist.isSmartPlaylist == false else {
            return .unavailable
        }
        let sorted = try fetchOrderedEntries()
        guard sorted.count > 1 else { return .unavailable }

        let pinnedIndex = nowPlayingURL.flatMap { url in
            sorted.firstIndex { $0.episode?.url == url }
        }
        var anonymousGroupIndex = 0
        let keys = sorted.map { entry -> String in
            guard let episode = entry.episode else {
                defer { anonymousGroupIndex += 1 }
                return "entry-\(anonymousGroupIndex)"
            }
            if let feedURL = episode.podcast?.feed {
                return "feed:\(PodcastFeedIdentity.normalizedFeedURLString(feedURL))"
            }
            if let podcastLink = episode.podcast?.link {
                return "site:\(podcastLink.absoluteString.lowercased())"
            }
            if let podcast = episode.podcast {
                return "podcast:\(podcast.persistentModelID)"
            }
            defer { anonymousGroupIndex += 1 }
            return "entry-\(anonymousGroupIndex)"
        }
        let order = SmartShuffleOrdering.interleavedIndices(groupKeys: keys, pinnedIndex: pinnedIndex)
        guard order.count == sorted.count else { return .unavailable }
        guard order.enumerated().contains(where: { $0.offset != $0.element }) else {
            return .alreadyBalanced
        }

        for (index, sourceIndex) in order.enumerated() {
            sorted[sourceIndex].order = index
        }
        if modelContext.hasChanges {
            try modelContext.save()
        }
        let committedSnapshot = try StoreSplitPlaylistSnapshotBuilder.build(
            playlistID: playlistID,
            in: modelContext
        )
        if let committedSnapshot { try await publishSplitStorePlaylist(committedSnapshot) }
        scheduleAutoDownloadPolicy()
        Task {
            await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: Set([playlistID]))
            WatchSyncCoordinator.refreshSoon(force: true)
        }
        return .reordered(entryCount: sorted.count)
    }

    func removeFromAllPlaylists(episodeURL: URL) async throws {
        let descriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.episode?.url == episodeURL
            }
        )

        let completionDate = try fetchEpisodes(byURL: episodeURL)
            .compactMap { $0.metaData?.completionDate }
            .max()
        let entries = try modelContext.fetch(descriptor).filter { entry in
            guard let completionDate,
                  let addedAt = entry.dateAdded else { return true }
            return addedAt <= completionDate
        }
        guard entries.isEmpty == false else { return }

        let playlists = Set(entries.compactMap { $0.playlist?.id })
        let removals = entries.compactMap { entry -> StoreSplitPlaylistRemoval? in
            guard let playlist = entry.playlist,
                  let identity = entry.episode?.stableEpisodeIdentity else {
                return nil
            }
            return StoreSplitPlaylistRemoval(
                playlistID: playlist.storeSplitSyncID,
                isDefaultQueue: playlist.title == Playlist.defaultQueueTitle,
                identity: identity
            )
        }

        for entry in entries {
            modelContext.delete(entry)
            entry.episode?.refresh.toggle()
        }

        for playlistID in playlists {
            let playlistDescriptor = FetchDescriptor<Playlist>(
                predicate: #Predicate<Playlist> { $0.id == playlistID }
            )
            if let playlist = try modelContext.fetch(playlistDescriptor).first, playlist.isSmartPlaylist == false {
                // Deleted-but-uncommitted entries can still come back from a
                // fetch, so drop them the same way the dequeue path does.
                let remaining = try fetchOrderedEntries(in: playlistID)
                    .filter { $0.episode?.url != episodeURL }
                for (index, entry) in remaining.enumerated() {
                    entry.order = index
                }
            }
        }

        if modelContext.hasChanges {
            try modelContext.save()
        }
        try await tombstoneSplitStoreEntries(removals, at: completionDate ?? .now)
        for affectedPlaylistID in playlists {
            scheduleAutoDownloadPolicy(for: affectedPlaylistID)
        }

        Task {
            await PlayNextWidgetSync.refresh(using: modelContainer, playlistIDs: playlists)
            WatchSyncCoordinator.refreshSoon(force: true)
        }
    }

    private func tombstoneSplitStoreEntries(
        _ removals: [StoreSplitPlaylistRemoval],
        at date: Date = .now
    ) async throws {
        guard removals.isEmpty == false else { return }
        await storeManager.prepareSplitStores()
        guard let userStateContainer = await MainActor.run(body: {
            storeManager.preparedUserStateContainer
        }) else {
            CrashBreadcrumbs.shared.record(
                "store_split_playlist_tombstone_deferred",
                details: "count=\(removals.count)"
            )
            throw PlaylistCompletionError.userStateUnavailable
        }

        let writer = StoreSplitPlaylistSyncWriter(modelContainer: userStateContainer)
        try await writer.tombstoneDurably(removals, at: date)
        Task { await storeManager.reconcileSplitRuntimePlaylists() }
        CrashBreadcrumbs.shared.record(
            "store_split_playlist_tombstone_committed",
            details: "count=\(removals.count)"
        )
    }

    private func recoveryRemovals(
        episodeURL: URL,
        playlist: Playlist
    ) -> [StoreSplitPlaylistRemoval] {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.url == episodeURL }
        )
        guard let episode = try? modelContext.fetch(descriptor).first else { return [] }
        let identity = episode.stableEpisodeIdentity
        let playlists = (try? modelContext.fetch(FetchDescriptor<Playlist>())) ?? []
        let eligiblePlaylists = playlists.filter {
            $0.isSmartPlaylist == false
                && ($0.id == playlistID || $0.title == Playlist.defaultQueueTitle || $0.removesEpisodesPlayedElsewhere)
        }
        return eligiblePlaylists.map { item in
            StoreSplitPlaylistRemoval(
                playlistID: item.storeSplitSyncID,
                isDefaultQueue: item.title == Playlist.defaultQueueTitle,
                identity: identity
            )
        }
    }

    private func publishSplitStorePlaylist(_ snapshot: StoreSplitPlaylistSnapshot) async throws {
        await storeManager.prepareSplitStores()
        guard let userStateContainer = await MainActor.run(body: {
            storeManager.preparedUserStateContainer
        }) else { throw PlaylistPersistenceError.storageUnavailable }
        try await StoreSplitPlaylistSyncWriter(modelContainer: userStateContainer)
            .upsertDurably(snapshot)
        // A cache completion may have started hydration before this commit.
        // Queue another pass so that the final UI reflects the committed order.
        Task { await storeManager.reconcileSplitRuntimePlaylists() }
    }

    // MARK: - Convenience helpers callable from outside

    func fetchEpisodeByURL(_ url: URL) throws -> Episode? { try fetchEpisode(byURL: url) }
}
