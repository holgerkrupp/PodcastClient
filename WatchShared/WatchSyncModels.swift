import Foundation

struct WatchSyncChapter: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let start: Double
    let duration: Double?
    let imageURL: String?
    let shouldPlay: Bool

    init(
        id: String,
        title: String,
        start: Double,
        duration: Double?,
        imageURL: String?,
        shouldPlay: Bool = true
    ) {
        self.id = id
        self.title = title
        self.start = start
        self.duration = duration
        self.imageURL = imageURL
        self.shouldPlay = shouldPlay
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case start
        case duration
        case imageURL
        case shouldPlay
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        start = try container.decode(Double.self, forKey: .start)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        imageURL = try container.decodeIfPresent(String.self, forKey: .imageURL)
        shouldPlay = try container.decodeIfPresent(Bool.self, forKey: .shouldPlay) ?? true
    }

    var resolvedImageURL: URL? {
        guard let imageURL else { return nil }
        return URL(string: imageURL)
    }
}

enum WatchSkipButtonBehavior: String, Codable, Hashable, Sendable {
    case seconds
    case chapter
}

struct WatchPlaybackSettings: Codable, Hashable, Sendable {
    let playbackSpeed: Float
    let skipBackSeconds: Int
    let skipForwardSeconds: Int
    let skipBackBehavior: WatchSkipButtonBehavior
    let skipForwardBehavior: WatchSkipButtonBehavior
    let continuousPlay: Bool
    let isPodcastSpecific: Bool

    static let `default` = WatchPlaybackSettings(
        playbackSpeed: 1.0,
        skipBackSeconds: 15,
        skipForwardSeconds: 30,
        skipBackBehavior: .seconds,
        skipForwardBehavior: .seconds,
        continuousPlay: true,
        isPodcastSpecific: false
    )

    init(
        playbackSpeed: Float = 1.0,
        skipBackSeconds: Int = 15,
        skipForwardSeconds: Int = 30,
        skipBackBehavior: WatchSkipButtonBehavior = .seconds,
        skipForwardBehavior: WatchSkipButtonBehavior = .seconds,
        continuousPlay: Bool = true,
        isPodcastSpecific: Bool = false
    ) {
        self.playbackSpeed = playbackSpeed
        self.skipBackSeconds = skipBackSeconds
        self.skipForwardSeconds = skipForwardSeconds
        self.skipBackBehavior = skipBackBehavior
        self.skipForwardBehavior = skipForwardBehavior
        self.continuousPlay = continuousPlay
        self.isPodcastSpecific = isPodcastSpecific
    }

    private enum CodingKeys: String, CodingKey {
        case playbackSpeed
        case skipBackSeconds
        case skipForwardSeconds
        case skipBackBehavior
        case skipForwardBehavior
        case continuousPlay
        case isPodcastSpecific
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        playbackSpeed = try container.decodeIfPresent(Float.self, forKey: .playbackSpeed) ?? 1.0
        skipBackSeconds = try container.decodeIfPresent(Int.self, forKey: .skipBackSeconds) ?? 15
        skipForwardSeconds = try container.decodeIfPresent(Int.self, forKey: .skipForwardSeconds) ?? 30
        skipBackBehavior = try container.decodeIfPresent(WatchSkipButtonBehavior.self, forKey: .skipBackBehavior) ?? .seconds
        skipForwardBehavior = try container.decodeIfPresent(WatchSkipButtonBehavior.self, forKey: .skipForwardBehavior) ?? .seconds
        continuousPlay = try container.decodeIfPresent(Bool.self, forKey: .continuousPlay) ?? true
        isPodcastSpecific = try container.decodeIfPresent(Bool.self, forKey: .isPodcastSpecific) ?? false
    }
}

enum WatchPlaybackMode: String, Codable, Hashable, Sendable {
    case local
    case remotePhone
}

struct WatchSyncEpisode: Codable, Hashable, Identifiable, Sendable {
    let episodeURL: String
    let audioURL: String
    let podcastFeedURL: String?
    let title: String
    let subtitle: String?
    let podcastTitle: String?
    let publishDate: Date?
    let duration: Double?
    let imageURL: String?
    let phoneHasLocalFile: Bool
    let fileSize: Int64?
    let playPosition: Double?
    let chapters: [WatchSyncChapter]
    let playbackSettings: WatchPlaybackSettings?
    /// The podcast's effective choice; nil from an older phone app.
    let networkTrackingProtectionEnabled: Bool?

    var id: String { episodeURL }

    init(
        episodeURL: String,
        audioURL: String,
        podcastFeedURL: String? = nil,
        title: String,
        subtitle: String?,
        podcastTitle: String?,
        publishDate: Date?,
        duration: Double?,
        imageURL: String?,
        phoneHasLocalFile: Bool,
        fileSize: Int64?,
        playPosition: Double? = nil,
        chapters: [WatchSyncChapter] = [],
        playbackSettings: WatchPlaybackSettings? = nil,
        networkTrackingProtectionEnabled: Bool? = nil
    ) {
        self.networkTrackingProtectionEnabled = networkTrackingProtectionEnabled
        self.episodeURL = episodeURL
        self.audioURL = audioURL
        self.podcastFeedURL = podcastFeedURL
        self.title = title
        self.subtitle = subtitle
        self.podcastTitle = podcastTitle
        self.publishDate = publishDate
        self.duration = duration
        self.imageURL = imageURL
        self.phoneHasLocalFile = phoneHasLocalFile
        self.fileSize = fileSize
        self.playPosition = playPosition
        self.chapters = chapters
        self.playbackSettings = playbackSettings
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case episodeURL
        case audioURL
        case podcastFeedURL
        case title
        case subtitle
        case podcastTitle
        case publishDate
        case duration
        case imageURL
        case phoneHasLocalFile
        case fileSize
        case playPosition
        case chapters
        case playbackSettings
        case networkTrackingProtectionEnabled
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyID = try container.decodeIfPresent(String.self, forKey: .id)
        episodeURL = try container.decodeIfPresent(String.self, forKey: .episodeURL) ?? legacyID ?? ""
        audioURL = try container.decode(String.self, forKey: .audioURL)
        podcastFeedURL = try container.decodeIfPresent(String.self, forKey: .podcastFeedURL)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        podcastTitle = try container.decodeIfPresent(String.self, forKey: .podcastTitle)
        publishDate = try container.decodeIfPresent(Date.self, forKey: .publishDate)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        imageURL = try container.decodeIfPresent(String.self, forKey: .imageURL)
        phoneHasLocalFile = try container.decode(Bool.self, forKey: .phoneHasLocalFile)
        fileSize = try container.decodeIfPresent(Int64.self, forKey: .fileSize)
        playPosition = try container.decodeIfPresent(Double.self, forKey: .playPosition)
        chapters = try container.decodeIfPresent([WatchSyncChapter].self, forKey: .chapters) ?? []
        playbackSettings = try container.decodeIfPresent(WatchPlaybackSettings.self, forKey: .playbackSettings)
        networkTrackingProtectionEnabled = try container.decodeIfPresent(Bool.self, forKey: .networkTrackingProtectionEnabled)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(episodeURL, forKey: .id)
        try container.encode(episodeURL, forKey: .episodeURL)
        try container.encode(audioURL, forKey: .audioURL)
        try container.encodeIfPresent(podcastFeedURL, forKey: .podcastFeedURL)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(subtitle, forKey: .subtitle)
        try container.encodeIfPresent(podcastTitle, forKey: .podcastTitle)
        try container.encodeIfPresent(publishDate, forKey: .publishDate)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(imageURL, forKey: .imageURL)
        try container.encode(phoneHasLocalFile, forKey: .phoneHasLocalFile)
        try container.encodeIfPresent(fileSize, forKey: .fileSize)
        try container.encodeIfPresent(playPosition, forKey: .playPosition)
        try container.encode(chapters, forKey: .chapters)
        try container.encodeIfPresent(playbackSettings, forKey: .playbackSettings)
        try container.encodeIfPresent(networkTrackingProtectionEnabled, forKey: .networkTrackingProtectionEnabled)
    }

    var resolvedEpisodeURL: URL? {
        URL(string: episodeURL)
    }

    var resolvedAudioURL: URL? {
        URL(string: audioURL)
    }

    var resolvedImageURL: URL? {
        guard let imageURL else { return nil }
        return URL(string: imageURL)
    }

    var playbackProgress: Double? {
        guard let playPosition, let duration, duration > 0 else { return nil }
        return min(max(playPosition / duration, 0), 1)
    }

    func chapter(at position: Double?) -> WatchSyncChapter? {
        guard let position else { return nil }
        return chapters.last(where: { $0.start <= position })
    }

    func artworkURL(at position: Double?) -> URL? {
        chapter(at: position)?.resolvedImageURL ?? resolvedImageURL
    }
}

struct WatchPhonePlaybackState: Codable, Hashable, Sendable {
    let generatedAt: Date
    let currentEpisodeURL: String?
    let playPosition: Double
    let duration: Double?
    let isPlaying: Bool
    let isBuffering: Bool
    let playbackRate: Float
    let outputName: String?

    init(
        generatedAt: Date,
        currentEpisodeURL: String?,
        playPosition: Double,
        duration: Double?,
        isPlaying: Bool,
        isBuffering: Bool,
        playbackRate: Float,
        outputName: String? = nil
    ) {
        self.generatedAt = generatedAt
        self.currentEpisodeURL = currentEpisodeURL
        self.playPosition = playPosition
        self.duration = duration
        self.isPlaying = isPlaying
        self.isBuffering = isBuffering
        self.playbackRate = playbackRate
        self.outputName = outputName
    }

    private enum CodingKeys: String, CodingKey {
        case generatedAt, currentEpisodeURL, playPosition, duration
        case isPlaying, isBuffering, playbackRate, outputName
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        currentEpisodeURL = try container.decodeIfPresent(String.self, forKey: .currentEpisodeURL)
        playPosition = try container.decode(Double.self, forKey: .playPosition)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
        isBuffering = try container.decode(Bool.self, forKey: .isBuffering)
        playbackRate = try container.decode(Float.self, forKey: .playbackRate)
        outputName = try container.decodeIfPresent(String.self, forKey: .outputName)
    }

    static let empty = WatchPhonePlaybackState(
        generatedAt: .distantPast,
        currentEpisodeURL: nil,
        playPosition: 0,
        duration: nil,
        isPlaying: false,
        isBuffering: false,
        playbackRate: 1.0,
        outputName: nil
    )
}

struct WatchSyncPlaylist: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let symbolName: String
    let isSelected: Bool
    let isDefault: Bool

    static let defaultQueue = WatchSyncPlaylist(
        id: "",
        title: "Up Next",
        symbolName: "calendar.day.timeline.leading",
        isSelected: true,
        isDefault: true
    )
}

struct WatchSyncSnapshot: Codable, Sendable {
    let generatedAt: Date
    let playlist: [WatchSyncEpisode]
    let inbox: [WatchSyncEpisode]
    let playlists: [WatchSyncPlaylist]
    let selectedPlaylistID: String?
    let selectedPlaylistTitle: String
    let skipBackSeconds: Int
    let skipForwardSeconds: Int
    let playbackSettings: WatchPlaybackSettings
    let networkTrackingProtectionEnabled: Bool
    let phoneTransferEpisodeIDs: [String]
    let phoneTransferProgressByEpisodeID: [String: Double]
    let phonePlaybackState: WatchPhonePlaybackState?

    static let empty = WatchSyncSnapshot(
        generatedAt: .distantPast,
        playlist: [],
        inbox: [],
        playlists: [WatchSyncPlaylist.defaultQueue],
        selectedPlaylistID: nil,
        selectedPlaylistTitle: WatchSyncPlaylist.defaultQueue.title,
        skipBackSeconds: 15,
        skipForwardSeconds: 30,
        playbackSettings: .default,
        phoneTransferEpisodeIDs: [],
        phoneTransferProgressByEpisodeID: [:],
        phonePlaybackState: nil
    )

    init(
        generatedAt: Date,
        playlist: [WatchSyncEpisode],
        inbox: [WatchSyncEpisode],
        playlists: [WatchSyncPlaylist] = [WatchSyncPlaylist.defaultQueue],
        selectedPlaylistID: String? = nil,
        selectedPlaylistTitle: String = WatchSyncPlaylist.defaultQueue.title,
        skipBackSeconds: Int = 15,
        skipForwardSeconds: Int = 30,
        playbackSettings: WatchPlaybackSettings = .default,
        networkTrackingProtectionEnabled: Bool = true,
        phoneTransferEpisodeIDs: [String] = [],
        phoneTransferProgressByEpisodeID: [String: Double] = [:],
        phonePlaybackState: WatchPhonePlaybackState? = nil
    ) {
        self.generatedAt = generatedAt
        self.playlist = playlist
        self.inbox = inbox
        self.playlists = playlists
        self.selectedPlaylistID = selectedPlaylistID
        self.selectedPlaylistTitle = selectedPlaylistTitle
        self.skipBackSeconds = skipBackSeconds
        self.skipForwardSeconds = skipForwardSeconds
        self.playbackSettings = playbackSettings
        self.networkTrackingProtectionEnabled = networkTrackingProtectionEnabled
        self.phoneTransferEpisodeIDs = phoneTransferEpisodeIDs
        self.phoneTransferProgressByEpisodeID = phoneTransferProgressByEpisodeID
        self.phonePlaybackState = phonePlaybackState
    }

    private enum CodingKeys: String, CodingKey {
        case generatedAt
        case playlist
        case inbox
        case playlists
        case selectedPlaylistID
        case selectedPlaylistTitle
        case skipBackSeconds
        case skipForwardSeconds
        case playbackSettings
        case networkTrackingProtectionEnabled
        case phoneTransferEpisodeIDs
        case phoneTransferProgressByEpisodeID
        case phonePlaybackState
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        playlist = try container.decode([WatchSyncEpisode].self, forKey: .playlist)
        inbox = try container.decode([WatchSyncEpisode].self, forKey: .inbox)
        playlists = try container.decodeIfPresent([WatchSyncPlaylist].self, forKey: .playlists) ?? [WatchSyncPlaylist.defaultQueue]
        selectedPlaylistID = try container.decodeIfPresent(String.self, forKey: .selectedPlaylistID)
        selectedPlaylistTitle = try container.decodeIfPresent(String.self, forKey: .selectedPlaylistTitle) ?? WatchSyncPlaylist.defaultQueue.title
        skipBackSeconds = try container.decodeIfPresent(Int.self, forKey: .skipBackSeconds) ?? 15
        skipForwardSeconds = try container.decodeIfPresent(Int.self, forKey: .skipForwardSeconds) ?? 30
        playbackSettings = try container.decodeIfPresent(WatchPlaybackSettings.self, forKey: .playbackSettings)
            ?? WatchPlaybackSettings(skipBackSeconds: skipBackSeconds, skipForwardSeconds: skipForwardSeconds)
        networkTrackingProtectionEnabled = try container.decodeIfPresent(Bool.self, forKey: .networkTrackingProtectionEnabled) ?? true
        phoneTransferEpisodeIDs = try container.decodeIfPresent([String].self, forKey: .phoneTransferEpisodeIDs) ?? []
        phoneTransferProgressByEpisodeID = try container.decodeIfPresent([String: Double].self, forKey: .phoneTransferProgressByEpisodeID) ?? [:]
        phonePlaybackState = try container.decodeIfPresent(WatchPhonePlaybackState.self, forKey: .phonePlaybackState)
    }
}

struct WatchStorageSettings: Codable, Hashable, Sendable {
    static let defaultLimitBytes: Int64 = 1_024 * 1_024 * 1_024

    var maxStorageBytes: Int64 = defaultLimitBytes
    var allowCellularDownloads: Bool = false
    var playbackMode: WatchPlaybackMode = .local
    /// How many playlist episodes (from the top) the Watch keeps on its own.
    /// 0 means the whole playlist, as far as the storage limit allows.
    var keepAheadCount: Int = 0

    private enum CodingKeys: String, CodingKey {
        case maxStorageBytes
        case allowCellularDownloads
        case playbackMode
        case keepAheadCount
    }

    init(
        maxStorageBytes: Int64 = defaultLimitBytes,
        allowCellularDownloads: Bool = false,
        playbackMode: WatchPlaybackMode = .local,
        keepAheadCount: Int = 0
    ) {
        self.maxStorageBytes = maxStorageBytes
        self.allowCellularDownloads = allowCellularDownloads
        self.playbackMode = playbackMode
        self.keepAheadCount = keepAheadCount
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maxStorageBytes = try container.decodeIfPresent(Int64.self, forKey: .maxStorageBytes) ?? Self.defaultLimitBytes
        allowCellularDownloads = try container.decodeIfPresent(Bool.self, forKey: .allowCellularDownloads) ?? false
        playbackMode = try container.decodeIfPresent(WatchPlaybackMode.self, forKey: .playbackMode) ?? .local
        keepAheadCount = max(0, try container.decodeIfPresent(Int.self, forKey: .keepAheadCount) ?? 0)
    }
}

struct WatchStorageReport: Codable, Sendable {
    let generatedAt: Date
    let usedBytes: Int64
    let maxStorageBytes: Int64
    let allowCellularDownloads: Bool
    let downloadedEpisodeIDs: [String]
}

enum WatchCommandKind: String, Codable, Sendable {
    case requestSnapshot
    case refreshInbox
    case queueEpisodeAtFront
    case selectPlaylist
    case syncPlaybackProgress
    case setChapterShouldPlay
    case setPlaybackSettings
    case requestFileTransfer
    case remotePlayEpisode
    case remotePause
    case remoteResume
    case remoteSeek
    case remoteSkipBackward
    case remoteSkipForward
    case remoteSkipToChapterStart
    case remoteSkipToNextChapter
    case remoteSetPlaybackRate
    case remoteRemovePlaylistEpisode
    case remoteMovePlaylistEpisode
}

enum WatchCommandPosition: String, Codable, Sendable {
    case front
    case end
}

struct WatchCommand: Codable, Sendable {
    let id: UUID
    let kind: WatchCommandKind
    let episodeID: String?
    let episodeURL: String?
    let playPosition: Double?
    let playlistID: String?
    let position: WatchCommandPosition?
    let chapterID: String?
    let shouldPlay: Bool?
    let podcastFeedURL: String?
    let playbackSettings: WatchPlaybackSettings?
    let playbackRate: Float?
    let sourceIndex: Int?
    let destinationIndex: Int?

    init(
        kind: WatchCommandKind,
        episodeID: String? = nil,
        episodeURL: String? = nil,
        playPosition: Double? = nil,
        playlistID: String? = nil,
        position: WatchCommandPosition? = nil,
        chapterID: String? = nil,
        shouldPlay: Bool? = nil,
        podcastFeedURL: String? = nil,
        playbackSettings: WatchPlaybackSettings? = nil,
        playbackRate: Float? = nil,
        sourceIndex: Int? = nil,
        destinationIndex: Int? = nil
    ) {
        self.id = UUID()
        self.kind = kind
        self.episodeID = episodeID
        self.episodeURL = episodeURL
        self.playPosition = playPosition
        self.playlistID = playlistID
        self.position = position
        self.chapterID = chapterID
        self.shouldPlay = shouldPlay
        self.podcastFeedURL = podcastFeedURL
        self.playbackSettings = playbackSettings
        self.playbackRate = playbackRate
        self.sourceIndex = sourceIndex
        self.destinationIndex = destinationIndex
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case episodeID
        case episodeURL
        case playPosition
        case playlistID
        case position
        case chapterID
        case shouldPlay
        case podcastFeedURL
        case playbackSettings
        case playbackRate
        case sourceIndex
        case destinationIndex
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try container.decode(WatchCommandKind.self, forKey: .kind)
        episodeID = try container.decodeIfPresent(String.self, forKey: .episodeID)
        episodeURL = try container.decodeIfPresent(String.self, forKey: .episodeURL)
        playPosition = try container.decodeIfPresent(Double.self, forKey: .playPosition)
        playlistID = try container.decodeIfPresent(String.self, forKey: .playlistID)
        position = try container.decodeIfPresent(WatchCommandPosition.self, forKey: .position)
        chapterID = try container.decodeIfPresent(String.self, forKey: .chapterID)
        shouldPlay = try container.decodeIfPresent(Bool.self, forKey: .shouldPlay)
        podcastFeedURL = try container.decodeIfPresent(String.self, forKey: .podcastFeedURL)
        playbackSettings = try container.decodeIfPresent(WatchPlaybackSettings.self, forKey: .playbackSettings)
        playbackRate = try container.decodeIfPresent(Float.self, forKey: .playbackRate)
        sourceIndex = try container.decodeIfPresent(Int.self, forKey: .sourceIndex)
        destinationIndex = try container.decodeIfPresent(Int.self, forKey: .destinationIndex)
    }
}

enum WatchSyncTransport {
    static let snapshotContextKey = "watchSyncSnapshot"
    static let storageContextKey = "watchSyncStorageReport"
    static let commandMessageKey = "watchSyncCommand"
    static let transferEpisodeIDKey = "watchSyncTransferEpisodeID"
    static let transferEpisodeURLKey = "watchSyncTransferEpisodeURL"
    static let transferQueuedAtKey = "watchSyncTransferQueuedAt"

    static func encode<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}
