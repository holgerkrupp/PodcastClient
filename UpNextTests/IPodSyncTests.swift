import Foundation
import Testing
@testable import UpNext

@Suite struct IPodSyncTests {
    private func track(_ dbid: UInt64, _ title: String, show: String = "Show") -> IPodTrack {
        IPodTrack(dbid: dbid, title: title, podcast: show, path: ":iPod_Control:Music:F00:\(dbid).mp3",
                  fileSize: 1000, durationMS: 60_000, bitrate: 128, sampleRate: 44_100, isMP3: true)
    }

    @Test func databaseKeepsForeignRecordsUnchanged() throws {
        var database = IPodDatabase(emptyNamed: "iPod")
        database.add([track(1, "Someone’s song", show: "Album")])
        let original = try IPodDatabase(data: database.serialized())

        var changed = original
        var episode = track(2, "Episode")
        episode.chapters = [.init(startMS: 0, title: "Intro")]
        changed.add([episode, track(3, "Second")])
        var reread = try IPodDatabase(data: changed.serialized())
        #expect(reread.trackIDs == [1, 2, 3])
        #expect(reread.shufflePlaylists.first { $0.kind == 1 }?.trackIDs.count == 3)
        #expect(reread.shufflePlaylists.first { $0.kind == 3 }?.trackIDs.count == 3)

        reread.remove([2, 3])
        let cleaned = try IPodDatabase(data: reread.serialized())
        #expect(cleaned.trackIDs == [1])
        // Removing what was added leaves the database as it was.
        #expect(cleaned.serialized() == original.serialized())
    }

    @Test func playCountsAreMergedByTrackPosition() throws {
        var database = IPodDatabase(emptyNamed: "iPod")
        database.add([track(1, "First"), track(2, "Second")])
        var file = IPodByteWriter()
        file.tag("mhdp")
        file.u32(96)
        file.u32(16)
        file.u32(2)
        file.zeros(80)
        file.zeros(16)
        file.u32(1)
        file.u32(IPodTime.stamp(Date(timeIntervalSince1970: 1_700_000_000)))
        file.u32(42_000)
        file.u32(0)

        database.merge(playCounts: try IPodPlayCounts.parse(file.data))

        #expect(database.playState(of: 1)?.playCount == 0)
        let second = try #require(database.playState(of: 2))
        #expect(second.playCount == 1)
        #expect(second.bookmarkMS == 42_000)
        #expect(second.lastPlayed == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func checksumTablesAndSignature() throws {
        #expect(Array(IPodHash58.tables.forward.prefix(8)) == [0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5])
        #expect(Array(IPodHash58.tables.inverse.prefix(4)) == [0x52, 0x09, 0x6A, 0xD5])
        let id = try #require(IPodHash58.firewireID("0x000A27001234ABCD"))
        var data = IPodDatabase(emptyNamed: "iPod").serialized()
        let unsigned = data
        IPodHash58.sign(&data, firewireID: id)
        // Database ID and the other masked block survive signing.
        #expect(data[0x18..<0x20] == unsigned[0x18..<0x20])
        #expect(data.u16(at: 0x30) == 1)
        #expect(data[0x58..<0x6C] != unsigned[0x58..<0x6C])
        var again = data
        IPodHash58.sign(&again, firewireID: id)
        #expect(again == data)
    }

    @Test func plannerLimitsPerShowAndKeepsIntactEpisodes() {
        func episode(_ name: String, day: Double) -> IPodEpisode {
            IPodEpisode(url: URL(string: "https://example.com/\(name)")!, title: name, podcast: "Show",
                        releaseDate: Date(timeIntervalSince1970: day * 86_400))
        }
        let old = episode("old", day: 1), mid = episode("mid", day: 2), new = episode("new", day: 3)
        let selected = IPodSyncPlanner.select([old, new, mid, new], perPodcast: 2)
        #expect(selected.map(\.title) == ["new", "mid"])

        let manifest = IPodManifest(items: [
            .init(key: old.key, dbid: 1, file: "a", size: 1),
            .init(key: mid.key, dbid: 2, file: "b", size: 1),
            .init(key: new.key, dbid: 3, file: "c", size: 1)
        ])
        let plan = IPodSyncPlanner.plan(desired: selected, manifest: manifest, intact: [1, 2])
        #expect(plan.keep.map(\.dbid) == [2])
        #expect(plan.remove.map(\.dbid) == [1, 3])
        #expect(plan.add.map(\.title) == ["new"])
    }

    @Test(arguments: [IPodModel.video, .classic, .shuffle2, .shuffle4])
    func syncAddsAndRemovesOnItsOwnFilesOnly(model: IPodModel) async throws {
        let root = URL.temporaryDirectory.appending(path: "ipod-test-\(UUID().uuidString)")
        let iTunes = root.appending(path: "iPod_Control/iTunes")
        try FileManager.default.createDirectory(at: iTunes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var existing = IPodDatabase(emptyNamed: "iPod")
        existing.add([track(7, "Own song", show: "Album")])
        try existing.serialized().write(to: iTunes.appending(path: "iTunesDB"))

        let audio = root.appending(path: "source.mp3")
        try Data(repeating: 1, count: 4096).write(to: audio)
        let episode = IPodEpisode(url: URL(string: "https://example.com/1.mp3")!, title: "Episode",
                                  podcast: "Show", localFile: audio,
                                  artworkURL: URL(string: "https://example.com/cover.png"))
        let engine = IPodSyncEngine(root: root, model: model,
                                    firewireID: IPodHash58.firewireID("000A27001234ABCD"), name: "iPod")
        func sync(_ desired: [IPodEpisode]) async throws -> IPodSyncResult {
            try await engine.sync(
                desired: desired,
                maximumBytes: nil,
                prepare: { IPodPreparedAudio(file: $0.localFile!, isMP3: true, durationMS: 1000,
                                             bitrate: 128, sampleRate: 44_100) },
                artwork: { _ in Self.png },
                progress: { _ in })
        }
        func database() throws -> IPodDatabase {
            try IPodDatabase(data: Data(contentsOf: iTunes.appending(path: "iTunesDB")))
        }

        let first = try await sync([episode])
        #expect(first.added == 1)
        #expect(try database().trackCount == 2)
        let copied = try #require(try database().shuffleTracks.last)
        let file = root.appending(path: copied.slashPath)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: iTunes.appending(path: "iTunesSD").path) == model.isShuffle)
        for format in model.artworkFormats {
            let ithmb = root.appending(path: "iPod_Control/Artwork/F\(format.id)_90.ithmb")
            #expect(try Data(contentsOf: ithmb).count == format.edge * format.edge * 2)
        }

        let second = try await sync([episode])
        #expect(second == IPodSyncResult(added: 0, removed: 0, kept: 1))

        let last = try await sync([])
        #expect(last.removed == 1)
        #expect(try database().trackIDs == [7])
        #expect(FileManager.default.fileExists(atPath: file.path) == false)
        #expect(FileManager.default.fileExists(atPath: iTunes.appending(path: "iTunesDB.upnext.bak").path))
    }

    @Test func damagedDatabaseIsNeverOverwritten() async throws {
        let root = URL.temporaryDirectory.appending(path: "ipod-test-\(UUID().uuidString)")
        let database = root.appending(path: "iPod_Control/iTunes/iTunesDB")
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let damaged = Data("mhbd but not really".utf8)
        try damaged.write(to: database)
        let engine = IPodSyncEngine(root: root, model: .video, firewireID: nil, name: "iPod")

        await #expect(throws: IPodSyncError.unreadableDatabase) {
            try await engine.sync(desired: [], maximumBytes: nil,
                                  prepare: { _ in throw CancellationError() },
                                  artwork: { _ in nil }, progress: { _ in })
        }
        #expect(try Data(contentsOf: database) == damaged)
    }

    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpcJwAAAABJRU5ErkJggg==")!
}
