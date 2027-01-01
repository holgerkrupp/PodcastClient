import Foundation
import SwiftData
import XCTest
@testable import UpNext

/// Unsubscribing deletes the podcast in a background context while a view may
/// still hold it from its last query (crash report of 2026-12-04).
@MainActor
final class DeletedPodcastAccessTests: XCTestCase {
    func testLivePodcastsSurviveADeletedPodcast() throws {
        try withDeletedPodcast { podcast in
            XCTAssertTrue(LivePodcastDiscovery.entries(from: [podcast], isEnabled: true).isEmpty)
        }
    }

    /// Library rows and the podcast page have shown the flag before the delete.
    func testSubscriptionFlagSurvivesOnceItWasRead() throws {
        try withDeletedPodcast(before: { XCTAssertTrue($0.isSubscribed) }) { podcast in
            _ = podcast.isSubscribed
            _ = podcast.title
        }
    }

    private func withDeletedPodcast(
        before: (Podcast) -> Void = { _ in },
        check: (Podcast) -> Void
    ) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try ModelContainer(
            for: Podcast.self,
            configurations: ModelConfiguration(url: folder.appending(path: "Test.sqlite"), cloudKitDatabase: .none)
        )
        let writer = ModelContext(container)
        writer.insert(Podcast(feed: try XCTUnwrap(URL(string: "https://example.com/feed.xml"))))
        try writer.save()

        let podcast = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertNotNil(podcast.metaData)
        before(podcast)

        let deleter = ModelContext(container)
        for stored in try deleter.fetch(FetchDescriptor<Podcast>()) {
            deleter.delete(stored)
        }
        try deleter.save()
        check(podcast)
    }
}
