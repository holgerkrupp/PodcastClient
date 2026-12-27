import Foundation
import SwiftData
import XCTest
@testable import UpNext

final class PlaybackPositionPolicyTests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + seconds) }

    private func session(_ position: Double, at time: TimeInterval, knownThrough: TimeInterval? = nil) -> RemotePlaybackSession {
        RemotePlaybackSession(
            episodeURL: "https://example.com/a.mp3", position: position, isPlaying: false,
            updatedAt: date(time), feedURL: "https://example.com/feed.xml", episodeID: "guid:a",
            knownThrough: knownThrough.map(date)
        )
    }

    private func local(_ position: Double, at time: TimeInterval, knownThrough: TimeInterval? = nil) -> PlaybackPositionPolicy.Local {
        .init(position: position, updatedAt: date(time), knownThrough: knownThrough.map(date))
    }

    /// iPhone plays to 40:00. The iPad has not heard of it and starts at 10:00.
    func testPlaybackStartedAtAnOutdatedPositionNeverWins() {
        let iPhone = session(2_400, at: 100)
        XCTAssertEqual(PlaybackPositionPolicy.continuation(from: [iPhone], local: local(600, at: 200)), iPhone)
        let iPad = session(610, at: 210)
        XCTAssertNil(PlaybackPositionPolicy.continuation(from: [iPad], local: local(2_400, at: 100)))
    }

    func testDeliberateRewindIsFollowedAndNotUndone() {
        let rewound = session(300, at: 200, knownThrough: 100)
        XCTAssertEqual(PlaybackPositionPolicy.continuation(from: [rewound], local: local(2_400, at: 100)), rewound)
        XCTAssertNil(PlaybackPositionPolicy.continuation(
            from: [session(2_400, at: 100)], local: local(300, at: 200, knownThrough: 100)
        ))
    }

    func testFurthestUnknownSessionWinsAmongSeveralDevices() {
        let mac = session(3_000, at: 50)
        XCTAssertEqual(
            PlaybackPositionPolicy.continuation(from: [session(900, at: 100), mac], local: local(600, at: 200)), mac
        )
    }

    func testSyncedRowDoesNotHideWhatTheKeyValueEntryKnows() {
        let beacon = PlaybackSessionBeacon(
            feedURL: "https://example.com/feed.xml", episodeID: "guid:a", episodeURL: "https://example.com/a.mp3",
            position: 300, isPlaying: false, updatedAt: date(200), knownThrough: date(100)
        )
        let same = PlaybackPositionPolicy.merged(rows: ["iPad": session(300, at: 203)], beacons: ["iPad": beacon])
        XCTAssertEqual(same, [RemotePlaybackSession(beacon)])
        let newer = session(500, at: 300)
        XCTAssertEqual(PlaybackPositionPolicy.merged(rows: ["iPad": newer], beacons: ["iPad": beacon]), [newer])
    }

    @MainActor
    func testImportKeepsTheFurthestPositionUnlessTheOtherDeviceKnewIt() async throws {
        let now = Date()
        // Local 2400 at -100 s; the other device saved a newer, lower position.
        let outdated = try await importedPosition(local: (2_400, 2_400), localDate: now - 100, state: (610, 610), stateDate: now)
        XCTAssertEqual(outdated, 2_400)
        let rewind = try await importedPosition(local: (2_400, 2_400), localDate: now - 100, state: (300, 2_400), stateDate: now)
        XCTAssertEqual(rewind, 300)
        // The late arrival of a position that is older but further.
        let late = try await importedPosition(local: (610, 610), localDate: now, state: (2_400, 2_400), stateDate: now - 100)
        XCTAssertEqual(late, 2_400)
        let ownRewind = try await importedPosition(local: (300, 2_400), localDate: now, state: (2_400, 2_400), stateDate: now - 100)
        XCTAssertEqual(ownRewind, 300)
    }

    @MainActor
    private func importedPosition(
        local: (position: Double, furthest: Double), localDate: Date,
        state: (position: Double, furthest: Double), stateDate: Date
    ) async throws -> Double? {
        let runtime = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        let episode = Episode(guid: "a", title: "A", url: URL(string: "https://example.com/a.mp3")!, podcast: podcast)
        runtime.mainContext.insert(podcast)
        runtime.mainContext.insert(episode)
        let metadata = episode.metaData ?? EpisodeMetaData()
        episode.metaData = metadata
        metadata.playPosition = local.position
        metadata.maxPlayposition = local.furthest
        metadata.lastPlayed = localDate
        metadata.stateUpdatedAt = localDate
        try runtime.mainContext.save()
        let identity = episode.stableEpisodeIdentity
        userState.mainContext.insert(EpisodeStateSync(
            feedURL: identity.feedURL, episodeID: identity.episodeID,
            playPosition: state.position, maxPlayPosition: state.furthest,
            lastPlayedAt: stateDate, updatedAt: stateDate
        ))
        try userState.mainContext.save()
        let suite = "PlaybackPositionPolicyTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let result = await StoreSplitUserStateImporter.apply(
            legacyContainer: runtime, userStateContainer: userState,
            projectListeningHistoryToLegacy: false, changedStreams: [.episodeState], cursorSuiteName: suite
        )
        XCTAssertEqual(result.failed, 0)
        return try ModelContext(runtime).fetch(FetchDescriptor<EpisodeMetaData>()).first?.playPosition
    }
}
