//
//  IPodLibrary.swift
//
//  Reads the episodes to sync from the library. Read-only.
//

#if os(macOS)
import Foundation
import SwiftData

@ModelActor
actor IPodLibrary {
    struct Source: Sendable {
        var playlists: [(id: UUID, title: String)] = []
        var podcasts: [(feed: URL, title: String)] = []
    }

    func sources() throws -> Source {
        let playlists = Playlist.visibleSorted(try modelContext.fetch(FetchDescriptor<Playlist>()))
        var podcasts = FetchDescriptor<Podcast>(sortBy: [SortDescriptor(\.title)])
        podcasts.propertiesToFetch = [\.title, \.feed]
        return Source(
            playlists: playlists.map { ($0.id, $0.displayTitle) },
            podcasts: try modelContext.fetch(podcasts)
                .filter { $0.metaData?.isSubscribed != false }
                .compactMap { podcast in podcast.feed.map { ($0, podcast.title) } }
        )
    }

    /// Unplayed episodes of the selected playlists and shows, in that order.
    func episodes(for configuration: IPodSyncConfiguration) async throws -> [IPodEpisode] {
        var result: [Episode] = []
        for id in configuration.playlistIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let actor = try? PlaylistModelActor(modelContainer: modelContainer, playlistID: id) else { continue }
            for url in try await actor.orderedEpisodeURLs() {
                if let episode = try episode(url) { result.append(episode) }
            }
        }
        for feed in configuration.podcastFeeds.sorted(by: { $0.absoluteString < $1.absoluteString }) {
            var descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.podcast != nil && $0.podcast!.feed == feed },
                sortBy: [SortDescriptor(\.publishDate, order: .reverse)]
            )
            // Enough to find the wanted number of unplayed ones.
            let limit = configuration.episodesPerPodcast
            descriptor.fetchLimit = limit > 0 ? limit * 10 + 20 : 200
            let unplayed = try modelContext.fetch(descriptor).filter {
                $0.isPlayed == false && $0.metaData?.isArchived != true
            }
            result += limit > 0 ? Array(unplayed.prefix(limit)) : unplayed
        }
        let episodes = result.filter { $0.isPlayed == false }.compactMap(Self.describe)
        return IPodSyncPlanner.select(episodes, perPodcast: configuration.episodesPerPodcast)
    }

    /// Looks up which library episodes the keys on the iPod belong to.
    func libraryState(for keys: Set<String>) throws -> [String: (url: URL, lastPlayed: Date?, isPlayed: Bool, duration: Double?)] {
        guard keys.isEmpty == false else { return [:] }
        var remaining = keys
        var result: [String: (url: URL, lastPlayed: Date?, isPlayed: Bool, duration: Double?)] = [:]
        var descriptor = FetchDescriptor<Episode>(sortBy: [SortDescriptor(\.publishDate, order: .reverse)])
        descriptor.propertiesToFetch = [\.url]
        descriptor.fetchLimit = 500
        var offset = 0
        // Newest first: the episodes on an iPod are nearly always recent.
        while remaining.isEmpty == false {
            descriptor.fetchOffset = offset
            let page = try modelContext.fetch(descriptor)
            if page.isEmpty { break }
            offset += page.count
            for episode in page {
                guard let url = episode.url else { continue }
                let key = IPodEpisode.key(for: url)
                guard remaining.remove(key) != nil else { continue }
                result[key] = (url, episode.metaData?.lastPlayed, episode.isPlayed, episode.duration)
            }
        }
        return result
    }

    private func episode(_ url: URL) throws -> Episode? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.url == url })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private static func describe(_ episode: Episode) -> IPodEpisode? {
        guard let url = episode.url, EpisodeMedia.isVideo(url: url, mimeType: episode.mediaType) == false else {
            return nil
        }
        let notes = (episode.content ?? episode.desc)?.plainTextFromHTML() ?? ""
        return IPodEpisode(
            url: url,
            title: episode.title,
            podcast: episode.displayPodcastTitle ?? "",
            feed: episode.podcast?.feed,
            notes: String(notes.prefix(4000)),
            releaseDate: episode.publishDate,
            duration: episode.duration,
            playPosition: episode.metaData?.playPosition ?? 0,
            lastPlayed: episode.metaData?.lastPlayed,
            localFile: episode.localFile,
            artworkURL: episode.imageURL ?? episode.podcast?.imageURL,
            chapters: episode.chaptersForDisplay().compactMap { marker in
                marker.start.map { IPodChapter(startMS: Int($0 * 1000), title: marker.title) }
            }.sorted { $0.startMS < $1.startMS }
        )
    }
}
#endif
