//
//  IPodSyncEngine.swift
//
//  All file work on the iPod. The order matters, because the cable can be
//  pulled at any moment: files are written before the database that refers to
//  them, and removed only after a database without them is on the iPod.
//

#if !os(tvOS)
import Foundation

/// A file that the iPod can play, ready to be copied.
struct IPodPreparedAudio: Sendable {
    var file: URL
    var isTemporary = false
    var isMP3: Bool
    var durationMS: Int
    var bitrate: Int
    var sampleRate: Int
}

enum IPodSyncError: LocalizedError, Equatable {
    case notAnIPod
    case unsupportedModel(IPodModel)
    case missingFirewireID
    case unreadableDatabase

    var errorDescription: String? {
        switch self {
        case .notAnIPod:
            String(localized: "This folder is not an iPod. Choose the iPod itself, not a folder on it.")
        case .unsupportedModel(let model):
            String(localized: "\(model.displayName) is not supported. Up Next can’t write its database.")
        case .missingFirewireID:
            String(localized: "Up Next couldn’t read this iPod’s identifier, which is needed to sign its database. Reconnect the iPod and try again.")
        case .unreadableDatabase:
            String(localized: "Up Next couldn’t read the database on this iPod and left it unchanged.")
        }
    }
}

struct IPodSyncProgress: Sendable {
    var completed: Int
    var total: Int
    var title: String
}

struct IPodSyncResult: Sendable, Equatable {
    var added = 0
    var removed = 0
    var kept = 0
    var failed: [String] = []
    var skippedForSpace = 0
}

struct IPodSyncEngine: Sendable {
    let root: URL
    let model: IPodModel
    let firewireID: [UInt8]?
    let name: String

    private var control: URL { root.appending(path: "iPod_Control", directoryHint: .isDirectory) }
    private var iTunes: URL { control.appending(path: "iTunes", directoryHint: .isDirectory) }
    private var databaseURL: URL { iTunes.appending(path: "iTunesDB") }
    private var playCountsURL: URL { iTunes.appending(path: "Play Counts") }
    private var manifestURL: URL { iTunes.appending(path: "UpNextSync.json") }
    private var artworkDirectory: URL { control.appending(path: "Artwork", directoryHint: .isDirectory) }
    private var artworkURL: URL { artworkDirectory.appending(path: "ArtworkDB") }

    private func validate() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: control.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw IPodSyncError.notAnIPod
        }
        guard model.isSupported,
              FileManager.default.fileExists(atPath: iTunes.appending(path: "iTunesCDB").path) == false else {
            throw IPodSyncError.unsupportedModel(model)
        }
        if model.needsHash58, firewireID == nil {
            throw IPodSyncError.missingFirewireID
        }
    }

    private func loadDatabase() throws -> IPodDatabase {
        var database: IPodDatabase
        do {
            if FileManager.default.fileExists(atPath: databaseURL.path) {
                database = try IPodDatabase(data: Data(contentsOf: databaseURL))
            } else {
                database = IPodDatabase(emptyNamed: name)
            }
        } catch {
            throw IPodSyncError.unreadableDatabase
        }
        if let data = try? Data(contentsOf: playCountsURL),
           let entries = try? IPodPlayCounts.parse(data) {
            database.merge(playCounts: entries)
        }
        return database
    }

    private func loadManifest() -> IPodManifest {
        (try? Data(contentsOf: manifestURL))
            .flatMap { try? JSONDecoder().decode(IPodManifest.self, from: $0) }
            ?? IPodManifest()
    }

    private func save(_ manifest: IPodManifest) throws {
        try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
    }

    /// What the iPod reports about the episodes Up Next put on it, by key.
    func playStates() throws -> [String: IPodPlayState] {
        try validate()
        let database = try loadDatabase()
        var states: [String: IPodPlayState] = [:]
        for item in loadManifest().items {
            states[item.key] = database.playState(of: item.dbid)
        }
        return states
    }

    var trackedEpisodeCount: Int { loadManifest().items.count }

    private func fileURL(_ item: IPodManifest.Item) -> URL? {
        // The manifest is read from the iPod; never follow it outside the
        // iPod's music folder.
        guard item.file.hasPrefix("iPod_Control/Music/"),
              item.file.split(separator: "/").contains("..") == false else { return nil }
        return root.appending(path: item.file)
    }

    // MARK: - Sync

    func sync(
        desired: [IPodEpisode],
        maximumBytes: Int?,
        prepare: @Sendable (IPodEpisode) async throws -> IPodPreparedAudio,
        artwork: @Sendable (URL) async -> Data?,
        progress: @Sendable (IPodSyncProgress) async -> Void
    ) async throws -> IPodSyncResult {
        try validate()
        try FileManager.default.createDirectory(at: iTunes, withIntermediateDirectories: true)

        var database = try loadDatabase()
        var manifest = loadManifest()
        let trackIDs = database.trackIDs
        let intact = Set(manifest.items.filter { item in
            trackIDs.contains(item.dbid)
                && fileURL(item).map { FileManager.default.fileExists(atPath: $0.path) } == true
        }.map(\.dbid))
        let plan = IPodSyncPlanner.plan(desired: desired, manifest: manifest, intact: intact)
        var result = IPodSyncResult(removed: plan.remove.count, kept: plan.keep.count)

        // Positions the user has moved on this Mac since the iPod last played.
        let byKey = Dictionary(desired.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for item in plan.keep {
            guard let episode = byKey[item.key], let lastPlayed = episode.lastPlayed,
                  let state = database.playState(of: item.dbid),
                  lastPlayed > (state.lastPlayed ?? .distantPast) else { continue }
            database.setBookmark(Int(episode.playPosition * 1000), for: item.dbid)
        }

        // Step 1: take out what is no longer wanted. This frees space.
        database.remove(Set(plan.remove.map(\.dbid)))
        manifest.items = plan.keep
        try await commit(&database, manifest: manifest, artwork: artwork)
        for item in plan.remove {
            if let file = fileURL(item) { try? FileManager.default.removeItem(at: file) }
        }
        try? FileManager.default.removeItem(at: playCountsURL)
        removeStaleSidecars()

        // Step 2: copy new episodes.
        var tracks: [IPodTrack] = []
        var added: [IPodManifest.Item] = []
        var used = plan.keep.reduce(0) { $0 + $1.size }
        do {
            for (index, episode) in plan.add.enumerated() {
                try Task.checkCancellation()
                await progress(.init(completed: index, total: plan.add.count, title: episode.title))
                let audio: IPodPreparedAudio
                do {
                    audio = try await prepare(episode)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    result.failed.append(episode.title)
                    continue
                }
                defer {
                    if audio.isTemporary { try? FileManager.default.removeItem(at: audio.file) }
                }
                let size = (try? audio.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size == 0 {
                    result.failed.append(episode.title)
                    continue
                }
                if let maximumBytes, used + size > maximumBytes {
                    result.skippedForSpace += 1
                    continue
                }
                // Keep room for the database and artwork.
                if let available = freeSpace(), available < size + 20_000_000 {
                    result.skippedForSpace += 1
                    continue
                }

                let dbid = UInt64.random(in: 1...UInt64.max)
                let folder = String(format: "F%02d", Int(dbid % UInt64(musicFolderCount())))
                let fileName = "UPNX\(String(dbid, radix: 36, uppercase: true).suffix(8)).\(audio.isMP3 ? "mp3" : "m4a")"
                let relative = "iPod_Control/Music/\(folder)/\(fileName)"
                let destination = root.appending(path: relative)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: audio.file, to: destination)

                used += size
                added.append(.init(key: episode.key, dbid: dbid, file: relative, size: size,
                                   artworkURL: episode.artworkURL))
                let position = Int(episode.playPosition * 1000)
                tracks.append(IPodTrack(
                    dbid: dbid,
                    title: episode.title,
                    podcast: episode.podcast,
                    notes: episode.notes,
                    path: ":" + relative.replacing("/", with: ":"),
                    fileSize: size,
                    durationMS: audio.durationMS,
                    bitrate: audio.bitrate,
                    sampleRate: audio.sampleRate,
                    isMP3: audio.isMP3,
                    releaseDate: episode.releaseDate,
                    bookmarkMS: position < audio.durationMS ? position : 0,
                    chapters: episode.chapters
                ))
                // Recorded at once, so an interrupted sync can clean the file up.
                try save(IPodManifest(items: manifest.items + added))
            }

            database.add(tracks)
            manifest.items += added
            try await commit(&database, manifest: manifest, artwork: artwork)
        } catch {
            // If the database already made it onto the iPod, its new files
            // stay; anything it does not refer to is removed again.
            let written = (try? loadDatabase().trackIDs) ?? []
            for item in added where written.contains(item.dbid) == false {
                if let file = fileURL(item) { try? FileManager.default.removeItem(at: file) }
            }
            try? save(IPodManifest(items: plan.keep + added.filter { written.contains($0.dbid) }))
            throw error
        }
        result.added = added.count
        await progress(.init(completed: plan.add.count, total: plan.add.count, title: ""))
        return result
    }

    /// Writes artwork, database, shuffle index and manifest.
    private func commit(
        _ database: inout IPodDatabase,
        manifest: IPodManifest,
        artwork: @Sendable (URL) async -> Data?
    ) async throws {
        // Covers are optional: a damaged artwork database must not stop a sync.
        try? await writeArtwork(&database, manifest: manifest, artwork: artwork)

        var data = database.serialized()
        if model.needsHash58, let firewireID {
            IPodHash58.sign(&data, firewireID: firewireID)
        }
        // Never write a database that cannot be read back.
        guard let check = try? IPodDatabase(data: data), check.trackCount == database.trackCount else {
            throw IPodSyncError.unreadableDatabase
        }
        try backUp(databaseURL)
        try data.write(to: databaseURL, options: .atomic)

        if model.isShuffle {
            let shuffle = IPodShuffleDatabase.data(
                tracks: database.shuffleTracks, playlists: database.shufflePlaylists, model: model)
            let url = iTunes.appending(path: "iTunesSD")
            try backUp(url)
            try shuffle.write(to: url, options: .atomic)
        }
        try save(manifest)
    }

    private func backUp(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let backup = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".upnext.bak")
        try? FileManager.default.removeItem(at: backup)
        try FileManager.default.copyItem(at: url, to: backup)
    }

    /// Files that index tracks by position and are wrong after a change.
    private func removeStaleSidecars() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: iTunes.path)) ?? []
        for name in names where name.hasPrefix("OTGPlaylistInfo") || name == "iTunesShuffle" || name == "iTunesStats" {
            try? FileManager.default.removeItem(at: iTunes.appending(path: name))
        }
    }

    private func writeArtwork(
        _ database: inout IPodDatabase,
        manifest: IPodManifest,
        artwork: @Sendable (URL) async -> Data?
    ) async throws {
        let formats = model.artworkFormats
        guard formats.isEmpty == false else { return }
        let current = try? Data(contentsOf: artworkURL)
        if current == nil, manifest.items.allSatisfy({ $0.artworkURL == nil }) { return }

        let tracked = Set(manifest.items.map(\.dbid)).union(loadManifest().items.map(\.dbid))
        var artworkDatabase = try IPodArtworkDatabase(data: current, replacing: tracked)

        var pixels = Array(repeating: Data(), count: formats.count)
        var cache: [URL: [IPodArtworkDatabase.Thumbnail]] = [:]
        var entries: [IPodArtworkDatabase.Entry] = []
        let trackIDs = database.trackIDs
        for item in manifest.items where trackIDs.contains(item.dbid) {
            guard let url = item.artworkURL else { continue }
            var thumbnails = cache[url]
            if thumbnails == nil, let image = await artwork(url) {
                var rendered: [IPodArtworkDatabase.Thumbnail] = []
                for (index, format) in formats.enumerated() {
                    guard let bytes = IPodArtworkDatabase.thumbnail(from: image, edge: format.edge) else { continue }
                    rendered.append(.init(format: format, offset: pixels[index].count, size: bytes.count))
                    pixels[index].append(bytes)
                }
                thumbnails = rendered
                cache[url] = rendered
            }
            guard let thumbnails, thumbnails.isEmpty == false else { continue }
            let imageID = artworkDatabase.reserveImageID()
            let size = thumbnails.reduce(0) { $0 + $1.size }
            entries.append(.init(imageID: imageID, trackID: item.dbid, sourceSize: size, thumbnails: thumbnails))
            database.setArtwork(id: imageID, size: size, for: item.dbid)
        }

        try FileManager.default.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)
        for (index, format) in formats.enumerated() {
            let file = artworkDirectory.appending(path: "F\(format.id)_\(IPodArtworkDatabase.fileNumber).ithmb")
            try pixels[index].write(to: file, options: .atomic)
        }
        try backUp(artworkURL)
        try artworkDatabase.serialized(adding: entries, formats: formats).write(to: artworkURL, options: .atomic)
    }

    private func freeSpace() -> Int? {
        (try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
    }

    /// Use the folders the iPod already has; a restored iPod may have none yet.
    private func musicFolderCount() -> Int {
        let music = control.appending(path: "Music")
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: music.path)) ?? []
        let numbered = existing.count { $0.count == 3 && $0.hasPrefix("F") }
        if numbered > 0 { return min(numbered, 50) }
        return model.isShuffle ? 3 : 20
    }
}
#endif
