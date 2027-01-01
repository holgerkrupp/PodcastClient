import SwiftData
import XCTest
@testable import UpNext

/// "Saved for Later" was merged into Favorites. Nothing saved before that may
/// get lost, whether it is a flag on an episode or a smart playlist rule.
@MainActor
final class SavedForLaterMergeTests: XCTestCase {
    func testFavoritesIncludeEpisodesSavedForLater() async throws {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        for title in ["Favorite", "Saved", "Neither"] {
            let episode = Episode(
                guid: title,
                title: title,
                url: URL(string: "https://example.com/\(title).mp3")!,
                duration: 100
            )
            context.insert(episode)
            let metadata = episode.metaData ?? EpisodeMetaData()
            episode.metaData = metadata
            metadata.isFavorite = title == "Favorite"
            metadata.isSavedForLater = title == "Saved"
        }
        try context.save()

        let ids = try await EpisodeListQueryActor(modelContainer: container).favoriteEpisodeIDs()
        let titles = ids.compactMap { (context.model(for: $0) as? Episode)?.title }

        XCTAssertEqual(Set(titles), ["Favorite", "Saved"])
    }

    func testRemovingAFavoriteClearsTheSavedFlag() {
        let metadata = EpisodeMetaData()
        metadata.isSavedForLater = true
        XCTAssertTrue(metadata.countsAsFavorite)

        metadata.setFavorite(false)

        XCTAssertFalse(metadata.countsAsFavorite)
        XCTAssertFalse(metadata.isSavedForLater)
    }

    func testSavedForLaterRuleIsReadAsFavorite() throws {
        let rule = SmartPlaylistRule(field: .favorite, comparator: .equals, query: "Yes")
        let filter = SmartPlaylistFilter(
            rules: [rule],
            rootGroup: SmartPlaylistRuleGroup(children: [.rule(rule)])
        )
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(filter), encoding: .utf8))
        let oldJSON = json.replacing("\"favorite\"", with: "\"savedForLater\"")
        XCTAssertNotEqual(json, oldJSON)

        let decoded = try JSONDecoder().decode(SmartPlaylistFilter.self, from: Data(oldJSON.utf8))

        XCTAssertEqual(decoded, filter)
        XCTAssertThrowsError(try JSONDecoder().decode(SmartPlaylistField.self, from: Data("\"unknown\"".utf8)))
    }

    func testFavoriteRuleSurvivesTheLibraryStore() throws {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let filter = SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .favorite, comparator: .equals, query: "Yes")])
        let playlist = Playlist()
        playlist.title = "Rules"
        playlist.smartFilter = filter
        context.insert(playlist)
        try context.save()

        let stored = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Playlist>()).first { $0.title == "Rules" })

        XCTAssertEqual(stored.smartFilter, filter)
    }
}
