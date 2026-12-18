import Foundation
import SwiftData

/// Builds one lookup for a discovery screen instead of making every result
/// row query and walk the subscription library independently.
struct PodcastDiscoverySubscriptionLookup {
    private let podcasts: [Podcast]
    private let feedMatches: [String: [Int]]
    private let webMatches: [String: [Int]]
    private let titleMatches: [String: [Int]]

    static func signature(for podcast: Podcast) -> String {
        let feedKeys = ([podcast.feed].compactMap { $0 } + podcast.alternativeFeeds.map(\.url))
            .flatMap(\.podcastFeedComparisonKeys)
            .sorted()
        let webKeys = podcast.link?.podcastWebComparisonKeys.sorted() ?? []
        let titleKey = podcast.title.podcastTitleComparisonKey ?? ""
        return ([String(describing: podcast.persistentModelID), titleKey] + feedKeys + webKeys)
            .joined(separator: "\u{1F}")
    }

    init(podcasts: [Podcast]) {
        let signpostID = PodcastDiscoverySignposts.begin("Discovery Subscription Index")
        defer { PodcastDiscoverySignposts.end("Discovery Subscription Index", id: signpostID, count: podcasts.count) }
        var feedMatches: [String: [Int]] = [:]
        var webMatches: [String: [Int]] = [:]
        var titleMatches: [String: [Int]] = [:]

        for (index, podcast) in podcasts.enumerated() {
            for url in ([podcast.feed].compactMap { $0 } + podcast.alternativeFeeds.map(\.url)) {
                for key in url.podcastFeedComparisonKeys {
                    feedMatches[key, default: []].append(index)
                }
            }
            if let link = podcast.link {
                for key in link.podcastWebComparisonKeys {
                    webMatches[key, default: []].append(index)
                }
            }
            if let key = podcast.title.podcastTitleComparisonKey {
                titleMatches[key, default: []].append(index)
            }
        }

        self.podcasts = podcasts
        self.feedMatches = feedMatches
        self.webMatches = webMatches
        self.titleMatches = titleMatches
    }

    func existingPodcast(for feed: PodcastFeed, context: ModelContext) -> Podcast? {
        var candidates = Set<Int>()

        func addFeedCandidates(for url: URL?) {
            guard let url else { return }
            for key in url.podcastFeedComparisonKeys {
                candidates.formUnion(feedMatches[key] ?? [])
            }
        }

        func addWebCandidates(for url: URL?) {
            guard let url else { return }
            for key in url.podcastWebComparisonKeys {
                candidates.formUnion(webMatches[key] ?? [])
            }
        }

        addFeedCandidates(for: feed.url)
        feed.alternativeFeeds.forEach { addFeedCandidates(for: $0.url) }
        addWebCandidates(for: feed.link)
        if let titleKey = feed.title?.podcastTitleComparisonKey {
            candidates.formUnion(titleMatches[titleKey] ?? [])
        }
        // A weak title/website candidate must never hide an exact endpoint.
        // Equal evidence retains the existing deterministic source ordering.
        var bestMatch: (podcast: Podcast, evidence: PodcastDiscoveryMatchEvidence)?
        for index in candidates.sorted() {
            let podcast = podcasts[index]
            guard let evidence = feed.discoveryMatchEvidence(for: podcast) else { continue }
            if bestMatch == nil || evidence.rawValue > bestMatch!.evidence.rawValue {
                bestMatch = (podcast, evidence)
            }
        }
        if let bestMatch, bestMatch.evidence.isVerified {
            return bestMatch.podcast
        }

        // Last-episode identity is deliberately a targeted slow path. Do not
        // fault every podcast's episode relationship while building the index.
        if let importedEpisodeURL = feed.importedLastEpisodeURL {
            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.url == importedEpisodeURL }
            )
            if let episode = try? context.fetch(descriptor).first {
                return episode.podcast
            }
        }
        return bestMatch?.podcast
    }
}
