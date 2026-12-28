import Foundation
import SwiftData

enum TranscriptSearchScope: Hashable, Sendable {
    case episode(String)
    case podcast(String)
    case library
}

struct TranscriptPageRequest: Sendable {
    let query: String
    let scope: TranscriptSearchScope
    let libraryScope: LibrarySearchScope
    let cursor: TranscriptSearchCursor?
    let limit: Int

    init(
        query: String,
        scope: TranscriptSearchScope,
        libraryScope: LibrarySearchScope = .all,
        cursor: TranscriptSearchCursor? = nil,
        limit: Int = 50
    ) {
        self.query = query
        self.scope = scope
        self.libraryScope = libraryScope
        self.cursor = cursor
        self.limit = max(1, min(limit, 250))
    }
}

/// Where the next page starts. Episodes are consumed newest first (undated
/// last) using the publish date as a key, so newly imported episodes neither
/// duplicate nor hide results of a running search.
struct TranscriptSearchCursor: Sendable, Hashable {
    fileprivate enum Stream: Sendable, Hashable {
        case library
        case podcast(PersistentIdentifier)
        case episode(PersistentIdentifier)
    }

    /// Last passage returned from an episode that has more matches.
    fileprivate struct Position: Sendable, Hashable {
        let episodeID: PersistentIdentifier
        let startTime: TimeInterval
        let passageID: String
    }

    fileprivate var streams: [Stream]
    fileprivate var streamIndex = 0
    fileprivate var undated = false
    fileprivate var date = Date.distantFuture
    /// Episodes already consumed at `date` (or in the undated phase).
    fileprivate var consumed = 0
    fileprivate var position: Position?

    fileprivate var stream: Stream? {
        streams.indices.contains(streamIndex) ? streams[streamIndex] : nil
    }

    fileprivate mutating func consumeEpisode(publishDate: Date?) {
        position = nil
        if case .episode = stream {
            consumed += 1
        } else if undated == false, let publishDate, publishDate != date {
            date = publishDate
            consumed = 1
        } else {
            consumed += 1
        }
    }

    fileprivate mutating func finishPhase() {
        if case .episode = stream {
            streamIndex += 1
        } else if undated {
            streamIndex += 1
            undated = false
            date = .distantFuture
        } else {
            undated = true
        }
        consumed = 0
        position = nil
    }
}

struct TranscriptSearchPassage: Identifiable, Hashable, Sendable {
    /// Transcript line or live cue UUID.
    let id: String
    let podcast: SearchPodcastSummary
    let episode: SearchEpisodeSummary
    let text: String
    let snippet: SearchSnippet
    let quality: SearchMatchQuality
    let speaker: String?
    let startTime: TimeInterval
    let endTime: TimeInterval?
}

/// Ordered by episode (newest first), then time. A page may hold fewer than
/// the requested passages, even none, and still have a continuation.
struct TranscriptSearchPage: Sendable {
    let passages: [TranscriptSearchPassage]
    let next: TranscriptSearchCursor?
}

enum TranscriptSearchError: LocalizedError {
    case invalidQuery

    var errorDescription: String? {
        switch self {
        case .invalidQuery:
            return String(localized: "Enter a word or phrase to search transcripts.")
        }
    }
}

protocol TranscriptSearching: Sendable {
    func page(_ request: TranscriptPageRequest) async throws -> TranscriptSearchPage
    func hasSearchableTranscripts(in scope: TranscriptSearchScope) async throws -> Bool
}

/// Queries canonical SwiftData transcript lines directly. This actor returns
/// immutable snapshots and never creates a second persisted copy of transcript
/// text for search.
@ModelActor
actor TranscriptSearchActor: TranscriptSearching {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "TranscriptSearchActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    private struct Candidate {
        let id: String
        let text: String
        let speaker: String?
        let startTime: TimeInterval
        let endTime: TimeInterval?
    }

    private static let episodeBatchSize = 40
    private static let episodesPerPage = 500
    private static let pageTimeBudget = Duration.milliseconds(200)

    /// The model context belongs to the thread that creates it, so UI callers
    /// use this to keep searching off the main actor.
    static func make(modelContainer: ModelContainer) async -> TranscriptSearchActor {
        await Task.detached { TranscriptSearchActor(modelContainer: modelContainer) }.value
    }

    /// Lines are only indexed by their episode, so a library-wide sort by time
    /// would scan and sort every line. Instead episodes are walked newest first
    /// with one indexed query each, and the page ends after a bounded amount of
    /// work so that results appear progressively.
    func page(_ request: TranscriptPageRequest) async throws -> TranscriptSearchPage {
        guard let matcher = SearchTextMatcher(query: request.query) else {
            throw TranscriptSearchError.invalidQuery
        }
        try Task.checkCancellation()

        var cursor = try request.cursor ?? TranscriptSearchCursor(streams: streams(for: request.scope))
        var passages: [TranscriptSearchPassage] = []
        var examined = 0
        let clock = ContinuousClock()
        let deadline = clock.now + Self.pageTimeBudget

        while cursor.stream != nil {
            try Task.checkCancellation()
            let batch = try episodes(at: cursor)
            if batch.isEmpty {
                cursor.finishPhase()
                continue
            }
            for episode in batch {
                try Task.checkCancellation()
                if passages.count >= request.limit
                    || examined >= Self.episodesPerPage
                    || (examined > 0 && clock.now >= deadline) {
                    return TranscriptSearchPage(passages: passages, next: cursor)
                }
                examined += 1

                let result = try matches(
                    in: episode,
                    matcher: matcher,
                    libraryScope: request.libraryScope,
                    position: cursor.position,
                    count: request.limit - passages.count
                )
                passages += result.passages
                if let position = result.more {
                    cursor.position = position
                    return TranscriptSearchPage(passages: passages, next: cursor)
                }
                cursor.consumeEpisode(publishDate: episode.publishDate)
            }
        }
        return TranscriptSearchPage(passages: passages, next: nil)
    }

    private func streams(for scope: TranscriptSearchScope) throws -> [TranscriptSearchCursor.Stream] {
        switch scope {
        case .library:
            return [.library]
        case .podcast(let identity):
            return try podcastIDs(inPodcastScope: identity).map { .podcast($0) }
        case .episode(let identity):
            return try resolveEpisodePersistentID(for: identity).map { [.episode($0)] } ?? []
        }
    }

    /// The next bounded batch of the cursor's current stream and phase.
    private func episodes(at cursor: TranscriptSearchCursor) throws -> [Episode] {
        let date = cursor.date
        let predicate: Predicate<Episode>
        guard let stream = cursor.stream else { return [] }
        switch stream {
        case .episode(let id):
            guard cursor.consumed == 0 else { return [] }
            var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.persistentModelID == id })
            descriptor.fetchLimit = 1
            return try modelContext.fetch(descriptor)
        case .library:
            if cursor.undated {
                predicate = #Predicate { $0.publishDate == nil }
            } else {
                predicate = #Predicate { $0.publishDate != nil && $0.publishDate! <= date }
            }
        case .podcast(let podcastID):
            if cursor.undated {
                predicate = #Predicate {
                    $0.podcast != nil && $0.podcast!.persistentModelID == podcastID && $0.publishDate == nil
                }
            } else {
                predicate = #Predicate {
                    $0.podcast != nil && $0.podcast!.persistentModelID == podcastID
                        && $0.publishDate != nil && $0.publishDate! <= date
                }
            }
        }
        var descriptor = FetchDescriptor<Episode>(
            predicate: predicate,
            sortBy: cursor.undated ? [] : [SortDescriptor(\.publishDate, order: .reverse)]
        )
        descriptor.fetchLimit = Self.episodeBatchSize
        descriptor.fetchOffset = cursor.consumed
        return try modelContext.fetch(descriptor)
    }

    /// Up to `count` passages of one episode after `position`, and the new
    /// position if the episode has more.
    private func matches(
        in episode: Episode,
        matcher: SearchTextMatcher,
        libraryScope: LibrarySearchScope,
        position: TranscriptSearchCursor.Position?,
        count: Int
    ) throws -> (passages: [TranscriptSearchPassage], more: TranscriptSearchCursor.Position?) {
        let episodeID = episode.persistentModelID
        let after = position?.episodeID == episodeID ? position : nil
        var candidates = try canonicalCandidates(
            episodeID: episodeID,
            variants: matcher.storeQueryVariants,
            after: after,
            need: count + 1
        )
        // A saved full transcript always wins over the live partial one.
        if candidates.isEmpty, episode.liveTranscriptData != nil, try hasLines(forEpisodeID: episodeID) == false {
            for cue in liveCues(of: episode) {
                try Task.checkCancellation()
                if matcher.matches(cue.text) {
                    candidates.append(Candidate(
                        id: cue.id.uuidString, text: cue.text, speaker: nil,
                        startTime: cue.start, endTime: cue.end
                    ))
                }
            }
        }
        if let after {
            candidates.removeAll { ($0.startTime, $0.id) <= (after.startTime, after.passageID) }
        }
        guard candidates.isEmpty == false,
              let podcast = episode.podcast,
              Self.includes(podcast, in: libraryScope) else { return ([], nil) }
        candidates.sort { ($0.startTime, $0.id) < ($1.startTime, $1.id) }

        let podcastSummary = SearchPodcastSummary(
            persistentID: podcast.persistentModelID,
            key: podcast.stablePodcastIdentityKey,
            title: podcast.title,
            author: podcast.author,
            imageURL: podcast.imageURL
        )
        let episodeSummary = SearchEpisodeSummary(
            persistentID: episodeID,
            key: episode.stableEpisodeIdentity.key,
            title: episode.title,
            publishDate: episode.publishDate,
            url: episode.url,
            imageURL: episode.imageURL
        )
        let passages = candidates.prefix(count).map {
            Self.passage($0, matcher: matcher, podcast: podcastSummary, episode: episodeSummary)
        }
        var more: TranscriptSearchCursor.Position?
        if candidates.count > count, let last = passages.last {
            more = .init(episodeID: episodeID, startTime: last.startTime, passageID: last.id)
        }
        return (passages, more)
    }

    /// Matching lines of one episode from `after` onwards: at least `need` of
    /// the earliest ones if there are that many. Lines sharing a start time are
    /// always loaded together so that paging by (time, ID) loses nothing.
    private func canonicalCandidates(
        episodeID: PersistentIdentifier,
        variants: [String],
        after: TranscriptSearchCursor.Position?,
        need: Int
    ) throws -> [Candidate] {
        var found: [String: Candidate] = [:]
        func add(_ lines: [TranscriptLineAndTime]) {
            for line in lines {
                let id = line.id.uuidString
                found[id] = Candidate(
                    id: id, text: line.text, speaker: line.speaker,
                    startTime: line.startTime, endTime: line.endTime
                )
            }
        }
        for variant in variants {
            try Task.checkCancellation()
            if let after {
                add(try lines(episodeID: episodeID, matching: variant, at: after.startTime))
            }
            let time = after?.startTime ?? -Double.greatestFiniteMagnitude
            var descriptor = FetchDescriptor<TranscriptLineAndTime>(
                predicate: #Predicate { line in
                    line.episode != nil && line.episode!.persistentModelID == episodeID
                        && line.startTime > time
                        && (line.text.localizedStandardContains(variant)
                            || line.speaker?.localizedStandardContains(variant) == true)
                },
                sortBy: [SortDescriptor(\.startTime)]
            )
            descriptor.fetchLimit = need
            let later = try modelContext.fetch(descriptor)
            add(later)
            if later.count == need, let boundary = later.last?.startTime {
                add(try lines(episodeID: episodeID, matching: variant, at: boundary))
            }
        }
        return Array(found.values)
    }

    private func lines(
        episodeID: PersistentIdentifier,
        matching variant: String,
        at time: TimeInterval
    ) throws -> [TranscriptLineAndTime] {
        try modelContext.fetch(FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { line in
                line.episode != nil && line.episode!.persistentModelID == episodeID
                    && line.startTime == time
                    && (line.text.localizedStandardContains(variant)
                        || line.speaker?.localizedStandardContains(variant) == true)
            }
        ))
    }

    private func liveCues(of episode: Episode) -> [LiveTranscriptState.Cue] {
        guard let data = episode.liveTranscriptData,
              let state = try? JSONDecoder().decode(LiveTranscriptState.self, from: data) else { return [] }
        return state.cues
    }

    private static func includes(_ podcast: Podcast, in scope: LibrarySearchScope) -> Bool {
        switch scope {
        case .all: true
        case .subscribed: podcast.metaData?.isSubscribed != false
        case .unsubscribed: podcast.metaData?.isSubscribed == false
        }
    }

    private static func passage(
        _ candidate: Candidate,
        matcher: SearchTextMatcher,
        podcast: SearchPodcastSummary,
        episode: SearchEpisodeSummary
    ) -> TranscriptSearchPassage {
        let quality: SearchMatchQuality
        let snippet: SearchSnippet
        if let match = matcher.match(in: candidate.text) {
            quality = match.quality
            snippet = match.snippet
        } else {
            // Only the speaker matched: show the line without highlights.
            quality = candidate.speaker.flatMap { matcher.match(in: $0)?.quality } ?? .substring
            var text = String(candidate.text.prefix(140))
            if text.count < candidate.text.count { text += "…" }
            snippet = SearchSnippet(text: text, highlights: [])
        }
        return TranscriptSearchPassage(
            id: candidate.id,
            podcast: podcast,
            episode: episode,
            text: candidate.text,
            snippet: snippet,
            quality: quality,
            speaker: candidate.speaker,
            startTime: candidate.startTime,
            endTime: candidate.endTime
        )
    }

    func hasSearchableTranscripts(in scope: TranscriptSearchScope) async throws -> Bool {
        let signpostID = PodcastDetailFetchSignposts.begin(
            "Podcast detail transcript availability fetch"
        )
        var resultCount = -1
        defer {
            PodcastDetailFetchSignposts.end(
                "Podcast detail transcript availability fetch",
                id: signpostID,
                count: resultCount
            )
        }
        let hasLines = try hasCanonicalLines(in: scope) || hasLiveCues(in: scope)
        resultCount = hasLines ? 1 : 0
        return hasLines
    }

    /// Only consulted when the scope has no canonical lines, so any live cue
    /// makes it searchable.
    private func hasLiveCues(in scope: TranscriptSearchScope) throws -> Bool {
        let predicates: [Predicate<Episode>]
        switch scope {
        case .library:
            predicates = [#Predicate { $0.liveTranscriptData != nil }]
        case .podcast(let identity):
            predicates = try podcastIDs(inPodcastScope: identity).map { podcastID in
                #Predicate<Episode> {
                    $0.liveTranscriptData != nil && $0.podcast != nil && $0.podcast!.persistentModelID == podcastID
                }
            }
        case .episode(let identity):
            guard let id = try resolveEpisodePersistentID(for: identity) else { return false }
            predicates = [#Predicate { $0.liveTranscriptData != nil && $0.persistentModelID == id }]
        }
        for predicate in predicates {
            var descriptor = FetchDescriptor<Episode>(predicate: predicate)
            descriptor.fetchLimit = 20
            var batch: [Episode]
            repeat {
                try Task.checkCancellation()
                batch = try modelContext.fetch(descriptor)
                if batch.contains(where: { liveCues(of: $0).isEmpty == false }) { return true }
                descriptor.fetchOffset = (descriptor.fetchOffset ?? 0) + batch.count
            } while batch.count == 20
        }
        return false
    }

    /// Existence check for canonical transcript lines. Library scope has no
    /// relationship predicate; episode scope compares one persistent ID; the
    /// podcast scope walks the podcast's episodes with one bounded,
    /// single-ID query each and stops at the first hit.
    private func hasCanonicalLines(in scope: TranscriptSearchScope) throws -> Bool {
        switch scope {
        case .library:
            var descriptor = FetchDescriptor<TranscriptLineAndTime>()
            descriptor.fetchLimit = 1
            return try modelContext.fetch(descriptor).isEmpty == false
        case .podcast(let identity):
            for (index, episodeID) in try episodeIDs(inPodcastScope: identity).enumerated() {
                if index.isMultiple(of: 200) { try Task.checkCancellation() }
                if try hasLines(forEpisodeID: episodeID) { return true }
            }
            return false
        case .episode(let identity):
            guard let episodeID = try resolveEpisodePersistentID(for: identity) else { return false }
            return try hasLines(forEpisodeID: episodeID)
        }
    }

    // Foreign-key comparisons use `x != nil && x!.persistentModelID == id`.
    // SwiftData compiles the optional-chain spelling (`x?.persistentModelID ==
    // id`) to `CASE … END = ?`, which SQLite cannot answer from the
    // relationship index; the short-circuiting force-unwrap form compiles to
    // `ZEPISODE IS NOT NULL AND ZEPISODE = ?` (verified with SQLDebug).
    private func hasLines(forEpisodeID episodeID: PersistentIdentifier) throws -> Bool {
        var descriptor = FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { $0.episode != nil && $0.episode!.persistentModelID == episodeID }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).isEmpty == false
    }

    /// Podcasts addressed by a podcast-scope identity, resolved by the scalar
    /// `feed` or `title` key in this actor's context. Every podcast sharing the
    /// key is included, matching the former relationship predicate.
    private func podcastIDs(inPodcastScope identity: String) throws -> [PersistentIdentifier] {
        let (feed, title) = podcastScopeValues(for: identity)
        if let feed {
            return try modelContext.fetchIdentifiers(FetchDescriptor<Podcast>(
                predicate: #Predicate { $0.feed == feed }
            ))
        }
        if let title {
            return try modelContext.fetchIdentifiers(FetchDescriptor<Podcast>(
                predicate: #Predicate { $0.title == title }
            ))
        }
        return []
    }

    /// Episode IDs of the scoped podcasts via the episode's own foreign key
    /// (`podcast!.persistentModelID` after a nil check), never a nested optional keypath.
    private func episodeIDs(inPodcastScope identity: String) throws -> [PersistentIdentifier] {
        var result: [PersistentIdentifier] = []
        for podcastID in try podcastIDs(inPodcastScope: identity) {
            result += try modelContext.fetchIdentifiers(FetchDescriptor<Episode>(
                predicate: #Predicate { $0.podcast != nil && $0.podcast!.persistentModelID == podcastID }
            ))
        }
        return result
    }

    private func resolveEpisodePersistentID(for identityKey: String) throws -> PersistentIdentifier? {
        guard let components = StableIdentityKey.components(from: identityKey),
              components.count >= 2,
              let feed = URL(string: components[0]) else {
            return nil
        }

        // Resolve the podcast by its scalar feed first, then compare the
        // episode's foreign key, instead of `episode.podcast?.feed == feed`.
        let podcastIDs = try modelContext.fetchIdentifiers(FetchDescriptor<Podcast>(
            predicate: #Predicate { $0.feed == feed }
        ))
        let episodeIdentity = components[1]
        for podcastID in podcastIDs {
            let descriptor: FetchDescriptor<Episode>
            if episodeIdentity.hasPrefix("guid:") {
                let guid = String(episodeIdentity.dropFirst("guid:".count))
                descriptor = FetchDescriptor<Episode>(predicate: #Predicate { episode in
                    episode.podcast != nil && episode.podcast!.persistentModelID == podcastID && episode.guid == guid
                })
            } else if episodeIdentity.hasPrefix("enclosure:") {
                let url = URL(string: String(episodeIdentity.dropFirst("enclosure:".count)))
                descriptor = FetchDescriptor<Episode>(predicate: #Predicate { episode in
                    episode.podcast != nil && episode.podcast!.persistentModelID == podcastID && episode.url == url
                })
            } else if episodeIdentity.hasPrefix("episode:") {
                let url = URL(string: String(episodeIdentity.dropFirst("episode:".count)))
                descriptor = FetchDescriptor<Episode>(predicate: #Predicate { episode in
                    episode.podcast != nil && episode.podcast!.persistentModelID == podcastID && episode.url == url
                })
            } else if episodeIdentity.hasPrefix("link:") {
                let url = URL(string: String(episodeIdentity.dropFirst("link:".count)))
                descriptor = FetchDescriptor<Episode>(predicate: #Predicate { episode in
                    episode.podcast != nil && episode.podcast!.persistentModelID == podcastID && episode.link == url
                })
            } else {
                var fallback = FetchDescriptor<Episode>(predicate: #Predicate { episode in
                    episode.podcast != nil && episode.podcast!.persistentModelID == podcastID
                })
                fallback.fetchLimit = 500
                if let id = try modelContext.fetch(fallback).first(where: {
                    $0.stableEpisodeIdentity.key == identityKey
                })?.persistentModelID {
                    return id
                }
                continue
            }

            var bounded = descriptor
            bounded.fetchLimit = 1
            if let id = try modelContext.fetch(bounded).first?.persistentModelID {
                return id
            }
        }
        return nil
    }

    private func podcastScopeValues(for identity: String) -> (URL?, String?) {
        if let feed = URL(string: identity), feed.scheme != nil {
            return (feed, nil)
        }
        if let components = StableIdentityKey.components(from: identity),
           components.first == "title",
           components.count > 1 {
            return (nil, components[1])
        }
        return (URL(string: identity), nil)
    }
}

enum TranscriptSearchLegacyStoreCleanup {
    /// Removes only the old derived search database and its SQLite sidecars.
    /// Canonical SwiftData stores are deliberately outside this path.
    static func removeObsoleteStore() {
        let baseURL = ModelContainerManager.sharedContainerURL
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let storeURL = baseURL
            .appendingPathComponent("TranscriptSearch", isDirectory: true)
            .appendingPathComponent("TranscriptSearch.sqlite")
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: storeURL.path + suffix))
        }
    }
}
