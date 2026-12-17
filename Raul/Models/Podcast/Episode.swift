//
//  Episode.swift
//  Raul
//
//  Created by Holger Krupp on 04.04.25.
//
import CryptoKit
import SwiftData
import Foundation
import SwiftUI
import mp3ChapterReader

/// Lightweight, sendable summary for use across actors/UI layers (e.g., CarPlay)
struct EpisodeSummary: Sendable, Hashable {
    let url: URL?
    let title: String?
    let desc: String?
    let podcast: String?
    let cover: URL?
    let podcastCover: URL?
    let file: URL?
    let localfile: URL?
    let playProgress: Double
    let maxPlayProgress: Double
    let duration: Double?

    init(
        url: URL?,
        title: String?,
        desc: String?,
        podcast: String?,
        cover: URL?,
        podcastCover: URL?,
        file: URL?,
        localfile: URL?,
        playProgress: Double,
        maxPlayProgress: Double,
        duration: Double? = nil
    ) {
        self.url = url
        self.title = title
        self.desc = desc
        self.podcast = podcast
        self.cover = cover
        self.podcastCover = podcastCover
        self.file = file
        self.localfile = localfile
        self.playProgress = playProgress
        self.maxPlayProgress = maxPlayProgress
        self.duration = duration
    }
}

struct ExternalFile: Codable, Hashable, Sendable {
    
    enum FileType: String, Codable, Sendable{
        case transcript, chapter, image
    }
    
    let url:String
    let category:FileType?
    let source:String?
    let fileType:String?
}

enum EpisodeType: String, Codable{
    case full, trailer, bonus, unknown
}

enum EpisodeMedia {
    struct AlternateVideo: Hashable {
        let url: URL
        let mimeType: String?
        let title: String?
    }

    static func isUnsupportedOggVorbis(url: URL?, mimeType: String?) -> Bool {
        if let mimeType = mimeType?.lowercased() {
            if mimeType.contains("ogg") || mimeType.contains("vorbis") {
                return true
            }
        }

        switch url?.pathExtension.lowercased() {
        case "ogg", "oga":
            return true
        default:
            return false
        }
    }

    static func isVideo(url: URL?, mimeType: String?) -> Bool {
        if let mimeType = mimeType?.lowercased() {
            if mimeType.hasPrefix("video/") {
                return true
            }

            if mimeType.contains("mpegurl") || mimeType.contains("vnd.apple.mpegurl") {
                return true
            }
        }

        let pathExtension = url?.pathExtension.lowercased()
        return pathExtension == "mp4" || pathExtension == "m3u8"
    }

    static func isPlayable(url: URL?, mimeType: String?) -> Bool {
        if isUnsupportedOggVorbis(url: url, mimeType: mimeType) {
            return false
        }

        if let mimeType = mimeType?.lowercased() {
            if mimeType.hasPrefix("audio/") || mimeType.hasPrefix("video/") {
                return true
            }

            if mimeType.contains("mpegurl") || mimeType.contains("vnd.apple.mpegurl") {
                return true
            }
        }

        guard let pathExtension = url?.pathExtension.lowercased(),
              pathExtension.isEmpty == false else {
            return false
        }

        let playableExtensions: Set<String> = [
            "aac", "aif", "aiff", "flac", "m4a", "m4v", "m3u8", "mov",
            "mp3", "mp4", "opus", "wav"
        ]
        return playableExtensions.contains(pathExtension)
    }

    static func isImage(url: URL?, mimeType: String?) -> Bool {
        if let mimeType = mimeType?.lowercased(), mimeType.hasPrefix("image/") {
            return true
        }

        guard let pathExtension = url?.pathExtension.lowercased(),
              pathExtension.isEmpty == false else {
            return false
        }

        let imageExtensions: Set<String> = ["avif", "gif", "heic", "jpeg", "jpg", "png", "webp"]
        return imageExtensions.contains(pathExtension)
    }

    static func playableEnclosure(from enclosures: [[String: Any]]?) -> [String: Any]? {
        enclosures?.first { enclosure in
            let url = (enclosure["url"] as? String).flatMap(URL.init(string:))
            let mimeType = enclosure["type"] as? String
            return isPlayable(url: url, mimeType: mimeType)
        }
    }

    static func imageEnclosure(from enclosures: [[String: Any]]?) -> [String: Any]? {
        enclosures?.first { enclosure in
            let url = (enclosure["url"] as? String).flatMap(URL.init(string:))
            let mimeType = enclosure["type"] as? String
            return isImage(url: url, mimeType: mimeType)
        }
    }

    static func alternateVideo(from optionalTags: PodcastNamespaceOptionalTags?) -> AlternateVideo? {
        optionalTags?.alternateEnclosure?
            .compactMap { node -> AlternateVideo? in
                let mimeType = node.attributes["type"] ?? node.attributes["contentType"]
                let sourceURLString = node.children
                    .first { localName(from: $0.name) == "source" }?
                    .attributes["uri"]
                    ?? node.attributes["url"]
                    ?? node.attributes["uri"]

                guard let sourceURLString,
                      let url = URL(string: sourceURLString),
                      isVideo(url: url, mimeType: mimeType) else {
                    return nil
                }

                return AlternateVideo(
                    url: url,
                    mimeType: mimeType,
                    title: node.attributes["title"]
                )
            }
            .first
    }

    private static func localName(from qualifiedName: String) -> String {
        if let separatorIndex = qualifiedName.firstIndex(of: ":") {
            return String(qualifiedName[qualifiedName.index(after: separatorIndex)...])
        }
        return qualifiedName
    }
}

/// Keeps existing short download filenames stable while avoiding APFS's
/// per-component filename limit for long publisher/CDN enclosure paths.
enum EpisodeDownloadDestination {
    static func fileURL(for remoteURL: URL, in folder: URL) -> URL {
        let digest = SHA256.hash(data: Data(remoteURL.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let originalName = remoteURL.lastPathComponent
        let escapedName = originalName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            ?? originalName
        let legacyName = "\(digest)_\(escapedName)"

        // Retain the established path for existing downloads. Never let a
        // remote filename turn into nested directories or exceed 255 bytes.
        if !escapedName.isEmpty,
           !escapedName.contains("/"),
           !escapedName.contains("\\"),
           legacyName.utf8.count <= 255 {
            return folder.appendingPathComponent(legacyName)
        }

        let pathExtension = remoteURL.pathExtension.lowercased()
        let allowedExtensionCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        let safeExtension = (1...8).contains(pathExtension.count)
            && pathExtension.unicodeScalars.allSatisfy { allowedExtensionCharacters.contains($0) }
            ? ".\(pathExtension)" : ""
        return folder.appendingPathComponent("\(digest)_audio\(safeExtension)")
    }
}

private final class EpisodeLocalFileCache: @unchecked Sendable {
    static let shared = EpisodeLocalFileCache()

    private let cache = NSCache<NSString, NSURL>()
    private let lock = NSLock()

    func url(for key: NSString) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return cache.object(forKey: key) as URL?
    }

    func store(_ url: URL, for key: NSString) {
        lock.lock()
        defer { lock.unlock() }
        cache.setObject(url as NSURL, forKey: key)
    }
}

enum EpisodeSource: String, Codable, CaseIterable, Hashable, Sendable {
    case feedDownload
    case sideLoaded
}

extension Notification.Name {
    static let episodeReferencesDidChange = Notification.Name("episodeReferencesDidChange")
    static let splitRuntimeDidHydrate = Notification.Name("splitRuntimeDidHydrate")
    static let smartPlaylistEpisodeDataDidChange = Notification.Name("smartPlaylistEpisodeDataDidChange")
    static let playerChapterDataDidChange = Notification.Name("playerChapterDataDidChange")
}

enum EpisodeReferenceNotificationKey {
    static let episodeURL = "episodeURL"
}

enum ChapterTimelineSegmentKind: String, Equatable {
    case editorial
    case advertisement
    case transcriptGap
}

/// A read-only chapter row. The ID is derived from the source marker and
/// projected interval so it remains stable when playback progress changes.
struct ChapterTimelineSegment: Identifiable {
    let id: String
    let sourceMarker: Marker?
    let sourceMarkerID: UUID?
    let sourceType: MarkerType
    let kind: ChapterTimelineSegmentKind
    let title: String
    let start: TimeInterval
    let end: TimeInterval?
    let shouldPlay: Bool
    let progress: Double

    var isAdvertisement: Bool { kind == .advertisement }
    var isTranscriptGap: Bool { kind == .transcriptGap }
}

private enum ChapterTimelineProjection {
    private struct Interval {
        let marker: Marker
        let start: TimeInterval
        let end: TimeInterval?
        let kind: ChapterTimelineSegmentKind
    }

    static func project(
        markers: [Marker],
        episodeDuration: TimeInterval?,
        activeVariantID: String?,
        preferredType: MarkerType?,
        includeDetectedAdvertisements: Bool,
        requireCurrentVariantForDetectedAdvertisements: Bool
    ) -> [ChapterTimelineSegment] {
        let eligibleMarkers = markers.filter { marker in
            guard marker.isDerivedPlaybackMarker,
                  let markerVariant = marker.analysisVariantID else {
                return true
            }
            return requireCurrentVariantForDetectedAdvertisements
                ? markerVariant == activeVariantID
                : true
        }

        let sourceMarkers = eligibleMarkers
            .filter { marker in
                guard marker.type != .soundbite,
                      marker.type != .bookmark,
                      marker.type != .transcriptGap,
                      marker.isAdvertisementResumeMarker == false,
                      marker.isDetectedAdvertisementMarker == false else {
                    return false
                }
                return preferredType == nil || marker.type == preferredType
            }
            .sorted { ($0.start ?? .greatestFiniteMagnitude) < ($1.start ?? .greatestFiniteMagnitude) }

        let selectedSource: [Marker]
        if preferredType == nil {
            let preferredOrder: [MarkerType] = [.mp3, .mp4, .podlove, .extracted, .ai]
            let selectedType = preferredOrder.first { type in
                sourceMarkers.contains { $0.type == type }
            }
            selectedSource = selectedType.map { type in
                sourceMarkers.filter { $0.type == type }
            } ?? sourceMarkers
        } else {
            selectedSource = sourceMarkers
        }

        let editorial = selectedSource.indices.compactMap { index -> Interval? in
            let marker = selectedSource[index]
            guard let start = finiteStart(of: marker) else { return nil }
            let nextStart = selectedSource.dropFirst(index + 1).first.flatMap { finiteStart(of: $0) }
            let explicitEnd = marker.end
            let end = [explicitEnd, nextStart, episodeDuration]
                .compactMap { $0 }
                .filter { $0 > start }
                .min()
            return Interval(marker: marker, start: start, end: end, kind: .editorial)
        }

        let gaps = eligibleMarkers.compactMap { marker -> Interval? in
            guard marker.type == .transcriptGap,
                  let start = finiteStart(of: marker),
                  let end = boundedEnd(of: marker, duration: episodeDuration),
                  end > start else { return nil }
            return Interval(marker: marker, start: start, end: end, kind: .transcriptGap)
        }

        let advertisements = includeDetectedAdvertisements
            ? normalizedAdvertisements(
                in: eligibleMarkers,
                duration: episodeDuration,
                activeVariantID: activeVariantID,
                requireCurrentVariant: requireCurrentVariantForDetectedAdvertisements
            )
            : []

        var result = projectEditorial(
            editorial,
            advertisements: advertisements,
            duration: episodeDuration
        )
        result.append(contentsOf: gaps.map { interval in
            makeSegment(
                interval.marker,
                start: interval.start,
                end: interval.end,
                kind: .transcriptGap,
                title: interval.marker.displayTitle
            )
        })
        let coalesced = coalesceAdjacent(result)
        var advertisementNumbers: [String: Int] = [:]
        var nextAdvertisementNumber = 1
        return coalesced.map { segment in
            guard segment.isAdvertisement else { return segment }
            let key = segment.sourceMarkerID?.uuidString ?? segment.id
            let number = advertisementNumbers[key] ?? {
                defer { nextAdvertisementNumber += 1 }
                return nextAdvertisementNumber
            }()
            advertisementNumbers[key] = number
            let advertisementTitle = segment.sourceMarker?.isUnconfirmedAdvertisementMarker == true
                ? String(localized: "Possible advertisement")
                : String(localized: "Advertisement")
            return ChapterTimelineSegment(
                id: segment.id,
                sourceMarker: segment.sourceMarker,
                sourceMarkerID: segment.sourceMarkerID,
                sourceType: segment.sourceType,
                kind: segment.kind,
                title: "\(advertisementTitle) \(number)",
                start: segment.start,
                end: segment.end,
                shouldPlay: segment.shouldPlay,
                progress: segment.progress
            )
        }.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.kind != $1.kind { return $0.kind == .advertisement }
            return $0.id < $1.id
        }
    }

    private static func coalesceAdjacent(_ segments: [ChapterTimelineSegment]) -> [ChapterTimelineSegment] {
        segments.reduce(into: [ChapterTimelineSegment]()) { result, segment in
            guard let previous = result.last,
                  previous.kind == segment.kind,
                  previous.sourceMarkerID == segment.sourceMarkerID,
                  let previousEnd = previous.end,
                  abs(previousEnd - segment.start) <= 0.1 else {
                result.append(segment)
                return
            }
            result[result.index(before: result.endIndex)] = ChapterTimelineSegment(
                id: previous.id,
                sourceMarker: previous.sourceMarker,
                sourceMarkerID: previous.sourceMarkerID,
                sourceType: previous.sourceType,
                kind: previous.kind,
                title: previous.title,
                start: previous.start,
                end: segment.end,
                shouldPlay: previous.shouldPlay,
                progress: previous.progress
            )
        }
    }

    private static func projectEditorial(
        _ editorial: [Interval],
        advertisements: [Interval],
        duration: TimeInterval?
    ) -> [ChapterTimelineSegment] {
        guard editorial.isEmpty == false else {
            return episodeWithAdvertisements(advertisements, duration: duration)
        }

        let boundaries = Set(
            editorial.flatMap { interval -> [TimeInterval] in
                [interval.start, interval.end].compactMap { $0 }
            } + advertisements.flatMap { [$0.start, $0.end].compactMap { $0 } }
        ).sorted()

        var result: [ChapterTimelineSegment] = []
        var continuationCounts: [String: Int] = [:]
        for index in boundaries.indices.dropLast() {
            let start = boundaries[index]
            let end = boundaries[index + 1]
            guard end - start > 0.05 else { continue }
            let midpoint = start + (end - start) / 2

            if let ad = advertisements.first(where: { $0.start <= midpoint && ($0.end ?? .greatestFiniteMagnitude) > midpoint }) {
                result.append(makeSegment(
                    ad.marker,
                    start: start,
                    end: end,
                    kind: .advertisement,
                    title: ad.marker.displayTitle
                ))
                continue
            }

            guard let chapter = editorial.last(where: { interval in
                interval.start <= midpoint
                    && (interval.end.map { midpoint < $0 } ?? true)
            }) else { continue }

            let sourceID = chapter.marker.uuid?.uuidString
                ?? "\(chapter.marker.title)|\(chapter.start)"
            let count = continuationCounts[sourceID, default: 0]
            continuationCounts[sourceID] = count + 1
            let resumedAfterAdvertisement = advertisements.contains { ad in
                guard let adEnd = ad.end else { return false }
                return adEnd <= start
                    && ad.start < chapter.start
                    && (chapter.end.map { ad.start < $0 } ?? true)
            }
            let title = count == 0 && resumedAfterAdvertisement == false
                ? chapter.marker.displayTitle
                : "\(chapter.marker.displayTitle) (\(String(localized: "continued")))"
            result.append(makeSegment(
                chapter.marker,
                start: start,
                end: end,
                kind: .editorial,
                title: title
            ))
        }

        // A final unbounded editorial chapter still needs a row when there is
        // no known duration or ad boundary after it.
        if let final = editorial.last,
           final.end == nil,
           result.contains(where: { $0.sourceMarkerID == final.marker.uuid }) == false {
            result.append(makeSegment(
                final.marker,
                start: final.start,
                end: duration,
                kind: .editorial,
                title: final.marker.displayTitle
            ))
        }
        return result
    }

    /// Without any chapters to split, the audio between the breaks gets rows of
    /// its own so the list reads as the whole episode and not only its ads.
    /// They have no marker behind them and so cannot be switched off.
    private static func episodeWithAdvertisements(
        _ advertisements: [Interval],
        duration: TimeInterval?
    ) -> [ChapterTimelineSegment] {
        guard advertisements.isEmpty == false else { return [] }

        var result: [ChapterTimelineSegment] = []
        var cursor: TimeInterval = 0
        func appendContent(until end: TimeInterval?) {
            // Slivers next to a break are padding, not something to listen to.
            if let end, end - cursor < 1 { return }
            let title = String(localized: "Episode")
            let isFirst = result.contains { $0.kind == .editorial } == false
            result.append(ChapterTimelineSegment(
                id: "editorial:episode:\(Int((cursor * 100).rounded()))",
                sourceMarker: nil,
                sourceMarkerID: nil,
                sourceType: .ai,
                kind: .editorial,
                title: isFirst ? title : "\(title) (\(String(localized: "continued")))",
                start: cursor,
                end: end,
                shouldPlay: true,
                progress: 0
            ))
        }

        for ad in advertisements {
            appendContent(until: ad.start)
            result.append(makeSegment(
                ad.marker,
                start: ad.start,
                end: ad.end,
                kind: .advertisement,
                title: ad.marker.displayTitle
            ))
            cursor = max(cursor, ad.end ?? ad.start)
        }
        appendContent(until: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        return result
    }

    private static func normalizedAdvertisements(
        in markers: [Marker],
        duration: TimeInterval?,
        activeVariantID: String?,
        requireCurrentVariant: Bool
    ) -> [Interval] {
        let candidates = markers.compactMap { marker -> Interval? in
            guard marker.isDetectedAdvertisementMarker,
                  (!requireCurrentVariant || marker.analysisVariantID == activeVariantID),
                  let start = finiteStart(of: marker),
                  let end = boundedEnd(of: marker, duration: duration),
                  end - start > 0.05 else { return nil }
            return Interval(marker: marker, start: start, end: end, kind: .advertisement)
        }.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return ($0.end ?? .greatestFiniteMagnitude) < ($1.end ?? .greatestFiniteMagnitude)
        }

        var merged: [Interval] = []
        for candidate in candidates {
            guard let last = merged.last,
                  candidate.start <= (last.end ?? candidate.start) + 0.1 else {
                merged.append(candidate)
                continue
            }
            let end = max(last.end ?? candidate.start, candidate.end ?? candidate.start)
            // A manual skip choice is attached to the persisted marker. If a
            // rolling probe joins two ranges, retain the opt-out choice even
            // when the deterministic representative would otherwise change.
            let primary: Marker
            if last.marker.shouldPlay != candidate.marker.shouldPlay {
                primary = last.marker.shouldPlay ? candidate.marker : last.marker
            } else {
                primary = (last.start, last.marker.uuid?.uuidString ?? "") <= (candidate.start, candidate.marker.uuid?.uuidString ?? "")
                    ? last.marker : candidate.marker
            }
            merged[merged.index(before: merged.endIndex)] = Interval(
                marker: primary,
                start: min(last.start, candidate.start),
                end: end,
                kind: .advertisement
            )
        }
        return merged
    }

    private static func finiteStart(of marker: Marker) -> TimeInterval? {
        guard let start = marker.start, start.isFinite, start >= 0 else { return nil }
        return start
    }

    private static func boundedEnd(of marker: Marker, duration: TimeInterval?) -> TimeInterval? {
        guard let start = finiteStart(of: marker),
              let end = marker.verifiedEndTime,
              end > start else { return nil }
        guard let duration, duration.isFinite, duration > 0 else { return end }
        return min(end, duration)
    }

    private static func makeSegment(
        _ marker: Marker,
        start: TimeInterval,
        end: TimeInterval?,
        kind: ChapterTimelineSegmentKind,
        title: String
    ) -> ChapterTimelineSegment {
        let normalizedStart = Int((start * 100).rounded())
        let normalizedEnd = end.map { Int(($0 * 100).rounded()) } ?? -1
        let markerID = marker.uuid
        return ChapterTimelineSegment(
            id: "\(kind.rawValue):\(markerID?.uuidString ?? marker.title):\(normalizedStart):\(normalizedEnd)",
            sourceMarker: marker,
            sourceMarkerID: markerID,
            sourceType: marker.type,
            kind: kind,
            title: title,
            start: start,
            end: end,
            shouldPlay: marker.shouldPlay,
            progress: marker.progress ?? 0
        )
    }
}

@Observable
class EpisodeDownloadStatus{
     var isDownloading: Bool = false
    private(set) var currentBytes: Int64 = 0
    private(set) var totalBytes: Int64 = 0
    var downloadProgress: Double {
        guard totalBytes > 0 else { return 0.0 }
        
        return Double(currentBytes) / Double(totalBytes)
    }
    
    
    
    func update(currentBytes: Int64, totalBytes: Int64) {
        self.currentBytes = currentBytes
        self.totalBytes = totalBytes
    }
    

}

@Model final class Episode {
    /// `publishDate` is the library's default ordering and the column the
    /// store-split slice engine pages `episode_states` by. Without an index
    /// SQLite answers every `ORDER BY ZPUBLISHDATE` with a full table scan into
    /// a temp B-tree, which it spills to disk — the slice engine issues one per
    /// slice with a growing `fetchOffset`, so the cost grows as the phase
    /// advances. CoreData only indexes relationship foreign keys on its own.
    ///
    /// The compound `(podcast, publishDate)` index serves the
    /// "latest episodes of this one podcast" query that the release predictor
    /// runs for every subscribed podcast; on the FK index alone SQLite still had
    /// to sort, which is what blocked the main thread through the suspension
    /// deadline.
    #Index<Episode>([\.publishDate], [\.podcast, \.publishDate], [\.url])

    var guid: String?
    var title: String = ""
    var author: String?
    var desc: String?
    var subtitle: String?
    var content: String?
    
    
    var publishDate: Date?
    var url: URL? // episodeURL - the mp3/m4a file
    var deeplinks: [URL]?
    var fileSize: Int64?
    var mediaType: String?
    var link: URL? // Link to the episode webpage
    var imageURL: URL? // Episode Image
    
    var podcast: Podcast?
    var duration:Double?
    var number: String?
    var type: EpisodeType?
    var sourceRawValue: String = EpisodeSource.feedDownload.rawValue
    
    @Relationship(deleteRule: .cascade) var transcriptLines: [TranscriptLineAndTime]?
    /// Local finalized live-caption coverage; kept separate from full transcripts.
    var liveTranscriptData: Data?
    @Relationship(deleteRule: .noAction) var playSessions: [PlaySession]?
    
    var externalFiles:[ExternalFile] = []
    
    // See also: Podcast.funding
    var funding: [FundingInfo] = []
    var social: [SocialInfo] = []
    var people: [PersonInfo] = []
    var optionalTags: PodcastNamespaceOptionalTags?
 
    @Relationship(deleteRule: .cascade) var chapters: [Marker]? = []
    @Relationship(deleteRule: .cascade) var bookmarks: [Bookmark]? = []
    
    @Relationship(deleteRule: .cascade) var metaData: EpisodeMetaData?
    @Relationship var playlist: [PlaylistEntry]? = []
    
    // temporary values that don't need to survive an app restart
    @Transient @Published var refresh: Bool = false {
        didSet {
            var userInfo: [String: Any] = [:]
            if let url {
                userInfo[EpisodeReferenceNotificationKey.episodeURL] = url
            }
            NotificationCenter.default.post(
                name: .episodeReferencesDidChange,
                object: nil,
                userInfo: userInfo
            )
        }
    }
    @Transient var downloadItem: DownloadItem? = nil {
        didSet {
            // print("downloadItem changed")
        }
    }
    // NEW: UI state for transcription
    @Transient var transcriptionItem: TranscriptionItem? = nil

    /// A lightweight, cross-actor safe snapshot of this episode
    var summary: EpisodeSummary {
        EpisodeSummary(
            url: url,
            title: title.isEmpty ? nil : title,
            desc: desc,
            podcast: displayPodcastTitle,
            cover: imageURL,
            podcastCover: podcast?.imageURL,
            file: url,
            localfile: localFile,
            playProgress: playProgress,
            maxPlayProgress: maxPlayProgress,
            duration: duration
        )
    }

    var remainingTime: Double? {
        return (duration ?? 0.0) - (metaData?.playPosition ?? 0.0)
    }

    var hasPlaybackHistory: Bool {
        metaData?.hasPlaybackHistory ?? false
    }

    var displayRemainingTime: Double? {
        guard let duration else { return nil }
        guard hasPlaybackHistory else { return duration }

        let remaining = duration - (metaData?.playPosition ?? 0.0)
        return remaining > 0 ? remaining : nil
    }

    func playbackTimeProjection(
        settings: PodcastSettings,
        skippedIntervals: [PlaybackTimeCalculator.Interval] = []
    ) -> PlaybackTimeCalculator.Projection? {
        PlaybackTimeCalculator.project(
            duration: duration,
            position: metaData?.playPosition ?? 0,
            skippedIntervals: skippedIntervals,
            accountForSkips: settings.accountForSkippedChaptersInTimeDisplay,
            playbackRate: Double(settings.playbackSpeed ?? 1),
            accountForPlaybackRate: settings.playSumAdjustedbyPlayspeed
        )
    }

    var displayProgress: Double {
        hasPlaybackHistory ? maxPlayProgress : 0
    }
    
    var playProgress: Double {
        get{
            guard metaData?.playPosition != nil else { return 0.0 }
            guard duration != 0.0 else { return 0.0 }
            guard duration != nil else { return 0.0 }
            let progress = Double(metaData?.playPosition ?? 0.0) / Double(duration ?? 1)
            
            return  progress > 1 ? 1 : progress
        }
        set{
            guard let duration, duration != 0 else { return }

            let clampedProgress = min(max(newValue, 0.0), 1.0)
            metaData?.playPosition = clampedProgress * duration
        }
    }
    
    var maxPlayProgress: Double {
       
        guard metaData?.maxPlayposition != nil else { return 0.0 }
        guard duration != 0.0 else { return 0.0 }
        guard duration != nil else { return 0.0 }
        let progress = Double(metaData?.maxPlayposition ?? 0.0) / Double(duration ?? 1)
        
        return  progress > 1 ? 1 : progress
    }

    /// Share of the episode that has to be heard before it counts as played.
    /// Mirrors `Player.progressThreshold`.
    static let playedProgressThreshold: Double = 0.99

    /// Whether the episode counts as listened to.
    ///
    /// This is the membership test for playlists: a played episode is not a queue
    /// member, so automatic paths must never (re-)insert one. Deliberate user
    /// re-queues are allowed and are distinguished by the entry's `dateAdded`
    /// being newer than `completionDate`, not by this flag.
    var isPlayed: Bool {
        if metaData?.completionDate != nil { return true }
        if metaData?.isHistory == true || metaData?.status == .history { return true }
        return maxPlayProgress >= Self.playedProgressThreshold
    }

    @Transient var isVideo: Bool {
        EpisodeMedia.isVideo(url: url, mimeType: mediaType)
    }

    @Transient var alternateVideo: EpisodeMedia.AlternateVideo? {
        EpisodeMedia.alternateVideo(from: optionalTags)
    }

    @Transient var hasAlternateVideo: Bool {
        alternateVideo != nil
    }

    var hasLoadedTranscript: Bool {
        transcriptLines?.isEmpty == false
    }
    
    //MARK: calculated properties that will be generated out of existing properties.
    var source: EpisodeSource {
        get {
            EpisodeSource(rawValue: sourceRawValue) ?? .feedDownload
        }
        set {
            sourceRawValue = newValue.rawValue
        }
    }

    var displayPodcastTitle: String? {
        podcast?.title ?? (source == .sideLoaded ? "Side loaded" : nil)
    }

    var localFile: URL? {
        let cacheKey = "\(source.rawValue)|\(url?.absoluteString ?? "")" as NSString
        if let cachedURL = EpisodeLocalFileCache.shared.url(for: cacheKey) {
            return cachedURL
        }

        let resolvedURL: URL?
        if source == .sideLoaded {
            resolvedURL = url
        } else if let remoteURL = url,
                  let baseURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            resolvedURL = EpisodeDownloadDestination.fileURL(for: remoteURL, in: baseURL)
        } else {
            resolvedURL = nil
        }

        if let resolvedURL {
            EpisodeLocalFileCache.shared.store(resolvedURL, for: cacheKey)
        }

        return resolvedURL
    }
    
    func chaptersForDisplay(preferredType: MarkerType? = nil) -> [Marker] {
        chaptersForDisplay(from: chapters ?? [], preferredType: preferredType)
    }

    /// The immutable value used by chapter UI and playback navigation after
    /// editorial chapters and confirmed detected advertisements have been
    /// combined. `sourceMarker` is retained only for an existing marker's
    /// preference/progress identity; projection never inserts or mutates a
    /// SwiftData marker.
    func chapterTimelineForDisplay(
        from markers: [Marker],
        preferredType: MarkerType? = nil,
        includeDetectedAdvertisements: Bool = false,
        requireCurrentVariantForDetectedAdvertisements: Bool = true
    ) -> [ChapterTimelineSegment] {
        ChapterTimelineProjection.project(
            markers: markers,
            episodeDuration: duration,
            activeVariantID: activeAudioVariantID,
            preferredType: preferredType,
            includeDetectedAdvertisements: includeDetectedAdvertisements,
            requireCurrentVariantForDetectedAdvertisements: requireCurrentVariantForDetectedAdvertisements
        )
    }

    func chapterTimelineForPlayback(
        mediaVariantID: String?,
        includeDetectedAdvertisements: Bool = true
    ) -> [ChapterTimelineSegment] {
        ChapterTimelineProjection.project(
            markers: chapters ?? [],
            episodeDuration: duration,
            activeVariantID: mediaVariantID,
            preferredType: nil,
            includeDetectedAdvertisements: includeDetectedAdvertisements,
            requireCurrentVariantForDetectedAdvertisements: true
        )
    }

    /// Returns the single chapter source that should be shown to listeners.
    ///
    /// Some older stores, and the refreshed-marker query used by the player,
    /// can contain the same source chapter more than once. Keep this
    /// projection read-only so it is safe to use during SwiftUI rendering,
    /// while ensuring duplicate rows never reach the list.
    func chaptersForDisplay(from markers: [Marker], preferredType: MarkerType? = nil) -> [Marker] {
        guard markers.isEmpty == false else { return [] }
        // A derived marker is reusable only for the media revision that
        // produced it. Keep unscoped legacy markers visible for review, but do
        // not project a known-stale range into the current chapter list.
        let activeVariantID = activeAudioVariantID
        let variantFilteredMarkers = markers.filter { marker in
            guard marker.isDerivedPlaybackMarker,
                  let markerVariant = marker.analysisVariantID else {
                return true
            }
            return markerVariant == activeVariantID
        }
        let chapters = variantFilteredMarkers
        let gapMarkers = chapters.filter { $0.isDerivedPlaybackMarker }

        let selectedChapters: [Marker]
        if let preferredType {
            selectedChapters = chapters
                .filter { $0.type == preferredType && $0.isDerivedPlaybackMarker == false }
        } else {
            // Feed-authored shownote timestamps are deterministic and generally more
            // complete than the locally generated transcript fallback.
            let preferredOrder: [MarkerType] = [.mp3, .mp4, .podlove, .extracted, .ai]

            // Pick a single type for the whole list based on availability and preference order.
            let availableTypes = Set(chapters.map { $0.type })
            if let chosenType = preferredOrder.first(where: { availableTypes.contains($0) }) {
                selectedChapters = chapters.filter { $0.type == chosenType }
            } else {
                // Fallback: no known preferred types found, return all chapters as-is.
                selectedChapters = chapters
            }
        }

        // Synchronization gap markers supplement the selected chapter source so
        // they remain visible and actionable without replacing publisher chapters.
        return deduplicatedChaptersForDisplay(selectedChapters + gapMarkers).sortedByStartTime()
    }

    private var activeAudioVariantID: String? {
        guard let url else { return nil }
        let mediaURL: URL
        if let localFile,
           localFile.isFileURL,
           FileManager.default.fileExists(atPath: localFile.path) {
            mediaURL = localFile
        } else {
            mediaURL = url
        }
        return AudioVariantIdentity.make(episodeURL: url, mediaURL: mediaURL)
    }

    /// Playback uses a stricter projection than the review/list projection:
    /// derived ranges need both the active media identity and a validated end.
    func chaptersForPlayback(
        mediaVariantID: String?,
        includeDetectedAdvertisements: Bool = true
    ) -> [Marker] {
        chaptersForDisplay().filter { marker in
            guard marker.isDerivedPlaybackMarker else { return true }
            if (marker.isAdvertisementMarker || marker.isAdvertisementResumeMarker), includeDetectedAdvertisements == false {
                return false
            }
            guard let mediaVariantID,
                  marker.analysisVariantID == mediaVariantID else {
                return false
            }
            if marker.isAdvertisementMarker {
                return marker.verifiedEndTime != nil
            }
            return true
        }
    }

    private func deduplicatedChaptersForDisplay(_ chapters: [Marker]) -> [Marker] {
        var seen = Set<String>()
        return chapters.filter { chapter in
            let normalizedTitle = chapter.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            let normalizedStart = Int(((chapter.start ?? 0) * 100).rounded())
            return seen.insert("\(normalizedStart)|\(normalizedTitle)").inserted
        }
    }

    @Transient var preferredChapters: [Marker] {
        chaptersForDisplay()
    }

    func displayTitle(for chapter: Marker) -> String {
        let ownTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if chapter.type == .ai,
           ownTitle.caseInsensitiveCompare(Marker.advertisementTitle) == .orderedSame {
            return String(localized: "Advertisement")
        }
        if chapter.isUnconfirmedAdvertisementMarker {
            return String(localized: "Possible advertisement")
        }
        if isUsableChapterTitle(ownTitle, for: chapter) {
            return ownTitle
        }

        if let matchedTitle = matchingChapterTitle(for: chapter) {
            return matchedTitle
        }

        return ownTitle.isEmpty ? "Untitled chapter" : ownTitle
    }

    private func matchingChapterTitle(for chapter: Marker) -> String? {
        let start = chapter.start ?? 0
        let titleSourcePreference: [MarkerType] = [.podlove, .mp4, .ai, .extracted, .mp3]
        let candidateTypes = titleSourcePreference.filter { $0 != chapter.type }

        return (chapters ?? [])
            .filter { candidate in
                candidate.id != chapter.id
                    && candidateTypes.contains(candidate.type)
                    && abs((candidate.start ?? 0) - start) <= 1.0
                    && isUsableChapterTitle(candidate.title, for: candidate)
            }
            .sorted { lhs, rhs in
                let lhsDelta = abs((lhs.start ?? 0) - start)
                let rhsDelta = abs((rhs.start ?? 0) - start)
                if lhsDelta != rhsDelta {
                    return lhsDelta < rhsDelta
                }
                let lhsTypeIndex = candidateTypes.firstIndex(of: lhs.type) ?? Int.max
                let rhsTypeIndex = candidateTypes.firstIndex(of: rhs.type) ?? Int.max
                return lhsTypeIndex < rhsTypeIndex
            }
            .first?
            .title
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isUsableChapterTitle(_ title: String, for chapter: Marker) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return false }

        if chapter.type == .mp3, looksLikeMP3ChapterElementID(trimmed) {
            return false
        }

        return true
    }

    private func looksLikeMP3ChapterElementID(_ title: String) -> Bool {
        let normalized = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.range(
            of: #"^(ch|chap|chapter)[-_]?\d+$"#,
            options: .regularExpression
        ) != nil
    }

    // Pure read of stored soundbite chapters. Must NOT mutate the model:
    // this is read during SwiftUI body evaluation, and synthesizing markers
    // (setting `marker.episode = self`) here mutates the episode's relationship
    // graph, which invalidates the view, re-triggers the read, and produces a
    // runaway main-thread update loop. Soundbites from optionalTags are
    // materialized into `chapters` once via materializeSoundbitesIfNeeded().
    @Transient var soundbitesForDisplay: [Marker] {
        (chapters ?? [])
            .filter { $0.type == .soundbite }
            .sorted { ($0.start ?? 0) < ($1.start ?? 0) }
    }

    /// Materializes `podcast:soundbite` entries from `optionalTags` into stored
    /// `.soundbite` chapters when they are missing. Idempotent and safe to call
    /// off the render path (e.g. from a view `.task`); once soundbites are
    /// stored the guard short-circuits so it never loops.
    func materializeSoundbitesIfNeeded() {
        let hasStoredSoundbites = (chapters ?? []).contains { $0.type == .soundbite }
        guard hasStoredSoundbites == false else { return }
        guard optionalTags?.soundbite?.isEmpty == false else { return }
        refreshSoundbitesFromOptionalTags()
    }

    @Transient var hasDisplayableChaptersOrSoundbites: Bool {
        hasChapterSelectionUI || soundbitesForDisplay.isEmpty == false
    }

    /// A lone chapter is useful for navigation when it starts after the
    /// episode begins (for example, a single chapter covering the main topic).
    @Transient var hasChapterSelectionUI: Bool {
        let displayChapters = preferredChapters
        return displayChapters.count > 1
            || (displayChapters.first?.start ?? 0) > 0.5
    }

    init(
        guid:String? = nil,
        title: String,
        publishDate: Date? = nil,
        url: URL,
        podcast: Podcast? = nil,
        duration:Double? = nil,
        author: String? = nil,
        source: EpisodeSource = .feedDownload
    ) {
        self.guid = guid
        self.title = title
        self.author = author
        self.publishDate = publishDate
        self.url = url
        self.podcast = podcast
        self.duration = duration
        self.source = source
        
        // Create metadata after all properties are initialized
        let metadata = EpisodeMetaData()
        metadata.episode = self
        self.metaData = metadata
    }
    


    convenience init(
        sideLoadedURL: URL,
        title: String,
        publishDate: Date? = nil,
        duration: Double? = nil,
        author: String? = nil
    ) {
        self.init(
            guid: sideLoadedURL.absoluteString,
            title: title,
            publishDate: publishDate,
            url: sideLoadedURL,
            podcast: nil,
            duration: duration,
            author: author,
            source: .sideLoaded
        )
    }
  
    private func updateEpisodeData(from episodeData: [String: Any]) {
        let feedDuration = (episodeData["itunes:duration"] as? String)?.durationAsSeconds
        let hasLocalFile = localFile.map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false

        if hasLocalFile == false {
            if let feedDuration, feedDuration > 0 {
                duration = feedDuration
            } else if duration == nil || duration == 0 {
                duration = feedDuration
            }
        }
        self.author = episodeData["itunes:author"] as? String
        let enclosures = episodeData["enclosure"] as? [[String: Any]]
        let playableEnclosure = EpisodeMedia.playableEnclosure(from: enclosures)
        let imageEnclosure = EpisodeMedia.imageEnclosure(from: enclosures)

        self.guid = episodeData["guid"] as? String
            ?? episodeData["podcast:guid"] as? String
            ?? playableEnclosure?["url"] as? String
            ?? episodeData["link"] as? String
        self.desc = episodeData["description"] as? String
        self.subtitle = episodeData["itunes:subtitle"] as? String
        self.content = episodeData["content"] as? String
        self.link = URL(string: episodeData["link"] as? String ?? "")
        self.type = EpisodeType(rawValue: episodeData["itunes:episodeType"] as? String ?? "unknown") ?? .unknown
        
        if let pubDateString = episodeData["pubDate"] as? String{
            self.publishDate = Date.dateFromRFC1123(dateString: pubDateString)
        }
        
        number = episodeData["itunes:episode"] as? String
        
        if let url = episodeData["itunes:image"] as? String{
            self.imageURL = URL(string: url)
        } else if let imageURLString = imageEnclosure?["url"] as? String {
            self.imageURL = URL(string: imageURLString)
        }
        
        if let assetDetails = playableEnclosure {
            if let url = URL(string: assetDetails["url"] as? String ?? "") {
                self.url = url
                self.mediaType = assetDetails["type"] as? String
            }
            if let length = Int64(assetDetails["length"] as? String ?? ""){
                self.fileSize = length
            }
        } else if EpisodeMedia.isImage(url: url, mimeType: mediaType) {
            self.url = nil
            self.mediaType = nil
            self.fileSize = nil
        }
        
        replaceExternalFiles(with: feedExternalFiles(from: episodeData))
        if let chaptersData = episodeData["psc:chapters"] as? [[String: Any]] {
            let feedChapters = chaptersData.map { Marker(details: $0) }
            replaceChapters(ofType: .podlove, with: feedChapters)
            fillMissingChapterDurations(for: .podlove)
        }
        
        if let deepLinks = episodeData["deepLinks"] as? [String] {
            self.deeplinks = deepLinks.compactMap { URL(string: $0) }
        } else {
            self.deeplinks = nil
        }
        
        if let fundingArr = episodeData["funding"] as? [[String: String]] {
            self.funding = fundingArr.compactMap { dict in
                guard let string = dict["url"], let url = URL(string: string), let label = dict["label"] else { return nil }
                return FundingInfo(url: url, label: label)
            }
        } else if let fundingArr = episodeData["funding"] as? [FundingInfo] {
            self.funding = fundingArr
        }
        
        // Map episode-level social interactions
        if let socialArr = episodeData["socialInteract"] as? [[String: Any]] {
            self.social = socialArr.compactMap { dict in
                guard
                    let proto = dict["protocol"] as? String,
                    let uriStr = dict["uri"] as? String,
                    let uri = URL(string: uriStr)
                else { return nil }
                let accountId = dict["accountId"] as? String
                let accountUrlString = dict["accountUrl"] as? String
                let accountURL = accountUrlString.flatMap(URL.init(string:))
                let priority = dict["priority"] as? Int
                return SocialInfo(url: uri, socialprotocol: proto, accountId: accountId, accountURL: accountURL, priority: priority)
            }
        } else if let socialArr = episodeData["socialInteract"] as? [SocialInfo] {
            self.social = socialArr
        }
        
        // Map episode-level people
        if let peopleArr = episodeData["people"] as? [[String: Any]] {
            self.people = peopleArr.compactMap { dict in
                guard let name = dict["name"] as? String, !name.isEmpty else { return nil }
                let role = dict["role"] as? String
                let href = (dict["href"] as? String).flatMap(URL.init(string:))
                let img = (dict["img"] as? String).flatMap(URL.init(string:))
                return PersonInfo(name: name, role: role, href: href, img: img)
            }
        } else if let peopleArr = episodeData["people"] as? [PersonInfo] {
            self.people = peopleArr
        }

        if let optionalTags = episodeData["optionalTags"] as? PodcastNamespaceOptionalTags,
           optionalTags.isEmpty == false {
            self.optionalTags = optionalTags
        } else {
            self.optionalTags = nil
        }

        refreshSoundbitesFromOptionalTags()
        
        if self.metaData == nil {
            let metadata = EpisodeMetaData()
            metadata.episode = self
            self.metaData = metadata
        }
        
    }

    func update(from episodeData: [String: Any]) {
        updateEpisodeData(from: episodeData)
    }

    func hasSameFeedData(as episodeData: [String: Any]) -> Bool {
        let parsedDuration = (episodeData["itunes:duration"] as? String)?.durationAsSeconds
        let hasLocalFile = localFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let expectedDuration = hasLocalFile ? duration : ((parsedDuration ?? 0) > 0 ? parsedDuration : duration)
        let enclosures = episodeData["enclosure"] as? [[String: Any]]
        let playable = EpisodeMedia.playableEnclosure(from: enclosures)
        let image = EpisodeMedia.imageEnclosure(from: enclosures)
        let expectedGUID = episodeData["guid"] as? String
            ?? episodeData["podcast:guid"] as? String
            ?? playable?["url"] as? String
            ?? episodeData["link"] as? String
        let expectedLink = URL(string: episodeData["link"] as? String ?? "")
        let expectedType = EpisodeType(rawValue: episodeData["itunes:episodeType"] as? String ?? "unknown") ?? .unknown
        let expectedPublishDate = (episodeData["pubDate"] as? String).flatMap(Date.dateFromRFC1123)
        let expectedImageURL = (episodeData["itunes:image"] as? String).flatMap(URL.init(string:))
            ?? (image?["url"] as? String).flatMap(URL.init(string:))
        let expectedURL = (playable?["url"] as? String).flatMap(URL.init(string:))
        let expectedMediaType = expectedURL == nil ? mediaType : playable?["type"] as? String
        let expectedFileSize = (playable?["length"] as? String).flatMap(Int64.init) ?? fileSize
        let expectedNumber = episodeData["itunes:episode"] as? String
        let expectedDeepLinks = (episodeData["deepLinks"] as? [String]).map { $0.compactMap(URL.init(string:)) }
        guard guid == expectedGUID,
              title == (episodeData["itunes:title"] as? String ?? episodeData["title"] as? String ?? ""),
              author == (episodeData["itunes:author"] as? String),
              desc == (episodeData["description"] as? String),
              subtitle == (episodeData["itunes:subtitle"] as? String),
              content == (episodeData["content"] as? String),
              publishDate == expectedPublishDate,
              duration == expectedDuration,
              number == expectedNumber,
              type == expectedType,
              link == expectedLink,
              imageURL == expectedImageURL,
              (url == expectedURL || (playable == nil && EpisodeMedia.isImage(url: url, mimeType: mediaType))),
              mediaType == expectedMediaType,
              fileSize == expectedFileSize,
              deeplinks == expectedDeepLinks else { return false }
        // Rich relationship-backed values can have publisher and app-generated
        // representations. Fall back to the normal merge unless input is absent.
        let incomingFiles = (episodeData["externalFiles"] as? [ExternalFile])
            ?? (episodeData["transcripts"] as? [ExternalFile])
            ?? []
        let expectedDeepLinksValue = expectedDeepLinks ?? (episodeData["deepLinks"] == nil ? nil : [])
        return externalFiles == incomingFiles
            && (episodeData["psc:chapters"] == nil || feedChaptersMatch(episodeData["psc:chapters"] as? [[String: Any]] ?? []))
            && (episodeData["optionalTags"] == nil || optionalTags == (episodeData["optionalTags"] as? PodcastNamespaceOptionalTags))
            && (episodeData["funding"] == nil || funding == parsedFunding(episodeData["funding"]))
            && (episodeData["socialInteract"] == nil || social == parsedSocial(episodeData["socialInteract"]))
            && (episodeData["people"] == nil || people == parsedPeople(episodeData["people"]))
            && deeplinks == expectedDeepLinksValue
    }

    private func parsedFunding(_ value: Any?) -> [FundingInfo] {
        if let rows = value as? [[String: String]] {
            return rows.compactMap { row in
                guard let url = row["url"].flatMap(URL.init(string:)), let label = row["label"] else { return nil }
                return FundingInfo(url: url, label: label)
            }
        }
        return value as? [FundingInfo] ?? []
    }

    private func parsedSocial(_ value: Any?) -> [SocialInfo] {
        if let rows = value as? [[String: Any]] {
            return rows.compactMap { row in
                guard let proto = row["protocol"] as? String,
                      let url = (row["uri"] as? String).flatMap(URL.init(string:)) else { return nil }
                return SocialInfo(url: url, socialprotocol: proto,
                                  accountId: row["accountId"] as? String,
                                  accountURL: (row["accountUrl"] as? String).flatMap(URL.init(string:)),
                                  priority: row["priority"] as? Int)
            }
        }
        return value as? [SocialInfo] ?? []
    }

    private func parsedPeople(_ value: Any?) -> [PersonInfo] {
        if let rows = value as? [[String: Any]] {
            return rows.compactMap { row in
                guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                return PersonInfo(name: name, role: row["role"] as? String,
                                  href: (row["href"] as? String).flatMap(URL.init(string:)),
                                  img: (row["img"] as? String).flatMap(URL.init(string:)))
            }
        }
        return value as? [PersonInfo] ?? []
    }

    private func feedChaptersMatch(_ rows: [[String: Any]]) -> Bool {
        let current = chapters?.filter { $0.type == .podlove } ?? []
        let incoming = rows.map { Marker(details: $0) }
        guard current.count == incoming.count else { return false }
        return zip(current, incoming).allSatisfy {
            $0.title == $1.title && $0.start == $1.start && $0.end == $1.end
        }
    }

    private func feedExternalFiles(from episodeData: [String: Any]) -> [ExternalFile] {
        (episodeData["externalFiles"] as? [ExternalFile])
        ?? (episodeData["transcripts"] as? [ExternalFile])
        ?? []
    }

    private func chapterIdentity(for chapter: Marker) -> String {
        let normalizedTitle = chapter.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let normalizedStart = Int(((chapter.start ?? 0) * 100).rounded())
        return "\(chapter.type.rawValue)|\(normalizedStart)|\(normalizedTitle)"
    }

    private func uniqueChapters(_ chapters: [Marker]) -> [Marker] {
        var seen = Set<String>()
        return chapters.filter { chapter in
            seen.insert(chapterIdentity(for: chapter)).inserted
        }
    }

    private func replaceChapters(ofType type: MarkerType, with newChapters: [Marker]) {
        if chapters == nil {
            chapters = []
        }

        let shouldPreserveChapterProgress = hasPlaybackHistory

        var existingByIdentity: [String: Marker] = [:]
        for chapter in (chapters ?? []) where chapter.type == type {
            let identity = chapterIdentity(for: chapter)
            if existingByIdentity[identity] == nil {
                existingByIdentity[identity] = chapter
            }
        }

        let replacementChapters = uniqueChapters(newChapters)
        var retainedChapters: [Marker] = []
        var chaptersToInsert: [Marker] = []
        for chapter in replacementChapters {
            if let existing = existingByIdentity[chapterIdentity(for: chapter)] {
                // Feed refreshes must not replace a matching Marker just because
                // its user-controlled `shouldPlay` value changed locally.
                existing.title = chapter.title
                existing.start = chapter.start
                existing.endTime = chapter.endTime
                existing.duration = chapter.duration
                existing.link = chapter.link
                existing.image = chapter.image
                existing.imageData = chapter.imageData ?? existing.imageData
                existing.progress = shouldPreserveChapterProgress ? existing.progress : 0
                retainedChapters.append(existing)
            } else {
                chapter.episode = self
                chaptersToInsert.append(chapter)
            }
        }

        chapters?.removeAll { chapter in
            chapter.type == type
                && retainedChapters.contains(where: { $0 === chapter }) == false
        }
        chapters?.append(contentsOf: chaptersToInsert)
        chapters?.sort { ($0.start ?? 0) < ($1.start ?? 0) }
    }

    private func fillMissingChapterDurations(for type: MarkerType) {
        let typedChapters = (chapters ?? [])
            .filter { $0.type == type }
            .sorted { ($0.start ?? 0) < ($1.start ?? 0) }

        for index in typedChapters.indices where typedChapters[index].duration == nil {
            if index + 1 < typedChapters.count, let nextStart = typedChapters[index + 1].start {
                typedChapters[index].duration = nextStart - (typedChapters[index].start ?? 0)
            } else {
                typedChapters[index].duration = (duration ?? 0) - (typedChapters[index].start ?? 0)
            }
        }
    }

    private func replaceExternalFiles(with files: [ExternalFile]) {
        var seen = Set<ExternalFile>()
        externalFiles = files.filter { seen.insert($0).inserted }
    }

    func refreshFeedExternalFiles(from episodeData: [String: Any]) {
        let updatedFiles = feedExternalFiles(from: episodeData)
        guard updatedFiles != externalFiles else { return }
        replaceExternalFiles(with: updatedFiles)
        refresh.toggle()
    }

    func refreshOptionalTags(from episodeData: [String: Any]) {
        let parsedOptionalTags = episodeData["optionalTags"] as? PodcastNamespaceOptionalTags
        let updatedOptionalTags = (parsedOptionalTags?.isEmpty == false) ? parsedOptionalTags : nil
        guard updatedOptionalTags != optionalTags else { return }
        optionalTags = updatedOptionalTags
        refreshSoundbitesFromOptionalTags()
        refresh.toggle()
    }

    private func refreshSoundbitesFromOptionalTags() {
        if chapters == nil {
            chapters = []
        }

        chapters?.removeAll { $0.type == .soundbite }

        let soundbiteMarkers = optionalTags?.soundbite?.compactMap { soundbiteMarker(from: $0) } ?? []
        guard soundbiteMarkers.isEmpty == false else { return }

        for marker in soundbiteMarkers {
            marker.episode = self
            chapters?.append(marker)
        }

        chapters?.sort { ($0.start ?? 0) < ($1.start ?? 0) }
    }

    private func soundbiteMarker(from node: NamespaceNode) -> Marker? {
        guard let start = soundbiteTimeValue(from: node, keys: ["startTime", "start"]) else {
            return nil
        }

        let title = soundbiteTitle(from: node)
        guard title.isEmpty == false else { return nil }

        let duration = soundbiteTimeValue(from: node, keys: ["duration"])
        let marker = Marker(start: start, title: title, type: .soundbite, duration: duration)
        return marker
    }

    private func soundbiteTitle(from node: NamespaceNode) -> String {
        if let title = node.attributes["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           title.isEmpty == false {
            return title
        }

        return node.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func soundbiteTimeValue(from node: NamespaceNode, keys: [String]) -> Double? {
        for key in keys {
            guard let rawValue = node.attributes[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  rawValue.isEmpty == false else {
                continue
            }

            if let seconds = Double(rawValue) {
                return seconds
            }

            if let seconds = rawValue.durationAsSeconds {
                return seconds
            }
        }

        return nil
    }
    

    
    convenience init?(from episodeData: [String: Any], podcast: Podcast) {
        guard let title = episodeData["itunes:title"] as? String ?? episodeData["title"] as? String,
              let firstEnclosure = EpisodeMedia.playableEnclosure(from: episodeData["enclosure"] as? [[String: Any]]),
              let urlString = firstEnclosure["url"] as? String,
              let url = URL(string: urlString)
              else {
            return nil
        }
        // Initialize with the convenience initializer
        self.init(title: title, url: url, podcast: podcast)

        // additional Optional Values
        updateEpisodeData(from: episodeData)

    }
}

/// Sort key for `sortedByStartTime()`, hoisted out because a generic extension
/// method cannot nest a type.
private struct MarkerStartKey {
    let start: Double
    let offset: Int
    let marker: Marker
}

private extension Array where Element == Marker {
    /// Reads each marker's `start` once, rather than once per comparison.
    ///
    /// `Marker` is a `@Model`, so `start` is a SwiftData accessor rather than a
    /// stored-property read: it boxes through `Any` and does a dynamic cast whose
    /// protocol-conformance lookup can miss the in-memory cache and fall through
    /// to dyld's on-disk table. Inside a comparator that is O(n log n) of them,
    /// and it showed up as the hot frame under a scene-update watchdog kill.
    ///
    /// The recorded offset also makes ties deterministic, so two sorts of the
    /// same chapters cannot disagree about their order.
    func sortedByStartTime() -> [Marker] {
        var keyed: [MarkerStartKey] = []
        keyed.reserveCapacity(count)
        for (offset, marker) in enumerated() {
            keyed.append(
                MarkerStartKey(start: marker.start ?? 0, offset: offset, marker: marker)
            )
        }
        keyed.sort { lhs, rhs in
            lhs.start == rhs.start ? lhs.offset < rhs.offset : lhs.start < rhs.start
        }
        return keyed.map(\.marker)
    }
}

enum EpisodeStatus: String, Codable{
    case inbox, history, archived, unknown
}

enum EpisodeSystemSuppressionReason: String, Codable, Sendable {
    case backCatalogImport
    case manualPlaylistRemoval
    case missingSideload
}

@Model final class EpisodeMetaData{
    var calculatedIsAvailableLocally: Bool {
        guard let url = episode?.localFile else {
            return false
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    var hasPlaybackHistory: Bool {
        completionDate != nil
            || firstListenDate != nil
            || lastPlayed != nil
            || wasSkipped
            || totalListenTime > 0
            || (playbackDurations?.elements.isEmpty == false)
            || (playbackStartTimes?.elements.isEmpty == false)
    }

    var isAvailableLocally: Bool = false
    
    var lastPlayed: Date?
    var maxPlayposition:Double? = 0.0 // in seconds
    var playPosition:Double? = 0.0  // in seconds
    
    var isArchived: Bool? = false
    var isHistory: Bool? = false
    var isInbox: Bool? = true
    /// Personal triage flags. These are independent of queue, bookmark,
    /// download, archive, and played state.
    var isSavedForLater: Bool = false
    var isFavorite: Bool = false
    
    var status: EpisodeStatus? = EpisodeStatus.inbox
    var systemSuppressionReasonRawValue: String?

    var systemSuppressionReason: EpisodeSystemSuppressionReason? {
        get {
            guard let systemSuppressionReasonRawValue else { return nil }
            return EpisodeSystemSuppressionReason(rawValue: systemSuppressionReasonRawValue)
        }
        set {
            systemSuppressionReasonRawValue = newValue?.rawValue
        }
    }

    /// Keeps the legacy mutually-exclusive status field aligned with the
    /// independent inbox, history, and archive flags.
    func reconcileLegacyStatus() {
        if isArchived == true {
            status = .archived
        } else if isHistory == true {
            status = .history
        } else if isInbox == true {
            status = .inbox
        } else {
            status = nil
        }
    }

    func setInboxMembership(_ isInInbox: Bool) {
        isInbox = isInInbox
        reconcileLegacyStatus()
    }

    func setArchived(_ archived: Bool, at date: Date = .now) {
        isArchived = archived
        archivedAt = archived ? date : nil
        reconcileLegacyStatus()
    }
   
    
    @Relationship(inverse: \Episode.metaData) var episode: Episode?
    
    /// Date the episode was finished
    var completionDate: Date?

    /// Date the episode was moved to archive
    var archivedAt: Date?

    /// Playback start times per session
    var playbackStartTimes: CodableArray<Date>?

    /// Playback durations per session
    var playbackDurations: CodableArray<TimeInterval>?

    /// Time saved per playback session by reducing silence gaps.
    var silenceGapTimeSavedDurations: CodableArray<TimeInterval>?

    /// Accumulated listening time
    var totalListenTime: TimeInterval = 0

    /// Accumulated time saved by reducing silence gaps.
    var totalSilenceGapTimeSaved: TimeInterval = 0

    /// Speeds used per session
    var playbackSpeeds: CodableArray<Double>?

    /// When playback first started
    var firstListenDate: Date?

    /// Whether the user skipped the episode
    var wasSkipped: Bool = false

    /// When this device last changed the synchronized part of the episode state.
    ///
    /// Stamped by the UserState dual-write. It lets the importer tell a genuinely
    /// newer remote record from a stale one, so a device that was offline — or
    /// that ran for a while without publishing — cannot have its local playback
    /// position, history, or archive state rolled back by an older CloudKit row.
    var stateUpdatedAt: Date?

    /// Best estimate of when the user state last changed, for devices whose rows
    /// predate `stateUpdatedAt`.
    var effectiveStateUpdatedAt: Date? {
        [stateUpdatedAt, lastPlayed, completionDate, archivedAt, firstListenDate]
            .compactMap { $0 }
            .max()
    }

    
    init() {
        self.playbackStartTimes = CodableArray([])
        self.playbackDurations = CodableArray([])
        self.silenceGapTimeSavedDurations = CodableArray([])
        self.playbackSpeeds = CodableArray([])
               
    }
}
