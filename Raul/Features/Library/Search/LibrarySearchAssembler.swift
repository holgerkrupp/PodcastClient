import Foundation

/// Merges hits from all search sources into one podcast → episode → evidence
/// hierarchy. The output does not depend on the order in which hits arrive.
struct LibrarySearchAssembler: Sendable {
    /// Chapters and transcript passages kept per row; episodes are never dropped.
    private static let passageLimit = 20

    private struct Group: Sendable {
        var podcast: SearchPodcastSummary
        var evidence: [SearchEvidence] = []
        var episodes: [String: LibrarySearchEpisodeResult] = [:]
    }

    private var storage: [String: Group] = [:]

    init() {}

    mutating func add(_ hits: [LibrarySearchHit]) {
        for hit in hits {
            var group = storage.removeValue(forKey: hit.podcast.key) ?? Group(podcast: hit.podcast)
            if group.podcast != hit.podcast,
               Self.sortKey(hit.podcast) < Self.sortKey(group.podcast) {
                group.podcast = hit.podcast
            }

            if let episode = hit.episode {
                var evidence = group.episodes[episode.key]?.evidence ?? []
                var summary = group.episodes[episode.key]?.episode ?? episode
                if summary != episode, Self.sortKey(episode) < Self.sortKey(summary) {
                    summary = episode
                }
                Self.merge(hit.evidence, into: &evidence)
                group.episodes[episode.key] = LibrarySearchEpisodeResult(episode: summary, evidence: evidence)
            } else {
                Self.merge(hit.evidence, into: &group.evidence)
            }
            storage[hit.podcast.key] = group
        }
    }

    var groups: [LibrarySearchGroup] {
        storage.values
            .map { group -> (rank: Rank, group: LibrarySearchGroup) in
                let episodes = group.episodes.values.sorted(by: Self.precedes)
                // Episodes are sorted, so the first one holds their best rank.
                let rank = min(Rank(group.evidence), Rank(episodes.first?.evidence ?? []))
                return (rank, LibrarySearchGroup(
                    podcast: group.podcast,
                    podcastEvidence: group.evidence,
                    episodes: episodes
                ))
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                let order = lhs.group.podcast.title.localizedStandardCompare(rhs.group.podcast.title)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.group.podcast.key < rhs.group.podcast.key
            }
            .map(\.group)
    }

    private struct Rank: Comparable {
        var field = Int.max
        var quality = Int.max

        /// `evidence` is already sorted strongest first.
        init(_ evidence: [SearchEvidence]) {
            if let best = evidence.first {
                field = best.field.rawValue
                quality = best.quality.rawValue
            }
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.field, lhs.quality) < (rhs.field, rhs.quality)
        }
    }

    private static func precedes(
        _ lhs: LibrarySearchEpisodeResult,
        _ rhs: LibrarySearchEpisodeResult
    ) -> Bool {
        let lhsRank = Rank(lhs.evidence)
        let rhsRank = Rank(rhs.evidence)
        if lhsRank != rhsRank { return lhsRank < rhsRank }
        let lhsDate = lhs.episode.publishDate ?? .distantPast
        let rhsDate = rhs.episode.publishDate ?? .distantPast
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        let order = lhs.episode.title.localizedStandardCompare(rhs.episode.title)
        if order != .orderedSame { return order == .orderedAscending }
        return lhs.episode.key < rhs.episode.key
    }

    private static func precedes(_ lhs: SearchEvidence, _ rhs: SearchEvidence) -> Bool {
        if lhs.field != rhs.field { return lhs.field < rhs.field }
        if lhs.quality != rhs.quality { return lhs.quality < rhs.quality }
        let lhsTime = lhs.startTime ?? .greatestFiniteMagnitude
        let rhsTime = rhs.startTime ?? .greatestFiniteMagnitude
        if lhsTime != rhsTime { return lhsTime < rhsTime }
        if lhs.id != rhs.id { return lhs.id < rhs.id }
        return lhs.snippet.text < rhs.snippet.text
    }

    private static func merge(_ new: [SearchEvidence], into evidence: inout [SearchEvidence]) {
        guard new.isEmpty == false else { return }
        var seen: Set<String> = []
        var passages: [SearchMatchField: Int] = [:]
        evidence = (evidence + new).sorted(by: precedes).filter { item in
            guard seen.insert(item.id).inserted else { return false }
            guard item.field == .chapter || item.field == .transcript else { return true }
            passages[item.field, default: 0] += 1
            return passages[item.field, default: 0] <= passageLimit
        }
    }

    // Only used to pick one of two differing summaries for the same key.
    private static func sortKey(_ podcast: SearchPodcastSummary) -> String {
        [podcast.title, podcast.author ?? "", podcast.imageURL?.absoluteString ?? "",
         String(describing: podcast.persistentID)].joined(separator: "\u{1}")
    }

    private static func sortKey(_ episode: SearchEpisodeSummary) -> String {
        [episode.title, String(episode.publishDate?.timeIntervalSince1970 ?? 0),
         episode.url?.absoluteString ?? "", episode.imageURL?.absoluteString ?? "",
         String(describing: episode.persistentID)].joined(separator: "\u{1}")
    }
}
