import Foundation
import SwiftData
import XCTest
@testable import UpNext

/// Starting an episode used to return it to the Inbox: the player saved an
/// older copy of its state over the one an actor had just stored.
@MainActor
final class EpisodeStateAdoptionTests: XCTestCase {
    func testPlayerEditKeepsStateSavedElsewhere() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(url: folder.appending(path: "Test.sqlite"), cloudKitDatabase: .none)
        )
        let player = container.mainContext
        let metadata = EpisodeMetaData()
        player.insert(metadata)
        try player.save()

        metadata.playPosition = 42
        let actor = ModelContext(container)
        let stored = try XCTUnwrap(actor.fetch(FetchDescriptor<EpisodeMetaData>()).first)
        stored.setInboxMembership(false)
        stored.setFavorite(true)
        stored.totalListenTime = 90
        try actor.save()

        metadata.adoptStoredState()
        try player.save()

        let result = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<EpisodeMetaData>()).first)
        XCTAssertEqual(result.playPosition, 42)
        XCTAssertEqual(result.isInbox, false)
        XCTAssertTrue(result.isFavorite)
        XCTAssertEqual(result.totalListenTime, 90)
    }
}
