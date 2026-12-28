//
//  IPodDatabase.swift
//
//  Reads and writes `iPod_Control/iTunes/iTunesDB`.
//
//  Music that is already on the iPod must survive a sync, so existing records
//  are kept as the original bytes. Up Next only appends its own records,
//  removes its own records and rebuilds the sizes, counts and sort indexes
//  around them.
//

import Foundation

/// What Up Next knows about one episode it writes to the iPod.
struct IPodTrack: Equatable, Sendable {
    var dbid: UInt64
    var title: String
    var podcast: String
    var notes: String = ""
    /// iPod path with colons, for example `:iPod_Control:Music:F00:ABCD.mp3`.
    var path: String
    var fileSize: Int
    var durationMS: Int
    var bitrate: Int
    var sampleRate: Int
    var isMP3: Bool
    var releaseDate: Date?
    var addedDate: Date = .now
    var bookmarkMS: Int = 0
    var playCount: Int = 0
    var lastPlayed: Date?
    var chapters: [IPodChapter] = []
    var artworkSize: Int = 0
    var artworkID: Int = 0
}

struct IPodChapter: Equatable, Sendable {
    var startMS: Int
    var title: String
}

/// The playback state the iPod reports for one track.
struct IPodPlayState: Equatable, Sendable {
    var playCount: Int
    var bookmarkMS: Int
    var lastPlayed: Date?
}

struct IPodDatabase {
    static let podcastMediaType = 4

    fileprivate struct Playlist {
        var header: Data
        var mhods: [Data]
        var mhips: [Data]

        var isMaster: Bool { header.u8(at: 20) == 1 }
        var isPodcasts: Bool { header.u16(at: 42) == 1 }
    }

    fileprivate enum Body {
        case tracks(header: Data, items: [Data])
        case playlists(header: Data, items: [Playlist])
        case opaque(Data)
    }

    fileprivate struct Section {
        var header: Data
        var body: Body
        var type: Int { header.u32(at: 12) }
    }

    private var header: Data
    private var sections: [Section]

    // MARK: - Reading

    init(data: Data) throws {
        guard data.tag(at: 0) == "mhbd" else {
            throw IPodFormatError.unexpectedChunk(expected: "mhbd", found: data.tag(at: 0))
        }
        let headerLength = data.u32(at: 4)
        header = try data.chunk(at: 0, length: headerLength)
        sections = []
        var offset = headerLength
        for _ in 0..<data.u32(at: 20) {
            try Self.expect("mhsd", in: data, at: offset)
            let length = data.u32(at: offset + 8)
            let chunk = try data.chunk(at: offset, length: length)
            sections.append(try Self.section(chunk))
            offset += length
        }
        guard sections.contains(where: { $0.type == 1 }),
              sections.contains(where: { $0.type == 2 || $0.type == 3 }) else {
            throw IPodFormatError.unsupported(String(localized: "The iPod database has no track list or playlists."))
        }
    }

    private static func expect(_ tag: String, in data: Data, at offset: Int) throws {
        guard data.tag(at: offset) == tag, data.u32(at: offset + 4) >= 12 else {
            throw IPodFormatError.unexpectedChunk(expected: tag, found: data.tag(at: offset))
        }
    }

    private static func section(_ chunk: Data) throws -> Section {
        let headerLength = chunk.u32(at: 4)
        let header = try chunk.chunk(at: 0, length: headerLength)
        let body = try chunk.chunk(at: headerLength, length: chunk.count - headerLength)
        switch header.u32(at: 12) {
        case 1:
            try expect("mhlt", in: body, at: 0)
            let listHeader = try body.chunk(at: 0, length: body.u32(at: 4))
            var offset = listHeader.count
            var items: [Data] = []
            for _ in 0..<listHeader.u32(at: 8) {
                try expect("mhit", in: body, at: offset)
                let length = body.u32(at: offset + 8)
                items.append(try body.chunk(at: offset, length: length))
                offset += length
            }
            return Section(header: header, body: .tracks(header: listHeader, items: items))
        case 2, 3:
            try expect("mhlp", in: body, at: 0)
            let listHeader = try body.chunk(at: 0, length: body.u32(at: 4))
            var offset = listHeader.count
            var playlists: [Playlist] = []
            for _ in 0..<listHeader.u32(at: 8) {
                try expect("mhyp", in: body, at: offset)
                let length = body.u32(at: offset + 8)
                playlists.append(try playlist(body.chunk(at: offset, length: length)))
                offset += length
            }
            return Section(header: header, body: .playlists(header: listHeader, items: playlists))
        default:
            return Section(header: header, body: .opaque(body))
        }
    }

    private static func playlist(_ chunk: Data) throws -> Playlist {
        let header = try chunk.chunk(at: 0, length: chunk.u32(at: 4))
        var offset = header.count
        var mhods: [Data] = []
        for _ in 0..<header.u32(at: 12) {
            try expect("mhod", in: chunk, at: offset)
            let length = chunk.u32(at: offset + 8)
            mhods.append(try chunk.chunk(at: offset, length: length))
            offset += length
        }
        var mhips: [Data] = []
        while offset < chunk.count {
            try expect("mhip", in: chunk, at: offset)
            var length = chunk.u32(at: offset + 8)
            // Older writers do not count the position mhod into the mhip.
            while chunk.tag(at: offset + length) == "mhod", chunk.u32(at: offset + length + 8) > 0 {
                length += chunk.u32(at: offset + length + 8)
            }
            mhips.append(try chunk.chunk(at: offset, length: length))
            offset += length
        }
        return Playlist(header: header, mhods: mhods, mhips: mhips)
    }

    // MARK: - Queries

    private var trackItems: [Data] {
        for section in sections {
            if case .tracks(_, let items) = section.body { return items }
        }
        return []
    }

    var trackIDs: Set<UInt64> {
        Set(trackItems.map { $0.u64(at: 112) })
    }

    var trackCount: Int { trackItems.count }

    func playState(of dbid: UInt64) -> IPodPlayState? {
        guard let item = trackItems.first(where: { $0.u64(at: 112) == dbid }) else { return nil }
        return IPodPlayState(
            playCount: item.u32(at: 80),
            bookmarkMS: item.u32(at: 108),
            lastPlayed: IPodTime.date(item.u32(at: 88))
        )
    }

    /// All tracks in database order, for the shuffle's own index.
    var shuffleTracks: [IPodShuffleTrack] {
        trackItems.map { item in
            IPodShuffleTrack(
                id: item.u32(at: 16),
                dbid: item.u64(at: 112),
                path: Self.string(ofType: 2, inTrack: item),
                startMS: item.u32(at: 68),
                stopMS: item.u32(at: 72),
                volume: Int(Int32(truncatingIfNeeded: item.u32(at: 64))),
                bookmarkMS: item.u32(at: 108),
                skipWhenShuffling: item.u8(at: 165) != 0,
                rememberPosition: item.u8(at: 166) != 0,
                isPodcastOrBook: item.u32(at: 208) & (Self.podcastMediaType | 8) != 0
            )
        }
    }

    /// Track IDs per playlist, for the 3rd and 4th generation shuffle.
    var shufflePlaylists: [IPodShufflePlaylist] {
        let section = sections.first { $0.type == 2 } ?? sections.first { $0.type == 3 }
        guard case .playlists(_, let playlists) = section?.body else { return [] }
        return playlists.map { playlist in
            IPodShufflePlaylist(
                id: playlist.header.u64(at: 28),
                kind: playlist.isMaster ? 1 : (playlist.isPodcasts ? 3 : 2),
                trackIDs: playlist.mhips.filter { $0.u32(at: 16) == 0 }.map { $0.u32(at: 24) }
            )
        }
    }

    /// Reads a string record of a track.
    static func string(ofType type: Int, inTrack item: Data) -> String {
        var offset = item.u32(at: 4)
        for _ in 0..<item.u32(at: 12) {
            guard item.tag(at: offset) == "mhod" else { break }
            let length = item.u32(at: offset + 8)
            guard length > 0 else { break }
            if item.u32(at: offset + 12) == type {
                let byteCount = item.u32(at: offset + 28)
                guard let bytes = try? item.chunk(at: offset + 40, length: byteCount) else { return "" }
                if item.u32(at: offset + 24) == 2 {
                    return String(decoding: bytes, as: UTF8.self)
                }
                return String(data: bytes, encoding: .utf16LittleEndian) ?? ""
            }
            offset += length
        }
        return ""
    }

    // MARK: - Changes

    /// Folds the iPod's `Play Counts` file into the tracks. Its entries are in
    /// the order of the tracks in the database that is on the iPod, so this has
    /// to run before any track is added or removed.
    mutating func merge(playCounts: [IPodPlayCounts.Entry]) {
        updateTracks { items in
            for (index, entry) in playCounts.enumerated() where index < items.count {
                var item = items[index]
                if entry.playCount > 0 {
                    item.setU32(item.u32(at: 80) + entry.playCount, at: 80)
                    item.setU32(item.u32(at: 84) + entry.playCount, at: 84)
                    item.setU8(1, at: 178)
                }
                if entry.lastPlayed > 0 {
                    item.setU32(entry.lastPlayed, at: 88)
                    item.setU32(entry.bookmarkMS, at: 108)
                }
                if entry.skipCount > 0 {
                    item.setU32(item.u32(at: 156) + entry.skipCount, at: 156)
                }
                if let rating = entry.rating {
                    item.setU8(rating, at: 31)
                }
                items[index] = item
            }
        }
    }

    /// Moves the resume position of a track.
    mutating func setBookmark(_ milliseconds: Int, for dbid: UInt64) {
        updateTracks { items in
            guard let index = items.firstIndex(where: { $0.u64(at: 112) == dbid }) else { return }
            items[index].setU32(milliseconds, at: 108)
        }
    }

    /// Points a track at its cover in the artwork database.
    mutating func setArtwork(id: Int, size: Int, for dbid: UInt64) {
        updateTracks { items in
            guard let index = items.firstIndex(where: { $0.u64(at: 112) == dbid }) else { return }
            items[index].setU8(1, at: 164)
            items[index].setU8(1, at: 124)
            items[index].setU8(0, at: 125)
            items[index].setU32(size, at: 128)
            items[index].setU32(id, at: 352)
        }
    }

    mutating func remove(_ dbids: Set<UInt64>) {
        guard dbids.isEmpty == false else { return }
        var removedIDs: Set<Int> = []
        updateTracks { items in
            removedIDs = Set(items.filter { dbids.contains($0.u64(at: 112)) }.map { $0.u32(at: 16) })
            items.removeAll { dbids.contains($0.u64(at: 112)) }
        }
        updatePlaylists { _, playlist in
            playlist.mhips.removeAll { $0.u32(at: 16) == 0 && removedIDs.contains($0.u32(at: 24)) }
            // Drop podcast group headings that lost their last episode.
            let usedGroups = Set(playlist.mhips.filter { $0.u32(at: 16) == 0 }.map { $0.u32(at: 32) })
            playlist.mhips.removeAll { $0.u32(at: 16) != 0 && !usedGroups.contains($0.u32(at: 20)) }
        }
    }

    mutating func add(_ tracks: [IPodTrack]) {
        guard tracks.isEmpty == false else { return }
        ensurePodcastPlaylist()

        var highestID = trackItems.map { $0.u32(at: 16) }.max() ?? 51
        for section in sections {
            guard case .playlists(_, let playlists) = section.body else { continue }
            for mhip in playlists.flatMap(\.mhips) {
                highestID = max(highestID, mhip.u32(at: 20))
            }
        }
        var nextID = highestID + 1

        var added: [(id: Int, track: IPodTrack)] = []
        for track in tracks {
            added.append((nextID, track))
            nextID += 1
        }
        let libraryID = header.u64(at: 36)
        updateTracks { items in
            items += added.map { Self.mhit(id: $0.id, track: $0.track, libraryID: libraryID) }
        }

        updatePlaylists { sectionType, playlist in
            if playlist.isMaster {
                for item in added {
                    playlist.mhips.append(Self.mhip(trackID: item.id, position: playlist.mhips.count))
                }
            } else if playlist.isPodcasts, sectionType == 2 {
                for item in added {
                    playlist.mhips.append(Self.mhip(trackID: item.id, position: playlist.mhips.count))
                }
            } else if playlist.isPodcasts, sectionType == 3 {
                // The podcast view groups episodes under a heading per show.
                for (show, episodes) in Dictionary(grouping: added, by: \.track.podcast).sorted(by: { $0.key < $1.key }) {
                    let groupID: Int
                    var insertAt: Int
                    if let index = playlist.mhips.firstIndex(where: {
                        $0.u32(at: 16) != 0 && Self.title(ofGroup: $0) == show
                    }) {
                        groupID = playlist.mhips[index].u32(at: 20)
                        insertAt = index + 1
                    } else {
                        groupID = nextID
                        nextID += 1
                        playlist.mhips.append(Self.group(id: groupID, title: show))
                        insertAt = playlist.mhips.count
                    }
                    for episode in episodes {
                        playlist.mhips.insert(
                            Self.mhip(trackID: episode.id, position: nextID, memberID: nextID, group: groupID),
                            at: insertAt
                        )
                        insertAt += 1
                        nextID += 1
                    }
                }
            }
        }
    }

    private mutating func updateTracks(_ change: (inout [Data]) -> Void) {
        for index in sections.indices {
            guard case .tracks(let header, var items) = sections[index].body else { continue }
            change(&items)
            sections[index].body = .tracks(header: header, items: items)
        }
    }

    private mutating func updatePlaylists(_ change: (Int, inout Playlist) -> Void) {
        for index in sections.indices {
            guard case .playlists(let header, var playlists) = sections[index].body else { continue }
            for position in playlists.indices {
                change(sections[index].type, &playlists[position])
            }
            sections[index].body = .playlists(header: header, items: playlists)
        }
    }

    private mutating func ensurePodcastPlaylist() {
        for index in sections.indices {
            guard case .playlists(let header, var playlists) = sections[index].body,
                  playlists.contains(where: \.isPodcasts) == false else { continue }
            playlists.append(Self.newPlaylist(name: "Podcasts", master: false, podcasts: true))
            sections[index].body = .playlists(header: header, items: playlists)
        }
    }

    // MARK: - Writing

    func serialized() -> Data {
        var output = header
        let tracks = trackItems
        for section in sections {
            var body = Data()
            switch section.body {
            case .tracks(var listHeader, let items):
                listHeader.setU32(items.count, at: 8)
                body.append(listHeader)
                items.forEach { body.append($0) }
            case .playlists(var listHeader, let playlists):
                listHeader.setU32(playlists.count, at: 8)
                body.append(listHeader)
                playlists.forEach { body.append(Self.serialize($0, tracks: tracks)) }
            case .opaque(let data):
                body = data
            }
            var sectionHeader = section.header
            sectionHeader.setU32(sectionHeader.count + body.count, at: 8)
            output.append(sectionHeader)
            output.append(body)
        }
        output.setU32(output.count, at: 8)
        output.setU32(sections.count, at: 20)
        return output
    }

    private static func serialize(_ playlist: Playlist, tracks: [Data]) -> Data {
        var mhods = playlist.mhods
        if playlist.isMaster {
            // The browse indexes refer to track positions and are rebuilt.
            mhods.removeAll { [52, 53].contains($0.u32(at: 12)) }
            mhods += indexRecords(for: tracks)
        }
        var header = playlist.header
        var body = Data()
        mhods.forEach { body.append($0) }
        playlist.mhips.forEach { body.append($0) }
        header.setU32(header.count + body.count, at: 8)
        header.setU32(mhods.count, at: 12)
        header.setU32(playlist.mhips.count, at: 16)
        return header + body
    }

    /// The sorted browse lists (title, artist, album, genre, composer) with
    /// their first-letter jump tables.
    private static func indexRecords(for tracks: [Data]) -> [Data] {
        guard tracks.isEmpty == false else { return [] }
        let titles = tracks.map { string(ofType: 1, inTrack: $0) }
        // (index type, string record that provides the sort key)
        let indexes = [(3, 1), (5, 4), (4, 3), (7, 5), (0x12, 12)]
        var records: [Data] = []
        for (indexType, stringType) in indexes {
            let keys = stringType == 1 ? titles : tracks.map { string(ofType: stringType, inTrack: $0) }
            let order = tracks.indices.sorted {
                let comparison = keys[$0].localizedStandardCompare(keys[$1])
                if comparison != .orderedSame { return comparison == .orderedAscending }
                return titles[$0].localizedStandardCompare(titles[$1]) == .orderedAscending
            }

            var index = IPodByteWriter()
            index.tag("mhod")
            index.u32(24)
            index.u32(72 + 4 * order.count)
            index.u32(52)
            index.zeros(8)
            index.u32(indexType)
            index.u32(order.count)
            index.zeros(40)
            order.forEach { index.u32($0) }
            records.append(index.data)

            var jumps: [(letter: Int, start: Int, count: Int)] = []
            for (position, trackIndex) in order.enumerated() {
                let letter = jumpLetter(keys[trackIndex])
                if jumps.last?.letter == letter {
                    jumps[jumps.count - 1].count += 1
                } else {
                    jumps.append((letter, position, 1))
                }
            }
            var table = IPodByteWriter()
            table.tag("mhod")
            table.u32(24)
            table.u32(40 + 12 * jumps.count)
            table.u32(53)
            table.zeros(8)
            table.u32(indexType)
            table.u32(jumps.count)
            table.zeros(8)
            for jump in jumps {
                table.u16(jump.letter)
                table.u16(0)
                table.u32(jump.start)
                table.u32(jump.count)
            }
            records.append(table.data)
        }
        return records
    }

    private static func jumpLetter(_ string: String) -> Int {
        guard let first = string.first(where: { $0.isLetter || $0.isNumber }) else { return 0 }
        if first.isNumber { return Int(UInt8(ascii: "0")) }
        return Int(String(first).uppercased().utf16.first ?? 0)
    }

    // MARK: - New records

    static func stringRecord(_ type: Int, _ value: String) -> Data {
        var writer = IPodByteWriter()
        writer.tag("mhod")
        writer.u32(24)
        writer.u32(40 + value.utf16.count * 2)
        writer.u32(type)
        writer.zeros(8)
        writer.u32(1)
        writer.u32(value.utf16.count * 2)
        writer.u32(1)
        writer.u32(0)
        writer.utf16LE(value)
        return writer.data
    }

    /// Chapter list; the atoms inside are big-endian.
    static func chapterRecord(_ chapters: [IPodChapter]) -> Data {
        var atoms = IPodByteWriter()
        for chapter in chapters {
            let title = String(chapter.title.prefix(250))
            let length = title.utf16.count
            atoms.u32BE(42 + 2 * length)
            atoms.tag("chap")
            atoms.u32BE(max(1, chapter.startMS))
            atoms.u32BE(1)
            atoms.u32BE(0)
            atoms.u32BE(22 + 2 * length)
            atoms.tag("name")
            atoms.u32BE(1)
            atoms.zeros(8)
            atoms.u16BE(length)
            title.utf16.forEach { atoms.u16BE(Int($0)) }
        }
        atoms.u32BE(28)
        atoms.tag("hedr")
        atoms.u32BE(1)
        atoms.u32BE(0)
        atoms.zeros(8)
        atoms.u32BE(1)

        var writer = IPodByteWriter()
        writer.tag("mhod")
        writer.u32(24)
        writer.u32(24 + 12 + 20 + atoms.count)
        writer.u32(17)
        writer.zeros(8)
        writer.zeros(12)
        writer.u32BE(20 + atoms.count)
        writer.tag("sean")
        writer.u32BE(1)
        writer.u32BE(chapters.count + 1)
        writer.u32BE(0)
        writer.bytes(atoms.data)
        return writer.data
    }

    private static func mhit(id: Int, track: IPodTrack, libraryID: UInt64) -> Data {
        var records = [
            stringRecord(1, track.title),
            stringRecord(2, track.path),
            stringRecord(3, track.podcast),
            stringRecord(4, track.podcast),
            stringRecord(5, "Podcast"),
            stringRecord(6, track.isMP3 ? "MPEG audio file" : "AAC audio file")
        ]
        if track.notes.isEmpty == false {
            records.append(stringRecord(14, track.notes))
        }
        if track.chapters.isEmpty == false {
            records.append(chapterRecord(track.chapters))
        }

        var writer = IPodByteWriter()
        writer.tag("mhit")
        writer.u32(0x248)
        writer.u32(0x248 + records.reduce(0) { $0 + $1.count })
        writer.u32(records.count)
        writer.u32(id)
        writer.u32(1) // visible
        writer.u32(track.isMP3 ? 0x4D50_3320 : 0x4D34_4120) // "MP3 " / "M4A "
        writer.u8(0)
        writer.u8(track.isMP3 ? 1 : 0)
        writer.u8(0)
        writer.u8(0) // rating
        writer.u32(IPodTime.stamp(track.addedDate))
        writer.u32(track.fileSize)
        writer.u32(track.durationMS)
        writer.zeros(8) // track number, track count
        writer.u32(track.releaseDate.map { Calendar(identifier: .gregorian).component(.year, from: $0) } ?? 0)
        writer.u32(track.bitrate)
        writer.u32(min(track.sampleRate, 0xFFFF) << 16)
        writer.zeros(16) // volume, start, stop, sound check
        writer.u32(track.playCount)
        writer.u32(track.playCount)
        writer.u32(IPodTime.stamp(track.lastPlayed))
        writer.zeros(12) // disc number, disc count, DRM user
        writer.u32(IPodTime.stamp(track.addedDate))
        writer.u32(track.bookmarkMS)
        writer.u64(track.dbid)
        writer.zeros(4) // checked, application rating, BPM
        writer.u16(track.artworkID == 0 ? 0 : 1)
        writer.u16(0xFFFF)
        writer.u32(track.artworkSize)
        writer.u32(0)
        writer.u32(Int(Float32(track.sampleRate).bitPattern))
        writer.u32(IPodTime.stamp(track.releaseDate))
        writer.u16(track.isMP3 ? 0x000C : 0x0033)
        writer.u16(0) // explicit
        writer.zeros(16) // unknown, unknown, skip count, last skipped
        writer.u8(track.artworkID == 0 ? 2 : 1)
        writer.u8(1) // skip when shuffling
        writer.u8(1) // remember playback position
        writer.u8(1) // show as podcast with description
        writer.u64(track.dbid)
        writer.u8(0) // lyrics
        writer.u8(0) // movie
        writer.u8(track.playCount > 0 ? 1 : 2) // 2 shows the unplayed dot
        writer.u8(0)
        writer.zeros(28)
        writer.u32(podcastMediaType)
        writer.zeros(352 - writer.count - 60)
        // Offsets 292 to 351.
        writer.u64(libraryID)
        writer.u32(track.fileSize)
        writer.u32(0)
        writer.u64(0x8080_8080_8080)
        writer.zeros(36)
        writer.u32(track.artworkID) // offset 352
        writer.u32(0)
        writer.u32(1)
        writer.zeros(0x248 - writer.count)
        records.forEach { writer.bytes($0) }
        return writer.data
    }

    private static func mhip(trackID: Int, position: Int, memberID: Int = 0, group: Int = 0) -> Data {
        var writer = IPodByteWriter()
        writer.tag("mhip")
        writer.u32(76)
        writer.u32(76 + 44)
        writer.u32(1)
        writer.u32(0)
        writer.u32(memberID)
        writer.u32(trackID)
        writer.u32(0)
        writer.u32(group)
        writer.zeros(40)
        writer.tag("mhod")
        writer.u32(24)
        writer.u32(44)
        writer.u32(100)
        writer.zeros(8)
        writer.u32(position)
        writer.zeros(16)
        return writer.data
    }

    private static func group(id: Int, title: String) -> Data {
        let record = stringRecord(1, title)
        var writer = IPodByteWriter()
        writer.tag("mhip")
        writer.u32(76)
        writer.u32(76 + record.count)
        writer.u32(1)
        writer.u32(256)
        writer.u32(id)
        writer.zeros(12)
        writer.zeros(40)
        writer.bytes(record)
        return writer.data
    }

    private static func title(ofGroup mhip: Data) -> String {
        let offset = mhip.u32(at: 4)
        guard mhip.tag(at: offset) == "mhod", mhip.u32(at: offset + 12) == 1,
              let bytes = try? mhip.chunk(at: offset + 40, length: mhip.u32(at: offset + 28)) else { return "" }
        return String(data: bytes, encoding: .utf16LittleEndian) ?? ""
    }

    private static func newPlaylist(name: String, master: Bool, podcasts: Bool) -> Playlist {
        var writer = IPodByteWriter()
        writer.tag("mhyp")
        writer.u32(108)
        writer.u32(108)
        writer.zeros(8)
        writer.u8(master ? 1 : 0)
        writer.zeros(3)
        writer.u32(IPodTime.stamp(.now))
        writer.u64(UInt64.random(in: 1...UInt64.max))
        writer.u32(0)
        writer.u16(1)
        writer.u16(podcasts ? 1 : 0)
        writer.u32(podcasts ? 0 : 1)
        writer.zeros(108 - writer.count)
        return Playlist(header: writer.data, mhods: [stringRecord(1, name)], mhips: [])
    }

    /// An empty database, for an iPod that was just restored.
    init(emptyNamed name: String) {
        var writer = IPodByteWriter()
        writer.tag("mhbd")
        writer.u32(244)
        writer.u32(244)
        writer.u32(1)
        writer.u32(0x30)
        writer.u32(0)
        writer.u64(UInt64.random(in: 1...UInt64.max))
        writer.u16(1)
        writer.u16(0)
        writer.u64(UInt64.random(in: 1...UInt64.max))
        writer.zeros(4 + 2 + 20)
        writer.tag("en") // language
        writer.u64(UInt64.random(in: 1...UInt64.max))
        writer.zeros(8 + 20)
        writer.u32(TimeZone.current.secondsFromGMT())
        writer.zeros(244 - writer.count)
        header = writer.data

        func sectionHeader(_ type: Int) -> Data {
            var writer = IPodByteWriter()
            writer.tag("mhsd")
            writer.u32(96)
            writer.u32(96)
            writer.u32(type)
            writer.zeros(80)
            return writer.data
        }
        func listHeader(_ tag: String) -> Data {
            var writer = IPodByteWriter()
            writer.tag(tag)
            writer.u32(92)
            writer.zeros(84)
            return writer.data
        }
        let master = { Self.newPlaylist(name: name, master: true, podcasts: false) }
        let shared = master()
        sections = [
            Section(header: sectionHeader(1), body: .tracks(header: listHeader("mhlt"), items: [])),
            Section(header: sectionHeader(3), body: .playlists(header: listHeader("mhlp"), items: [shared])),
            Section(header: sectionHeader(2), body: .playlists(header: listHeader("mhlp"), items: [shared]))
        ]
    }
}

/// The iPod's own record of what was played since the last sync.
enum IPodPlayCounts {
    struct Entry: Equatable {
        var playCount: Int
        var lastPlayed: Int
        var bookmarkMS: Int
        var rating: Int?
        var skipCount: Int
    }

    static func parse(_ data: Data) throws -> [Entry] {
        guard data.tag(at: 0) == "mhdp" else {
            throw IPodFormatError.unexpectedChunk(expected: "mhdp", found: data.tag(at: 0))
        }
        let headerLength = data.u32(at: 4)
        let entryLength = data.u32(at: 8)
        let count = data.u32(at: 12)
        guard headerLength >= 16, entryLength >= 12,
              count <= (data.count - headerLength) / entryLength else {
            throw IPodFormatError.truncated
        }
        return (0..<count).map { index in
            let offset = headerLength + index * entryLength
            return Entry(
                playCount: data.u32(at: offset),
                lastPlayed: data.u32(at: offset + 4),
                bookmarkMS: data.u32(at: offset + 8),
                rating: entryLength >= 16 ? data.u32(at: offset + 12) : nil,
                skipCount: entryLength >= 24 ? data.u32(at: offset + 20) : 0
            )
        }
    }
}
