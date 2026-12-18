import Foundation
import SwiftData
import os

enum PodcastDetailFetchSignposts {
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "PodcastClient",
        category: .pointsOfInterest
    )

    static func begin(_ name: StaticString) -> OSSignpostID {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return id
    }

    static func end(_ name: StaticString, id: OSSignpostID, count: Int = -1) {
        os_signpost(.end, log: log, name: name, signpostID: id, "count=%{public}d", count)
    }
}

enum PodcastEpisodeListSort: Sendable {
    case newestFirst
    case oldestFirst
    case titleAZ
    case titleZA
}

struct PodcastEpisodeFilterRequest: Sendable {
    let query: String
    let searchInTitle: Bool
    let searchInAuthor: Bool
    let searchInDescription: Bool
    let searchInTranscript: Bool
    let hidePlayedAndArchived: Bool
    let sort: PodcastEpisodeListSort
}

struct PodcastEpisodeFilterResult: Sendable {
    let episodeIDs: [PersistentIdentifier]
    /// Kept in the same order as `episodeIDs` so the UI can resolve a visible
    /// page with one URL membership fetch and restore the actor's sort order.
    let episodeURLs: [URL?]
    /// Whether the podcast has any episode before filtering. Comes from the
    /// same relationship read as `episodeIDs`, so Podcast Detail needs no
    /// separate existence query.
    let podcastHasEpisodes: Bool
}

@ModelActor
actor PodcastEpisodeFilterActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PodcastEpisodeFilterActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func episodeIDs(
        podcastID: PersistentIdentifier,
        request: PodcastEpisodeFilterRequest
    ) throws -> PodcastEpisodeFilterResult {
        // Resolve the parent in this actor's context. Keep relationship
        // traversal out of predicates because Core Data's SQL generator can
        // abort the process while compiling those SwiftData fetches on device.
        let parentFetchID = PodcastDetailFetchSignposts.begin("Podcast detail parent lookup")
        var podcastDescriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.persistentModelID == podcastID }
        )
        podcastDescriptor.fetchLimit = 1
        var parentCount = -1
        defer {
            PodcastDetailFetchSignposts.end(
                "Podcast detail parent lookup",
                id: parentFetchID,
                count: parentCount
            )
        }
        let podcast = try modelContext.fetch(podcastDescriptor).first
        parentCount = podcast == nil ? 0 : 1
        guard let podcast else {
            return PodcastEpisodeFilterResult(episodeIDs: [], episodeURLs: [], podcastHasEpisodes: false)
        }
        let episodesForPodcast: [Episode]
        let episodeFetchID = PodcastDetailFetchSignposts.begin("Podcast detail episode relationship fetch")
        var episodeCount = -1
        defer {
            PodcastDetailFetchSignposts.end(
                "Podcast detail episode relationship fetch",
                id: episodeFetchID,
                count: episodeCount
            )
        }
        // The build-560 report has no app frame and does not identify this
        // fetch as its trigger. Still, avoid compiling the previous optional
        // relationship traversal (`episode.podcast?.feed == feed`) here: use
        // the resolved parent's relationship in this actor-owned context and
        // retain exact podcast scoping without scanning episodes from other
        // feeds.
        episodesForPodcast = podcast.episodes ?? []
        episodeCount = episodesForPodcast.count
        var episodes = episodesForPodcast

        if request.hidePlayedAndArchived {
            episodes.removeAll { episode in
                let metadata = episode.metaData
                let isPlayed = metadata?.completionDate != nil
                    || metadata?.isHistory == true
                    || metadata?.status == .history
                    || episode.maxPlayProgress >= 0.95
                let isArchived = metadata?.isArchived == true
                    || metadata?.status == .archived
                return isPlayed || isArchived
            }
        }

        if request.query.isEmpty == false {
            try episodes.removeAll { episode in
                if request.searchInTitle,
                   episode.title.localizedStandardContains(request.query) {
                    return false
                }
                if request.searchInAuthor,
                   episode.author?.localizedStandardContains(request.query) == true {
                    return false
                }
                if request.searchInDescription,
                   episode.desc?.localizedStandardContains(request.query) == true {
                    return false
                }
                if request.searchInTranscript,
                   try transcriptContains(
                    request.query,
                    forEpisodeID: episode.persistentModelID
                   ) {
                    return false
                }
                return true
            }
        }

        switch request.sort {
        case .newestFirst:
            episodes.sort {
                ($0.publishDate ?? .distantPast) > ($1.publishDate ?? .distantPast)
            }
        case .oldestFirst:
            episodes.sort {
                ($0.publishDate ?? .distantFuture) < ($1.publishDate ?? .distantFuture)
            }
        case .titleAZ:
            episodes.sort {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
        case .titleZA:
            episodes.sort {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedDescending
            }
        }

        return PodcastEpisodeFilterResult(
            episodeIDs: episodes.map(\.persistentModelID),
            episodeURLs: episodes.map(\.url),
            podcastHasEpisodes: episodesForPodcast.isEmpty == false
        )
    }

    /// Queries transcript rows directly rather than faulting
    /// `episode.transcriptLines`, which can be replaced while transcription or
    /// an import is running in another model context. Fetch errors propagate
    /// so a failed read is not reported as "no transcript match".
    private func transcriptContains(
        _ query: String,
        forEpisodeID episodeID: PersistentIdentifier
    ) throws -> Bool {
        var descriptor = FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { line in
                line.episode != nil && line.episode!.persistentModelID == episodeID
                    && line.text.localizedStandardContains(query)
            }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).isEmpty == false
    }
}
