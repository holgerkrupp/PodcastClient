#if os(tvOS)
import Foundation

struct TVChapter: Sendable, Hashable {
    let start: TimeInterval
    let title: String
}

struct TVEpisode: Identifiable, Sendable, Hashable {
    let identity: EpisodeStableIdentity
    let title: String
    let podcastTitle: String
    let summary: String?
    let mediaURL: URL
    let artworkURL: URL?
    let publishDate: Date?
    let duration: TimeInterval?
    let chapters: [TVChapter]

    var id: String { membershipKey }

    /// Matches records across feed URL spelling variants, like the phone does.
    var membershipKey: String {
        PlaylistMembershipResolver.identityKey(for: identity)
    }
}

struct TVPodcast: Identifiable, Sendable {
    let feedURL: URL
    var title: String
    var artworkURL: URL?
    var episodes: [TVEpisode]
    var loadFailed = false

    var id: URL { feedURL }
}

/// The values of one `EpisodeStateSync` record the TV app needs.
struct TVProgress: Sendable {
    var position: TimeInterval
    var maxPosition: TimeInterval
    var duration: TimeInterval?
    var isPlayed: Bool
    var isArchived: Bool
    var wasSkipped: Bool
    var isSavedForLater: Bool
    var isFavorite: Bool
    var completedAt: Date?
    var archivedAt: Date?
    var firstPlayedAt: Date?
    var lastPlayedAt: Date?
    var updatedAt: Date
}

struct TVQueueEntry: Sendable {
    let key: String
    let identity: EpisodeStableIdentity
    let addedAt: Date
}

/// One consistent read of the synced records.
struct TVRecords: Sendable {
    var subscribedFeeds: [URL] = []
    var progress: [String: TVProgress] = [:]
    var queue: [TVQueueEntry] = []
    var session: RemotePlaybackSession?
    var playbackSpeed: Double = 1
    var continuousPlay = true
}

extension TVEpisode {
    static func chapters(from data: [String: Any]) -> [TVChapter] {
        (data["psc:chapters"] as? [[String: Any]] ?? []).compactMap { chapter in
            guard let title = chapter["title"] as? String,
                  let start = (chapter["start"] as? String)?.durationAsSeconds else { return nil }
            return TVChapter(start: start, title: title)
        }
        .sorted { $0.start < $1.start }
    }

    /// Feed descriptions are HTML; a TV screen only needs the text.
    static func plainText(_ html: String?) -> String? {
        guard let html else { return nil }
        let text = html
            .replacing(/<[^>]+>/, with: " ")
            .replacing("&amp;", with: "&")
            .replacing("&nbsp;", with: " ")
            .replacing("&quot;", with: "\"")
            .replacing("&#39;", with: "'")
            .replacing("&lt;", with: "<")
            .replacing("&gt;", with: ">")
            .replacing(/\s+/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(1200))
    }
}
#endif
