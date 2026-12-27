import Foundation
import SwiftData

/// Loads podcast row covers ahead of scrolling. Episode rows only show a handful
/// of covers that stay in memory; the Library can hold hundreds, and without
/// this each one was first read or downloaded when its row appeared.
enum PodcastRowArtworkPreloader {
    private struct Artwork: Sendable {
        let url: URL
        let profile: PodcastAccessProfile?
    }

    /// Leaves most of the shared 120-image memory cache to other screens.
    private static let memoryLimit = 60

    /// Runs as long as the Library is visible; a cancelled pass resumes at the
    /// next visit because finished covers are skipped.
    static func preload(modelContainer: ModelContainer, blurRadius: CGFloat?) async {
        let artwork = await subscribedArtwork(in: modelContainer)

        // Disk only: the first rows are decoded before they scroll into view.
        for item in artwork.prefix(memoryLimit) {
            guard Task.isCancelled == false else { return }
            let profileID = SharedImageRepository.artworkProfile(item.profile)?.id
            _ = await ImageLoaderAndCache.loadPersistedUIImage(
                from: item.url,
                maxPixelSize: PodcastRowContentView.coverPixelSize,
                profileID: profileID
            )
            if let blurRadius {
                _ = await ImageLoaderAndCache.loadPersistedBlurredUIImage(
                    from: item.url,
                    radius: blurRadius,
                    maxPixelSize: PodcastRowContentView.blurPixelSize,
                    profileID: profileID
                )
            }
        }

        // Missing covers are fetched one at a time so visible rows keep
        // priority. On mobile data or in Low Data Mode only rows load covers.
        guard await AutoDownloadNetworkGate.isOnWiFi(allowsLowDataMode: false) else { return }
        for item in artwork {
            guard Task.isCancelled == false else { return }
            await SharedImageRepository.shared.storeRowArtworkOnDisk(
                for: item.url,
                coverPixelSize: PodcastRowContentView.coverPixelSize,
                blurRadius: blurRadius,
                blurPixelSize: PodcastRowContentView.blurPixelSize,
                profile: item.profile
            )
        }
    }

    /// Covers in Library order, read on a background context.
    @concurrent
    private static func subscribedArtwork(in container: ModelContainer) async -> [Artwork] {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate<Podcast> { $0.metaData?.isSubscribed != false },
            sortBy: [SortDescriptor(\Podcast.title)]
        )
        descriptor.relationshipKeyPathsForPrefetching = [\Podcast.metaData]
        let podcasts = (try? context.fetch(descriptor)) ?? []
        return podcasts.compactMap { podcast in
            podcast.imageURL.map { Artwork(url: $0, profile: storedPodcastAccessProfile(for: podcast)) }
        }
    }
}
