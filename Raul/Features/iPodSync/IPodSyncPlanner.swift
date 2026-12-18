//
//  IPodSyncPlanner.swift
//
//  Settings for one iPod and the decision what to copy and what to remove.
//

import CryptoKit
import Foundation

/// Stored per iPod on this Mac; it is not synced.
struct IPodSyncConfiguration: Codable, Equatable, Sendable {
    var playlistIDs: Set<UUID> = []
    var podcastFeeds: Set<URL> = []
    /// Unplayed episodes kept per show; 0 means no limit.
    var episodesPerPodcast = 5
    /// Upper limit for the audio Up Next puts on the iPod; 0 means no limit.
    var maximumGigabytes = 0
    var importPlayback = true

    var maximumBytes: Int? {
        maximumGigabytes > 0 ? maximumGigabytes * 1_000_000_000 : nil
    }

    var hasSources: Bool {
        playlistIDs.isEmpty == false || podcastFeeds.isEmpty == false
    }

    private static func key(_ volumeID: String) -> String { "iPodSync.configuration.\(volumeID)" }

    static func load(volumeID: String, defaults: UserDefaults = .standard) -> IPodSyncConfiguration {
        defaults.data(forKey: key(volumeID))
            .flatMap { try? JSONDecoder().decode(IPodSyncConfiguration.self, from: $0) }
            ?? IPodSyncConfiguration()
    }

    func save(volumeID: String, defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key(volumeID))
    }
}

/// An episode the library wants on the iPod.
struct IPodEpisode: Equatable, Sendable {
    var url: URL
    var title: String
    var podcast: String
    var feed: URL?
    var notes: String = ""
    var releaseDate: Date?
    var duration: Double?
    var playPosition: Double = 0
    var lastPlayed: Date?
    var localFile: URL?
    var artworkURL: URL?
    var chapters: [IPodChapter] = []

    /// Identifies the episode on the iPod without writing its address there:
    /// private feed URLs can contain access tokens.
    var key: String { Self.key(for: url) }

    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// What Up Next has put on the iPod. Only these files and tracks are ever
/// removed; everything else on the iPod is left alone.
struct IPodManifest: Codable, Equatable {
    struct Item: Codable, Equatable {
        var key: String
        var dbid: UInt64
        /// Path below the iPod's root, with slashes.
        var file: String
        var size: Int
        /// The image used for the cover, so it can be rebuilt.
        var artworkURL: URL?
    }

    var items: [Item] = []
}

enum IPodSyncPlanner {
    /// Applies the per-show limit and removes duplicates, keeping the order.
    static func select(_ episodes: [IPodEpisode], perPodcast limit: Int) -> [IPodEpisode] {
        var seen: Set<String> = []
        let unique = episodes.filter { seen.insert($0.key).inserted }
        guard limit > 0 else { return unique }
        var allowed: Set<String> = []
        for (_, show) in Dictionary(grouping: unique, by: { $0.feed?.absoluteString ?? $0.podcast }) {
            let newest = show.sorted { ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast) }
            allowed.formUnion(newest.prefix(limit).map(\.key))
        }
        return unique.filter { allowed.contains($0.key) }
    }

    struct Plan: Equatable {
        var keep: [IPodManifest.Item] = []
        var remove: [IPodManifest.Item] = []
        var add: [IPodEpisode] = []
    }

    /// `intact` are the manifest items whose track and file still exist.
    static func plan(
        desired: [IPodEpisode],
        manifest: IPodManifest,
        intact: Set<UInt64>
    ) -> Plan {
        let wanted = Set(desired.map(\.key))
        var plan = Plan()
        var kept: Set<String> = []
        for item in manifest.items {
            if wanted.contains(item.key), intact.contains(item.dbid), kept.insert(item.key).inserted {
                plan.keep.append(item)
            } else {
                plan.remove.append(item)
            }
        }
        plan.add = desired.filter { kept.contains($0.key) == false }
        return plan
    }
}
