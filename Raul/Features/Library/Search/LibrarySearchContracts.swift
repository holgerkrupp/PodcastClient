import Foundation
import SwiftData

// Shared, immutable values that cross the search actor boundaries (#559).
// Only Sendable values and persistent identifiers may appear here.

enum LibrarySearchScope: String, CaseIterable, Identifiable, Sendable, Hashable {
    case subscribed
    case unsubscribed
    case all

    var id: String { rawValue }
}

struct LibrarySearchFilters: Sendable, Hashable {
    var titles = true
    var authors = false
    var descriptions = true
    var episodes = true
    var transcripts = true
}

struct LibrarySearchRequest: Sendable, Hashable {
    /// Trimmed, non-empty query as typed.
    var query: String
    var scope: LibrarySearchScope = .subscribed
    var filters = LibrarySearchFilters()
}

/// Metadata sources, cheapest and most relevant first. Each stage pages
/// independently; transcripts are a separate, concurrent source.
enum LibrarySearchStage: Int, CaseIterable, Sendable, Hashable {
    case podcasts
    case episodeTitles
    case showNotes
    case chapters
}

/// Declared in rank order: a lower raw value is a stronger match.
enum SearchMatchField: Int, Sendable, Hashable, Comparable {
    case podcastTitle
    case episodeTitle
    case podcastAuthor
    case episodeAuthor
    case podcastDescription
    case showNotes
    case chapter
    case transcript

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Declared in rank order: a lower raw value is a stronger match.
enum SearchMatchQuality: Int, Sendable, Hashable, Comparable {
    case exact
    case prefix
    case wordPrefix
    case substring

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Display text plus the matched ranges, as `Character` offsets into `text`.
struct SearchSnippet: Sendable, Hashable {
    var text: String
    var highlights: [Range<Int>]
}

struct SearchPodcastSummary: Sendable, Hashable, Identifiable {
    let persistentID: PersistentIdentifier
    /// `Podcast.stablePodcastIdentityKey`
    let key: String
    let title: String
    let author: String?
    let imageURL: URL?

    var id: String { key }
}

struct SearchEpisodeSummary: Sendable, Hashable, Identifiable {
    let persistentID: PersistentIdentifier
    /// `Episode.stableEpisodeIdentity.key`
    let key: String
    let title: String
    let publishDate: Date?
    let url: URL?
    let imageURL: URL?

    var id: String { key }
}

/// Why something matched. `id` is stable for the same match across pages and
/// queries (field plus chapter/line identifier).
struct SearchEvidence: Sendable, Hashable, Identifiable {
    let id: String
    let field: SearchMatchField
    let quality: SearchMatchQuality
    let snippet: SearchSnippet
    var startTime: TimeInterval?
    var speaker: String?
}

/// One hit from one source. `episode == nil` means the podcast itself matched.
struct LibrarySearchHit: Sendable {
    let podcast: SearchPodcastSummary
    let episode: SearchEpisodeSummary?
    let evidence: [SearchEvidence]
}

/// Opaque to callers: how far one stage has consumed its ordered candidates.
struct LibrarySearchCursor: Sendable, Hashable {
    var offsets: [Int]
}

struct LibrarySearchPage: Sendable {
    let hits: [LibrarySearchHit]
    /// `nil` when the stage is exhausted. A page may hold fewer than `limit`
    /// hits, even none, and still have a continuation.
    let next: LibrarySearchCursor?
}

struct LibrarySearchEpisodeResult: Sendable, Hashable, Identifiable {
    let episode: SearchEpisodeSummary
    /// Deduplicated by `SearchEvidence.id`, strongest first.
    var evidence: [SearchEvidence]

    var id: String { episode.key }
}

struct LibrarySearchGroup: Sendable, Hashable, Identifiable {
    let podcast: SearchPodcastSummary
    var podcastEvidence: [SearchEvidence]
    var episodes: [LibrarySearchEpisodeResult]

    var id: String { podcast.key }
}
