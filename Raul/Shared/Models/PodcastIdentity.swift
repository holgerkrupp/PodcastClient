import CryptoKit
import Foundation

enum PodcastFeedIdentity {
    static func normalizedFeedURLString(_ url: URL) -> String {
        normalizedURLString(url)
    }

    static func normalizedResourceURLString(_ url: URL) -> String {
        normalizedURLString(url)
    }

    private static func normalizedURLString(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        if url.isLikelyPrivatePodcastURL {
            components?.user = nil
            components?.password = nil
            components?.query = nil
        }
        let normalizedScheme = components?.scheme?.lowercased()
        let normalizedHost = components?.host?.lowercased()
        components?.scheme = normalizedScheme
        components?.host = normalizedHost

        if (components?.scheme == "https" && components?.port == 443)
            || (components?.scheme == "http" && components?.port == 80) {
            components?.port = nil
        }

        guard let normalizedURL = components?.url else {
            return url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return normalizedURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct EpisodeStableIdentity: Codable, Hashable, Sendable {
    let feedURL: String
    let episodeID: String

    var key: String {
        StableIdentityKey.make(feedURL, episodeID)
    }

    static func make(
        feedURL: URL?,
        episodeGUID: String?,
        enclosureURL: URL?,
        episodeURL: URL?,
        linkURL: URL?,
        title: String? = nil,
        publishDate: Date? = nil
    ) -> EpisodeStableIdentity {
        let normalizedFeed = feedURL.map(PodcastFeedIdentity.normalizedFeedURLString)
            ?? "__missing_feed__"

        let primaryCandidate = Self.normalizedCandidate(
            episodeGUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        ).map { "guid:\($0)" }

        let fallbackCandidates = [
            enclosureURL.map {
                "enclosure:\(PodcastFeedIdentity.normalizedResourceURLString($0))"
            },
            episodeURL.map {
                "episode:\(PodcastFeedIdentity.normalizedResourceURLString($0))"
            },
            linkURL.map {
                "link:\(PodcastFeedIdentity.normalizedResourceURLString($0))"
            }
        ]
        .compactMap { $0 }

        let stableEpisodeID = primaryCandidate ?? fallbackCandidates.first ?? Self.hashFallback(
            feedURL: normalizedFeed,
            title: title,
            publishDate: publishDate
        )

        return EpisodeStableIdentity(feedURL: normalizedFeed, episodeID: stableEpisodeID)
    }

    private static func normalizedCandidate(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func hashFallback(
        feedURL: String,
        title: String?,
        publishDate: Date?
    ) -> String {
        let normalizedTitle = title?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            ?? ""
        let publicationTimestamp = publishDate.map {
            String(Int($0.timeIntervalSince1970.rounded()))
        } ?? ""
        let payload = StableIdentityKey.make(
            feedURL,
            normalizedTitle,
            publicationTimestamp
        )
        let digest = SHA256.hash(data: Data(payload.utf8))
        return "hash:" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

enum StableIdentityKey {
    static func make(_ components: String...) -> String {
        components.map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func components(from key: String) -> [String]? {
        var result: [String] = []
        var cursor = key.startIndex
        while cursor < key.endIndex {
            guard let colon = key[cursor...].firstIndex(of: ":"),
                  let byteCount = Int(key[cursor..<colon]) else { return nil }
            let valueStart = key.index(after: colon)
            var valueEnd = valueStart
            var consumed = 0
            while valueEnd < key.endIndex, consumed < byteCount {
                consumed += String(key[valueEnd]).utf8.count
                valueEnd = key.index(after: valueEnd)
            }
            guard consumed == byteCount else { return nil }
            result.append(String(key[valueStart..<valueEnd]))
            cursor = valueEnd
        }
        return result
    }

    static func uuid(for value: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

#if !os(tvOS)
extension Episode {
    var stableFeedURLString: String? {
        podcast?.feed.map(PodcastFeedIdentity.normalizedFeedURLString)
    }

    var stableEpisodeIdentity: EpisodeStableIdentity {
        EpisodeStableIdentity.make(
            feedURL: podcast?.feed,
            episodeGUID: guid,
            enclosureURL: url,
            episodeURL: url,
            linkURL: link,
            title: title,
            publishDate: publishDate
        )
    }

    var stableEpisodeIdentityKey: String {
        stableEpisodeIdentity.key
    }
}

extension Podcast {
    /// Stable local identity used by transcript-search scopes. Feed identity is
    /// preferred; the title fallback keeps side-loaded/imported previews
    /// searchable without relying on SwiftData's temporary persistent ID.
    var stablePodcastIdentityKey: String {
        if let feed {
            return PodcastFeedIdentity.normalizedFeedURLString(feed)
        }

        let normalizedTitle = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return StableIdentityKey.make("title", normalizedTitle)
    }
}
#endif
