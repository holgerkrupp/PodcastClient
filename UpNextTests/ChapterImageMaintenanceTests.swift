import SwiftData
import XCTest
@testable import UpNext

#if os(iOS)
import UIKit

final class ChapterImageMaintenanceTests: XCTestCase {
    func testDiskCompactionPreservesQueueBookmarksAndChapterState() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapterImages-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Library.sqlite")
        func openContainer() throws -> ModelContainer {
            try ModelContainer(
                for: Podcast.self, PodcastMetaData.self, Episode.self, EpisodeMetaData.self,
                Playlist.self, PlaylistEntry.self, Marker.self, Bookmark.self,
                configurations: ModelConfiguration(url: storeURL, cloudKitDatabase: .none)
            )
        }
        let imageData = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 800, height: 800))
            .image { context in
                UIColor.orange.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 800, height: 800))
            }.pngData())
        let queuedURL = URL(string: "https://example.com/queued.mp3")!
        let outsideURL = URL(string: "https://example.com/outside.mp3")!
        do {
            let writer = ModelContext(try openContainer())
            let queued = Episode(title: "Queued", url: queuedURL)
            let outside = Episode(title: "Outside queue", url: outsideURL)
            writer.insert(queued)
            writer.insert(outside)
            queued.chapters = [Marker(start: 0, title: "Queued chapter", type: .mp3, imageData: imageData)]
            let chapter = Marker(start: 12, title: "Stored chapter", type: .mp3, imageData: imageData, duration: 30)
            chapter.shouldPlay = false
            chapter.progress = 0.4
            outside.chapters = [chapter, Marker(start: 42, title: "Invalid image", imageData: Data([1, 2, 3]))]
            let bookmark = Bookmark(start: 20, title: "Keep bookmark", type: .bookmark, imageData: imageData)
            outside.bookmarks = [bookmark]
            let queue = Playlist.ensureDefaultQueue(in: writer)
            let entry = PlaylistEntry(episode: queued, order: 0)
            writer.insert(entry)
            entry.playlist = queue
            try writer.save()
        }

        let originalLoader = ChapterExtractionHooks.loadRemoteEmbeddedChapters
        defer { ChapterExtractionHooks.loadRemoteEmbeddedChapters = originalLoader }
        // Restoration must start only after compaction is durable. Read through
        // another context, as a feed refresh can do while this loader awaits.
        // Keep this test offline; no source means queued artwork stays as-is.
        ChapterExtractionHooks.loadRemoteEmbeddedChapters = { _, _ in
            do {
                let context = ModelContext(try openContainer())
                let outside = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first { $0.url == outsideURL })
                let data = try XCTUnwrap(outside.chapters?.first { $0.imageData != Data([1, 2, 3]) }?.imageData)
                XCTAssertLessThan(data.count, imageData.count, "Compaction must commit before restoration suspends")
            } catch {
                XCTFail("Could not read compacted artwork: \(error)")
            }
            return []
        }
        let container = try openContainer()
        let actor = EpisodeActor(modelContainer: container)
        let result = await actor.maintainChapterImageStorage()
        XCTAssertEqual(result.optimizedImageCount, 1)
        XCTAssertGreaterThan(result.optimizedBytesSaved, 0)
        XCTAssertEqual(result.restoredImageCount, 0)

        let reader = ModelContext(try openContainer())
        let episodes = try reader.fetch(FetchDescriptor<Episode>())
        let queued = try XCTUnwrap(episodes.first { $0.url == queuedURL })
        let outside = try XCTUnwrap(episodes.first { $0.url == outsideURL })
        let chapter = try XCTUnwrap(outside.chapters?.first { $0.title == "Stored chapter" })
        let compactData = try XCTUnwrap(chapter.imageData)
        XCTAssertLessThan(compactData.count, imageData.count)
        XCTAssertLessThanOrEqual(try XCTUnwrap(UIImage(data: compactData)).size.width, 240)
        XCTAssertEqual(chapter.start, 12)
        XCTAssertEqual(chapter.duration, 30)
        XCTAssertEqual(chapter.progress, 0.4)
        XCTAssertFalse(chapter.shouldPlay)
        XCTAssertEqual(queued.chapters?.first?.imageData, imageData)
        XCTAssertEqual(outside.bookmarks?.first?.imageData, imageData)
        XCTAssertEqual(outside.chapters?.first { $0.title == "Invalid image" }?.imageData, Data([1, 2, 3]))
        XCTAssertEqual(try reader.fetchCount(FetchDescriptor<PlaylistEntry>()), 1)

        // Reuse the actor after a different context deletes/replaces chapters.
        // A fresh compaction context must read current rows rather than its old
        // relationship graph, and a second pass must otherwise be idempotent.
        let unchanged = await actor.maintainChapterImageStorage()
        XCTAssertEqual(unchanged.optimizedImageCount, 0)
        for old in outside.chapters ?? [] { reader.delete(old) }
        outside.chapters = [Marker(start: 60, title: "Replacement", type: .mp3, imageData: imageData)]
        try reader.save()
        let replaced = await actor.maintainChapterImageStorage()
        XCTAssertEqual(replaced.optimizedImageCount, 1)
        let finalReader = ModelContext(try openContainer())
        let finalEpisodes = try finalReader.fetch(FetchDescriptor<Episode>())
        let finalOutside = try XCTUnwrap(finalEpisodes.first { $0.url == outsideURL })
        XCTAssertEqual(finalOutside.chapters?.map(\.title), ["Replacement"])
        XCTAssertEqual(finalOutside.bookmarks?.first?.imageData, imageData)
    }
}
#endif
