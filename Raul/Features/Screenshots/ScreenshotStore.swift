#if SCREENSHOT_MODE
import Foundation
import SwiftData

/// Builds the isolated, in-memory library for one screenshot scenario.
@MainActor
enum ScreenshotStore {
    struct Library {
        let runtime: ModelContainer
        let userState: ModelContainer
        let defaultPlaylistID: UUID
        let currentEpisodeURL: URL
    }

    static func build(fixture: ScreenshotFixture, directory: URL, now: Date = .now) throws -> Library {
        let runtime = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let context = runtime.mainContext

        let queue = Playlist()
        context.insert(queue)
        var currentEpisodeURL: URL?

        for item in fixture.podcasts {
            let podcast = Podcast(feed: URL(string: "https://fixtures.invalid/\(item.id)/feed.xml")!)
            podcast.title = item.title
            podcast.author = item.author
            podcast.desc = item.summary
            podcast.imageURL = try ScreenshotFixture.mediaURL(item.artworkFile, in: directory)
            context.insert(podcast)

            for entry in item.episodes {
                let url = URL(string: "https://fixtures.invalid/\(item.id)/\(entry.id).wav")!
                let episode = Episode(
                    guid: entry.id,
                    title: entry.title,
                    publishDate: now.addingTimeInterval(-entry.ageHours * 3600),
                    url: url,
                    duration: entry.durationSeconds,
                    author: item.author
                )
                context.insert(episode)
                episode.podcast = podcast
                episode.desc = entry.summary
                episode.mediaType = "audio/wav"
                episode.imageURL = try entry.artworkFile.map {
                    try ScreenshotFixture.mediaURL($0, in: directory)
                } ?? podcast.imageURL

                let metadata = episode.metaData
                metadata?.isInbox = entry.inbox == true
                metadata?.status = entry.inbox == true ? .inbox : nil
                if let position = entry.playPositionSeconds {
                    metadata?.playPosition = position
                    metadata?.maxPlayposition = position
                }
                if entry.downloaded == true || entry.current == true {
                    try writeSilence(seconds: entry.durationSeconds, for: url)
                    metadata?.isAvailableLocally = true
                }
                if entry.current == true {
                    metadata?.lastPlayed = now
                    currentEpisodeURL = url
                }
                for chapter in entry.chapters ?? [] {
                    let marker = Marker(start: chapter.startSeconds, title: chapter.title, type: .podlove)
                    context.insert(marker)
                    marker.shouldPlay = chapter.skipped != true
                    marker.episode = episode
                }
                for line in entry.transcript ?? [] {
                    let transcriptLine = TranscriptLineAndTime(
                        speaker: line.speaker, text: line.text, startTime: line.startSeconds, endTime: line.endSeconds,
                        source: .publisher, timedSpans: wordSpans(line))
                    context.insert(transcriptLine)
                    transcriptLine.episode = episode
                }
                if let order = entry.queuePosition {
                    let playlistEntry = PlaylistEntry(episode: episode, order: order)
                    playlistEntry.dateAdded = now.addingTimeInterval(-Double(order) * 60)
                    context.insert(playlistEntry)
                    playlistEntry.playlist = queue
                }
            }
        }
        try context.save()
        guard let currentEpisodeURL else { throw ScreenshotError.invalidFixture("no current episode") }
        return Library(runtime: runtime, userState: userState, defaultPlaylistID: queue.id, currentEpisodeURL: currentEpisodeURL)
    }

    /// Word timings spread over the cue by length, so the current word can be highlighted.
    private static func wordSpans(_ line: ScreenshotFixture.TranscriptLine) -> [TranscriptTimedSpan] {
        let text = line.text as NSString
        guard text.length > 0 else { return [] }
        let perUnit = (line.endSeconds - line.startSeconds) / Double(text.length)
        var spans: [TranscriptTimedSpan] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byWords) { _, range, _, _ in
            spans.append(TranscriptTimedSpan(
                location: range.location, length: range.length,
                startTime: line.startSeconds + Double(range.location) * perUnit,
                endTime: line.startSeconds + Double(range.location + range.length) * perUnit))
        }
        return spans
    }

    /// A silent 8 kHz mono WAV at the app's normal download location, so the episode
    /// is "downloaded" and the player never asks the network for it.
    private static func writeSilence(seconds: Double, for remoteURL: URL) throws {
        let caches = URL.cachesDirectory
        let file = EpisodeDownloadDestination.fileURL(for: remoteURL, in: caches)
        let byteCount = UInt32(max(1, seconds.rounded()) * 8000)
        func little(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func little(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var data = Data("RIFF".utf8) + little(36 + byteCount) + Data("WAVEfmt ".utf8)
        data += little(UInt32(16)) + little(UInt16(1)) + little(UInt16(1))
        data += little(UInt32(8000)) + little(UInt32(8000)) + little(UInt16(1)) + little(UInt16(8))
        data += Data("data".utf8) + little(byteCount) + Data(repeating: 128, count: Int(byteCount))
        try data.write(to: file, options: .atomic)
    }
}
#endif
