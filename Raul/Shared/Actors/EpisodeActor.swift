//
//  EpisodeTranscriptActor.swift
//  Raul
//
//  Created by Holger Krupp on 08.04.25.
//
import SwiftData
import Foundation
import CryptoKit
import os
import mp3ChapterReader
import AVFoundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import ImageIO

/// The result of an archive mutation.  Callers may ignore this for legacy
/// fire-and-forget behavior, while user-facing surfaces can distinguish a
/// committed change from an idempotent no-op or a failed save.
enum EpisodeArchiveMutationOutcome: Equatable, Sendable {
    case changed
    case alreadyInRequestedState
    case missingEpisode
    case failed
}

/// The result of removing a device-local managed media file.
enum EpisodeFileDeletionOutcome: Equatable, Sendable {
    case removed
    case alreadyMissing
    case protected
    case activePlayback
    case failed
}

extension Notification.Name {
    static let episodeArchiveStateDidChange = Notification.Name("episodeArchiveStateDidChange")
}


struct EpisodePlaybackStateSnapshot: Sendable {
    let playPosition: Double?
    let maxPlayPosition: Double?
}

struct LastPlayedEpisodeReference: Sendable {
    let url: URL
    let lastPlayed: Date
}

private struct EpisodeTranscriptionSnapshot {
    let url: URL
    let id: PersistentIdentifier
    let hasLoadedTranscript: Bool
    let hasExternalTranscript: Bool
    let publishesTranscripts: Bool
}

private struct EpisodeSmartPlaylistMembershipState: Equatable {
    let hasPlaybackHistory: Bool
    let isPlayed: Bool

    init(_ episode: Episode) {
        hasPlaybackHistory = episode.hasPlaybackHistory
        isPlayed = episode.isPlayed
    }
}

private struct PersistedAdvertisementInterval {
    var start: TimeInterval
    var end: TimeInterval
    var markers: [Marker]
}

enum EpisodeCompletionError: LocalizedError {
    case episodeNotFound(URL)

    var errorDescription: String? {
        switch self {
        case .episodeNotFound(let episodeURL):
            return "Finished episode was not found: \(episodeURL.redactedPodcastURLString)"
        }
    }
}

enum EpisodeChapterMerger {
    static func identity(for chapter: Marker) -> String {
        let normalizedTitle = chapter.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let normalizedStart = Int(((chapter.start ?? 0) * 100).rounded())
        return "\(chapter.type.rawValue)|\(normalizedStart)|\(normalizedTitle)"
    }

    static func replaceChapters(
        on episode: Episode,
        replacingTypes types: Set<MarkerType>,
        with newChapters: [Marker]
    ) {
        if episode.chapters == nil {
            episode.chapters = []
        }

        let shouldPreserveChapterProgress = episode.hasPlaybackHistory
        var existingByIdentity: [String: Marker] = [:]
        for chapter in (episode.chapters ?? []) where types.contains(chapter.type) {
            let identity = identity(for: chapter)
            if existingByIdentity[identity] == nil {
                existingByIdentity[identity] = chapter
            }
        }

        var seen = Set<String>()
        let replacementChapters = newChapters.filter { chapter in
            seen.insert(identity(for: chapter)).inserted
        }
        var retainedChapters: [Marker] = []
        var chaptersToInsert: [Marker] = []
        for chapter in replacementChapters {
            if let existing = existingByIdentity[identity(for: chapter)] {
                // Keep user-controlled skip settings and listening progress.
                existing.title = chapter.title
                existing.start = chapter.start
                existing.endTime = chapter.endTime
                existing.duration = chapter.duration
                existing.analysisVariantID = chapter.analysisVariantID
                existing.image = chapter.image ?? existing.image
                existing.imageData = chapter.imageData ?? existing.imageData
                existing.link = chapter.link ?? existing.link
                existing.progress = shouldPreserveChapterProgress ? existing.progress : 0
                retainedChapters.append(existing)
            } else {
                chapter.episode = episode
                chaptersToInsert.append(chapter)
            }
        }

        episode.chapters?.removeAll { chapter in
            types.contains(chapter.type)
                && retainedChapters.contains(where: { $0 === chapter }) == false
        }
        episode.chapters?.append(contentsOf: chaptersToInsert)
        episode.chapters?.sort { ($0.start ?? 0) < ($1.start ?? 0) }
    }
}

enum ChapterSkipKeywordPolicy {
    static func apply(_ rules: [skipKey], to chapters: [Marker]) -> Bool {
        var didChange = false
        for rule in rules {
            guard let keyword = rule.keyWord?.lowercased(), !keyword.isEmpty else { continue }
            let matches: (String) -> Bool
            switch rule.keyOperator {
            case .Contains:
                matches = { $0.contains(keyword) }
            case .Is:
                matches = { $0 == keyword }
            case .StartsWith:
                matches = { $0.hasPrefix(keyword) }
            case .EndsWith:
                matches = { $0.hasSuffix(keyword) }
            }
            for chapter in chapters
            where chapter.isAdvertisementResumeMarker == false
                && chapter.isUnconfirmedAdvertisementMarker == false
                // A loosely bounded gap contains editorial audio on both sides.
                && (chapter.type != .transcriptGap || chapter.allowsAutomaticTranscriptGapSkip)
                && matches(chapter.title.lowercased()) {
                didChange = didChange || chapter.shouldPlay
                chapter.shouldPlay = false
            }
        }
        return didChange
    }
}

/// Keeps pre-playback chapter work bounded when episode creation, detail
/// navigation, foreground recovery, and a player fallback all request the
/// same episode at once.
private actor RemoteChapterFetchCoordinator {
    private var inFlight: [URL: Task<Void, Never>] = [:]

    func schedule(episodeURL: URL, modelContainer: ModelContainer) {
        guard inFlight[episodeURL] == nil else { return }

        let task = Task.detached(priority: .utility) {
            await EpisodeActor.runScheduledRemoteChapterFetch(
                episodeURL: episodeURL,
                modelContainer: modelContainer
            )
        }
        inFlight[episodeURL] = task

        Task { [weak self] in
            await task.value
            await self?.finish(episodeURL: episodeURL)
        }
    }

    private func finish(episodeURL: URL) {
        inFlight[episodeURL] = nil
    }
}

enum ChapterLifecycleTrace {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: "ChapterLifecycle"
    )

    static func record(
        stage: String,
        episode: Episode,
        chapterCount: Int? = nil
    ) {
        record(
            stage: stage,
            identity: episode.stableEpisodeIdentityKey,
            chapterCount: chapterCount
        )
    }

    static func record(
        stage: String,
        episodeURL: URL,
        chapterCount: Int? = nil
    ) {
        record(stage: stage, identity: episodeURL.absoluteString, chapterCount: chapterCount)
    }

    private static func record(stage: String, identity: String, chapterCount: Int?) {
        let identityHash = SHA256.hash(data: Data(identity.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        let count = chapterCount.map { " chapter_count=\($0)" } ?? ""
        logger.info("chapter_lifecycle stage=\(stage, privacy: .public) identity=\(identityHash, privacy: .public)\(count, privacy: .public)")
    }
}


@ModelActor
actor EpisodeActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "EpisodeActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    private static let legacyBackCatalogSuppressionMigrationKey = "EpisodeMetaData.backCatalogSuppressionMigration.v1"
    private static let legacyBackCatalogSuppressionArchiveWindow: TimeInterval = 24 * 60 * 60
    private static let remoteChapterFetchCoordinator = RemoteChapterFetchCoordinator()
    private var cachedEpisodeStateWriter: StoreSplitEpisodeStateSyncWriter?
    private var cachedEpisodeStateWriterStoreID: ObjectIdentifier?

    /// Creates the model context on a utility executor. Calling the generated
    /// `@ModelActor` initializer from a main-actor caller can otherwise bind
    /// SwiftData's default executor to the main queue before the first query.
    nonisolated static func makeOffMain(modelContainer: ModelContainer) async -> EpisodeActor {
        await ModelActorBootstrap.makeOffMain(label: "EpisodeActor") {
            EpisodeActor(modelContainer: modelContainer)
        }
    }

    static func scheduleRemoteChapterFetch(episodeURL: URL, modelContainer: ModelContainer) {
        Task {
            await remoteChapterFetchCoordinator.schedule(
                episodeURL: episodeURL,
                modelContainer: modelContainer
            )
        }
    }

    fileprivate static func runScheduledRemoteChapterFetch(
        episodeURL: URL,
        modelContainer: ModelContainer
    ) async {
#if canImport(UIKit)
        // Chapter extraction parses arbitrary HTML and may fault several
        // related SwiftData records. Starting that work from a download
        // callback while the app is backgrounded can keep scene updates alive
        // long enough for the watchdog to terminate the process.
        let isBackgrounded = await MainActor.run {
            UIApplication.shared.applicationState != .active
        }
        guard isBackgrounded == false else {
            skippedRemoteChapterFetches.withLock { urls in
                guard urls.contains(episodeURL) == false else { return }
                urls.append(episodeURL)
                if urls.count > maximumSkippedRemoteChapterFetches { urls.removeFirst() }
            }
            await RemoteEmbeddedChapterLoader.record(.skippedInBackground, for: episodeURL)
            ChapterLifecycleTrace.record(stage: "skipped_in_background", episodeURL: episodeURL)
            return
        }
#endif
        ChapterLifecycleTrace.record(stage: "scheduled", episodeURL: episodeURL)
        await EpisodeActor(modelContainer: modelContainer)
            .getRemoteChapters(episodeURL: episodeURL)
    }

    private static let maximumSkippedRemoteChapterFetches = 20
    private static let skippedRemoteChapterFetches = OSAllocatedUnfairLock<[URL]>(initialState: [])

    /// Runs the chapter reads that `scheduleRemoteChapterFetch` skipped while
    /// the app was in the background, one at a time.
    static func resumeSkippedRemoteChapterFetches(modelContainer: ModelContainer) {
        let urls = skippedRemoteChapterFetches.withLock { urls in
            defer { urls.removeAll() }
            return urls
        }
        guard urls.isEmpty == false else { return }
        Task.detached(priority: .utility) {
            let actor = EpisodeActor(modelContainer: modelContainer)
            for url in urls {
                guard Task.isCancelled == false else { return }
                await actor.getRemoteChapters(episodeURL: url)
            }
        }
    }

    private func logAutoDownload(_ message: String) async {
        await MainActor.run {
            AppDiagnostics.log("[AutoDL] \(message)")
        }
    }

    private func episodeLogID(_ episode: Episode) -> String {
        if let episodeURL = episode.url?.redactedPodcastURLString {
            return episodeURL
        }
        return episode.title
    }

    private func chapterIdentity(for chapter: Marker) -> String {
        EpisodeChapterMerger.identity(for: chapter)
    }

    private func replaceChapters(
        on episode: Episode,
        replacingTypes types: Set<MarkerType>,
        with newChapters: [Marker]
    ) {
        EpisodeChapterMerger.replaceChapters(on: episode, replacingTypes: types, with: newChapters)
    }

    @discardableResult
    private func removeDuplicateChapters(on episode: Episode) -> Bool {
        guard let chapters = episode.chapters, chapters.isEmpty == false else { return false }

        var seen = Set<String>()
        let originalCount = chapters.count
        episode.chapters = chapters.filter { chapter in
            seen.insert(chapterIdentity(for: chapter)).inserted
        }

        if episode.chapters?.count != originalCount {
            episode.chapters?.sort { ($0.start ?? 0) < ($1.start ?? 0) }
            return true
        }

        return false
    }

    private func shouldExtractShownotesChapters(for episode: Episode) -> Bool {
        ChapterSourcePolicy.shouldExtractShownotes(from: episode.chapters ?? [])
    }

    func fetchMarker(byID markerID: UUID) async -> Bookmark? {
        let optionalID: UUID? = markerID
        // Marker root query: inherited-keypath predicates on Bookmark trap (#420).
        let predicate = #Predicate<Marker> { marker in
            marker.uuid == optionalID
        }

        do {
            let results = try modelContext.fetch(FetchDescriptor<Marker>(predicate: predicate))
            return results.lazy.compactMap { $0 as? Bookmark }.first
        } catch {
            print("❌ Error fetching episode for Marker ID: \(markerID), Error: \(error)")
            return nil
        }
    }

    
    
    func fetchEpisode(byURL fileURL: URL) async -> Episode? {
        let predicate = #Predicate<Episode> { episode in
            episode.url == fileURL
        }

        do {
            let results = try modelContext.fetch(FetchDescriptor<Episode>(predicate: predicate))
            return results.first
        } catch {
            // print("❌ Error fetching episode for file URL: \(fileURL.absoluteString), Error: \(error)")
            return nil
        }
    }

    func fetchEpisodes(byURL fileURL: URL) async -> [Episode] {
        let predicate = #Predicate<Episode> { episode in
            episode.url == fileURL
        }

        do {
            return try modelContext.fetch(FetchDescriptor<Episode>(predicate: predicate))
        } catch {
            return []
        }
    }

    private func fetchEpisodes(byURLs urls: [URL]) throws -> [Episode] {
        let uniqueURLs = Array(Set(urls))
        guard uniqueURLs.isEmpty == false else { return [] }

        var episodes: [Episode] = []
        episodes.reserveCapacity(uniqueURLs.count)
        for start in stride(from: 0, to: uniqueURLs.count, by: 250) {
            let batch = Array(uniqueURLs[start..<min(start + 250, uniqueURLs.count)])
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { episode in
                episode.url != nil && batch.contains(episode.url!)
            })
            episodes.append(contentsOf: try modelContext.fetch(descriptor))
        }
        return episodes
    }

    private func ensureMetadata(for episode: Episode) {
        guard episode.metaData == nil else { return }
        let metadata = EpisodeMetaData()
        metadata.episode = episode
        episode.metaData = metadata
    }

    private func notifySmartPlaylistMembershipChangeIfNeeded(
        from previousStates: [EpisodeSmartPlaylistMembershipState],
        for episodes: [Episode]
    ) async {
        guard previousStates.count == episodes.count,
              zip(previousStates, episodes).contains(where: { pair in
                  pair.0 != EpisodeSmartPlaylistMembershipState(pair.1)
              }) else {
            return
        }

        // Some history setters are intentionally lightweight and do not save
        // themselves. Persist only when they cross one of the status-filter
        // boundaries so another ModelContext can observe the new membership.
        modelContext.saveIfNeeded()
        await MainActor.run {
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
        }
    }

    private func notifySmartPlaylistMembershipChangeIfNeeded(
        from previousState: EpisodeSmartPlaylistMembershipState,
        for episode: Episode
    ) async {
        await notifySmartPlaylistMembershipChangeIfNeeded(from: [previousState], for: [episode])
    }
    
    func getLastPlayedEpisode() async -> Episode? {
        guard let episodeURL = await getLastPlayedEpisodeURL() else { return nil }
        return await fetchEpisode(byURL: episodeURL)
    }

    
    @discardableResult
    func updateDuration(fileURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: fileURL) else { return false }
        print("updateDuration of \(episode.title)")

        guard let localFile = episode.localFile,
              FileManager.default.fileExists(atPath: localFile.path) else {
            print("no local file")
            return false
        }

        do {
            let duration = try await PreciseMediaAsset.make(url: localFile).load(.duration)
            let seconds = CMTimeGetSeconds(duration)

            guard seconds.isFinite, seconds > 0 else {
                print("invalid local duration: \(seconds)")
                return false
            }

            if let existingDuration = episode.duration,
               abs(existingDuration - seconds) < 0.5 {
                return false
            }

            let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
            episode.duration = seconds
            episode.refresh.toggle()
            print("new duration: \(seconds)")
            modelContext.saveIfNeeded()
            await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
            return true
        } catch {
            print(error)
            return false
        }
    }
    
    @discardableResult
    func updateChapterDurations(fileURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: fileURL) else { return false }
        guard !(episode.chapters?.isEmpty ?? true) else { return false }
        guard let totalDuration = episode.duration else { return false }
        
        // print("updateChapterDurations")
        
        var didChange = false
        if let  chapters = episode.chapters{
            var lastEnd = totalDuration
            for chapter in chapters.sorted(by: {$0.start ?? 0.0 > $1.start ?? lastEnd}){
                let start = chapter.start ?? 0.0
                let end = max(lastEnd, start)
                let duration = end - start

                if chapter.duration != duration {
                    chapter.duration = duration
                    didChange = true
                }
                if chapter.endTime != end {
                    chapter.endTime = end
                    didChange = true
                }

                lastEnd = start
            }
        }
        if didChange {
            episode.refresh.toggle()
            modelContext.saveIfNeeded()
        }
        return didChange
    }
    
    //MARK: Meta Data for Statistics
    
    func addplaybackStartTimes(episodeURL: URL, date: Date = Date()) async{
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        if episode.metaData?.playbackStartTimes == nil  {
            episode.metaData?.playbackStartTimes = .init([])
        }
        episode.metaData?.playbackStartTimes?.elements.append(date)
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
        persistPlaybackAnalytics()
    }
    
    func addPlaybackDuration(episodeURL: URL, duration: TimeInterval) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        if episode.metaData?.playbackDurations == nil {
            episode.metaData?.playbackDurations = .init([])
        }
        episode.metaData?.playbackDurations?.elements.append(duration)
        episode.metaData?.totalListenTime += duration
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
        persistPlaybackAnalytics()
    }

    func addPlaybackSpeed(episodeURL: URL, speed: Double) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        if episode.metaData?.playbackSpeeds == nil {
            episode.metaData?.playbackSpeeds = .init([])
        }
        episode.metaData?.playbackSpeeds?.elements.append(speed)
        persistPlaybackAnalytics()
    }

    private func persistPlaybackAnalytics() {
        modelContext.saveIfNeeded()
    }

    func setCompletionDate(episodeURL: URL, date: Date? = nil) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        ensureMetadata(for: episode)
        episode.metaData?.completionDate = date ?? Date()
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
    }

    func setFirstListenDateIfNeeded(episodeURL: URL, date: Date? = nil) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        if episode.metaData?.firstListenDate == nil {
            episode.metaData?.firstListenDate = date ?? Date()
        }
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
    }

    func markEpisodeAsSkipped(episodeURL: URL) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        episode.metaData?.wasSkipped = true
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
    }
    
    func getLastPlayedEpisodeURL() async -> URL? {
        await lastPlayedEpisodeReference()?.url
    }

    /// Newest played episode, resolved with a sorted single-row fetch.
    ///
    /// This runs on the launch path before playback can be restored, so it must
    /// not materialize every episode that was ever played just to take the
    /// maximum in memory.
    func lastPlayedEpisodeReference() async -> LastPlayedEpisodeReference? {
        let predicate = #Predicate<EpisodeMetaData> { metadata in
            metadata.isHistory != true && metadata.lastPlayed != nil
        }
        var descriptor = FetchDescriptor<EpisodeMetaData>(
            predicate: predicate,
            sortBy: [SortDescriptor(\EpisodeMetaData.lastPlayed, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        do {
            guard let metadata = try modelContext.fetch(descriptor).first,
                  let url = metadata.episode?.url,
                  let lastPlayed = metadata.lastPlayed else {
                return nil
            }
            return LastPlayedEpisodeReference(url: url, lastPlayed: lastPlayed)
        } catch {
            // print("❌ Error fetching or saving metadata: \(error)")
        }
        return nil

    }
    
    func setLastPlayed(episodeURL: URL, to date: Date = Date()) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        ensureMetadata(for: episode)
        episode.metaData?.lastPlayed = date
        modelContext.saveIfNeeded()
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
        await publishSplitEpisodeState(episode)
    }
    
    func setPlayPosition(episodeURL: URL, position: TimeInterval, force: Bool = false) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        ensureMetadata(for: episode)
        let previousPosition = episode.metaData?.playPosition ?? 0.0
        if force || abs(previousPosition - position) >= 10 {
            if position > episode.metaData?.maxPlayposition ?? 0.0 {
                episode.metaData?.maxPlayposition = position
            }
            episode.metaData?.playPosition = position
            modelContext.saveIfNeeded()
            await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
            await publishSplitEpisodeState(episode)
        }

    }

    /// Commits the local source of truth for a naturally finished episode in one
    /// explicit SwiftData save. The player keeps its transition background lease
    /// until this method and the queue mutation both complete.
    func commitFinishedEpisode(
        episodeURL: URL,
        finalPlaybackPosition: TimeInterval,
        completionDate: Date = Date()
    ) async throws {
        let predicate = #Predicate<Episode> { episode in
            episode.url == episodeURL
        }
        let episodes = try modelContext.fetch(FetchDescriptor<Episode>(predicate: predicate))
        guard episodes.isEmpty == false else {
            throw EpisodeCompletionError.episodeNotFound(episodeURL)
        }

        let position = max(0, finalPlaybackPosition.isFinite ? finalPlaybackPosition : 0)
        let previousMemberships = episodes.map(EpisodeSmartPlaylistMembershipState.init)
        for episode in episodes {
            ensureMetadata(for: episode)
            let durableCompletionDate = episode.metaData?.completionDate ?? completionDate
            episode.metaData?.playPosition = position
            episode.metaData?.maxPlayposition = max(
                episode.metaData?.maxPlayposition ?? 0,
                position
            )
            episode.metaData?.completionDate = durableCompletionDate
            episode.metaData?.lastPlayed = durableCompletionDate
            episode.metaData?.isArchived = false
            episode.metaData?.isHistory = true
            episode.metaData?.isInbox = false
            episode.metaData?.status = .history
            episode.metaData?.systemSuppressionReason = nil
        }

        // Do not use saveIfNeeded here: a completion handoff must be able to
        // report a failed commit instead of continuing as though it succeeded.
        try modelContext.save()
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMemberships, for: episodes)

        // These projections are useful follow-up work, but the local SwiftData
        // save above is the durable completion boundary used by playback recovery.
        let podcastFeeds = Set(episodes.compactMap { $0.podcast?.feed })
        Task { [self] in
            for episode in episodes {
                await publishSplitEpisodeState(episode)
            }

            // Moving to history used to trigger automatic download policy updates.
            // Keep that work off the protected playback handoff while preserving
            // the post-completion behavior.
            for podcastFeed in podcastFeeds {
                await applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
            }
        }
    }

    func applyCachedPlaybackProgress(
        episodeURL: URL,
        playPosition: Double,
        maxPlayPosition: Double,
        chapterProgresses: [String: Double],
        lastPlayed: Date? = nil
    ) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        ensureMetadata(for: episode)

        let storedMaxPosition = episode.metaData?.maxPlayposition ?? 0.0
        let storedPosition = episode.metaData?.playPosition
        let newMaxPosition = max(storedMaxPosition, maxPlayPosition, playPosition)
        // Idle lifecycle saves repeat the same position. Restamping lastPlayed
        // for them made every save a material UserState change and export (#549).
        let progressMoved = storedPosition.map { abs($0 - playPosition) >= 1 } ?? true
            || newMaxPosition - storedMaxPosition >= 1
        if storedPosition != playPosition {
            episode.metaData?.playPosition = playPosition
        }
        if storedMaxPosition != newMaxPosition {
            episode.metaData?.maxPlayposition = newMaxPosition
        }
        let hasRecoveredPlaybackState = playPosition > 0
            || maxPlayPosition > 0
            || chapterProgresses.values.contains(where: { $0 > 0 })
        if let lastPlayed, progressMoved || episode.metaData?.lastPlayed == nil {
            episode.metaData?.lastPlayed = lastPlayed
        } else if hasRecoveredPlaybackState, episode.metaData?.lastPlayed == nil {
            episode.metaData?.lastPlayed = .now
        }
        if hasRecoveredPlaybackState, episode.metaData?.firstListenDate == nil {
            episode.metaData?.firstListenDate = episode.metaData?.lastPlayed ?? .now
        }

        for (chapterIDString, progress) in chapterProgresses {
            guard let chapterID = UUID(uuidString: chapterIDString) else { continue }
            if let chapter = episode.chapters?.first(where: { $0.uuid == chapterID }),
               chapter.progress != progress {
                chapter.progress = progress
            }
        }

        guard modelContext.hasChanges else {
            PortableWriteCounters.record(.episodeProgress, outcome: .noOp)
            return true
        }
        do {
            try modelContext.save()
            PortableWriteCounters.record(.episodeProgress, outcome: .effective)
            await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
            await publishSplitEpisodeState(episode)
            return true
        } catch {
            return false
        }
    }

    func playbackStateSnapshot(for episodeURL: URL) async -> EpisodePlaybackStateSnapshot? {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return nil }
        return EpisodePlaybackStateSnapshot(
            playPosition: episode.metaData?.playPosition,
            maxPlayPosition: episode.metaData?.maxPlayposition
        )
    }
    
    func markasPlayed(_ episodeURL: URL) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let previousMembership = EpisodeSmartPlaylistMembershipState(episode)
        ensureMetadata(for: episode)
        episode.metaData?.completionDate = Date()
        episode.metaData?.isHistory = true
        episode.metaData?.isInbox = false
        episode.metaData?.status = .history

        modelContext.saveIfNeeded()
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMembership, for: episode)
        await publishSplitEpisodeState(episode)

        if let podcastFeed = episode.podcast?.feed {
            await applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
        }
    }

    private func playlistActor(for playlistID: UUID?) -> PlaylistModelActor? {
        if let playlistID,
           let actor = try? PlaylistModelActor(modelContainer: modelContainer, playlistID: playlistID) {
            return actor
        }

        return try? PlaylistModelActor(modelContainer: modelContainer)
    }

    func removeFromPlaylist(_ episodeURL: URL) async {
        await logAutoDownload("trigger/remove-from-all-playlists episode=\(episodeURL.redactedPodcastURLString)")
        if let playlistModelActor = try? PlaylistModelActor(modelContainer: modelContainer) {
            try? await playlistModelActor.removeFromAllPlaylists(episodeURL: episodeURL)
        } else {
            await logAutoDownload("trigger/remove-from-all-playlists failed-to-create-playlist-actor episode=\(episodeURL.redactedPodcastURLString)")
        }
    }
    
    @discardableResult
    func archiveEpisode(_ episodeURL: URL?) async -> EpisodeArchiveMutationOutcome {
        guard let episodeURL else { return .missingEpisode }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else {
            AppDiagnostics.log("Episode archive could not find the requested episode")
            return .missingEpisode
        }
        let podcastFeeds = Set(episodes.compactMap { $0.podcast?.feed })
        await logAutoDownload("trigger/archive episode=\(episodeURL.redactedPodcastURLString) matchedEpisodes=\(episodes.count) affectedFeeds=\(podcastFeeds.count)")
        
        var didChange = false
        var removedFromInbox = false
        for episode in episodes {
            ensureMetadata(for: episode)
            guard let metadata = episode.metaData else { continue }
            if metadata.isArchived != true {
                metadata.setArchived(true)
                didChange = true
            }
            if metadata.isInbox == true {
                metadata.setInboxMembership(false)
                removedFromInbox = true
                didChange = true
            }
        }

        guard didChange else { return .alreadyInRequestedState }
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            modelContext.rollback()
            AppDiagnostics.log("Episode archive save failed: \(error.localizedDescription)")
            return .failed
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .episodeArchiveStateDidChange, object: episodeURL)
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
            if removedFromInbox {
                InboxChangeBroadcaster.notifyInboxDidChange()
            }
        }
        for episode in episodes {
            await publishSplitEpisodeState(episode)
        }
        WatchSyncCoordinator.refreshSoon(force: true)

        for podcastFeed in podcastFeeds {
            await logAutoDownload("trigger/archive applying-policy feed=\(podcastFeed.redactedPodcastURLString)")
            await applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
        }
        return .changed
    }
    
    @discardableResult
    func unarchiveEpisode(_ episodeURL: URL?) async -> EpisodeArchiveMutationOutcome {
        guard let episodeURL else { return .missingEpisode }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return .missingEpisode }
        await logAutoDownload("trigger/unarchive episode=\(episodeURL.redactedPodcastURLString) matchedEpisodes=\(episodes.count)")

        var didChange = false
        for episode in episodes {
            ensureMetadata(for: episode)
            guard let metadata = episode.metaData,
                  metadata.isArchived == true || metadata.status == .archived else { continue }
            metadata.setArchived(false)
            didChange = true
        }
        guard didChange else { return .alreadyInRequestedState }
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            modelContext.rollback()
            AppDiagnostics.log("Episode unarchive save failed: \(error.localizedDescription)")
            return .failed
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .episodeArchiveStateDidChange, object: episodeURL)
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
        }
        for episode in episodes {
            await publishSplitEpisodeState(episode)
        }
        WatchSyncCoordinator.refreshSoon(force: true)
        return .changed
    }

    func removeFromInbox(_ episodeURL: URL?) async {
        guard let episodeURL else { return }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return }

        for episode in episodes {
            ensureMetadata(for: episode)
            episode.metaData?.setInboxMembership(false)
        }

        modelContext.saveIfNeeded()
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
        }
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    func setTriageFlag(
        episodeURL: URL?,
        savedForLater: Bool? = nil,
        favorite: Bool? = nil
    ) async {
        guard let episodeURL else { return }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return }
        var changed: [Episode] = []
        for episode in episodes {
            ensureMetadata(for: episode)
            guard let metadata = episode.metaData else { continue }
            var didChange = false
            if let savedForLater, metadata.isSavedForLater != savedForLater {
                metadata.isSavedForLater = savedForLater
                didChange = true
            }
            if let favorite, metadata.isFavorite != favorite {
                metadata.isFavorite = favorite
                didChange = true
            }
            if didChange { changed.append(episode) }
        }
        guard changed.isEmpty == false else { return }
        modelContext.saveIfNeeded()
        for episode in changed { await publishSplitEpisodeState(episode) }
        WatchSyncCoordinator.refreshSoon(force: true)
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
        }
    }

    /// Applies one triage choice to a stable URL snapshot and emits one Inbox
    /// refresh notification. The view remains responsive while the actor walks
    /// large selections in bounded fetches.
    func setTriageFlags(
        episodeURLs: [URL],
        savedForLater: Bool? = nil,
        favorite: Bool? = nil
    ) async {
        guard let episodes = try? fetchEpisodes(byURLs: episodeURLs), episodes.isEmpty == false else { return }
        var changed: [Episode] = []
        changed.reserveCapacity(episodes.count)

        for episode in episodes {
            ensureMetadata(for: episode)
            guard let metadata = episode.metaData else { continue }
            var didChange = false
            if let savedForLater, metadata.isSavedForLater != savedForLater {
                metadata.isSavedForLater = savedForLater
                didChange = true
            }
            if let favorite, metadata.isFavorite != favorite {
                metadata.isFavorite = favorite
                didChange = true
            }
            if didChange { changed.append(episode) }
        }

        guard changed.isEmpty == false else { return }
        modelContext.saveIfNeeded()
        for episode in changed { await publishSplitEpisodeState(episode) }
        WatchSyncCoordinator.refreshSoon(force: true)
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
        }
    }

    /// Restores only changes whose triage flags still match the result written
    /// by the original action. A later local or synced mutation therefore wins.
    func undoTriageChanges(_ changes: [InboxTriageChange]) async {
        let urls = changes.map(\.episodeURL)
        guard let episodes = try? fetchEpisodes(byURLs: urls), episodes.isEmpty == false else { return }
        let changesByURL = Dictionary(uniqueKeysWithValues: changes.map { ($0.episodeURL, $0) })
        var changed: [Episode] = []

        for episode in episodes {
            guard let url = episode.url,
                  let change = changesByURL[url] else { continue }
            ensureMetadata(for: episode)
            guard let metadata = episode.metaData,
                  metadata.isInbox == change.resultInbox,
                  metadata.isSavedForLater == change.resultSavedForLater,
                  metadata.isFavorite == change.resultFavorite else { continue }
            metadata.setInboxMembership(change.previousInbox)
            metadata.isSavedForLater = change.previousSavedForLater
            metadata.isFavorite = change.previousFavorite
            changed.append(episode)
        }

        guard changed.isEmpty == false else { return }
        modelContext.saveIfNeeded()
        for episode in changed { await publishSplitEpisodeState(episode) }
        WatchSyncCoordinator.refreshSoon(force: true)
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
        }
    }

    /// Marks a stable URL snapshot as played in one transaction. This keeps
    /// explicit completion distinct from dismissing an Inbox item.
    func markEpisodesAsPlayed(_ episodeURLs: [URL]) async {
        guard let episodes = try? fetchEpisodes(byURLs: episodeURLs), episodes.isEmpty == false else { return }
        var changed: [Episode] = []
        var podcastFeeds: Set<URL> = []

        for episode in episodes {
            ensureMetadata(for: episode)
            guard let metadata = episode.metaData else { continue }
            let wasPlayed = metadata.completionDate != nil || metadata.isHistory == true
            let wasInInbox = metadata.isInbox == true
            guard wasPlayed == false || wasInInbox else { continue }
            metadata.completionDate = metadata.completionDate ?? .now
            metadata.isHistory = true
            metadata.setInboxMembership(false)
            changed.append(episode)
            if let feed = episode.podcast?.feed { podcastFeeds.insert(feed) }
        }

        guard changed.isEmpty == false else { return }
        modelContext.saveIfNeeded()
        for episode in changed { await publishSplitEpisodeState(episode) }
        for feed in podcastFeeds {
            await applyAutomaticDownloadPolicy(for: feed, force: true)
        }
        WatchSyncCoordinator.refreshSoon(force: true)
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            NotificationCenter.default.post(name: .smartPlaylistEpisodeDataDidChange, object: nil)
        }
    }

    /// Computes safe cleanup candidates from one actor-owned snapshot. Queue
    /// membership is fetched once, not by each rendered row.
    func inboxCleanupCandidates(
        episodeURLs: [URL],
        policy: InboxCleanupPolicy,
        now: Date = .now
    ) throws -> [URL] {
        guard policy.isEnabled else { return [] }
        let episodes = try fetchEpisodes(byURLs: episodeURLs)
        guard episodes.isEmpty == false else { return [] }
        let targetURLs = Set(episodes.compactMap(\.url))
        let queuedURLs = Set(
            try modelContext.fetch(FetchDescriptor<PlaylistEntry>())
                .compactMap { $0.episode?.url }
                .filter { targetURLs.contains($0) }
        )

        let projections = episodes.map { episode in
            let metadata = episode.metaData
            let playPosition = max(0, metadata?.playPosition ?? 0)
            let duration = max(0, episode.duration ?? 0)
            return InboxEpisodeProjection(
                id: episode.stableEpisodeIdentityKey,
                title: episode.title,
                podcastKey: episode.podcast?.stablePodcastIdentityKey ?? "sideloaded",
                podcastTitle: episode.displayPodcastTitle ?? String(localized: "Sideloaded"),
                publishedAt: episode.publishDate,
                remainingDuration: max(0, duration - playPosition),
                isSavedForLater: metadata?.isSavedForLater == true,
                isFavorite: metadata?.isFavorite == true,
                isQueued: episode.url.map(queuedURLs.contains) == true,
                isDownloaded: episode.source == .sideLoaded
                    || metadata?.calculatedIsAvailableLocally == true
                    || episode.localFile.map { FileManager.default.fileExists(atPath: $0.path) } == true,
                hasPlaybackHistory: metadata?.hasPlaybackHistory == true || playPosition > 0
            )
        }
        let eligibleIDs = policy.eligibleIDs(from: projections, now: now)
        return episodes.compactMap { episode in
            guard eligibleIDs.contains(episode.stableEpisodeIdentityKey) else { return nil }
            return episode.url
        }
    }

    /// Apply one snapshot of the inbox in bounded batches, preserving playlist,
    /// playback, archive and synced user state. Publish only once after the work.
    func removeEpisodesFromInbox(episodeURLs: [URL]) async throws {
        let urls = Array(Set(episodeURLs))
        for start in stride(from: 0, to: urls.count, by: 250) {
            let batch = Array(urls[start..<min(start + 250, urls.count)])
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                $0.url != nil && batch.contains($0.url!)
            })
            let episodes = try modelContext.fetch(descriptor)
            for episode in episodes {
                ensureMetadata(for: episode)
                episode.metaData?.setInboxMembership(false)
            }
            try modelContext.save()
        }
        await InboxChangeBroadcaster.notifyInboxDidChange()
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    func addToInbox(_ episodeURL: URL?) async {
        guard let episodeURL else { return }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return }

        for episode in episodes {
            ensureMetadata(for: episode)
            episode.metaData?.setInboxMembership(true)
        }

        modelContext.saveIfNeeded()
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
        }
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    func suppressEpisodeFromInbox(
        _ episodeURL: URL?,
        reason: EpisodeSystemSuppressionReason
    ) async {
        guard let episodeURL else { return }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return }

        for episode in episodes {
            ensureMetadata(for: episode)
            episode.metaData?.setInboxMembership(false)
            episode.metaData?.systemSuppressionReason = reason
        }

        modelContext.saveIfNeeded()
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
        }
    }

    private func publishSplitEpisodeState(_ episode: Episode) async {
        guard StoreDevelopmentConfiguration.splitStoresEnabled else { return }
        guard let metadata = episode.metaData else { return }
        // Stamp before publishing so the local row and the UserState record carry
        // the same generation. The importer compares the two and refuses to
        // replace local state with an older remote record.
        //
        // `setPlayPosition` calls this every 10 seconds during playback, so the
        // stamp is only advanced when the published state actually differs from
        // what this device last published. Writing it unconditionally dirtied the
        // row on every tick and forced a save each time.
        let publishedAt = Date()
        let snapshot = StoreSplitEpisodeStateSnapshot(
            identity: episode.stableEpisodeIdentity,
            playPosition: max(0, metadata.playPosition ?? 0),
            maxPlayPosition: max(
                0,
                metadata.maxPlayposition ?? 0,
                metadata.playPosition ?? 0
            ),
            duration: episode.duration,
            isPlayed: metadata.completionDate != nil || metadata.isHistory == true,
            isArchived: metadata.isArchived == true || metadata.status == .archived,
            wasSkipped: metadata.wasSkipped,
            isSavedForLater: metadata.isSavedForLater,
            isFavorite: metadata.isFavorite,
            completedAt: metadata.completionDate,
            archivedAt: metadata.archivedAt,
            firstPlayedAt: metadata.firstListenDate,
            lastPlayedAt: metadata.lastPlayed
        )
        let mayPublish = await MainActor.run {
            ModelContainerManager.shared.mayStartCloudKitBackedStoreWrite
        }
        guard mayPublish else {
            await enqueuePortableWrite(.episodeState(snapshot, publishedAt))
            // This is local recency, not proof of a portable commit. Keep a
            // delayed older import from overwriting the local position.
            metadata.stateUpdatedAt = publishedAt
            modelContext.saveIfNeeded()
            return
        }
        guard let writer = await episodeStateWriter() else {
            await enqueuePortableWrite(.episodeState(snapshot, publishedAt))
            metadata.stateUpdatedAt = publishedAt
            modelContext.saveIfNeeded()
            return
        }
        do {
            let didChange = try await writer.upsert(snapshot, at: publishedAt)
            if didChange {
                metadata.stateUpdatedAt = publishedAt
                modelContext.saveIfNeeded()
            }
        } catch {
            await enqueuePortableWrite(.episodeState(snapshot, publishedAt))
            metadata.stateUpdatedAt = publishedAt
            modelContext.saveIfNeeded()
        }
    }

    /// Returns false when even the retry record cannot be persisted. Existing
    /// callers retain their local source and do not mark the portable write as
    /// committed in that case.
    @discardableResult
    private func enqueuePortableWrite(_ operation: StoreSplitPortableWriteOutbox.Operation) async -> Bool {
        do {
            try await StoreSplitPortableWriteOutbox.shared.enqueue(operation)
            return true
        } catch {
            CrashBreadcrumbs.shared.record("store_split_portable_write_retry_enqueue_failed")
            return await MainActor.run {
                PortableWriteFailureMonitor.shared.reportFailure(operation: operation, error: error)
            }
        }
    }

    private func episodeStateWriter() async -> StoreSplitEpisodeStateSyncWriter? {
        guard let userStateContainer = await preparedUserStateContainer() else {
            return nil
        }

        let storeID = ObjectIdentifier(userStateContainer)
        if let cachedEpisodeStateWriter,
           cachedEpisodeStateWriterStoreID == storeID {
            return cachedEpisodeStateWriter
        }

        let writer = StoreSplitEpisodeStateSyncWriter(
            modelContainer: userStateContainer
        )
        cachedEpisodeStateWriter = writer
        cachedEpisodeStateWriterStoreID = storeID
        return writer
    }

    func clearSystemSuppression(_ episodeURL: URL?) async {
        guard let episodeURL else { return }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return }

        for episode in episodes {
            ensureMetadata(for: episode)
            episode.metaData?.systemSuppressionReason = nil
        }

        modelContext.saveIfNeeded()
    }
    
    func moveToHistory(episodeURL: URL) async {
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return }
        let previousMemberships = episodes.map(EpisodeSmartPlaylistMembershipState.init)
        let podcastFeeds = Set(episodes.compactMap { $0.podcast?.feed })
        await logAutoDownload("trigger/move-to-history episode=\(episodeURL.redactedPodcastURLString) matchedEpisodes=\(episodes.count) affectedFeeds=\(podcastFeeds.count)")
        await removeFromPlaylist(episodeURL)

        for episode in episodes {
            ensureMetadata(for: episode)
            if episode.metaData?.lastPlayed == nil {
                episode.metaData?.lastPlayed = Date()
            }

            episode.metaData?.isArchived = false
            episode.metaData?.isHistory = true
            episode.metaData?.isInbox = false
            episode.metaData?.status = .history
            episode.metaData?.systemSuppressionReason = nil
        }
        
        modelContext.saveIfNeeded()
        await notifySmartPlaylistMembershipChangeIfNeeded(from: previousMemberships, for: episodes)
        for episode in episodes {
            await publishSplitEpisodeState(episode)
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            WatchSyncCoordinator.refreshSoon(force: true)
        }

        for podcastFeed in podcastFeeds {
            await logAutoDownload("trigger/move-to-history applying-policy feed=\(podcastFeed.redactedPodcastURLString)")
            await applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
        }
    }

    func applyAutomaticDownloadPolicy(for podcastFeed: URL, force: Bool = false) async {
        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        let playedProgressThreshold = 0.99
        let throttle = AutoDownloadPolicyThrottle.shared

        switch await throttle.begin(feed: podcastFeed, force: force) {
        case .run:
            break
        case .skip(let reason):
            await logAutoDownload("policy/skip feed=\(podcastFeed.redactedPodcastURLString) reason=\(reason)")
            return
        }
        defer {
            Task {
                await throttle.finish(feed: podcastFeed)
            }
        }

        await logAutoDownload("policy/start feed=\(podcastFeed.redactedPodcastURLString) force=\(force)")

        guard let policy = await settingsActor.autoDownloadPolicy(for: podcastFeed) else {
            await logAutoDownload("policy/skip feed=\(podcastFeed.redactedPodcastURLString) reason=no-policy")
            return
        }

        let keepCount = policy.keepCount
        let selection = policy.selection
        let queuePosition = policy.queuePosition
        let playlistID = policy.playlistID
        let networkMode = policy.networkMode
        let includesBackCatalogEpisodes = policy.includesArchivedEpisodes
        let episodeFilter = policy.episodeFilter
        await logAutoDownload(
            "policy/config feed=\(podcastFeed.redactedPodcastURLString) keep=\(keepCount) selection=\(selection.rawValue) queuePosition=\(queuePosition) playlistID=\(playlistID?.uuidString ?? "nil") network=\(networkMode.rawValue) includeBackCatalog=\(includesBackCatalogEpisodes)"
        )

        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { episode in
                episode.podcast?.feed == podcastFeed
            }
        )

        let podcastEpisodes: [Episode]
        do {
            podcastEpisodes = try modelContext.fetch(descriptor)
        } catch {
            await logAutoDownload("policy/error feed=\(podcastFeed.redactedPodcastURLString) step=fetch-episodes error=\(error.localizedDescription)")
            return
        }

        guard podcastEpisodes.isEmpty == false else {
            await logAutoDownload("policy/skip feed=\(podcastFeed.redactedPodcastURLString) reason=no-episodes")
            return
        }

        var skippedHistory = 0
        var skippedArchived = 0
        var skippedPlayed = 0
        var skippedManualPlaylistRemoval = 0
        var skippedMissingSideload = 0
        var skippedBackCatalogToggle = 0
        var sampledDecisions: [String] = []
        let maxSampledDecisions = 25

        let eligibleEpisodes = podcastEpisodes.filter { episode in
            let isHistory = episode.metaData?.isHistory == true
            let isUserArchived = episode.metaData?.isArchived == true
            let hasCompletionDate = episode.metaData?.completionDate != nil
            let isPlayed = hasCompletionDate || episode.maxPlayProgress >= playedProgressThreshold
            let suppressionReason = episode.metaData?.systemSuppressionReason

            if isHistory {
                skippedHistory += 1
                if sampledDecisions.count < maxSampledDecisions {
                    sampledDecisions.append("\(episodeLogID(episode)) => skipped:history")
                }
                return false
            }

            if isUserArchived {
                skippedArchived += 1
                if sampledDecisions.count < maxSampledDecisions {
                    sampledDecisions.append("\(episodeLogID(episode)) => skipped:userArchived")
                }
                return false
            }

            // Auto-download selection is explicitly based on unplayed episodes.
            if isPlayed {
                skippedPlayed += 1
                if sampledDecisions.count < maxSampledDecisions {
                    sampledDecisions.append("\(episodeLogID(episode)) => skipped:played")
                }
                return false
            }

            if suppressionReason == .missingSideload {
                skippedMissingSideload += 1
                if sampledDecisions.count < maxSampledDecisions {
                    sampledDecisions.append("\(episodeLogID(episode)) => skipped:missingSideload")
                }
                return false
            }

            if suppressionReason == .manualPlaylistRemoval {
                skippedManualPlaylistRemoval += 1
                if sampledDecisions.count < maxSampledDecisions {
                    sampledDecisions.append("\(episodeLogID(episode)) => skipped:manualPlaylistRemoval")
                }
                return false
            }

            if suppressionReason == .backCatalogImport && includesBackCatalogEpisodes == false {
                skippedBackCatalogToggle += 1
                if sampledDecisions.count < maxSampledDecisions {
                    sampledDecisions.append("\(episodeLogID(episode)) => skipped:backCatalogToggleOff")
                }
                return false
            }

            if sampledDecisions.count < maxSampledDecisions {
                sampledDecisions.append("\(episodeLogID(episode)) => eligible")
            }
            return true
        }

        await logAutoDownload(
            "policy/eligibility feed=\(podcastFeed.redactedPodcastURLString) total=\(podcastEpisodes.count) eligible=\(eligibleEpisodes.count) skippedHistory=\(skippedHistory) skippedArchived=\(skippedArchived) skippedPlayed=\(skippedPlayed) skippedManualPlaylistRemoval=\(skippedManualPlaylistRemoval) skippedMissingSideload=\(skippedMissingSideload) skippedBackCatalogToggle=\(skippedBackCatalogToggle) sampleCount=\(sampledDecisions.count)"
        )
        if sampledDecisions.isEmpty == false {
            await logAutoDownload("policy/eligibility-sample feed=\(podcastFeed.redactedPodcastURLString) \(sampledDecisions.joined(separator: " | "))")
        }

        guard eligibleEpisodes.isEmpty == false else {
            await logAutoDownload("policy/stop feed=\(podcastFeed.redactedPodcastURLString) reason=no-eligible-episodes")
            return
        }

        let sortedEpisodes = eligibleEpisodes.sorted { lhs, rhs in
            let lhsDate: Date
            let rhsDate: Date

            switch selection {
            case .newestUnplayed:
                lhsDate = lhs.publishDate ?? .distantPast
                rhsDate = rhs.publishDate ?? .distantPast
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }
            case .oldestUnplayed:
                lhsDate = lhs.publishDate ?? .distantFuture
                rhsDate = rhs.publishDate ?? .distantFuture
                if lhsDate != rhsDate {
                    return lhsDate < rhsDate
                }
            }

            let lhsKey = lhs.url?.absoluteString ?? lhs.title
            let rhsKey = rhs.url?.absoluteString ?? rhs.title
            return lhsKey.localizedStandardCompare(rhsKey) == .orderedAscending
        }

        // The established queue and retention policy uses this stable set. New
        // metadata rules only gate downloads, so they never alter queue membership.
        let policyTargetEpisodes = Array(sortedEpisodes.prefix(keepCount))
        let targetEpisodes = policyTargetEpisodes.filter { episode in
            let result = episodeFilter.eligibility(
                title: episode.title,
                duration: episode.duration,
                publishDate: episode.publishDate,
                type: episode.type
            )
            return result.isEligible
        }
        let overflowEpisodes = Array(sortedEpisodes.dropFirst(keepCount))
        let targetEpisodeURLs = Set(policyTargetEpisodes.compactMap(\.url))
        let downloadTargetURLs = Set(targetEpisodes.compactMap(\.url))
        let playlistActor = playlistActor(for: playlistID)
        let canScheduleDownloads = await canScheduleAutoDownloads(for: networkMode)
        await logAutoDownload(
            "policy/target feed=\(podcastFeed.redactedPodcastURLString) targetCount=\(targetEpisodes.count) queuePosition=\(queuePosition) playlistActorAvailable=\(playlistActor != nil) canScheduleDownloads=\(canScheduleDownloads)"
        )
        if targetEpisodes.isEmpty == false {
            let targetIDs = targetEpisodes.map(episodeLogID).joined(separator: ", ")
            await logAutoDownload("policy/target-episodes feed=\(podcastFeed.redactedPodcastURLString) \(targetIDs)")
        }

        for episode in policyTargetEpisodes {
            guard let episodeURL = episode.url else { continue }
            let isDownloaded = episode.metaData?.calculatedIsAvailableLocally == true

            if queuePosition != .none {
                let isUserArchived = episode.metaData?.isArchived == true
                let hasCompletionDate = episode.metaData?.completionDate != nil
                let isPlayed = hasCompletionDate || episode.maxPlayProgress >= playedProgressThreshold
                var isQueued = false
                if let playlistActor {
                    do {
                        isQueued = try await playlistActor.containsEpisodeURL(episodeURL)
                    } catch {
                        await logAutoDownload("policy/error feed=\(podcastFeed.redactedPodcastURLString) step=contains-in-playlist episode=\(episodeURL.redactedPodcastURLString) error=\(error.localizedDescription)")
                    }
                } else {
                    await logAutoDownload("policy/queue-skip feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) reason=no-playlist-actor")
                }
                if isQueued == false && isUserArchived == false && isPlayed == false {
                    if let playlistActor {
                        do {
                            try await playlistActor.add(
                                episodeURL: episodeURL,
                                to: queuePosition,
                                startDownload: false,
                                origin: .automatic
                            )
                            await logAutoDownload("policy/queue-add feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) result=success")
                        } catch {
                            await logAutoDownload("policy/queue-add feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) result=failure error=\(error.localizedDescription)")
                        }
                    } else {
                        await logAutoDownload("policy/queue-add feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) result=skipped-no-playlist-actor")
                    }
                } else {
                    await logAutoDownload(
                        "policy/queue-skip feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) reason=\(isQueued ? "already-queued" : (isUserArchived ? "user-archived" : "played"))"
                    )
                }
            } else {
                await logAutoDownload("policy/queue-skip feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) reason=queue-position-none")
            }

            if downloadTargetURLs.contains(episodeURL) == false {
                await logAutoDownload("policy/download feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) action=skip-filter")
            } else if canScheduleDownloads && isDownloaded == false {
                await logAutoDownload("policy/download feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) action=start")
                _ = await download(episodeURL: episodeURL, networkMode: networkMode)
            } else if canScheduleDownloads == false && isDownloaded == false {
                await logAutoDownload("policy/download feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) action=defer-network-gate")
            }
        }

        var removedFromPlaylist = 0
        if overflowEpisodes.isEmpty == false {
            if queuePosition == .none {
                await logAutoDownload("policy/prune-skip feed=\(podcastFeed.redactedPodcastURLString) reason=queue-position-none overflowCount=\(overflowEpisodes.count)")
            } else if let playlistActor {
                let queuedEpisodeURLs: Set<URL>
                do {
                    queuedEpisodeURLs = Set(try await playlistActor.orderedEpisodeURLs())
                } catch {
                    await logAutoDownload("policy/error feed=\(podcastFeed.redactedPodcastURLString) step=fetch-playlist-urls error=\(error.localizedDescription)")
                    queuedEpisodeURLs = []
                }

                for episode in overflowEpisodes {
                    guard let episodeURL = episode.url else { continue }
                    guard queuedEpisodeURLs.contains(episodeURL) else { continue }

                    do {
                        try await playlistActor.remove(
                            episodeURL: episodeURL,
                            origin: .policyMaintenance
                        )
                        removedFromPlaylist += 1
                        await logAutoDownload("policy/prune-remove feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString)")
                    } catch {
                        await logAutoDownload("policy/prune-remove feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) result=failure error=\(error.localizedDescription)")
                    }
                }
            } else {
                await logAutoDownload("policy/prune-skip feed=\(podcastFeed.redactedPodcastURLString) reason=no-playlist-actor overflowCount=\(overflowEpisodes.count)")
            }
        }
        await logAutoDownload("policy/prune-summary feed=\(podcastFeed.redactedPodcastURLString) overflowCount=\(overflowEpisodes.count) removedFromPlaylist=\(removedFromPlaylist)")

        let hasTargetCoverage = targetEpisodes.allSatisfy { episode in
            episode.metaData?.calculatedIsAvailableLocally == true
        }

        if hasTargetCoverage == false {
            await logAutoDownload("policy/cleanup-skip feed=\(podcastFeed.redactedPodcastURLString) reason=targets-not-downloaded")
            return
        }

        var deletedDownloads = 0
        for episode in podcastEpisodes {
            guard let episodeURL = episode.url else { continue }
            guard targetEpisodeURLs.contains(episodeURL) == false else { continue }
            guard episode.metaData?.calculatedIsAvailableLocally == true else { continue }
            guard (episode.playlist?.isEmpty ?? true) else { continue }

            let deletionOutcome = await deleteFile(episodeURL: episodeURL)
            switch deletionOutcome {
            case .removed, .alreadyMissing:
                deletedDownloads += 1
                await logAutoDownload("policy/cleanup-delete feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString)")
            case .protected, .activePlayback, .failed:
                await logAutoDownload("policy/cleanup-delete-skipped feed=\(podcastFeed.redactedPodcastURLString) episode=\(episodeURL.redactedPodcastURLString) result=\(deletionOutcome)")
            }
        }
        await logAutoDownload("policy/done feed=\(podcastFeed.redactedPodcastURLString) deletedDownloads=\(deletedDownloads)")
    }

    func migrateLegacyBackCatalogSuppressionIfNeeded() async {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.legacyBackCatalogSuppressionMigrationKey) == false else {
            return
        }

        let descriptor = FetchDescriptor<Episode>()
        guard let episodes = try? modelContext.fetch(descriptor),
              episodes.isEmpty == false else {
            defaults.set(true, forKey: Self.legacyBackCatalogSuppressionMigrationKey)
            return
        }

        var didChange = false

        for episode in episodes {
            guard let metadata = episode.metaData,
                  metadata.isArchived == true else {
                continue
            }
            guard metadata.isHistory != true else { continue }
            guard metadata.completionDate == nil else { continue }
            guard metadata.lastPlayed == nil else { continue }
            guard episode.maxPlayProgress <= 0.01 else { continue }
            guard let publishDate = episode.publishDate,
                  let subscriptionDate = episode.podcast?.metaData?.subscriptionDate else {
                continue
            }
            guard publishDate < subscriptionDate else { continue }
            guard let archivedAt = metadata.archivedAt else { continue }

            let interval = abs(archivedAt.timeIntervalSince(subscriptionDate))
            guard interval <= Self.legacyBackCatalogSuppressionArchiveWindow else { continue }

            metadata.isArchived = false
            metadata.isInbox = false
            metadata.status = nil
            metadata.archivedAt = nil
            metadata.systemSuppressionReason = .backCatalogImport
            didChange = true
        }

        if didChange {
            modelContext.saveIfNeeded()
            await MainActor.run {
                NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            }
        }

        defaults.set(true, forKey: Self.legacyBackCatalogSuppressionMigrationKey)
    }

    private func canScheduleAutoDownloads(for networkMode: AutoDownloadNetworkMode) async -> Bool {
        await AutoDownloadNetworkGate.canScheduleDownloads(for: networkMode)
    }
    
    
    func download(
        episodeURL: URL,
        networkMode: AutoDownloadNetworkMode = .wifiAndCellular
    ) async -> DownloadSchedulingOutcome {
        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            return .failed(reason: "episode-not-found")
        }
        guard episode.source != .sideLoaded else { return .failed(reason: "sideloaded") }

        guard let localFile = episode.localFile, let url = episode.url else {
            return .failed(reason: "missing-download-destination")
        }

        let accessProfile = episode.podcast?.metaData.flatMap { metadata -> PodcastAccessProfile? in
            guard let feedURL = episode.podcast?.feed,
                  let profileID = metadata.accessProfileID,
                  let rawKind = metadata.accessKindRawValue,
                  let kind = PodcastAccessKind(rawValue: rawKind) else {
                return nil
            }
            return PodcastAccessProfile(
                id: profileID,
                kind: kind,
                resourceURL: feedURL,
                providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
            )
        }

        let outcome = await DownloadManager.shared.scheduleAutomaticDownload(
            from: url,
            saveTo: localFile,
            profile: accessProfile,
            networkTrackingProtectionEnabled: PodcastNetworkPrivacyPolicy.isEnabled(forPodcast: episode.podcast),
            allowsCellularAccess: networkMode == .wifiAndCellular
        )
        switch outcome {
        case .alreadyAvailable, .alreadyScheduled, .scheduled:
            // Audio task registration is the launch-critical handoff. Transcript
            // enrichment is secondary and must not delay feed completion.
            let episodeID = episode.persistentModelID
            Task(priority: .utility) { [self] in
                try? await downloadTranscript(episodeID)
            }
        case .deferred, .failed:
            break
        }
        return outcome
    }
    
    func processAfterCreation(
        episodeURL: URL,
        sendNotification: Bool = true
    ) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            return }
        
        
     /*   if episode.publishDate ?? Date() < episode.podcast?.metaData?.subscriptionDate ?? Date() {
            episode.metaData?.status = .archived
            episode.metaData?.isArchived = true
            modelContext.saveIfNeeded()
            return
        }
     */
        
        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        let routing = await settingsActor.automaticEpisodeRouting(for: episode.podcast?.feed)
        let playnext = routing.position
        print("Processing episode: \(episode.title) - playnext Status is \(playnext)")

        if routing.ignoresNewEpisodes {
            // Neither Inbox, playlist, notification nor prefetch.
            episode.metaData?.setInboxMembership(false)
            modelContext.saveIfNeeded()
            await InboxChangeBroadcaster.notifyInboxDidChange()
            return
        }

        if playnext != .none {
            let targets: [(playlistID: UUID?, position: Playlist.Position)]
            if routing.hasConfiguredRoutes {
                // A configured multi-route document is authoritative. An
                // unresolved route is not silently redirected to Up Next.
                targets = routing.routes.map { ($0.playlistID, $0.position) }
            } else {
                // Preserve legacy single-route fallback behavior exactly.
                targets = [(routing.playlistID, playnext)]
            }

            for target in targets {
                var playlistActor = target.playlistID.flatMap { playlistID in
                    try? PlaylistModelActor(modelContainer: modelContainer, playlistID: playlistID)
                }
                if playlistActor == nil, routing.hasConfiguredRoutes == false {
                    playlistActor = try? PlaylistModelActor(
                        modelContainer: modelContainer,
                        playlistTitle: Playlist.defaultQueueTitle
                    )
                }

                var insertionError: Error?
                if let playlistActor {
                    // Playlist insertion is idempotent, so retrying a transient
                    // store failure cannot create a second entry.
                    for attempt in 0..<3 {
                        do {
                            try await playlistActor.add(
                                episodeURL: episodeURL,
                                to: target.position,
                                startDownload: false,
                                origin: .automatic
                            )
                            insertionError = nil
                            break
                        } catch {
                            insertionError = error
                            if attempt < 2 {
                                try? await Task.sleep(for: .milliseconds(150 * (attempt + 1)))
                            }
                        }
                    }
                }
                if let error = insertionError {
                    CrashBreadcrumbs.shared.record(
                        "episode_automatic_playlist_insert_failed",
                        details: "code=\((error as NSError).code)"
                    )
                }
            }
        }

        if sendNotification {
            await NotificationManager().sendNotification(title: episode.displayPodcastTitle ?? String(localized: "New Episode"), body: episode.title)
        }
        Self.scheduleRemoteChapterFetch(episodeURL: episodeURL, modelContainer: modelContainer)
        await fillMissingDurationFromServer(episodeURL: episodeURL)
    }

    /// For feeds that publish no duration (or "00:00:00"): reads it from the
    /// remote MP3 header without downloading the episode.
    func fillMissingDurationFromServer(episodeURL: URL) async {
        guard episodeURL.pathExtension.lowercased() == "mp3",
              let episode = await fetchEpisode(byURL: episodeURL),
              (episode.duration ?? 0) <= 0,
              let duration = await RemoteMP3PlaybackDurationReader.duration(from: episodeURL),
              duration.isFinite, duration > 0,
              let current = await fetchEpisode(byURL: episodeURL),
              (current.duration ?? 0) <= 0 else {
            return
        }

        current.duration = duration
        modelContext.saveIfNeeded()
        await InboxChangeBroadcaster.notifyInboxDidChange()
    }
    
    func getRemoteChapters(episodeURL: URL) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            ChapterLifecycleTrace.record(stage: "episode_missing", episodeURL: episodeURL)
            return }
        guard let url = episode.url else { return }
        ChapterLifecycleTrace.record(stage: "prefetch_started", episode: episode)

        // Remote episodes do not pass through markEpisodeAvailable(), so run the
        // regular chapter creation flow here before attempting remote embedded
        // extraction. This keeps shownotes/external JSON chapters available for
        // streamed episodes published without embedded chapter metadata.
        _ = await createChapters(url)

        // Re-read after the local pass. A completed download may have supplied
        // embedded chapters, in which case a remote request is unnecessary and
        // would be especially wasteful for a private feed.
        let hasEmbeddedChapters = (await fetchEpisode(byURL: url)?.chapters ?? [])
            .contains { $0.type == .mp3 || $0.type == .mp4 }
        if hasEmbeddedChapters == false {
            var attempt = 0
            repeat {
                _ = await extractRemoteEmbeddedChapters(url)
                attempt += 1
                guard attempt < 2,
                      await RemoteChapterDiagnostics.shared.latest(for: url)?.isTransient == true else {
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            } while Task.isCancelled == false
        }
        await applyAutoSkipWords(episodeURL: episodeURL)
        ChapterLifecycleTrace.record(
            stage: "prefetch_finished",
            episodeURL: episodeURL,
            chapterCount: await fetchEpisode(byURL: url)?.chapters?.count ?? 0
        )
    }
    
    func createBookmark(for episodeURL: URL, at playPosition: Double) async throws {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { throw BookmarkSaveError.episodeUnavailable }

        let bookmarkTitle = episode.transcriptLines?.sorted(by: { $0.startTime < $1.startTime }).last(where: { $0.startTime < playPosition })?.text ?? episode.title
        let bookmark = Bookmark(start: playPosition, title: bookmarkTitle, type: .bookmark)
        episode.bookmarks?.append(bookmark)
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            modelContext.rollback()
            throw BookmarkSaveError.localSaveFailed
        }
        guard let bookmarkID = bookmark.uuid?.uuidString else { throw BookmarkSaveError.localSaveFailed }
        let snapshot = StoreSplitBookmarkSnapshot(
            id: bookmarkID,
            identity: episode.stableEpisodeIdentity,
            time: playPosition,
            title: bookmarkTitle,
            createdAt: bookmark.creationtime ?? .now
        )
        let publishedAt = Date()
        if StoreDevelopmentConfiguration.splitStoresEnabled {
            let mayPublish = await MainActor.run {
                ModelContainerManager.shared.mayStartCloudKitBackedStoreWrite
            }
            if mayPublish, let userStateContainer = await preparedUserStateContainer() {
                do {
                    try await StoreSplitBookmarkSyncWriter(modelContainer: userStateContainer)
                        .upsert(snapshot, at: publishedAt)
                } catch {
                    guard await enqueuePortableWrite(.bookmarkUpsert(snapshot, publishedAt)) else {
                        throw BookmarkSaveError.portableRetryUnavailable
                    }
                }
            } else {
                guard await enqueuePortableWrite(.bookmarkUpsert(snapshot, publishedAt)) else {
                    throw BookmarkSaveError.portableRetryUnavailable
                }
            }
        }
    }
    
    @discardableResult
    func deleteFile(episodeURL: URL?) async -> EpisodeFileDeletionOutcome {
        guard let episodeURL else { return .alreadyMissing }
        let episodes = await fetchEpisodes(byURL: episodeURL)
        guard episodes.isEmpty == false else { return .alreadyMissing }
        guard episodes.allSatisfy({ $0.source != .sideLoaded }) else { return .protected }

        // Do not remove the media item currently owned by the player.  The
        // download UI can retry once playback has moved elsewhere, without
        // stopping playback or silently switching to streaming.
        let isActivePlayback = await MainActor.run {
            Player.shared.currentEpisodeURL == episodeURL
        }
        guard isActivePlayback == false else { return .activePlayback }

        guard let file = episodes.first?.localFile else { return .alreadyMissing }
        let standardizedFile = file.standardizedFileURL
        guard let cacheDirectory = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first?.standardizedFileURL,
        standardizedFile.path.hasPrefix(cacheDirectory.path + "/") else {
            return .protected
        }
        guard isManagedDownloadPath(standardizedFile) else {
            return .protected
        }

        let fileManager = FileManager.default
        let fileWasPresent = fileManager.fileExists(atPath: standardizedFile.path)
        if fileWasPresent {
            do {
                try fileManager.removeItem(at: standardizedFile)
            } catch {
                AppDiagnostics.log("Episode file removal failed: \(error.localizedDescription)")
                return .failed
            }
        }

        var metadataChanged = false
        for episode in episodes {
            ensureMetadata(for: episode)
            if episode.metaData?.isAvailableLocally == true {
                episode.metaData?.isAvailableLocally = false
                metadataChanged = true
                episode.refresh.toggle()
            }
        }

        if metadataChanged {
            do {
                try modelContext.commitChangesIfNeeded()
            } catch {
                modelContext.rollback()
                AppDiagnostics.log("Episode file availability save failed: \(error.localizedDescription)")
                return .failed
            }
        }

        WatchSyncCoordinator.refreshSoon(force: true)
        await MainActor.run {
            NotificationCenter.default.post(name: .spotlightLibraryDidChange, object: episodeURL)
        }
        return fileWasPresent ? .removed : .alreadyMissing
    }

    private func isManagedDownloadPath(_ url: URL) -> Bool {
        let characters = Array(url.lastPathComponent)
        guard characters.count > 65, characters[64] == "_" else { return false }
        let hexadecimal = Set("0123456789abcdef")
        return characters.prefix(64).allSatisfy { hexadecimal.contains($0) }
    }

    func markEpisodeAvailable(fileURL: URL) async {
        print("mark Available for \(fileURL.redactedPodcastURLString)")
        guard let episode = await fetchEpisode(byURL: fileURL) else {
            print("episode not found")
            return }

        print ("markEpisodeAvailable for \(episode.title)")
        guard let url = episode.url else {
            return
        }
        if let artworkURL = episode.imageURL ?? episode.podcast?.imageURL {
            Task(priority: .utility) {
                _ = await ImageLoaderAndCache.loadUIImage(from: artworkURL)
            }
        }
        ensureMetadata(for: episode)
        let wasAvailableLocally = episode.metaData?.isAvailableLocally == true
            && episode.metaData?.calculatedIsAvailableLocally == true

        if wasAvailableLocally == false {
            episode.metaData?.isAvailableLocally = true
            episode.refresh.toggle()
            modelContext.saveIfNeeded()
            WatchSyncCoordinator.refreshSoon(force: true)
        }

        await updateDuration(fileURL: url)
        ChapterLifecycleTrace.record(stage: "download_file_finalized", episode: episode)
        await createChapters(url)

        if wasAvailableLocally {
            return
        }

        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        let transcriptionsEnabled = await settingsActor.getTranscriptionsEnabled()
        let automaticOnDeviceTranscriptionsEnabled = await settingsActor
            .getAutomaticOnDeviceTranscriptionsEnabled()
        let automaticOnDeviceTranscriptionsRequireCharging = await settingsActor
            .getAutomaticOnDeviceTranscriptionsRequiresCharging()
        let isConnectedToPower = automaticOnDeviceTranscriptionsRequireCharging
            ? await isDeviceConnectedToPower()
            : true
        let allowAutomaticOnDeviceFallback = automaticOnDeviceTranscriptionsEnabled
            && isConnectedToPower
        if transcriptionsEnabled {
            try? await transcribe(
                url,
                allowOnDeviceFallback: allowAutomaticOnDeviceFallback,
                origin: .automatic
            )
        }
        modelContext.saveIfNeeded()
        WatchSyncCoordinator.refreshSoon(force: true)
    }
    
    // NEW: Delegate to TranscriptionManager
    func transcribe(
        _ fileURL: URL,
        allowOnDeviceFallback: Bool = true,
        origin: TranscriptionStartOrigin = .manual
    ) async throws {
        print("transcribe")
        guard let snapshot = await transcriptionSnapshot(for: fileURL, origin: origin) else { return }
        let episodeURL = snapshot.url
        let episodeID = snapshot.id
        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        if origin == .automatic, await settingsActor.getTranscriptionsEnabled() == false { return }

        if snapshot.hasLoadedTranscript {
            await finalizeTranscriptChapters(for: episodeURL)
            return
        }
        
        if snapshot.hasExternalTranscript {
            do {
                try await downloadTranscript(episodeID, manuallyRequested: origin == .manual)
                return
            } catch let error as TranscriptError {
                switch error {
                case .transcriptionExists:
                    return
                case .noTranscriptFileFound, .decodingFailed:
                    print(error)
                case .episodeNotFound:
                    throw error
                }
            } catch {
                print(error)
            }
        }

        guard allowOnDeviceFallback else {
            return
        }

        // A podcast that publishes transcripts for its other episodes publishes
        // one for this episode too, usually within a day of release. Running the
        // analyzer automatically would spend minutes of CPU and battery on a
        // transcript the next feed refresh imports for free. A transcription the
        // user asked for still goes ahead.
        if origin == .automatic, snapshot.publishesTranscripts {
            return
        }

        let transcriptionManager = await MainActor.run { TranscriptionManager.shared }
        _ = await transcriptionManager.enqueueTranscription(
            episodeURL: episodeURL,
            origin: origin
        )
    }

    /// Full transcription supersedes partial live coverage. Keep this separate
    /// from the transcription write so failed runs leave live coverage intact.
    func clearLiveTranscriptDataAfterFullTranscript(for episodeURL: URL) async {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              episode.transcriptLines?.isEmpty == false,
              episode.liveTranscriptData != nil else { return }
        episode.liveTranscriptData = nil
        try? modelContext.save()
        episode.refresh.toggle()
    }

    private func transcriptionSnapshot(
        for fileURL: URL,
        origin: TranscriptionStartOrigin
    ) async -> EpisodeTranscriptionSnapshot? {
        guard let episode = await fetchEpisode(byURL: fileURL),
              let episodeURL = episode.url else { return nil }
        return EpisodeTranscriptionSnapshot(
            url: episodeURL,
            id: episode.persistentModelID,
            hasLoadedTranscript: episode.hasLoadedTranscript,
            hasExternalTranscript: episode.externalFiles.contains {
                $0.category == .transcript
            },
            publishesTranscripts: origin == .automatic
                && podcastPublishesTranscripts(for: episode)
        )
    }

    /// Whether the episode's podcast ships transcript files with its feed.
    func podcastPublishesTranscripts(for episode: Episode) -> Bool {
        guard let podcastID = episode.podcast?.persistentModelID else { return false }
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { candidate in
                candidate.podcast?.persistentModelID == podcastID
            }
        )
        guard let episodes = try? modelContext.fetch(descriptor) else { return false }
        return episodes.contains { candidate in
            candidate.externalFiles.contains { $0.category == .transcript }
        }
    }

    private func isDeviceConnectedToPower() async -> Bool {
#if canImport(UIKit)
        await MainActor.run {
            let device = UIDevice.current
            let wasBatteryMonitoringEnabled = device.isBatteryMonitoringEnabled
            if wasBatteryMonitoringEnabled == false {
                device.isBatteryMonitoringEnabled = true
            }

            let isConnectedToPower: Bool
            switch device.batteryState {
            case .charging, .full:
                isConnectedToPower = true
            case .unknown, .unplugged:
                isConnectedToPower = false
            @unknown default:
                isConnectedToPower = false
            }

            if wasBatteryMonitoringEnabled == false {
                device.isBatteryMonitoringEnabled = false
            }

            return isConnectedToPower
        }
#else
        true
#endif
    }

    
    func decodeTranscription(_ transcription: String) -> [TranscriptLineAndTime] {
        print("decodeTranscription")
        let snapshots = decodeTranscriptSnapshots(transcription)
        print("created \(snapshots.count) lines")
        return snapshots.map {
            TranscriptLineAndTime(
                speaker: $0.speaker,
                text: $0.text,
                startTime: $0.startTime,
                endTime: $0.endTime,
                timedSpans: $0.timedSpans
            )
        }
    }

    private func decodeTranscriptSnapshots(_ transcription: String) -> [TranscriptLineSnapshot] {
        let decoder = TranscriptDecoder(transcription)
        return decoder.transcriptLines.map {
            TranscriptLineSnapshot(
                speaker: $0.speaker,
                text: $0.text,
                startTime: $0.startTime,
                endTime: $0.endTime,
                timedSpans: $0.timedSpans
            )
        }.sorted {
            if $0.startTime != $1.startTime {
                return $0.startTime < $1.startTime
            }
            let leftEnd = $0.endTime ?? .greatestFiniteMagnitude
            let rightEnd = $1.endTime ?? .greatestFiniteMagnitude
            return leftEnd < rightEnd
        }
    }
    
    func deleteMarker(markerID: UUID) async throws {
        guard let marker = await fetchMarker(byID: markerID) else { throw BookmarkSaveError.deleteFailed }
        if let episode = marker.bookmarkEpisode {
            let snapshot = StoreSplitBookmarkSnapshot(
                id: markerID.uuidString, identity: episode.stableEpisodeIdentity,
                time: marker.start ?? 0, title: marker.title,
                createdAt: marker.creationtime ?? .now
            )
            let publishedAt = Date()
            if StoreDevelopmentConfiguration.splitStoresEnabled {
                // Persist the intent before the local deletion. The worker
                // confirms the durable local bookmark is absent before it
                // publishes the UserState tombstone.
                guard await enqueuePortableWrite(.bookmarkDeletionAfterLocalCommit(snapshot, publishedAt)) else {
                    throw BookmarkSaveError.deleteFailed
                }
            }
        } else if StoreDevelopmentConfiguration.splitStoresEnabled {
            throw BookmarkSaveError.deleteFailed
        }
        marker.episode = nil
        marker.bookmarkEpisode = nil
        modelContext.delete(marker)
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            modelContext.rollback()
            throw BookmarkSaveError.deleteFailed
        }
    }

    @discardableResult
    func createChapters(_ fileURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: fileURL) else { return false }
        ChapterLifecycleTrace.record(stage: "chapter_pass_started", episode: episode)
        var didChange = false
        
        if episode.chapters == nil {
            episode.chapters = []
        }
        let removedDuplicateChapters = removeDuplicateChapters(on: episode)
        didChange = didChange || removedDuplicateChapters

        let refreshedLocalChapters = await refreshLocalFileChapters(for: episode)
        didChange = didChange || refreshedLocalChapters

        if let chapters = episode.chapters, chapters.isEmpty,
           let chapterFile = episode.externalFiles.first(where: { $0.category == .chapter }),
           let url = URL(string: chapterFile.url) {
            let isJSON = (url.pathExtension.lowercased() == "json")
                || (chapterFile.fileType?.lowercased().contains("json") == true)
            if isJSON,
               let jsonString = await downloadAndParseStringFile(
                   url: url,
                   profile: accessProfile(for: episode)
               ),
               let jsonData = jsonString.data(using: .utf8),
               let chapters = await parseJSONChapters(
                   jsonData: jsonData,
                   profile: accessProfile(for: episode)
               ) {
                replaceChapters(on: episode, replacingTypes: [.extracted], with: chapters)
                modelContext.saveIfNeeded()
                didChange = true
            }
        }

        if shouldExtractShownotesChapters(for: episode), let url = episode.url {
            let extractedShownotesChapters = await extractShownotesChapters(fileURL: url)
            didChange = didChange || extractedShownotesChapters
        }
        if let url = episode.url {
            let finalizedTranscriptChapters = await finalizeTranscriptChapters(for: url)
            didChange = didChange || finalizedTranscriptChapters
        }
        if removedDuplicateChapters {
            modelContext.saveIfNeeded()
        }
        await publishChapterExtractionResult(
            for: episode,
            didChange: didChange,
            stage: "chapter_pass_finished"
        )
        return didChange
    }

    private func publishChapterExtractionResult(
        for episode: Episode,
        didChange: Bool,
        stage: String
    ) async {
        let episodeURL = episode.url
        let chapterCount = episode.chapters?.count ?? 0
        ChapterLifecycleTrace.record(
            stage: stage,
            episode: episode,
            chapterCount: chapterCount
        )
        guard let episodeURL else { return }

        await MainActor.run {
            let userInfo: [String: Any] = [
                EpisodeChapterExtractionNotificationKey.episodeURL: episodeURL,
                EpisodeChapterExtractionNotificationKey.didChange: didChange,
                EpisodeChapterExtractionNotificationKey.chapterCount: chapterCount
            ]
            NotificationCenter.default.post(
                name: .episodeChapterExtractionFinished,
                object: nil,
                userInfo: userInfo
            )
            // This is deliberately posted after the chapter transaction. The
            // player and episode detail use it to refresh cross-context model
            // relationships without relying on an actor-local @Transient flag.
            NotificationCenter.default.post(
                name: .episodeReferencesDidChange,
                object: nil,
                userInfo: [EpisodeReferenceNotificationKey.episodeURL: episodeURL]
            )
        }
        ChapterLifecycleTrace.record(
            stage: "chapter_notification_delivered",
            episode: episode,
            chapterCount: chapterCount
        )
    }

    func maintainChapterImageStorage() async -> ChapterImageMaintenanceResult {
        let upNextEpisodeURLs = await currentUpNextEpisodeURLs()
        var result = ChapterImageMaintenanceResult()
        let start = ContinuousClock.now
        do {
            try await optimizeStoredChapterImages(excluding: upNextEpisodeURLs, into: &result)
        } catch {
            AppDiagnostics.log("Chapter image compaction failed")
            CrashBreadcrumbs.shared.record("chapter_image_compaction_failed")
        }
        AppDiagnostics.log(
            "chapter image compaction: examined \(result.examinedImageCount) images in \(result.savedBatchCount) batches, optimized \(result.optimizedImageCount), cancelled \(Task.isCancelled), duration \(ContinuousClock.now - start)"
        )

        // Only value identities cross restoration's network/file awaits. Keeping
        // a fetched episode array here can leave chapter faults pointing at rows
        // replaced or deleted while restoration is suspended.
        for episodeURL in upNextEpisodeURLs {
            guard Task.isCancelled == false else { break }
            result.restoredImageCount += await restoreFullSizeChapterImages(for: episodeURL)
        }
        result.wasCancelled = Task.isCancelled
        return result
    }

    @discardableResult
    func restoreFullSizeChapterImages(for episodeURL: URL) async -> Int {
        let sourceDataByKey = await bestChapterSourceData(for: episodeURL)
        guard !sourceDataByKey.isEmpty,
              let episode = await fetchEpisode(byURL: episodeURL),
              let chapters = episode.chapters,
              !chapters.isEmpty else {
            return 0
        }

        var restoredImageCount = 0
        var didChange = false

        for chapter in chapters {
            let key = chapterKey(for: chapter.title, start: chapter.start ?? 0, type: chapter.type)
            guard let source = sourceDataByKey[key] else { continue }

            if chapter.image == nil, let imageURL = source.imageURL {
                chapter.image = imageURL
                didChange = true
            }

            guard let sourceImageData = source.imageData else { continue }
            if shouldReplaceChapterImage(currentData: chapter.imageData, sourceData: sourceImageData) {
                chapter.imageData = sourceImageData
                restoredImageCount += 1
                didChange = true
            }
        }

        if didChange {
            episode.refresh.toggle()
            modelContext.saveIfNeeded()
        }

        return restoredImageCount
    }
    
    @discardableResult
    func rerunChapterSkipRules(for episodeURL: URL) async -> Bool {
        return await applyAutoSkipWords(episodeURL: episodeURL)
    }

    @discardableResult
    private func applyAutoSkipWords(episodeURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        let actor = PodcastSettingsModelActor(modelContainer: modelContainer)
        guard let skipWords = await actor.getChapterSkipKeywords(for: episode.podcast?.feed) else {
            return false
        }
        let didChange = ChapterSkipKeywordPolicy.apply(skipWords, to: episode.chapters ?? [])
        if didChange {
            episode.refresh.toggle()
            modelContext.saveIfNeeded()
        }
        return didChange
    }

    private func currentUpNextEpisodeURLs() async -> Set<URL> {
        guard let playlistActor = try? PlaylistModelActor(modelContainer: modelContainer) else {
            return []
        }

        let upNextURLs = (try? await playlistActor.orderedEpisodeURLs()) ?? []
        return Set(upNextURLs)
    }

    private func bestChapterSourceData(for episodeURL: URL) async -> [String: SendableChapterSourceData] {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return [:] }

        let snapshot = EpisodeChapterSourceSnapshot(
            remoteURL: episode.url,
            localFile: episode.localFile,
            chapterFiles: episode.externalFiles
                .filter { $0.category == .chapter }
                .map {
                    ChapterExternalFileSnapshot(
                        urlString: $0.url,
                        fileType: $0.fileType,
                        profile: accessProfile(for: episode)
                    )
                },
            chapterImages: (episode.chapters ?? []).map {
                StoredChapterImageSnapshot(
                    title: $0.title,
                    start: $0.start ?? 0,
                    type: $0.type,
                    imageURL: $0.image
                )
            }
        )

        var sourceDataByKey: [String: SendableChapterSourceData] = [:]

        for source in await chapterSourceData(for: snapshot) {
            let key = chapterKey(for: source.title, start: source.start, type: source.type)
            if let existing = sourceDataByKey[key] {
                sourceDataByKey[key] = mergedChapterSource(existing, with: source)
            } else {
                sourceDataByKey[key] = source
            }
        }

        return sourceDataByKey
    }

    private func chapterSourceData(for snapshot: EpisodeChapterSourceSnapshot) async -> [SendableChapterSourceData] {
        var sources: [SendableChapterSourceData] = []

        sources.append(contentsOf: await existingChapterImageSourceData(
            for: snapshot.chapterImages,
            profile: snapshot.profile
        ))
        sources.append(contentsOf: await jsonChapterSourceData(
            for: snapshot.chapterFiles,
            profile: snapshot.profile
        ))

        if let localFile = snapshot.localFile {
            let lowercasedExtension = localFile.pathExtension.lowercased()
            if lowercasedExtension == "mp3" {
                sources.append(contentsOf: mp3ChapterSourceData(from: localFile))
            } else if ChapterImageStorageConfiguration.mpeg4Extensions.contains(lowercasedExtension) {
                sources.append(contentsOf: await m4aChapterSourceData(from: localFile))
            } else if let formatInfo = try? await MetadataLoader.getAudioFormat(from: localFile) {
                switch formatInfo.formatID {
                case kAudioFormatMPEGLayer3:
                    sources.append(contentsOf: mp3ChapterSourceData(from: localFile))
                case kAudioFormatMPEG4AAC:
                    sources.append(contentsOf: await m4aChapterSourceData(from: localFile))
                default:
                    break
                }
            }
        } else if let remoteURL = snapshot.remoteURL {
            sources.append(contentsOf: await remoteEmbeddedChapterSourceData(
                from: remoteURL,
                profile: snapshot.profile
            ))
        }

        return sources
    }

    private func existingChapterImageSourceData(
        for chapters: [StoredChapterImageSnapshot],
        profile: PodcastAccessProfile?
    ) async -> [SendableChapterSourceData] {
        var sources: [SendableChapterSourceData] = []

        for chapter in chapters {
            guard let imageURL = chapter.imageURL else { continue }
            let imageData = await downloadBinaryFile(url: imageURL, profile: profile)
            sources.append(
                SendableChapterSourceData(
                    title: chapter.title,
                    start: chapter.start,
                    type: chapter.type,
                    imageURL: imageURL,
                    imageData: imageData
                )
            )
        }

        return sources
    }

    private func mp3ChapterSourceData(from url: URL) -> [SendableChapterSourceData] {
        guard let mp3Reader = mp3ChapterReader(with: url),
              let chapters = parse(chapters: mp3Reader.getID3Dict()) else {
            return []
        }

        return chapters.map {
            SendableChapterSourceData(
                title: $0.title,
                start: $0.start ?? 0,
                type: .mp3,
                imageURL: nil,
                imageData: $0.imageData
            )
        }
    }

    private func remoteEmbeddedChapterSourceData(
        from url: URL,
        profile: PodcastAccessProfile?
    ) async -> [SendableChapterSourceData] {
        let chapters = await ChapterExtractionHooks.loadRemoteEmbeddedChapters(url, profile)
        return chapters.map {
            SendableChapterSourceData(
                title: $0.title,
                start: $0.start ?? 0,
                type: $0.type,
                imageURL: nil,
                imageData: $0.imageData
            )
        }
    }

    private func m4aChapterSourceData(
        from url: URL,
        profile: PodcastAccessProfile? = nil
    ) async -> [SendableChapterSourceData] {
        guard let chapterData = try? await MetadataLoader.loadChapters(from: url, profile: profile) else {
            return []
        }

        return chapterData.map {
            SendableChapterSourceData(
                title: $0.title,
                start: $0.start,
                type: .mp4,
                imageURL: nil,
                imageData: $0.imageData
            )
        }
    }

    private func jsonChapterSourceData(
        for chapterFiles: [ChapterExternalFileSnapshot],
        profile: PodcastAccessProfile?
    ) async -> [SendableChapterSourceData] {
        var sources: [SendableChapterSourceData] = []

        for chapterFile in chapterFiles {
            guard let url = URL(string: chapterFile.urlString) else { continue }

            let isJSON = url.pathExtension.lowercased() == "json"
                || (chapterFile.fileType?.lowercased().contains("json") == true)
            guard isJSON,
                  let jsonString = await downloadAndParseStringFile(url: url, profile: profile ?? chapterFile.profile),
                  let jsonData = jsonString.data(using: .utf8),
                  let chapterSources = await parseJSONChapterData(
                      jsonData: jsonData,
                      profile: profile ?? chapterFile.profile
                  ) else {
                continue
            }

            sources.append(contentsOf: chapterSources)
        }

        return sources
    }

    private func parseJSONChapterData(
        jsonData: Data,
        profile: PodcastAccessProfile?
    ) async -> [SendableChapterSourceData]? {
        do {
            let decoder = JSONDecoder()
            let chapterList = try decoder.decode(JSONChapterList.self, from: jsonData)
            var chapters: [SendableChapterSourceData] = []

            for chapter in chapterList.chapters {
                let imageURL = chapter.img.flatMap(URL.init(string:))
                let imageData: Data?
                if let imageURL {
                    imageData = await downloadBinaryFile(url: imageURL, profile: profile)
                } else {
                    imageData = nil
                }

                chapters.append(
                    SendableChapterSourceData(
                        title: chapter.title,
                        start: chapter.startTime,
                        type: .extracted,
                        imageURL: imageURL,
                        imageData: imageData
                    )
                )
            }

            return chapters
        } catch {
            return nil
        }
    }

    private func mergedChapterSource(
        _ current: SendableChapterSourceData,
        with candidate: SendableChapterSourceData
    ) -> SendableChapterSourceData {
        let imageData = preferredImageData(current.imageData, candidate.imageData)

        return SendableChapterSourceData(
            title: current.title,
            start: current.start,
            type: current.type,
            imageURL: current.imageURL ?? candidate.imageURL,
            imageData: imageData
        )
    }

    private func preferredImageData(_ lhs: Data?, _ rhs: Data?) -> Data? {
        switch (lhs, rhs) {
        case let (left?, right?):
            let leftDimension = imageMaxDimension(for: left)
            let rightDimension = imageMaxDimension(for: right)

            if rightDimension > leftDimension + 1 {
                return right
            }
            if leftDimension > rightDimension + 1 {
                return left
            }

            return right.count > left.count ? right : left
        case (nil, let right?):
            return right
        case (let left?, nil):
            return left
        case (nil, nil):
            return nil
        }
    }

    /// Compacts chapter artwork in small, individually saved batches. A library
    /// can hold gigabytes of these blobs: one context for all of them kept every
    /// blob resident until a single final save (#539).
    private func optimizeStoredChapterImages(
        excluding upNextEpisodeURLs: Set<URL>,
        into result: inout ChapterImageMaintenanceResult
    ) async throws {
        // Identifiers only, so this does not load any artwork.
        let chapterIDs = try ModelContext(modelContainer).fetchIdentifiers(
            FetchDescriptor<Marker>(
                predicate: #Predicate<Marker> { $0.imageData != nil && $0.episode != nil }
            )
        )
        let batchSize = ChapterImageStorageConfiguration.compactionBatchSize

        for batchStart in stride(from: 0, to: chapterIDs.count, by: batchSize) {
            // Cancelled when the app leaves the foreground. Saved batches stay
            // compacted, so the next run has less to do.
            guard Task.isCancelled == false else { return }
            let batch = chapterIDs[batchStart..<min(batchStart + batchSize, chapterIDs.count)]
            try compactChapterImages(batch, excluding: upNextEpisodeURLs, into: &result)
            await Task.yield()
        }
    }

    /// Stays synchronous: the context, and with it every loaded blob, is
    /// released on return and no model is held across a suspension.
    private func compactChapterImages(
        _ chapterIDs: ArraySlice<PersistentIdentifier>,
        excluding upNextEpisodeURLs: Set<URL>,
        into result: inout ChapterImageMaintenanceResult
    ) throws {
        try autoreleasepool {
            // A short-lived context and a direct chapter fetch avoid stale
            // to-many relationship faults in the actor's loaded episode graph.
            let context = ModelContext(modelContainer)
            context.autosaveEnabled = false
            var optimizedCount = 0
            var bytesSaved: Int64 = 0
            var refreshedEpisodeIDs = Set<PersistentIdentifier>()

            for chapterID in chapterIDs {
                var descriptor = FetchDescriptor<Marker>(
                    predicate: #Predicate<Marker> { $0.persistentModelID == chapterID }
                )
                descriptor.fetchLimit = 1
                guard let chapter = try context.fetch(descriptor).first else { continue }
                result.examinedImageCount += 1

                autoreleasepool {
                    guard let episode = chapter.episode,
                          let episodeURL = episode.url,
                          !upNextEpisodeURLs.contains(episodeURL),
                          let currentData = chapter.imageData,
                          let downscaledData = downscaledChapterImageData(from: currentData) else {
                        return
                    }

                    chapter.imageData = downscaledData
                    optimizedCount += 1
                    bytesSaved += Int64(currentData.count - downscaledData.count)
                    if refreshedEpisodeIDs.insert(episode.persistentModelID).inserted {
                        episode.refresh.toggle()
                    }
                }
            }

            guard context.hasChanges else { return }
            try context.save()
            result.savedBatchCount += 1
            result.optimizedImageCount += optimizedCount
            result.optimizedBytesSaved += bytesSaved
        }
    }

    private func downscaledChapterImageData(from data: Data) -> Data? {
        let maxDimension = imageMaxDimension(for: data)
        guard maxDimension > ChapterImageStorageConfiguration.compactMaxPixelSize
                || data.count > ChapterImageStorageConfiguration.minimumCandidateBytes else {
            return nil
        }

        // A compact JPEG is finished. Re-encoding it each run only loses quality
        // and, on a large library, costs most of the pass again.
        if maxDimension <= ChapterImageStorageConfiguration.compactMaxPixelSize,
           data.starts(with: [0xFF, 0xD8]) {
            return nil
        }

        guard let image = ImageLoaderAndCache.makeUIImage(
            from: data,
            maxPixelSize: ChapterImageStorageConfiguration.compactMaxPixelSize
        ) else {
            return nil
        }

        if let jpegData = image.jpegData(compressionQuality: ChapterImageStorageConfiguration.jpegQuality),
           jpegData.count < data.count {
            return jpegData
        }

        if let pngData = image.pngData(), pngData.count < data.count {
            return pngData
        }

        return nil
    }

    private func shouldReplaceChapterImage(currentData: Data?, sourceData: Data) -> Bool {
        guard !sourceData.isEmpty else { return false }
        guard let currentData, !currentData.isEmpty else { return true }

        let currentDimension = imageMaxDimension(for: currentData)
        let sourceDimension = imageMaxDimension(for: sourceData)

        if sourceDimension > currentDimension + ChapterImageStorageConfiguration.minimumRestorePixelGain {
            return true
        }

        return sourceData.count > currentData.count + ChapterImageStorageConfiguration.minimumRestoreByteGain
    }

    private func chapterKey(for title: String, start: Double, type: MarkerType) -> String {
        let normalizedTitle = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let normalizedStart = Int((start * 100).rounded())
        return "\(type.rawValue)|\(normalizedStart)|\(normalizedTitle)"
    }

    private func imageMaxDimension(for data: Data) -> CGFloat {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return 0
        }

        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        return CGFloat(max(width, height))
    }

    private func downloadBinaryFile(url: URL, profile: PodcastAccessProfile? = nil) async -> Data? {
        await ImageLoaderAndCache.loadImageData(from: url, saveTo: nil, profile: profile)
    }
    
    @discardableResult
    private func extractMP3Chapters(_ episodeID: PersistentIdentifier) async -> Bool {
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return false }
        guard let url = episode.localFile else {
            return false
        }
        let chapters = await ChapterExtractionHooks.loadLocalMP3Chapters(url)
        guard chapters.isEmpty == false else { return false }

        // Re-acquired rather than carried across the await: reading the file
        // takes long enough that the episode may be gone by now.
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return false }
        replaceChapters(on: episode, replacingTypes: [.mp3], with: chapters)
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            ChapterLifecycleTrace.record(stage: "local_mp3_save_failed", episode: episode)
            return false
        }
        ChapterLifecycleTrace.record(
            stage: "local_mp3_persisted",
            episode: episode,
            chapterCount: chapters.count
        )
        return true
    }
    
    @discardableResult
    func extractRemoteEmbeddedChapters(_ fileURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: fileURL) else { return false }
        guard let remoteURL = episode.url else { return false }
        let episodeID = episode.persistentModelID

        let chapters = await ChapterExtractionHooks.loadRemoteEmbeddedChapters(
            remoteURL,
            accessProfile(for: episode)
        )
        guard chapters.isEmpty == false else {
            ChapterLifecycleTrace.record(stage: "remote_finished_without_markers", episode: episode)
            await publishChapterExtractionResult(
                for: episode,
                didChange: false,
                stage: "remote_finished_without_markers"
            )
            return false
        }
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return false }

        replaceChapters(on: episode, replacingTypes: Set(chapters.map(\.type)), with: chapters)
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            ChapterLifecycleTrace.record(stage: "remote_save_failed", episode: episode)
            return false
        }
        await publishChapterExtractionResult(
            for: episode,
            didChange: true,
            stage: "remote_persisted"
        )
        await MainActor.run { NotificationCenter.default.post(name: .inboxDidChange, object: nil) }
        WatchSyncCoordinator.refreshSoon(force: true)
        return true
    }

    @discardableResult
    func rerunLocalAudioChapters(for episodeURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        let didChange = await refreshLocalFileChapters(for: episode, force: true)
        await publishChapterExtractionResult(
            for: episode,
            didChange: didChange,
            stage: "local_rerun_finished"
        )
        return didChange
    }

    @discardableResult
    private func refreshLocalFileChapters(for episode: Episode, force: Bool = false) async -> Bool {
        if force == false,
           (episode.chapters ?? []).contains(where: { $0.type == .mp3 || $0.type == .mp4 }) {
            return false
        }
        guard let localFile = episode.localFile else { return false }
        guard FileManager.default.fileExists(atPath: localFile.path) else { return false }

        let lowercasedExtension = localFile.pathExtension.lowercased()
        if lowercasedExtension == "mp3" {
            return await extractMP3Chapters(episode.persistentModelID)
        }

        if ChapterImageStorageConfiguration.mpeg4Extensions.contains(lowercasedExtension) {
            return await extractM4AChapters(episode.persistentModelID)
        }

        do {
            if let formatInfo = try await MetadataLoader.getAudioFormat(from: localFile) {
                if formatInfo.formatID == kAudioFormatMPEGLayer3 {
                    return await extractMP3Chapters(episode.persistentModelID)
                } else if formatInfo.formatID == kAudioFormatMPEG4AAC {
                    return await extractM4AChapters(episode.persistentModelID)
                }
            }
        } catch {
            return false
        }
        return false
    }
    
    private func parse(chapters: [String: Any]) -> [Marker]? {
        parseMP3Chapters(from: chapters)
    }

    private func chapterTitle(from chapterData: [String: Any], elementID: String) -> String {
        UpNext.chapterTitle(from: chapterData, fallback: elementID)
    }

    private func firstNonEmptyString(from value: Any?) -> String? {
        UpNext.firstNonEmptyString(in: value)
    }
    
    func parseJSONChapters(
        jsonData: Data,
        profile: PodcastAccessProfile? = nil
    ) async -> [Marker]? {
        do {
            let decoder = JSONDecoder()
            let chapterList = try decoder.decode(JSONChapterList.self, from: jsonData)
            var chapters: [Marker] = []
            for ch in chapterList.chapters {
                let chapter = Marker()
                chapter.title = ch.title
                chapter.start = ch.startTime
                chapter.type = .extracted
                if let imgUrlStr = ch.img, let imgUrl = URL(string: imgUrlStr) {
                    chapter.image = imgUrl
                    chapter.imageData = await downloadBinaryFile(url: imgUrl, profile: profile)
                }
                chapters.append(chapter)
            }
            return chapters
        } catch {
            return nil
        }
    }
    
    nonisolated func loadMetadata(from asset: AVURLAsset) async throws -> [AVMetadataItem] {
        return try await asset.load(.metadata)
    }
    
    nonisolated func loadChapterGroups(from asset: AVURLAsset, languages: [String]) async throws -> [AVTimedMetadataGroup] {
        return try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages)
    }
    
    nonisolated func loadMetadataValue(from item: AVMetadataItem) async throws -> Any? {
        return try await item.load(.value)
    }

    func getEpisodeTitlefrom(url: URL) async -> String? {
        guard let episode = await fetchEpisode(byURL: url) else { return nil }
        return episode.title
    }
    
    @discardableResult
    private func extractM4AChapters(_ episodeID: PersistentIdentifier) async -> Bool {
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return false }
        guard let url = episode.localFile else {
            return false
        }
        let chapters = await ChapterExtractionHooks.loadM4AChapters(url, nil)
        guard chapters.isEmpty == false else { return false }

        // Re-acquired rather than carried across the await: reading the file
        // takes long enough that the episode may be gone by now.
        guard let episode: Episode = modelContext.existingModel(for: episodeID) else { return false }
        replaceChapters(on: episode, replacingTypes: [.mp4], with: chapters)
        do {
            try modelContext.commitChangesIfNeeded()
        } catch {
            ChapterLifecycleTrace.record(stage: "local_m4a_save_failed", episode: episode)
            return false
        }
        ChapterLifecycleTrace.record(
            stage: "local_m4a_persisted",
            episode: episode,
            chapterCount: chapters.count
        )
        return true
    }
    
    @discardableResult
    func extractTranscriptChapters(fileURL: URL, force: Bool = false) async -> Bool {
        guard let episode = await fetchEpisode(byURL: fileURL) else { return false }
        let automaticGenerationEnabled = await shouldAutomaticallyGenerateChapters()
        guard force || automaticGenerationEnabled else { return false }
        return await generateEpisodeChapters(for: episode, fileURL: fileURL, force: force)
    }

    /// Generates editorial and confirmed-ad chapters together, while leaving
    /// publisher, embedded, and extracted chapters untouched.
    @discardableResult
    func generateEpisodeChapters(for episodeURL: URL, force: Bool = false) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        let automaticGenerationEnabled = await shouldAutomaticallyGenerateChapters()
        guard force || automaticGenerationEnabled else { return false }
        return await generateEpisodeChapters(for: episode, fileURL: episodeURL, force: force)
    }

    struct AdvertisementDetectionInput: Sendable {
        let fileURL: URL
        let language: String?
    }

    /// The downloaded file to look for advertising in, or nil when the podcast
    /// didn't opt in or there is nothing to analyze.
    func advertisementDetectionInput(for episodeURL: URL) async -> AdvertisementDetectionInput? {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              let fileURL = episode.localFile,
              fileURL.isFileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let feed = episode.podcast?.feed
        let language = episode.podcast?.language
        guard await PodcastSettingsModelActor(modelContainer: modelContainer)
            .getAdvertisementDetectionEnabled(for: feed) else { return nil }
        return AdvertisementDetectionInput(fileURL: fileURL, language: language)
    }

    /// Word timings of the generated transcript, if it was recognized from
    /// exactly the file with this fingerprint.
    func generatedTranscriptWords(
        for episodeURL: URL,
        mediaFingerprint: String
    ) async -> [AdTimedWord] {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return [] }
        let episodeID = episode.persistentModelID
        let lines = (try? modelContext.fetch(FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { line in
                line.episode?.persistentModelID == episodeID
            }
        ))) ?? []
        return lines
            .filter { $0.generatedMediaFingerprint == mediaFingerprint }
            .sorted { $0.startTime < $1.startTime }
            .flatMap {
                EpisodeAdDetection.words(
                    text: $0.text,
                    start: $0.startTime,
                    end: $0.endTime,
                    spans: $0.timedSpans
                )
            }
    }

    private static func normalizedAdvertisementIntervals(
        _ rawIntervals: [(start: TimeInterval, end: TimeInterval, marker: Marker?)]
    ) -> [PersistedAdvertisementInterval] {
        let intervals = rawIntervals
            .filter { $0.start.isFinite && $0.start >= 0 && $0.end.isFinite && $0.end > $0.start }
            .sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.end < $1.end
            }

        var merged: [PersistedAdvertisementInterval] = []
        for interval in intervals {
            guard let last = merged.last,
                  interval.start <= last.end + 0.1 else {
                merged.append(
                    PersistedAdvertisementInterval(
                        start: interval.start,
                        end: interval.end,
                        markers: interval.marker.map { [$0] } ?? []
                    )
                )
                continue
            }

            var updated = last
            updated.end = max(updated.end, interval.end)
            if let marker = interval.marker {
                updated.markers.append(marker)
            }
            merged[merged.index(before: merged.endIndex)] = updated
        }
        return merged
    }

    /// Materializes explicitly bounded ad breaks. This path supplements publisher
    /// chapters directly and never requires the editorial chapter generator to run.
    @discardableResult
    func materializeDetectedAdvertisementChapters(
        for episodeURL: URL,
        breaks: [DetectedAdBreak],
        audioVariantID: String
    ) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              audioVariantID.isEmpty == false else { return false }
        let expectedVariantID = AudioVariantIdentity.make(
            episodeURL: episodeURL,
            mediaURL: episode.localFile ?? episode.url
        )
        guard audioVariantID == expectedVariantID else { return false }

        let proposals = breaks.compactMap { adBreak -> DetectedAdBreak? in
            guard adBreak.start.isFinite, adBreak.start >= 0, adBreak.end.isFinite else { return nil }
            let end = episode.duration.map { min(adBreak.end, $0) } ?? adBreak.end
            guard end > adBreak.start else { return nil }
            return DetectedAdBreak(start: adBreak.start, end: end, isConfident: adBreak.isConfident)
        }
        guard proposals.isEmpty == false else { return false }

        var didChange = false
        // A new media revision must not retain markers from the previous
        // downloaded file, while markers for the current revision are merged
        // so a bounded ahead probe cannot erase an earlier confirmed range.
        let staleDerivedMarkers = (episode.chapters ?? []).filter { chapter in
            (chapter.isDetectedAdvertisementMarker
                || (chapter.isAdvertisementResumeMarker && chapter.analysisVariantID != nil))
                && chapter.analysisVariantID != audioVariantID
        }
        for chapter in staleDerivedMarkers {
            chapter.episode = nil
        }
        episode.chapters?.removeAll { chapter in
            staleDerivedMarkers.contains { $0 === chapter }
        }
        didChange = staleDerivedMarkers.isEmpty == false

        if episode.chapters == nil { episode.chapters = [] }

        let existingIntervals = (episode.chapters ?? []).compactMap { chapter -> (start: TimeInterval, end: TimeInterval, marker: Marker?)? in
            guard chapter.isDetectedAdvertisementMarker,
                  chapter.analysisVariantID == audioVariantID,
                  let start = chapter.start,
                  let end = chapter.verifiedEndTime,
                  start.isFinite,
                  start >= 0,
                  end.isFinite,
                  end > start else { return nil }
            let boundedEnd = episode.duration.map { min(end, $0) } ?? end
            guard boundedEnd > start else { return nil }
            return (start, boundedEnd, chapter)
        }
        let normalizedIntervals = Self.normalizedAdvertisementIntervals(
            existingIntervals + proposals.map {
                (start: $0.start, end: $0.end, marker: Optional<Marker>.none)
            }
        )

        var retainedAdvertisementMarkers = Set<ObjectIdentifier>()
        for interval in normalizedIntervals {
            let existingMarkers = interval.markers
                .sorted { lhs, rhs in
                    if lhs.shouldPlay != rhs.shouldPlay {
                        return lhs.shouldPlay == false
                    }
                    return (lhs.uuid?.uuidString ?? "") < (rhs.uuid?.uuidString ?? "")
                }
            if let existing = existingMarkers.first {
                retainedAdvertisementMarkers.insert(ObjectIdentifier(existing))
                if existing.start != interval.start {
                    existing.start = interval.start
                    didChange = true
                }
                if existing.endTime != interval.end {
                    existing.endTime = interval.end
                    didChange = true
                }
                let expectedDuration = interval.end - interval.start
                if existing.duration != expectedDuration {
                    existing.duration = expectedDuration
                    didChange = true
                }
                if existingMarkers.contains(where: { $0.shouldPlay == false }) && existing.shouldPlay {
                    existing.shouldPlay = false
                    didChange = true
                }
            } else {
                let marker = Marker(
                    start: interval.start,
                    title: proposals.contains {
                        $0.isConfident && $0.start < interval.end && $0.end > interval.start
                    } ? Marker.advertisementTitle : Marker.unconfirmedAdvertisementTitle,
                    type: .ai,
                    duration: interval.end - interval.start
                )
                marker.endTime = interval.end
                marker.analysisVariantID = audioVariantID
                marker.episode = episode
                episode.chapters?.append(marker)
                retainedAdvertisementMarkers.insert(ObjectIdentifier(marker))
                didChange = true
            }

            for duplicate in existingMarkers.dropFirst() {
                duplicate.episode = nil
                episode.chapters?.removeAll { $0 === duplicate }
                didChange = true
            }
        }

        // Keep valid earlier detections, but remove duplicate current-variant rows that were
        // coalesced above. Malformed evidence is left intact as evidence and
        // remains ignored by the read-only projection.
        let redundantAdvertisementMarkers = (episode.chapters ?? []).filter { chapter in
            chapter.isDetectedAdvertisementMarker
                && chapter.analysisVariantID == audioVariantID
                && retainedAdvertisementMarkers.contains(ObjectIdentifier(chapter)) == false
                && chapter.verifiedEndTime != nil
        }
        for duplicate in redundantAdvertisementMarkers {
            duplicate.episode = nil
        }
        if redundantAdvertisementMarkers.isEmpty == false {
            episode.chapters?.removeAll { chapter in
                redundantAdvertisementMarkers.contains { $0 === chapter }
            }
            didChange = true
        }

        // Resume rows are only compatibility markers for existing playback
        // consumers. Their boundaries must come from the selected editorial
        // source, never from a lower-priority source or from another ad.
        let selectedEditorialBoundaries = episode.chapterTimelineForDisplay(
            from: episode.chapters ?? [],
            includeDetectedAdvertisements: false,
            requireCurrentVariantForDetectedAdvertisements: true
        )
        let canonicalAdEnds = normalizedIntervals.map(\.end)
        let currentResumes = (episode.chapters ?? []).filter {
            $0.isAdvertisementResumeMarker && $0.analysisVariantID == audioVariantID
        }
        let staleResumes = currentResumes.filter { resume in
            guard let start = resume.start, start.isFinite else { return true }
            let isAdEnd = canonicalAdEnds.contains { abs($0 - start) <= 0.5 }
            let hasSelectedBoundary = selectedEditorialBoundaries.contains {
                $0.kind == .editorial && abs($0.start - start) <= 0.5
            }
            let isEpisodeEnd = episode.duration.map { start >= $0 - 0.5 } ?? false
            return isAdEnd == false || hasSelectedBoundary || isEpisodeEnd
        }
        for resume in staleResumes {
            resume.episode = nil
        }
        if staleResumes.isEmpty == false {
            episode.chapters?.removeAll { chapter in
                staleResumes.contains { $0 === chapter }
            }
            didChange = true
        }

        for end in canonicalAdEnds {
            let hasSelectedBoundary = selectedEditorialBoundaries.contains {
                $0.kind == .editorial && abs($0.start - end) <= 0.5
            }
            let isEpisodeEnd = episode.duration.map { end >= $0 - 0.5 } ?? false
            guard hasSelectedBoundary == false, isEpisodeEnd == false else { continue }
            guard (episode.chapters ?? []).contains(where: {
                $0.isAdvertisementResumeMarker
                    && $0.analysisVariantID == audioVariantID
                    && abs(($0.start ?? .nan) - end) <= 0.5
            }) == false else { continue }

            let resume = Marker(start: end, title: "Podcast continues", type: .ai)
            resume.analysisVariantID = audioVariantID
            resume.episode = episode
            episode.chapters?.append(resume)
            didChange = true
        }

        guard didChange else { return false }
        let rules = await PodcastSettingsModelActor(modelContainer: modelContainer)
            .getChapterSkipKeywords(for: episode.podcast?.feed) ?? []
        _ = ChapterSkipKeywordPolicy.apply(rules, to: episode.chapters ?? [])
        episode.chapters?.sort { ($0.start ?? 0) < ($1.start ?? 0) }
        episode.refresh.toggle()
        modelContext.saveIfNeeded()
        return true
    }

    /// Removes detector-derived markers when the podcast opt-in is disabled or
    /// when playback moves to a different downloaded media revision.
    @discardableResult
    func removeDetectedAdvertisementChapters(
        for episodeURL: URL,
        keepingAudioVariantID: String? = nil
    ) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        let removable = (episode.chapters ?? []).filter { chapter in
            guard chapter.isDetectedAdvertisementMarker
                    || (chapter.isAdvertisementResumeMarker && chapter.analysisVariantID != nil) else {
                return false
            }
            guard let keepingAudioVariantID else { return true }
            return chapter.analysisVariantID != keepingAudioVariantID
        }
        guard removable.isEmpty == false else { return false }
        for chapter in removable { chapter.episode = nil }
        episode.chapters?.removeAll { chapter in removable.contains { $0 === chapter } }
        episode.refresh.toggle()
        modelContext.saveIfNeeded()
        return true
    }

    private func generateEpisodeChapters(
        for episode: Episode,
        fileURL: URL,
        force: Bool,
        isRetry: Bool = false,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> Bool {
        guard force || shouldGenerateTranscriptChapters(for: episode) else { return false }
        // Automatic triggers fire again on every download and chapter refresh. An
        // existing generated set is only replaced on request.
        if force == false, isRetry == false,
           (episode.chapters ?? []).contains(where: { $0.type == .ai && !$0.isDerivedPlaybackMarker }) {
            return false
        }

        let registry = GeneratedChapterWorkRegistry.shared
        if case .completed(let result) = await registry.claim(fileURL) {
            return result
        }
        let didGenerate = await generateClaimedEpisodeChapters(
            for: episode,
            fileURL: fileURL,
            force: force,
            progress: progress
        )
        await registry.finish(fileURL, result: Task.isCancelled ? nil : didGenerate)
        return didGenerate
    }

    private func generateClaimedEpisodeChapters(
        for episode: Episode,
        fileURL: URL,
        force: Bool,
        progress: (@Sendable (String) -> Void)?
    ) async -> Bool {
        let transcriptLines = episode.transcriptLines ?? []
        let audioVariantID = AudioVariantIdentity.make(
            episodeURL: fileURL,
            mediaURL: episode.localFile ?? episode.url
        )
        var editorialCandidates: [GeneratedEditorialChapterCandidate] = []
        if transcriptLines.isEmpty == false {
            progress?(String(localized: "Preparing transcript chapters…"))
            // Optional automatic runs wait out thermal and memory pressure.
            let (extractedData, retryReason) = await generateAIChapters(
                from: transcriptLines,
                yieldsToSystemPressure: force == false,
                progress: progress
            )
            if let retryReason {
                // A requested pass reports its failure to the user instead.
                if force == false {
                    await GeneratedChapterRetryQueue.shared.enqueue(fileURL, reason: retryReason)
                }
                return false
            }
            await GeneratedChapterRetryQueue.shared.remove(fileURL)
            guard Task.isCancelled == false else { return false }
            editorialCandidates = extractedData.compactMap { timecode, title in
                guard let start = timecode.durationAsSeconds else { return nil }
                // Ad chapters need a verified end and come from EpisodeAdDetection.
                if title.lowercased().hasPrefix("advertisement:") { return nil }
                let normalizedTitle = title
                    .replacingOccurrences(
                        of: #"(?i)^\s*advertisement\s*:\s*"#,
                        with: "",
                        options: .regularExpression
                    )
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard normalizedTitle.isEmpty == false else { return nil }
                return GeneratedEditorialChapterCandidate(title: normalizedTitle, start: start)
            }
        }

        return await materializeGeneratedChapters(
            for: episode,
            fileURL: fileURL,
            editorialCandidates: editorialCandidates,
            audioVariantID: audioVariantID
        )
    }

    private func materializeGeneratedChapters(
        for episode: Episode,
        fileURL: URL,
        editorialCandidates: [GeneratedEditorialChapterCandidate],
        audioVariantID: String? = nil
    ) async -> Bool {
        let resolvedAudioVariantID = audioVariantID ?? AudioVariantIdentity.make(
            episodeURL: fileURL,
            mediaURL: episode.localFile ?? episode.url
        )
        let proposals = GeneratedChapterEngine.makeProposals(
            editorialCandidates: editorialCandidates,
            existingTypes: (episode.chapters ?? []).filter { !$0.isDerivedPlaybackMarker }.map(\.type),
            audioVariantID: resolvedAudioVariantID
        )
        guard proposals.isEmpty == false, Task.isCancelled == false else { return false }
        // Rewriting an identical set only causes store writes and a UI refresh.
        if Self.generatedChapters(episode.chapters ?? [], match: proposals) { return true }

        let newChapters = proposals.map { proposal in
            let chapter = Marker(
                start: proposal.start,
                title: proposal.title,
                type: .ai
            )
            chapter.analysisVariantID = proposal.audioVariantID
            return chapter
        }
        var generatedTypes: Set<MarkerType> = [.ai]
        if ChapterSourcePolicy.shouldGenerateTranscriptChapters(from: episode.chapters ?? []) {
            generatedTypes.insert(.extracted)
        }
        let adChapters = (episode.chapters ?? []).filter {
            $0.type == .ai && ($0.isDetectedAdvertisementMarker || $0.isAdvertisementResumeMarker)
        }.map { marker in
            let copy = Marker(start: marker.start ?? 0, title: marker.title, type: .ai, duration: marker.duration)
            copy.endTime = marker.endTime
            copy.analysisVariantID = marker.analysisVariantID
            copy.shouldPlay = marker.shouldPlay
            return copy
        }
        replaceChapters(on: episode, replacingTypes: generatedTypes, with: newChapters + adChapters)
        episode.refresh.toggle()
        modelContext.saveIfNeeded()
        return true
    }

    static func generatedChapters(
        _ chapters: [Marker],
        match proposals: [GeneratedChapterProposal]
    ) -> Bool {
        let existing = chapters.filter {
            ($0.type == .ai || $0.type == .extracted) && !$0.isDerivedPlaybackMarker
        }
        guard existing.allSatisfy({ $0.type == .ai }),
              existing.count == proposals.count else { return false }
        let sorted = existing.sorted { ($0.start ?? 0) < ($1.start ?? 0) }
        return zip(sorted, proposals.sorted { $0.start < $1.start }).allSatisfy { chapter, proposal in
            guard let start = chapter.start else { return false }
            return abs(start - proposal.start) < 0.01 && chapter.title == proposal.title
        }
    }

    private func shouldAutomaticallyGenerateChapters() async -> Bool {
        await PodcastSettingsModelActor(modelContainer: modelContainer)
            .getAutomaticChapterGenerationEnabled()
    }
    
    @discardableResult
    func rerunExternalJSONChapters(for episodeURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        var didChange = false

        for chapterFile in episode.externalFiles where chapterFile.category == .chapter {
            guard let url = URL(string: chapterFile.url) else { continue }
            let isJSON = (url.pathExtension.lowercased() == "json")
                || (chapterFile.fileType?.lowercased().contains("json") == true)
            guard isJSON,
                  let jsonString = await downloadAndParseStringFile(
                      url: url,
                      profile: accessProfile(for: episode)
                  ),
                  let jsonData = jsonString.data(using: .utf8),
                  let chapters = await parseJSONChapters(
                      jsonData: jsonData,
                      profile: accessProfile(for: episode)
                  ),
                  chapters.isEmpty == false else {
                continue
            }

            replaceChapters(on: episode, replacingTypes: [.extracted], with: chapters)
            didChange = true
        }

        if didChange {
            episode.refresh.toggle()
            modelContext.saveIfNeeded()
        }
        return didChange
    }

    @discardableResult
    func extractShownotesChapters(fileURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: fileURL) else { return false }
        let shownotesCandidates = [episode.content, episode.desc]
        guard let text = shownotesCandidates.compactMap({ $0 }).first(where: { $0.isEmpty == false }) else {
            return false
        }
        let parsedShownotes = ShownotesChapterExtractor.extractTimeCodesAndTitles(
            fromShownotesCandidates: shownotesCandidates
        )
        var extractedData = parsedShownotes

        // Keep an existing transcript-derived result when there are no actual
        // timestamps in the shownotes. The AI fallback below is only useful when
        // no better generated chapter set already exists.
        // The model can only reformat timestamps that are present. Without this
        // check every new episode cost a model call, even with the setting off.
        if extractedData == nil,
           (episode.chapters ?? []).contains(where: { $0.type == .ai }) == false,
           ChapterSourcePolicy.mayContainChapterTimecodes(text),
           await shouldAutomaticallyGenerateChapters() {
            extractedData = await generateAIChapters(from: text)
        }
       
        if let extractedData {
            var newchapters:[Marker] = []
            for extractedChapter in extractedData.sorted(by: { ($0.key.durationAsSeconds ?? 0) < ($1.key.durationAsSeconds ?? 0) }) {
                if let startingTime =  extractedChapter.key.durationAsSeconds{
                    let newChapter = Marker(start: startingTime, title: extractedChapter.value, type: .extracted)
                    newchapters.append(newChapter)
                }
            }
            guard Set(newchapters.compactMap(\.start)).count >= 2 else { return false }
            let replacedTypes: Set<MarkerType> = parsedShownotes == nil
                ? [.extracted]
                : [.extracted, .ai]
            replaceChapters(on: episode, replacingTypes: replacedTypes, with: newchapters)
            do {
                try modelContext.commitChangesIfNeeded()
            } catch {
                ChapterLifecycleTrace.record(stage: "shownotes_save_failed", episode: episode)
                return false
            }
            await publishChapterExtractionResult(
                for: episode,
                didChange: true,
                stage: "shownotes_persisted"
            )
            return true
        }
        return false
    }
    
    func extractTimeCodesAndTitles(from htmlEncodedText: String) -> [String: String]? {
        ShownotesChapterExtractor.extractTimeCodesAndTitles(from: htmlEncodedText)
    }
    
    func generateAIChapters(from htmlEncodedText: String) async -> [String: String] {
        let chapterGenerator = AIChapterGenerator()
        let aiChapters = await chapterGenerator.extractChaptersFromText(htmlEncodedText)
        return aiChapters
    }
    
    func generateAIChapters(from transcript: [TranscriptLineAndTime]) async -> [String: String] {
        await generateAIChapters(from: transcript, yieldsToSystemPressure: false, progress: nil).chapters
    }

    func generateAIChapters(
        from transcript: [TranscriptLineAndTime],
        yieldsToSystemPressure: Bool,
        progress: (@Sendable (String) -> Void)?
    ) async -> (chapters: [String: String], retryReason: GeneratedChapterRetryReason?) {
        let chapterGenerator = AIChapterGenerator()
        let orderedTranscript = transcript.enumerated().sorted { left, right in
            if left.element.startTime != right.element.startTime {
                return left.element.startTime < right.element.startTime
            }
            return left.offset < right.offset
        }.map(\.element)

        let snapshots = orderedTranscript.map {
            TranscriptLineSnapshot(
                speaker: $0.speaker,
                text: $0.text,
                startTime: $0.startTime,
                endTime: $0.endTime
            )
        }
        let aiChapters = await chapterGenerator.createChaptersFromTranscriptLines(
            snapshots,
            yieldsToSystemPressure: yieldsToSystemPressure,
            progress: progress
        )
        return (aiChapters, await chapterGenerator.retryReason)
    }
    
    private func shouldGenerateTranscriptChapters(for episode: Episode) -> Bool {
        guard episode.transcriptLines?.isEmpty == false else { return false }
        return ChapterSourcePolicy.shouldGenerateTranscriptChapters(from: episode.chapters ?? [])
    }

    @discardableResult
    func finalizeTranscriptChapters(for episodeURL: URL, force: Bool = false) async -> Bool {
        let didGenerate = await extractTranscriptChapters(fileURL: episodeURL, force: force)
        await updateChapterDurations(episodeURL: episodeURL)
        await applyAutoSkipWords(episodeURL: episodeURL)
        return didGenerate
    }

    /// Runs a chapter pass that stopped earlier. Drops the entry when the episode no
    /// longer needs one, for example because the publisher added chapters meanwhile.
    func retryGeneratedChapters(for episodeURL: URL) async {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              shouldGenerateTranscriptChapters(for: episode) else {
            await GeneratedChapterRetryQueue.shared.remove(episodeURL)
            return
        }
        let didGenerate = await generateEpisodeChapters(
            for: episode,
            fileURL: episodeURL,
            force: false,
            isRetry: true
        )
        guard didGenerate else { return }
        await updateChapterDurations(episodeURL: episodeURL)
        await applyAutoSkipWords(episodeURL: episodeURL)
    }

    @discardableResult
    func regenerateTranscriptChapters(for episodeURL: URL) async -> Bool {
        return await finalizeTranscriptChapters(for: episodeURL, force: true)
    }

    func hasTranscript(for episodeURL: URL) async -> Bool {
        await fetchEpisode(byURL: episodeURL)?.transcriptLines?.isEmpty == false
    }

    @discardableResult
    func generateChaptersOnDemand(
        for episodeURL: URL,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              episode.transcriptLines?.isEmpty == false else { return false }
        return await generateEpisodeChapters(
            for: episode,
            fileURL: episodeURL,
            force: true,
            progress: progress
        )
    }
    
    @discardableResult
    func updateChapterDurations(episodeURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            return false
        }
        var chapters = episode.preferredChapters
        chapters.sort { ($0.start ?? 0.0) < ($1.start ?? 0.0) }
        var didChange = false
        for i in 0..<chapters.count {
            guard let start = chapters[i].start else { continue }
            let end: Double?
            if i + 1 < chapters.count, let nextStart = chapters[i + 1].start {
                end = max(nextStart, start)
            } else {
                end = episode.duration.map { max($0, start) }
            }

            let duration = end.map { $0 - start }
            if isGeneratedAdvertisementChapter(chapters[i]) {
                continue
            }
            if chapters[i].duration != duration {
                chapters[i].duration = duration
                didChange = true
            }
            if chapters[i].endTime != end {
                chapters[i].endTime = end
                didChange = true
            }
        }
        if didChange {
            episode.refresh.toggle()
            modelContext.saveIfNeeded()
        }
        return didChange
    }

    private func isGeneratedAdvertisementChapter(_ chapter: Marker) -> Bool {
        guard chapter.type == .ai, chapter.end != nil else { return false }
        return chapter.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("Advertisement") == .orderedSame
    }
    
    
    
    /// The advertised transcript file to fetch, by format preference.
    ///
    /// Preference order wins over feed order: a feed listing a plain-text
    /// transcript before its VTT used to get the untimed text file, which
    /// decodes to no lines, so the episode never had a transcript (#520).
    nonisolated static func bestExternalFile(
        in files: [ExternalFile],
        preferredTypes: [String] = [
            "text/vtt",
            "text/webvtt",
            "application/vtt",
            "application/x-subrip",
            "text/srt",
            "application/json",
            "text/json",
            "text/plain"
        ]
    ) -> ExternalFile? {
        // 1) Declared fileType, most preferred format first (e.g. "text/vtt")
        for preferred in preferredTypes {
            if let match = files.first(where: { $0.fileType?.lowercased().contains(preferred) == true }) {
                return match
            }
        }

        // 2) URL extension contains "vtt" (or "srt" as a fallback)
        if let vttByExt = files.first(where: { URL(string: $0.url)?.pathExtension.lowercased() == "vtt" }) {
            return vttByExt
        }
        if let srtByExt = files.first(where: { URL(string: $0.url)?.pathExtension.lowercased() == "srt" }) {
            return srtByExt
        }
        if let jsonByExt = files.first(where: { URL(string: $0.url)?.pathExtension.lowercased() == "json" }) {
            return jsonByExt
        }

        // 3) Otherwise fall back to the first file
        return files.first
    }
    
    
    enum TranscriptError: LocalizedError {
        case transcriptionExists
        case noTranscriptFileFound
        case episodeNotFound
        case decodingFailed

        var errorDescription: String? {
            switch self {
            case .transcriptionExists:
                return String(localized: "This episode already has transcript lines.")
            case .noTranscriptFileFound:
                return String(localized: "No supported transcript file was found for this episode.")
            case .episodeNotFound:
                return String(localized: "The episode could not be found.")
            case .decodingFailed:
                return String(localized: "The transcript file could not be downloaded or decoded.")
            }
        }
    }
    
    /// Fetches the publisher transcript the feed advertises when nothing is
    /// stored yet. Until now this only happened after the audio download
    /// finished, so a streamed episode never had its transcript: no inline
    /// toggle, an empty Transcript tab. Only the small text file is fetched;
    /// the Transcriptions setting and an existing transcript still win.
    /// - Returns: true when transcript lines were saved.
    func fetchAdvertisedTranscriptIfNeeded(episodeURL: URL) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              episode.externalFiles.contains(where: { $0.category == .transcript }) else { return false }
        do {
            try await downloadTranscript(episode.persistentModelID)
            return true
        } catch {
            return false
        }
    }

    func downloadTranscript(_ episodeID: PersistentIdentifier, manuallyRequested: Bool = false) async throws {
        print("downloading transcript")
        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        if manuallyRequested == false, await settingsActor.getTranscriptionsEnabled() == false {
            throw TranscriptError.noTranscriptFileFound
        }

        guard let episode: Episode = modelContext.existingModel(for: episodeID) else {
            throw TranscriptError.episodeNotFound }

        guard episode.transcriptLines == nil || episode.transcriptLines == [] else {
            throw TranscriptError.transcriptionExists }
        if manuallyRequested == false, StoreRuntimeProjection.isLibraryBackfillPending {
            throw TranscriptError.transcriptionExists
        }
        

        if let transcriptfile = Self.bestExternalFile(
            in: episode.externalFiles.filter { $0.category == .transcript },
            preferredTypes: [
                "text/vtt",
                "text/webvtt",
                "application/vtt",
                "application/x-subrip",
                "text/srt",
                "application/json",
                "text/json",
                "text/plain"
            ]
        ) {
            if let url = URL(string: transcriptfile.url) {
                let transcription = await downloadAndParseStringFile(
                    url: url,
                    profile: accessProfile(for: episode)
                )
                if let transcription {
                    let snapshots = decodeTranscriptSnapshots(transcription)
                    // An empty decode is a failure, not an empty transcript:
                    // callers fall back (for example to on-device transcription).
                    guard snapshots.isEmpty == false else { throw TranscriptError.decodingFailed }
                    // The episode is taken from the store again: the download
                    // above may have outlived it.
                    guard let episode: Episode = modelContext.existingModel(for: episodeID) else {
                        throw TranscriptError.episodeNotFound
                    }
                    try await replaceTranscriptLines(for: episode, with: snapshots, source: .publisher)
                    episode.refresh.toggle()
                    if let episodeURL = episode.url {
                        await finalizeTranscriptChapters(for: episodeURL)
                    }
                    return
                }else{
                    throw TranscriptError.decodingFailed
                }
                
            }else{
                throw TranscriptError.noTranscriptFileFound
            }
        }else{
            throw TranscriptError.noTranscriptFileFound
        }
        
    }
    
    // Inside EpisodeActor
    func setTranscript(for episodeURL: URL, lines: [TranscriptLineAndTime]) async throws {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        let snapshots = lines.map {
            TranscriptLineSnapshot(
                speaker: $0.speaker,
                text: $0.text,
                startTime: $0.startTime,
                endTime: $0.endTime,
                timedSpans: $0.timedSpans,
                generatedMediaFingerprint: $0.generatedMediaFingerprint
            )
        }
        try await replaceTranscriptLines(
            for: episode,
            with: snapshots,
            source: lines.first?.transcriptSource ?? .unknown
        )
        episode.refresh.toggle()
        await finalizeTranscriptChapters(for: episodeURL)
    }
    
    
    // EpisodeActor.swift additions

    // 1) Snapshot-only getter for local file URL and (optional) language string
    func episodeLocalFileAndLanguage(for episodeURL: URL) async -> (URL, String?)? {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              let local = episode.localFile else { return nil }
        return (local, episode.podcast?.language)
    }

    func transcriptionSnapshot(for episodeURL: URL) async -> TranscriptionEpisodeSnapshot? {
        guard let episode = await fetchEpisode(byURL: episodeURL),
              let localFile = episode.localFile,
              FileManager.default.fileExists(atPath: localFile.path) else { return nil }

        return TranscriptionEpisodeSnapshot(
            episodeURL: episodeURL,
            episodeTitle: episode.title,
            podcastTitle: episode.displayPodcastTitle,
            audioDuration: episode.duration ?? 0,
            localFile: localFile,
            language: episode.podcast?.language
        )
    }

    func transcriptSynchronizationInput(for episodeURL: URL) async -> TranscriptSynchronizationInput? {
        await transcriptSynchronizationInputResult(for: episodeURL).input
    }

    /// Like `transcriptSynchronizationInput(for:)`, but reports why no input
    /// is available so callers can cache stable absence and back off from
    /// transient fetch failures instead of re-reading every tick (#547).
    func transcriptSynchronizationInputResult(for episodeURL: URL) async -> TranscriptSynchronizationInputResult {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return .unavailable(.episodeMissing) }
        guard let localMediaURL = episode.localFile,
              FileManager.default.fileExists(atPath: localMediaURL.path) else {
            return .unavailable(.missingLocalMedia)
        }

        let episodePersistentID = episode.persistentModelID
        let descriptor = FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { line in
                line.episode?.persistentModelID == episodePersistentID
            },
            sortBy: [SortDescriptor(\.startTime)]
        )
        let lines: [TranscriptLineAndTime]
        do {
            lines = try modelContext.fetch(descriptor)
        } catch {
            return .unavailable(.fetchFailed)
        }
        guard lines.count >= 3 else { return .unavailable(.insufficientPublisherLines) }
        guard lines.allSatisfy({ $0.transcriptSource == .publisher }) else {
            return .unavailable(.nonPublisherLines)
        }

        // Candidates and revision come from the same canonical document the
        // transcript UI shows (#492). Hashing the raw stored lines instead
        // included blank lines and SQLite tie order, so the revisions differed
        // and cached word timing never reached playback highlighting.
        let sources = lines.map {
            TranscriptSegmentSource(id: $0.id, speaker: $0.speaker, text: $0.text, startTime: $0.startTime,
                                    endTime: $0.endTime, sourceRawValue: $0.sourceRawValue, timedSpans: $0.timedSpans)
        }
        guard let document = TranscriptDocumentSnapshot.resolve(
                episodeID: episode.stableEpisodeIdentity.key, storedLines: sources
              ),
              document.source == .publisher, document.lines.count >= 3,
              let revision = document.timingRevision else { return .unavailable(.invalidDocument) }
        let candidates = document.lines.map {
            TranscriptAlignmentCandidate(
                id: $0.id.uuidString,
                transcriptTime: $0.startTime,
                text: $0.text,
                source: $0.sourceRawValue.flatMap(CachedTranscriptSource.init(rawValue:)),
                endTime: $0.endTime,
                timedSpans: $0.timedSpans
            )
        }

        return .available(TranscriptSynchronizationInput(
            episodeID: episode.stableEpisodeIdentity.key,
            episodeURL: episodeURL,
            localMediaURL: localMediaURL,
            language: episode.podcast?.language,
            transcriptRevision: revision,
            candidates: candidates
        ))
    }

    func transcriptSynchronizationRevision(for episodeURL: URL) async -> String? {
        await transcriptSynchronizationInput(for: episodeURL)?.transcriptRevision
    }

    func clipTranscriptSnapshot(for episodeURL: URL) async -> ClipTranscriptSnapshot? {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return nil }
        let episodeID = episode.persistentModelID
        let descriptor = FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { $0.episode?.persistentModelID == episodeID },
            sortBy: [SortDescriptor(\.startTime)]
        )
        guard let lines = try? modelContext.fetch(descriptor) else { return nil }
        if lines.isEmpty {
            guard let data = episode.liveTranscriptData,
                  let state = try? JSONDecoder().decode(LiveTranscriptState.self, from: data),
                  !state.cues.isEmpty else { return nil }
            return ClipTranscriptSnapshot(
                episodeID: episode.stableEpisodeIdentity.key,
                origin: .generated(mediaFingerprint: state.mediaFingerprint),
                lines: state.cues.map {
                    TranscriptSegmentSource(id: $0.id, text: $0.text, startTime: $0.start,
                                            endTime: $0.end, timedSpans: $0.spans)
                },
                coverage: state.coverage
            )
        }
        let origin: ClipTranscriptSnapshot.Origin
        if lines.allSatisfy({ $0.transcriptSource == .publisher }) {
            let candidates = lines.map {
                TranscriptAlignmentCandidate(id: $0.id.uuidString, transcriptTime: $0.startTime,
                    text: $0.text, source: $0.transcriptSource, endTime: $0.endTime, timedSpans: $0.timedSpans)
            }
            guard let revision = TranscriptSynchronizationRevision.make(candidates: candidates) else { return nil }
            origin = .publisher(revision: revision)
        } else {
            guard lines.allSatisfy({ $0.transcriptSource == .localAI || $0.transcriptSource == .ai }),
                  let fingerprint = lines.first?.generatedMediaFingerprint, !fingerprint.isEmpty,
                  lines.allSatisfy({ $0.generatedMediaFingerprint == fingerprint }) else { return nil }
            origin = .generated(mediaFingerprint: fingerprint)
        }
        return ClipTranscriptSnapshot(
            episodeID: episode.stableEpisodeIdentity.key, origin: origin,
            lines: lines.map {
                TranscriptSegmentSource(id: $0.id, speaker: $0.speaker, text: $0.text,
                    startTime: $0.startTime, endTime: $0.endTime, timedSpans: $0.timedSpans)
            }
        )
    }

    @discardableResult
    func updateTranscriptGapChapters(
        for episodeURL: URL,
        gaps: [TranscriptAudioGap],
        audioVariantID: String
    ) async -> Bool {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return false }
        let replacementChapters = gaps.compactMap { gap -> Marker? in
            guard gap.audioStart.isFinite,
                  gap.audioEnd.isFinite,
                  gap.audioStart >= 0,
                  gap.audioEnd > gap.audioStart else { return nil }
            let marker = Marker(
                start: gap.audioStart,
                title: Marker.transcriptGapTitle(for: gap),
                type: .transcriptGap,
                duration: gap.audioEnd - gap.audioStart
            )
            marker.analysisVariantID = audioVariantID
            return marker
        }
        let existing = (episode.chapters ?? []).filter { $0.type == .transcriptGap }
        let existingIdentity = Set(existing.map(EpisodeChapterMerger.identity))
        let replacementIdentity = Set(replacementChapters.map(EpisodeChapterMerger.identity))
        guard existingIdentity != replacementIdentity else { return false }
        EpisodeChapterMerger.replaceChapters(
            on: episode,
            replacingTypes: [.transcriptGap],
            with: replacementChapters
        )
        episode.refresh.toggle()
        modelContext.saveIfNeeded()
        return true
    }

    // 2) Attach a TranscriptionItem to the Episode safely
    @MainActor
    func attachTranscriptionItem(_ item: TranscriptionItem, to episodeURL: URL) async {
        // Hop back into EpisodeActor isolation to fetch and mutate the model
        await self._attachTranscriptionItem(item, to: episodeURL)
    }

    // Private actor-isolated worker
    private func _attachTranscriptionItem(_ item: TranscriptionItem, to episodeURL: URL) async {
        guard let episode = await fetchEpisode(byURL: episodeURL) else { return }
        episode.transcriptionItem = item
        modelContext.saveIfNeeded()
    }

    // 3) Decode VTT and persist transcript lines inside EpisodeActor
    func decodeAndSetTranscript(
        for episodeURL: URL,
        vtt: String
    ) async throws -> [TranscriptLineSnapshot] {
        print("decoding vtt")
        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            throw TranscriptError.episodeNotFound
        }
        let snapshots = decodeTranscriptSnapshots(vtt)
        try await replaceTranscriptLines(for: episode, with: snapshots, source: .localAI)
        episode.refresh.toggle()
        return snapshots
    }

    func setGeneratedTranscript(for episodeURL: URL, lines: [TranscriptLineSnapshot]) async throws {
        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            throw TranscriptError.episodeNotFound
        }
        // Publisher wording is the canonical document. A late local Speech job
        // may finish after a feed refresh, but it must never replace that text.
        // Use a bounded fetch instead of materializing the transcript relationship.
        let episodeID = episode.persistentModelID
        let generatedRawValue: String? = CachedTranscriptSource.ai.rawValue
        let liveRawValue: String? = CachedTranscriptSource.localAI.rawValue
        var publisherDescriptor = FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { line in
                line.episode?.persistentModelID == episodeID
                    && line.sourceRawValue != generatedRawValue
                    && line.sourceRawValue != liveRawValue
            }
        )
        publisherDescriptor.fetchLimit = 1
        if try modelContext.fetch(publisherDescriptor).isEmpty == false {
            return
        }
        try await replaceTranscriptLines(for: episode, with: lines, source: .localAI)
        episode.refresh.toggle()
    }

    private func replaceTranscriptLines(
        for episode: Episode,
        with snapshots: [TranscriptLineSnapshot],
        source: CachedTranscriptSource
    ) async throws {
        let episodeID = episode.persistentModelID
        try Task.checkCancellation()

        // The deletions and the insertions are one commit, with no cancellation
        // point in between: the episode has either its old transcript or its new
        // one, never an empty or truncated one.
        //
        // Do not touch episode.transcriptLines here. Reading or assigning the
        // relationship materializes the entire old/new graph and was the direct
        // cause of the 1.8 GB CPU-kill report. Delete through a fetch instead.
        do {
            let existing = try modelContext.fetch(FetchDescriptor<TranscriptLineAndTime>(
                predicate: #Predicate { line in
                    line.episode?.persistentModelID == episodeID
                }
            ))
            for line in existing {
                modelContext.delete(line)
            }
            for snapshot in snapshots {
                let line = TranscriptLineAndTime(
                    speaker: snapshot.speaker,
                    text: snapshot.text,
                    startTime: snapshot.startTime,
                    endTime: snapshot.endTime,
                    source: source,
                    timedSpans: snapshot.timedSpans,
                    generatedMediaFingerprint: snapshot.generatedMediaFingerprint
                )
                // Insert first so SwiftData uses managed backing storage for the inverse
                // relationship update. Setting the relationship on an uninserted model
                // repeatedly copied the growing Episode.transcriptLines graph (O(n²)).
                modelContext.insert(line)
                line.episode = episode
            }
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }

        NotificationCenter.default.post(
            name: .transcriptContentDidChange,
            object: nil,
            userInfo: episode.url.map { [PublisherTimingEvidenceLoader.episodeURLKey: $0] }
        )
#if canImport(UIKit)
        if source == .publisher, let episodeURL = episode.url, episode.localFile != nil {
            await AppDelegate.enqueuePublisherTranscriptSynchronization(for: episodeURL)
        }
#endif
    }

    func transcriptLineCount() async -> Int {
        let lines = (try? modelContext.fetchCount(FetchDescriptor<TranscriptLineAndTime>())) ?? 0
        let partialEpisodes = (try? modelContext.fetchCount(FetchDescriptor<Episode>(
            predicate: #Predicate { $0.liveTranscriptData != nil }
        ))) ?? 0
        return lines + partialEpisodes
    }

#if DEBUG
    func deleteTranscript(for episodeURL: URL) async throws {
        if await LiveTranscriptController.shared.episodeURL == episodeURL {
            await LiveTranscriptController.shared.stopAndWait()
        }
        await LiveTranscriptController.shared.discardPendingSaves(for: episodeURL)
        // The singleton is initialized from the app's main-actor model container.
        // Resolve it on the main actor before crossing to this model actor; accessing
        // it here can be its first initialization and trips MainActor.assumeIsolated.
        let transcriptionManager = await MainActor.run { TranscriptionManager.shared }
        await transcriptionManager.clearTranscriptionState(for: episodeURL)

        guard let episode = await fetchEpisode(byURL: episodeURL) else {
            throw TranscriptError.episodeNotFound
        }

        let identity = episode.stableEpisodeIdentity
        try Task.checkCancellation()

        // Detaching the relationship is sufficient to make the episode eligible for
        // transcription again. Deleting every line individually updates the inverse
        // relationship once per row and becomes quadratic for long transcripts.
        episode.transcriptLines = nil
        episode.liveTranscriptData = nil

        let recordDescriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { record in
                record.episodeURL == episodeURL
            }
        )
        for record in try modelContext.fetch(recordDescriptor) {
            modelContext.delete(record)
        }
        try modelContext.save()
        episode.refresh.toggle()
        NotificationCenter.default.post(
            name: .transcriptContentDidChange,
            object: nil,
            userInfo: [PublisherTimingEvidenceLoader.episodeURLKey: episodeURL]
        )

        if StoreSplitCacheAIContentMigration.isComplete == false,
           let cacheContainer = await preparedCacheContainer() {
            await StoreSplitAIContentSyncWriter(modelContainer: cacheContainer)
                .tombstoneTranscripts(identities: [identity])
        }
    }
#endif

    @discardableResult
    func deleteAllTranscriptLines() async -> Int {
        await LiveTranscriptController.shared.stopAndWait()
        await LiveTranscriptController.shared.discardPendingSaves(for: nil)
        let lines = (try? modelContext.fetch(FetchDescriptor<TranscriptLineAndTime>())) ?? []
        let episodes = (try? modelContext.fetch(FetchDescriptor<Episode>())) ?? []
        let liveCount = episodes.compactMap(\.liveTranscriptData).reduce(0) { count, data in
            count + ((try? JSONDecoder().decode(LiveTranscriptState.self, from: data).cues.count) ?? 0)
        }
        guard !lines.isEmpty || episodes.contains(where: { $0.liveTranscriptData != nil }) else { return 0 }
        let generatedEpisodeURLs = Set(
            ((try? modelContext.fetch(FetchDescriptor<TranscriptionRecord>())) ?? [])
                .compactMap(\.episodeURL)
        )
        let generatedIdentities = episodes.compactMap { episode -> EpisodeStableIdentity? in
            guard let episodeURL = episode.url,
                  generatedEpisodeURLs.contains(episodeURL),
                  episode.transcriptLines?.isEmpty == false else {
                return nil
            }
            return episode.stableEpisodeIdentity
        }
        for episode in episodes where episode.transcriptLines?.isEmpty == false || episode.liveTranscriptData != nil {
            episode.transcriptLines = nil
            episode.liveTranscriptData = nil
            episode.refresh.toggle()
        }

        for line in lines {
            modelContext.delete(line)
        }

        modelContext.saveIfNeeded()
        NotificationCenter.default.post(name: .transcriptContentDidChange, object: nil)
        if generatedIdentities.isEmpty == false,
           StoreSplitCacheAIContentMigration.isComplete == false,
           let cacheContainer = await preparedCacheContainer() {
            let writer = StoreSplitAIContentSyncWriter(
                modelContainer: cacheContainer
            )
            await writer.tombstoneTranscripts(identities: generatedIdentities)
        }
        WatchSyncCoordinator.refreshSoon()
        return lines.count + liveCount
    }

    func saveTranscriptionRecord(
        for snapshot: TranscriptionEpisodeSnapshot,
        localeIdentifier: String,
        startedAt: Date,
        finishedAt: Date
    ) async {
        let record = TranscriptionRecord(
            episodeURL: snapshot.episodeURL,
            episodeTitle: snapshot.episodeTitle,
            podcastTitle: snapshot.podcastTitle,
            localeIdentifier: localeIdentifier,
            startedAt: startedAt,
            finishedAt: finishedAt,
            audioDuration: snapshot.audioDuration
        )
        modelContext.insert(record)
        modelContext.saveIfNeeded()
        guard await fetchEpisode(byURL: snapshot.episodeURL) != nil else {
            return
        }
    }

    private func preparedUserStateContainer() async -> ModelContainer? {
        await ModelContainerManager.shared.prepareSplitStores()
        return await MainActor.run {
            ModelContainerManager.shared.preparedUserStateContainer
        }
    }

    private func preparedCacheContainer() async -> ModelContainer? {
        await ModelContainerManager.shared.prepareSplitStores()
        return await MainActor.run {
            ModelContainerManager.shared.preparedCacheContainer
        }
    }

    
    
    
    private func accessProfile(for episode: Episode) -> PodcastAccessProfile? {
        guard let metadata = episode.podcast?.metaData,
              let id = metadata.accessProfileID,
              let rawKind = metadata.accessKindRawValue,
              let kind = PodcastAccessKind(rawValue: rawKind),
              let feedURL = episode.podcast?.feed else { return nil }
        return PodcastAccessProfile(
            id: id,
            kind: kind,
            resourceURL: feedURL,
            providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        )
    }

    private func downloadAndParseStringFile(
        url: URL,
        profile: PodcastAccessProfile? = nil
    ) async -> String?{
        print("downloadAndParseStringFile called with: \(url.redactedPodcastURLString)")
        var stringURL = url
        do{
            let status = try await stringURL.status(profile: profile)
            switch status?.statusCode {
            case 200:
                break
            case 404:
                return nil
            case 410:
                if let newURL = status?.newURL{
                    stringURL = newURL
                }else{
                   break
                }
            default:
               break
            }
            do{
                let (data, _) = try await PodcastHTTPClient.shared.data(for: stringURL, profile: profile, purpose: .transcript)
                return String(decoding: data, as: UTF8.self)
            }catch{
                return nil
            }
        }catch {
            return nil
        }
    }
}

private struct SendableChapterData: Sendable {
    let title: String
    let start: Double
    let duration: Double?
    let imageData: Data?
}

struct ChapterImageMaintenanceResult: Sendable {
    var optimizedImageCount: Int = 0
    var optimizedBytesSaved: Int64 = 0
    var restoredImageCount: Int = 0
    var examinedImageCount: Int = 0
    var savedBatchCount: Int = 0
    var wasCancelled = false

    var hasChanges: Bool {
        optimizedImageCount > 0 || optimizedBytesSaved > 0 || restoredImageCount > 0
    }
}

struct TranscriptionEpisodeSnapshot: Sendable {
    let episodeURL: URL
    let episodeTitle: String
    let podcastTitle: String?
    let audioDuration: Double
    let localFile: URL
    let language: String?
}

private struct AudioFormatInfo: Sendable {
    let formatID: AudioFormatID
}

private struct SendableChapterSourceData: Sendable {
    let title: String
    let start: Double
    let type: MarkerType
    let imageURL: URL?
    let imageData: Data?
}

private struct ChapterExternalFileSnapshot: Sendable {
    let urlString: String
    let fileType: String?
    let profile: PodcastAccessProfile?
}

private struct StoredChapterImageSnapshot: Sendable {
    let title: String
    let start: Double
    let type: MarkerType
    let imageURL: URL?
}

private struct EpisodeChapterSourceSnapshot: Sendable {
    let remoteURL: URL?
    let localFile: URL?
    let chapterFiles: [ChapterExternalFileSnapshot]
    let chapterImages: [StoredChapterImageSnapshot]
    var profile: PodcastAccessProfile? {
        chapterFiles.first?.profile
    }
}

private enum ChapterImageStorageConfiguration {
    static let compactMaxPixelSize: CGFloat = 240
    static let jpegQuality: CGFloat = 0.62
    static let compactionBatchSize = 20
    static let minimumCandidateBytes = 30 * 1024
    static let minimumRestoreByteGain = 4 * 1024
    static let minimumRestorePixelGain: CGFloat = 24
    static let mpeg4Extensions: Set<String> = ["m4a", "m4b", "mp4"]
}

fileprivate func parseMP3Chapters(from chapters: [String: Any]) -> [Marker]? {
    guard let chaptersDict = chapters["Chapters"] as? [String: Any] else {
        return nil
    }

    let parsedChapters = chaptersDict.compactMap { elementID, value -> Marker? in
        guard let chapterData = value as? [String: Any] else {
            return nil
        }

        let chapter = Marker()
        chapter.title = chapterTitle(from: chapterData, fallback: elementID)
        chapter.start = chapterData["startTime"] as? Double ?? 0
        chapter.duration = (chapterData["endTime"] as? Double ?? 0) - (chapter.start ?? 0)
        chapter.type = .mp3
        if let imageData = (chapterData["APIC"] as? [String: Any])?["Data"] as? Data {
            chapter.imageData = imageData
        }
        return chapter
    }

    return parsedChapters.sorted { ($0.start ?? 0) < ($1.start ?? 0) }
}

fileprivate func chapterTitle(from chapterData: [String: Any], fallback elementID: String) -> String {
    let titleCandidates = [
        chapterData["TIT2"],
        chapterData["Title"],
        chapterData["TIT3"],
        chapterData["TIT1"]
    ]

    for candidate in titleCandidates {
        if let title = firstNonEmptyString(in: candidate) {
            return title
        }
    }

    return elementID
}

fileprivate func firstNonEmptyString(in value: Any?) -> String? {
    if let string = value as? String {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    if let strings = value as? [String] {
        return strings.lazy.compactMap { firstNonEmptyString(in: $0) }.first
    }

    if let values = value as? [Any] {
        return values.lazy.compactMap { firstNonEmptyString(in: $0) }.first
    }

    if let dictionary = value as? [String: Any] {
        let nestedCandidates = [
            dictionary["Value"],
            dictionary["Title"],
            dictionary["Description"],
            dictionary["Text"],
            dictionary["rawText"]
        ]

        for candidate in nestedCandidates {
            if let string = firstNonEmptyString(in: candidate) {
                return string
            }
        }
    }

    return nil
}

enum ChapterSourcePolicy {
    /// A usable chapter list needs at least two timestamps.
    static func mayContainChapterTimecodes(_ text: String) -> Bool {
        text.matches(of: /\b\d{1,2}:\d{2}\b/).count >= 2
    }

    static func shouldExtractShownotes(from chapters: [Marker]) -> Bool {
        let timelineChapters = chapters.filter { $0.type != .soundbite }
        guard timelineChapters.isEmpty == false else { return true }

        // Publisher timestamps in the shownotes are preferable to locally
        // generated transcript chapters. Re-check shownotes when AI is the only
        // timeline source so a later feed refresh can promote those timestamps.
        if timelineChapters.allSatisfy({ $0.type == .ai || $0.type == .extracted }),
           timelineChapters.contains(where: { $0.type == .ai }) {
            return true
        }

        guard timelineChapters.allSatisfy({ $0.type == .extracted }) else { return false }
        return Set(timelineChapters.compactMap(\.start)).count < 2
    }

    static func shouldGenerateTranscriptChapters(from chapters: [Marker]) -> Bool {
        let timelineChapters = chapters.filter { $0.type != .soundbite }
        guard timelineChapters.isEmpty == false else { return true }

        // Do not overwrite a valid publisher timestamp list with a usually
        // smaller, locally generated set. Invalid legacy extractions still fall
        // through so transcript generation can repair them.
        let extractedStartTimes = Set(
            timelineChapters
                .filter { $0.type == .extracted }
                .compactMap(\.start)
        )
        return extractedStartTimes.count < 2
            && timelineChapters.allSatisfy { $0.type == .extracted || $0.type == .ai }
    }
}

enum ChapterExtractionHooks {
    nonisolated(unsafe) static var loadLocalMP3Chapters: (URL) async -> [Marker] = { url in
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }

        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            let headerData = try handle.read(upToCount: 10) ?? Data()
            guard headerData.count >= 3,
                  let id3Identifier = String(data: headerData.prefix(3), encoding: .utf8),
                  id3Identifier == "ID3" else {
                return []
            }

            guard let mp3Reader = mp3ChapterReader(with: url) else { return [] }
            return parseMP3Chapters(from: mp3Reader.getID3Dict()) ?? []
        } catch {
            return []
        }
    }

    /// Embedded chapters of a remote episode, read with byte-range requests:
    /// ID3 for MP3 and AVFoundation for MPEG-4. The file's first bytes decide
    /// the format, so extensionless or mislabelled enclosure URLs work too.
    nonisolated(unsafe) static var loadRemoteEmbeddedChapters: (URL, PodcastAccessProfile?) async -> [Marker] = { url, profile in
        let outcome: RemoteChapterOutcome
        var chapters: [Marker] = []
        do {
            let isMPEG4 = ChapterImageStorageConfiguration.mpeg4Extensions.contains(url.pathExtension.lowercased())
            let probe: RemoteMediaProbe = isMPEG4
                ? .mpeg4
                : try await RemoteEmbeddedChapterLoader.probe(url, profile: profile)
            switch probe {
            case .id3Tag(let tag):
                chapters = mp3ChapterReader(fromData: tag)
                    .flatMap { parseMP3Chapters(from: $0.getID3Dict()) } ?? []
                outcome = chapters.isEmpty
                    ? .noEmbeddedChapters(format: .mp3)
                    : .success(format: .mp3, chapterCount: chapters.count, bytes: tag.count)
            case .mpeg4:
                let chapterData = try await MetadataLoader.loadChapters(from: url, profile: profile)
                chapters = mpeg4Markers(from: chapterData)
                outcome = chapters.isEmpty
                    ? .noEmbeddedChapters(format: .mpeg4)
                    : .success(format: .mpeg4, chapterCount: chapters.count, bytes: 0)
            case .untaggedAudio:
                outcome = .noEmbeddedChapters(format: .mp3)
            }
        } catch {
            outcome = RemoteChapterOutcome.classify(error)
        }
        await RemoteEmbeddedChapterLoader.record(outcome, for: url)
        return chapters
    }

    nonisolated(unsafe) static var loadM4AChapters: (URL, PodcastAccessProfile?) async -> [Marker] = { url, profile in
        guard let chapterData = try? await MetadataLoader.loadChapters(from: url, profile: profile) else {
            return []
        }
        return mpeg4Markers(from: chapterData)
    }

    private static func mpeg4Markers(from chapterData: [SendableChapterData]) -> [Marker] {
        chapterData.map { data in
            let chapter = Marker()
            chapter.title = data.title
            chapter.start = data.start
            chapter.duration = data.duration
            chapter.type = .mp4
            chapter.imageData = data.imageData
            return chapter
        }
    }
}

private struct MetadataLoader {
    static func loadChapters(
        from url: URL,
        profile: PodcastAccessProfile? = nil
    ) async throws -> [SendableChapterData] {
        let asset = try authorizedAsset(for: url, profile: profile)
        let metadata = try await asset.load(.metadata)
        guard !metadata.isEmpty else { return [] }
        
        let languages = Locale.preferredLanguages
        let chapterMetadataGroups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages)
        
        var chapters: [SendableChapterData] = []
        
        for group in chapterMetadataGroups {
            guard let titleItem = group.items.first(where: { $0.commonKey == .commonKeyTitle }),
                  let title = try? await titleItem.load(.value) as? String else {
                continue
            }
            
            let artworkData = try? await group.items.first(where: { $0.commonKey == .commonKeyArtwork })?.load(.value) as? Data
            
            let timeRange = group.timeRange
            let start = timeRange.start.seconds
            let duration = timeRange.duration.seconds
            
            let correctedStart = (start.isNaN || start < 0) ? 0 : start
            let correctedDuration = (duration.isNaN || duration < 0) ? nil : duration
            
            let chapter = SendableChapterData(
                title: title,
                start: correctedStart,
                duration: correctedDuration,
                imageData: artworkData
            )
            chapters.append(chapter)
        }
        
        return chapters
    }

    static func getAudioFormat(
        from url: URL,
        profile: PodcastAccessProfile? = nil
    ) async throws -> AudioFormatInfo? {
        let asset = try authorizedAsset(for: url, profile: profile)
        
        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
           let audioTrack = audioTracks.first,
           let formatDescriptions = try? await audioTrack.load(.formatDescriptions) {
            
            for formatDescription in formatDescriptions {
                guard let audioStreamBasicDescription = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
                    continue
                }
                
                let audioFormatID = audioStreamBasicDescription.pointee.mFormatID
                return AudioFormatInfo(formatID: audioFormatID)
            }
        }
        return nil
    }

    private static func authorizedAsset(
        for url: URL,
        profile: PodcastAccessProfile?
    ) throws -> AVURLAsset {
        guard url.isFileURL == false else { return AVURLAsset(url: url) }
        let protectedURL = try PodcastNetworkPrivacyPolicy.wireURL(for: url, purpose: .chapter)
        guard let profile else { return AVURLAsset(url: protectedURL) }
        let request = try PodcastAccessResolver().request(for: protectedURL, profile: profile)
        var options: [String: Any] = [:]
        if let authorization = request.value(forHTTPHeaderField: "Authorization") {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": authorization]
        }
        options["AVURLAssetHTTPUserAgentKey"] = "UpNext/1.0"
        return AVURLAsset(url: request.url ?? protectedURL, options: options)
    }
}

private struct JSONChapterList: Decodable {
    let version: String?
    let chapters: [JSONChapter]
}

private struct JSONChapter: Decodable {
    let startTime: Double
    let title: String
    let img: String?
    let url: String?
}
