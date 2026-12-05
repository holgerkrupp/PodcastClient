import SwiftData
import XCTest
@testable import UpNext

@MainActor
final class UpNextAutoDownloadDefaultMigrationTests: XCTestCase {
    func testEnablesUpNextOnceAndLeavesOtherPlaylistsAlone() throws {
        let fixture = try makeFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let changed = UpNextAutoDownloadDefaultMigration.runIfNeeded(
            modelContainer: fixture.container,
            defaults: fixture.defaults,
            userStateContainer: fixture.userState
        )

        XCTAssertTrue(changed)
        XCTAssertTrue(fixture.queue.autoDownloadEnabled)
        XCTAssertNil(fixture.queue.autoDownloadEpisodeLimit)
        XCTAssertFalse(fixture.custom.autoDownloadEnabled)

        let records = try ModelContext(fixture.userState).fetch(FetchDescriptor<PlaylistSync>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.autoDownloadEnabled, true)

        // A later explicit "off" is the user's choice and is never reverted.
        fixture.queue.autoDownloadEnabled = false
        try fixture.container.mainContext.save()
        XCTAssertFalse(UpNextAutoDownloadDefaultMigration.runIfNeeded(
            modelContainer: fixture.container,
            defaults: fixture.defaults,
            userStateContainer: fixture.userState
        ))
        XCTAssertFalse(fixture.queue.autoDownloadEnabled)
    }

    func testMissingQueueRetriesOnALaterLaunch() throws {
        let fixture = try makeFixture(includeQueue: false)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        XCTAssertFalse(UpNextAutoDownloadDefaultMigration.runIfNeeded(
            modelContainer: fixture.container,
            defaults: fixture.defaults,
            userStateContainer: fixture.userState
        ))
        XCTAssertFalse(fixture.defaults.bool(forKey: UpNextAutoDownloadDefaultMigration.completedKey))
    }

    private struct Fixture {
        let container: ModelContainer
        let userState: ModelContainer
        let queue: Playlist
        let custom: Playlist
        let defaults: UserDefaults
        let suiteName: String
    }

    private func makeFixture(includeQueue: Bool = true) throws -> Fixture {
        let container = try ModelContainer(
            for: Podcast.self, PodcastMetaData.self, Episode.self, EpisodeMetaData.self,
            Playlist.self, PlaylistEntry.self, Marker.self, Bookmark.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = container.mainContext
        let queue = Playlist()
        if includeQueue { context.insert(queue) }
        let custom = Playlist()
        custom.title = "Commute"
        custom.deleteable = true
        context.insert(custom)
        try context.save()

        let suiteName = "UpNextAutoDownloadDefaultMigrationTests-\(UUID().uuidString)"
        return Fixture(
            container: container,
            userState: try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true),
            queue: queue,
            custom: custom,
            defaults: UserDefaults(suiteName: suiteName)!,
            suiteName: suiteName
        )
    }
}
