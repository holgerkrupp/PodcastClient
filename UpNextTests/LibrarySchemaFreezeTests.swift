import CoreData
import XCTest
@testable import UpNext

/// Any change to the schema of `SharedDatabase.sqlite` makes Core Data copy the
/// whole database on the next launch, which blocks the app for minutes on a large
/// library. See "Library schema is frozen" in AGENTS.md before touching these values.
final class LibrarySchemaFreezeTests: XCTestCase {
    /// Version-hash prefixes of a library created by the released app, v2026.43.
    private let releasedEntities = [
        "Bookmark": "eff6eeae3383d523",
        "CachedMissingEpisodeReference": "e303aafa75f671a0",
        "CachedTranscriptAlignment": "5e1c54e6acbb4582",
        "CachedTranscriptSynchronizationJob": "3930dac3bff5c29a",
        "Episode": "f6f089a17bf2e877",
        "EpisodeMetaData": "68c6c7cea1124a5e",
        "ListeningStat": "86d5492faddd61c4",
        "Marker": "28a771e5842a1949",
        "PlaySession": "be2d658f9d643b7c",
        "PlaySessionSummary": "901ab21b6bb8492f",
        "Playlist": "73af2cc822f3d3f2",
        "PlaylistEntry": "2015b22c693177e0",
        "Podcast": "f046e0850aa22ecc",
        "PodcastMetaData": "5c4ee7538988e90e",
        "PodcastSettings": "c77c8d61f85b0151",
        "RateSegment": "b52711d4aa0569c8",
        "TranscriptLineAndTime": "999fec89c867750e",
        "TranscriptionRecord": "06216ee4c035f8b3",
    ]

    func testLibrarySchemaMatchesTheReleasedApp() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "LibrarySchemaFreezeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "SharedDatabase.sqlite")
        let container = try ModelContainerManager.makeLegacyContainer(storageURL: url)

        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: url)
        let hashes = try XCTUnwrap(metadata[NSStoreModelVersionHashesKey] as? [String: Data])
        let current = hashes.mapValues { hash in
            String(hash.map { String(format: "%02x", $0) }.joined().prefix(16))
        }
        let changed = Set(current.keys).union(releasedEntities.keys)
            .filter { current[$0] != releasedEntities[$0] }
            .sorted()
        XCTAssertEqual(
            changed, [],
            "The library schema changed. Every user's next launch would copy their whole library. See AGENTS.md."
        )
        withExtendedLifetime(container) {}
    }
}
