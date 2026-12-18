//
//  IPodShuffleDatabase.swift
//
//  The iPod shuffle plays from its own small index, `iTunesSD`. The first two
//  generations use a flat big-endian list, the later ones a chunked format
//  with playlists.
//

import Foundation

struct IPodShuffleTrack: Equatable {
    var id: Int
    var dbid: UInt64
    var path: String
    var startMS: Int
    var stopMS: Int
    var volume: Int
    var bookmarkMS: Int
    var skipWhenShuffling: Bool
    var rememberPosition: Bool
    var isPodcastOrBook: Bool

    var slashPath: String { path.replacing(":", with: "/") }

    var fileType: Int {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp3": 1
        case "wav": 4
        default: 2
        }
    }
}

struct IPodShufflePlaylist: Equatable {
    var id: UInt64
    /// 1 everything, 2 ordinary playlist, 3 podcasts.
    var kind: Int
    var trackIDs: [Int]
}

enum IPodShuffleDatabase {
    static func data(tracks: [IPodShuffleTrack], playlists: [IPodShufflePlaylist], model: IPodModel) -> Data {
        switch model {
        case .shuffle1, .shuffle2: flat(tracks)
        default: chunked(tracks, playlists)
        }
    }

    private static func flat(_ tracks: [IPodShuffleTrack]) -> Data {
        var writer = IPodByteWriter()
        writer.u24BE(tracks.count)
        writer.u24BE(0x010600)
        writer.u24BE(0x12)
        writer.u24BE(0)
        writer.u24BE(0)
        writer.u24BE(0)
        for track in tracks {
            writer.u24BE(0x00022E)
            writer.u24BE(0x5AA501)
            writer.u24BE(track.startMS / 256)
            writer.u24BE(0)
            writer.u24BE(0)
            writer.u24BE(track.stopMS / 256)
            writer.u24BE(0)
            writer.u24BE(0)
            writer.u24BE((max(-255, min(255, track.volume)) + 255) * 201 / 511)
            writer.u24BE(track.fileType)
            writer.u24BE(0x200)
            let path = Array(track.slashPath.utf16.prefix(261))
            path.forEach { writer.u16(Int($0)) }
            writer.zeros(2 * (261 - path.count))
            writer.u8(track.skipWhenShuffling ? 1 : 0)
            writer.u8(track.rememberPosition ? 1 : 0)
            writer.u8(0)
        }
        return writer.data
    }

    private static func chunked(_ tracks: [IPodShuffleTrack], _ playlists: [IPodShufflePlaylist]) -> Data {
        let lists = playlists.filter { $0.trackIDs.isEmpty == false }
        var writer = IPodByteWriter()
        writer.tag("bdhs")
        writer.u32(0x0200_0003)
        writer.u32(64)
        writer.u32(tracks.count)
        writer.u32(lists.count)
        writer.zeros(8)
        writer.zeros(4) // no volume limit, no VoiceOver recordings
        writer.u32(tracks.count(where: { $0.isPodcastOrBook == false }))
        writer.u32(64) // track header offset
        writer.u32(0) // playlist header offset, set below
        writer.zeros(20)

        let trackHeader = writer.count
        writer.tag("hths")
        writer.u32(20 + 4 * tracks.count)
        writer.u32(tracks.count)
        writer.zeros(8)
        writer.zeros(4 * tracks.count)
        for (index, track) in tracks.enumerated() {
            writer.patchU32(writer.count, at: trackHeader + 20 + 4 * index)
            writer.tag("rths")
            writer.u32(372)
            writer.u32(track.startMS)
            writer.u32(track.stopMS)
            writer.u32(track.volume)
            writer.u32(track.fileType)
            var path = Data(track.slashPath.utf8.prefix(255))
            path.append(Data(count: 256 - path.count))
            writer.bytes(path)
            writer.u32(track.bookmarkMS)
            writer.u8(track.skipWhenShuffling ? 0 : 1)
            writer.u8(track.rememberPosition ? 1 : 0)
            writer.zeros(2)
            writer.zeros(12) // pregap, postgap, sample count
            writer.zeros(12) // unknown, gapless data, unknown
            writer.zeros(4) // album ID
            writer.zeros(4) // track and disc number
            writer.zeros(8)
            writer.u64(track.dbid)
            writer.zeros(4) // artist ID
            writer.zeros(32)
        }

        let playlistHeader = writer.count
        writer.patchU32(playlistHeader, at: 40)
        let podcasts = lists.count(where: { $0.kind == 3 })
        writer.tag("hphs")
        writer.u32(20 + 4 * lists.count)
        writer.u16(lists.count)
        writer.u16(0)
        writer.u16(lists.count - podcasts)
        writer.u16(lists.count(where: { $0.kind == 1 }))
        writer.u16(lists.count)
        writer.u16(0)
        writer.zeros(4 * lists.count)

        let positions = Dictionary(tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, list) in lists.enumerated() {
            writer.patchU32(writer.count, at: playlistHeader + 20 + 4 * index)
            let members = list.trackIDs.compactMap { positions[$0] }
            writer.tag("lphs")
            writer.u32(44 + 4 * members.count)
            writer.u32(members.count)
            writer.u32(members.count(where: { tracks[$0].isPodcastOrBook == false }))
            writer.u64(list.kind == 1 ? 0 : list.id)
            writer.u32(list.kind)
            writer.zeros(16)
            members.forEach { writer.u32($0) }
        }
        return writer.data
    }
}
