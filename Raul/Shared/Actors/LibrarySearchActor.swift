import Foundation
import SwiftData

protocol LibrarySearching: Sendable {
    func page(
        _ request: LibrarySearchRequest,
        stage: LibrarySearchStage,
        cursor: LibrarySearchCursor?,
        limit: Int
    ) async throws -> LibrarySearchPage
}

/// Bounded, ordered library metadata search (#559). Text predicates run in the
/// store; podcast scope and visible-text verification are applied to each
/// candidate before it counts towards the page limit. No to-many relationship
/// is ever faulted (#168/#348).
///
/// Cursor offsets are `[podcast index]` for the podcast stage and
/// `[stream, row offset]` for the others, where a stream is one field searched
/// with one query variant.
@ModelActor
actor LibrarySearchActor: LibrarySearching {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "LibrarySearchActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    /// Most candidates one page examines before it returns a continuation.
    private static let candidateBudget = 800

    private var scopedIDs: [LibrarySearchScope: Set<PersistentIdentifier>] = [:]
    private var podcastSummaries: [PersistentIdentifier: SearchPodcastSummary] = [:]

    /// A model context created on the main thread does its work there, so the
    /// actor has to be constructed off it.
    static func make(modelContainer: ModelContainer) async -> LibrarySearchActor {
        await Task.detached(priority: .userInitiated) {
            LibrarySearchActor(modelContainer: modelContainer)
        }.value
    }

    func page(
        _ request: LibrarySearchRequest,
        stage: LibrarySearchStage,
        cursor: LibrarySearchCursor?,
        limit: Int
    ) throws -> LibrarySearchPage {
        try Task.checkCancellation()
        let empty = LibrarySearchPage(hits: [], next: nil)
        guard limit > 0, let matcher = SearchTextMatcher(query: request.query) else { return empty }
        let filters = request.filters

        switch stage {
        case .podcasts:
            guard filters.titles || filters.authors || filters.descriptions else { return empty }
            return try podcastPage(request, matcher: matcher, cursor: cursor, limit: limit)
        case .episodeTitles:
            guard filters.episodes else { return empty }
            var fields: [EpisodeField] = []
            if filters.titles { fields.append(.title) }
            if filters.authors { fields.append(.author) }
            return try episodePage(request, matcher: matcher, fields: fields, cursor: cursor, limit: limit)
        case .showNotes:
            guard filters.episodes, filters.descriptions else { return empty }
            return try episodePage(
                request,
                matcher: matcher,
                fields: [.desc, .subtitle, .content],
                cursor: cursor,
                limit: limit
            )
        case .chapters:
            guard filters.episodes else { return empty }
            return try chapterPage(request, matcher: matcher, cursor: cursor, limit: limit)
        }
    }

    // MARK: - Podcasts

    /// The podcast table is small, so it is matched directly against the
    /// visible text without a store predicate.
    private func podcastPage(
        _ request: LibrarySearchRequest,
        matcher: SearchTextMatcher,
        cursor: LibrarySearchCursor?,
        limit: Int
    ) throws -> LibrarySearchPage {
        let scope = try podcastIDs(in: request.scope)
        let podcasts = try modelContext.fetch(
            FetchDescriptor<Podcast>(sortBy: [SortDescriptor(\Podcast.title)])
        )
        var index = cursor?.offsets.first ?? 0
        var hits: [LibrarySearchHit] = []

        while index < podcasts.count, hits.count < limit {
            try Task.checkCancellation()
            let podcast = podcasts[index]
            index += 1
            guard scope.contains(podcast.persistentModelID) else { continue }

            var evidence: [SearchEvidence] = []
            if request.filters.titles,
               let match = self.evidence(.podcastTitle, id: "podcastTitle", text: podcast.title, matcher: matcher) {
                evidence.append(match)
            }
            if request.filters.authors,
               let match = self.evidence(.podcastAuthor, id: "podcastAuthor", text: podcast.author, matcher: matcher) {
                evidence.append(match)
            }
            if request.filters.descriptions,
               let match = self.evidence(
                   .podcastDescription,
                   id: "podcastDescription",
                   text: podcast.desc.map(SearchTextMatcher.visibleText(fromMarkup:)),
                   matcher: matcher
               ) {
                evidence.append(match)
            }
            guard evidence.isEmpty == false else { continue }
            hits.append(LibrarySearchHit(podcast: summary(of: podcast), episode: nil, evidence: evidence))
        }

        return LibrarySearchPage(
            hits: hits,
            next: index < podcasts.count ? LibrarySearchCursor(offsets: [index]) : nil
        )
    }

    // MARK: - Episodes

    private enum EpisodeField {
        case title, author, desc, subtitle, content

        func value(of episode: Episode) -> String? {
            switch self {
            case .title: episode.title
            case .author: episode.author
            case .desc: episode.desc
            case .subtitle: episode.subtitle
            case .content: episode.content
            }
        }

        func predicate(_ query: String) -> Predicate<Episode> {
            switch self {
            case .title: return #Predicate<Episode> { $0.title.localizedStandardContains(query) }
            case .author: return #Predicate<Episode> { $0.author?.localizedStandardContains(query) == true }
            case .desc: return #Predicate<Episode> { $0.desc?.localizedStandardContains(query) == true }
            case .subtitle: return #Predicate<Episode> { $0.subtitle?.localizedStandardContains(query) == true }
            case .content: return #Predicate<Episode> { $0.content?.localizedStandardContains(query) == true }
            }
        }
    }

    private func episodePage(
        _ request: LibrarySearchRequest,
        matcher: SearchTextMatcher,
        fields: [EpisodeField],
        cursor: LibrarySearchCursor?,
        limit: Int
    ) throws -> LibrarySearchPage {
        let scope = try podcastIDs(in: request.scope)
        guard fields.isEmpty == false, scope.isEmpty == false else {
            return LibrarySearchPage(hits: [], next: nil)
        }
        let isShowNotes = fields.contains(.desc)
        let streams = fields.flatMap { field in
            matcher.storeQueryVariants.map { (field: field, variant: $0) }
        }
        let descriptors = streams.map { stream -> FetchDescriptor<Episode> in
            var descriptor = FetchDescriptor<Episode>(
                predicate: stream.field.predicate(stream.variant),
                sortBy: [SortDescriptor(\Episode.publishDate, order: .reverse)]
            )
            var properties: [PartialKeyPath<Episode>] = [
                \.title, \.author, \.publishDate, \.url, \.imageURL, \.guid, \.link
            ]
            if isShowNotes {
                properties += [\.desc, \.subtitle, \.content]
            }
            descriptor.propertiesToFetch = properties
            descriptor.relationshipKeyPathsForPrefetching = [\.podcast]
            return descriptor
        }

        var hits = EpisodeHits()
        let next = try scan(descriptors, cursor: cursor, isFull: { hits.count >= limit }) { episode, index in
            // An episode an earlier stream already returns is not repeated.
            let foundEarlier = streams[..<index].contains {
                $0.field.value(of: episode)?.localizedStandardContains($0.variant) == true
            }
            guard foundEarlier == false,
                  let podcast = episode.podcast,
                  scope.contains(podcast.persistentModelID) else { return }

            var evidence: [SearchEvidence] = []
            if isShowNotes {
                for field in fields {
                    try Task.checkCancellation()
                    let text = field.value(of: episode).map(SearchTextMatcher.visibleText(fromMarkup:))
                    if let match = self.evidence(.showNotes, id: "showNotes", text: text, matcher: matcher) {
                        evidence.append(match)
                        break
                    }
                }
            } else {
                for field in fields {
                    let isTitle = field == .title
                    if let match = self.evidence(
                        isTitle ? .episodeTitle : .episodeAuthor,
                        id: isTitle ? "episodeTitle" : "episodeAuthor",
                        text: field.value(of: episode),
                        matcher: matcher
                    ) {
                        evidence.append(match)
                    }
                }
            }
            hits.add(evidence, episode: episode, podcast: self.summary(of: podcast))
        }
        return LibrarySearchPage(hits: hits.all, next: next)
    }

    // MARK: - Chapters

    private func chapterPage(
        _ request: LibrarySearchRequest,
        matcher: SearchTextMatcher,
        cursor: LibrarySearchCursor?,
        limit: Int
    ) throws -> LibrarySearchPage {
        let scope = try podcastIDs(in: request.scope)
        guard scope.isEmpty == false else { return LibrarySearchPage(hits: [], next: nil) }
        let variants = matcher.storeQueryVariants
        let descriptors = variants.map { variant -> FetchDescriptor<Marker> in
            var descriptor = FetchDescriptor<Marker>(
                // Bookmarks have no `episode`, so this also leaves them out.
                predicate: #Predicate<Marker> {
                    $0.episode != nil && $0.title.localizedStandardContains(variant)
                },
                sortBy: [
                    SortDescriptor(\Marker.creationtime, order: .reverse),
                    SortDescriptor(\Marker.title)
                ]
            )
            descriptor.relationshipKeyPathsForPrefetching = [\.episode]
            return descriptor
        }

        var hits = EpisodeHits()
        let next = try scan(descriptors, cursor: cursor, isFull: { hits.count >= limit }) { chapter, index in
            let foundEarlier = variants[..<index].contains { chapter.title.localizedStandardContains($0) }
            guard foundEarlier == false,
                  chapter.type != .bookmark,
                  chapter.type != .transcriptGap,
                  let episode = chapter.episode,
                  let podcast = episode.podcast,
                  scope.contains(podcast.persistentModelID) else { return }
            // Start and title, so the same chapter from two sources merges.
            guard var match = self.evidence(
                .chapter,
                id: "chapter-\(Int(exactly: (chapter.start ?? 0).rounded()) ?? 0)-\(chapter.title)",
                text: chapter.title,
                matcher: matcher
            ) else { return }
            match.startTime = chapter.start
            hits.add([match], episode: episode, podcast: self.summary(of: podcast))
        }
        return LibrarySearchPage(hits: hits.all, next: next)
    }

    // MARK: - Shared

    /// Walks the streams in order, in growing batches, until the page is full,
    /// the candidate budget is spent or everything is exhausted.
    private func scan<Model: PersistentModel>(
        _ streams: [FetchDescriptor<Model>],
        cursor: LibrarySearchCursor?,
        isFull: () -> Bool,
        consume: (Model, Int) throws -> Void
    ) throws -> LibrarySearchCursor? {
        var stream = cursor?.offsets.first ?? 0
        var offset = cursor?.offsets.last ?? 0
        var budget = Self.candidateBudget
        var batchSize = 100

        while stream < streams.count, budget > 0, isFull() == false {
            try Task.checkCancellation()
            let fetchLimit = min(batchSize, budget)
            var descriptor = streams[stream]
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = fetchLimit
            let batch = try modelContext.fetch(descriptor)

            var consumed = 0
            for model in batch {
                try Task.checkCancellation()
                try consume(model, stream)
                consumed += 1
                if isFull() { break }
            }
            offset += consumed
            budget -= consumed
            if consumed == batch.count, batch.count < fetchLimit {
                stream += 1
                offset = 0
            }
            batchSize = min(batchSize * 2, 400)
        }

        return stream < streams.count ? LibrarySearchCursor(offsets: [stream, offset]) : nil
    }

    private func podcastIDs(in scope: LibrarySearchScope) throws -> Set<PersistentIdentifier> {
        if let cached = scopedIDs[scope] { return cached }
        try Task.checkCancellation()
        var descriptor = FetchDescriptor<Podcast>()
        descriptor.relationshipKeyPathsForPrefetching = [\.metaData]
        // Filtered in memory: no optional relationship keypath in a predicate.
        let podcasts = try modelContext.fetch(descriptor).filter {
            switch scope {
            case .all: true
            case .subscribed: $0.isSubscribed
            case .unsubscribed: $0.isSubscribed == false
            }
        }
        let ids = Set(podcasts.map(\.persistentModelID))
        scopedIDs[scope] = ids
        return ids
    }

    private func summary(of podcast: Podcast) -> SearchPodcastSummary {
        let id = podcast.persistentModelID
        if let cached = podcastSummaries[id] { return cached }
        let summary = SearchPodcastSummary(
            persistentID: id,
            key: podcast.stablePodcastIdentityKey,
            title: podcast.title,
            author: podcast.author,
            imageURL: podcast.imageURL
        )
        podcastSummaries[id] = summary
        return summary
    }

    private func evidence(
        _ field: SearchMatchField,
        id: String,
        text: String?,
        matcher: SearchTextMatcher
    ) -> SearchEvidence? {
        guard let text, let match = matcher.match(in: text) else { return nil }
        return SearchEvidence(id: id, field: field, quality: match.quality, snippet: match.snippet)
    }

    /// One hit per episode, in the order the episodes were first found.
    private struct EpisodeHits {
        private var order: [PersistentIdentifier] = []
        private var episodes: [PersistentIdentifier: (SearchPodcastSummary, SearchEpisodeSummary)] = [:]
        private var evidence: [PersistentIdentifier: [SearchEvidence]] = [:]

        var count: Int { order.count }

        var all: [LibrarySearchHit] {
            order.compactMap { id in
                episodes[id].map { podcast, episode in
                    LibrarySearchHit(podcast: podcast, episode: episode, evidence: evidence[id] ?? [])
                }
            }
        }

        mutating func add(_ matches: [SearchEvidence], episode: Episode, podcast: SearchPodcastSummary) {
            guard matches.isEmpty == false else { return }
            let id = episode.persistentModelID
            if episodes[id] == nil {
                order.append(id)
                episodes[id] = (podcast, SearchEpisodeSummary(
                    persistentID: id,
                    key: episode.stableEpisodeIdentityKey,
                    title: episode.title,
                    publishDate: episode.publishDate,
                    url: episode.url,
                    imageURL: episode.imageURL
                ))
            }
            for match in matches where evidence[id]?.contains(where: { $0.id == match.id }) != true {
                evidence[id, default: []].append(match)
            }
        }
    }
}
