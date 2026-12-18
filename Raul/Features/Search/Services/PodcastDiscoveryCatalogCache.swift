import Foundation

/// Process-local cache for public Apple Podcasts discovery data. Personal RSS
/// URLs and credentials never enter this cache.
actor PodcastDiscoveryCatalogCache {
    static let shared = PodcastDiscoveryCatalogCache()

    private struct Entry<Value> {
        let value: Value
        let expiresAt: Date
    }

    private var feedEntries: [String: Entry<[PodcastFeed]>] = [:]
    private var feedTasks: [String: Task<[PodcastFeed], Never>] = [:]
    private var genreEntries: [String: Entry<[AppleGenre]>] = [:]
    private var genreTasks: [String: Task<[AppleGenre], Never>] = [:]

    func feeds(
        for key: String,
        ttl: TimeInterval,
        load: @escaping @Sendable () async -> [PodcastFeed]
    ) async -> [PodcastFeed] {
        if let entry = feedEntries[key], entry.expiresAt > .now {
            return entry.value
        }
        let task: Task<[PodcastFeed], Never>
        if let inFlight = feedTasks[key] {
            task = inFlight
        } else {
            task = Task { await load() }
            feedTasks[key] = task
        }

        let value = await task.value
        feedTasks[key] = nil
        let isPublicCatalogData = value.allSatisfy {
            $0.accessCredential == nil && $0.url?.isLikelyPrivatePodcastURL != true
        }
        if value.isEmpty == false, isPublicCatalogData {
            feedEntries[key] = Entry(value: value, expiresAt: .now.addingTimeInterval(ttl))
        }
        return value
    }

    func genres(
        for key: String,
        ttl: TimeInterval,
        load: @escaping @Sendable () async -> [AppleGenre]
    ) async -> [AppleGenre] {
        if let entry = genreEntries[key], entry.expiresAt > .now {
            return entry.value
        }
        let task: Task<[AppleGenre], Never>
        if let inFlight = genreTasks[key] {
            task = inFlight
        } else {
            task = Task { await load() }
            genreTasks[key] = task
        }

        let value = await task.value
        genreTasks[key] = nil
        if value.isEmpty == false {
            genreEntries[key] = Entry(value: value, expiresAt: .now.addingTimeInterval(ttl))
        }
        return value
    }
}
