#if os(tvOS)
import Foundation

struct TVChapter: Sendable, Hashable {
    let start: TimeInterval
    let title: String
}

struct TVTranscriptLine: Sendable, Hashable {
    let start: TimeInterval
    /// Set only where the speaker changes.
    let speaker: String?
    let text: String
}

struct TVEpisode: Identifiable, Sendable, Hashable {
    let identity: EpisodeStableIdentity
    let feedURL: URL
    let title: String
    let podcastTitle: String
    let summary: String?
    let mediaURL: URL
    let artworkURL: URL?
    let publishDate: Date?
    let duration: TimeInterval?
    let chapters: [TVChapter]
    let transcriptURL: URL?

    var id: String { membershipKey }

    /// Matches records across feed URL spelling variants, like the phone does.
    var membershipKey: String {
        PlaylistMembershipResolver.identityKey(for: identity)
    }
}

struct TVPodcast: Identifiable, Sendable {
    let feedURL: URL
    var title: String
    var summary: String?
    var artworkURL: URL?
    var episodes: [TVEpisode]
    var loadFailed = false

    var id: URL { feedURL }
}

/// The values of one `EpisodeStateSync` record the TV app needs.
struct TVProgress: Sendable {
    var position: TimeInterval = 0
    var maxPosition: TimeInterval = 0
    var duration: TimeInterval?
    var isPlayed = false
    var isArchived = false
    var wasSkipped = false
    var isSavedForLater = false
    var isFavorite = false
    /// Episodes once saved for later are shown as favorites.
    var countsAsFavorite: Bool { isFavorite || isSavedForLater }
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

/// A manual playlist made on another device.
struct TVPlaylist: Identifiable, Sendable, Hashable {
    let id: String
    let title: String
    let symbolName: String
}

struct TVBookmark: Identifiable, Sendable, Hashable {
    let id: String
    let identity: EpisodeStableIdentity
    let time: TimeInterval
    let title: String
    let createdAt: Date

    var episodeKey: String { PlaylistMembershipResolver.identityKey(for: identity) }
}

/// The synced per-podcast settings Apple TV honours.
struct TVFeedPreference: Sendable {
    var playbackSpeed: Double?
    var introSkip: TimeInterval = 0
    var outroSkip: TimeInterval = 0
    var trackingProtection: Bool?
}

/// One consistent read of the synced records.
struct TVRecords: Sendable {
    /// Feed addresses of every subscription record, subscribed or not.
    var subscriptionRecords: [URL] = []
    var subscribedFeeds: [URL] = []
    var progress: [String: TVProgress] = [:]
    var queue: [TVQueueEntry] = []
    var playlists: [TVPlaylist] = []
    var playlistEntries: [String: [TVQueueEntry]] = [:]
    var bookmarks: [TVBookmark] = []
    var session: RemotePlaybackSession?
    var playbackSpeed: Double = 1
    var continuousPlay = true
    var feedPreferences: [String: TVFeedPreference] = [:]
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

    /// The timed transcript the publisher offers, in the phone's order of preference.
    static func transcriptURL(from data: [String: Any]) -> URL? {
        let files = data["transcripts"] as? [ExternalFile] ?? []
        for type in ["vtt", "subrip", "srt", "json", "text/plain"] {
            if let file = files.first(where: { $0.fileType?.localizedCaseInsensitiveContains(type) == true }) {
                return URL(string: file.url)
            }
        }
        return nil
    }

    @concurrent
    static func loadTranscript(from url: URL) async -> [TVTranscriptLine] {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode ?? 200 < 400,
              let content = String(data: data, encoding: .utf8) else { return [] }
        var speaker: String?
        return TranscriptDecoder(content).transcriptLines.compactMap { line in
            let text = line.text
                .replacing(/<[^>]+>/, with: "")
                .replacing(/\s+/, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.isEmpty == false else { return nil }
            defer { speaker = line.speaker }
            return TVTranscriptLine(start: line.startTime, speaker: line.speaker == speaker ? nil : line.speaker, text: text)
        }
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

extension TimeInterval {
    /// "1:02:03" or "2:03".
    var tvTimestamp: String {
        Duration.seconds(self).formatted(.time(pattern: self >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}
#endif
