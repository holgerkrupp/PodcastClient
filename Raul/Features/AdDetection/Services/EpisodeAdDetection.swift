import Foundation
import SwiftData

/// One advertising break on the clock of a downloaded episode file.
struct DetectedAdBreak: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    /// False when the second look at the passage disagreed. Such a break is shown,
    /// but skip rules leave it alone.
    let isConfident: Bool
}

enum AdBreakTiming {
    /// Room kept around the spoken words, taken from the pause next to them.
    static let edgePadding: TimeInterval = 0.3

    static func breaks(
        for candidates: [AdBreakCandidate],
        sentences: [AdSentence]
    ) -> [DetectedAdBreak] {
        candidates.compactMap { candidate in
            guard candidate.sentences.lowerBound >= 0,
                  candidate.sentences.upperBound < sentences.count else { return nil }
            let first = sentences[candidate.sentences.lowerBound]
            let last = sentences[candidate.sentences.upperBound]

            // Never reach past the middle of a pause into the neighbouring sentence.
            var start = max(0, first.start - edgePadding)
            if candidate.sentences.lowerBound > 0 {
                let previous = sentences[candidate.sentences.lowerBound - 1]
                start = max(start, min(first.start, (previous.end + first.start) / 2))
            }
            var end = last.end + edgePadding
            if candidate.sentences.upperBound + 1 < sentences.count {
                let next = sentences[candidate.sentences.upperBound + 1]
                end = min(end, max(last.end, (last.end + next.start) / 2))
            }
            guard end > start else { return nil }
            return DetectedAdBreak(start: start, end: end, isConfident: candidate.isConfident)
        }
    }
}

/// Finds the advertising in a downloaded episode, once per file, and stores it
/// as advertisement chapters.
///
/// The work is: word timings (from the episode's own generated transcript, or a
/// private recognition run when there is none), then `AdBreakFinder`. The result
/// is cached per media file, so replaying an episode costs nothing.
actor EpisodeAdDetection {
    static let shared = EpisodeAdDetection()

    private var running = Set<URL>()

    /// Returns true when the episode's advertisement chapters changed. Safe to
    /// call whenever something relevant may have happened; it does nothing for
    /// podcasts that didn't opt in or files that aren't downloaded.
    @discardableResult
    func run(episodeURL: URL, modelContainer: ModelContainer) async -> Bool {
#if canImport(FoundationModels)
        guard FoundationModelAdClassifier.isAvailable,
              running.insert(episodeURL).inserted else { return false }
        defer { running.remove(episodeURL) }

        let episodeActor = EpisodeActor(modelContainer: modelContainer)
        guard let input = await episodeActor.advertisementDetectionInput(for: episodeURL) else {
            return false
        }
        let variantID = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: input.fileURL)

        do {
            let breaks: [DetectedAdBreak]
            if let cached = DetectedAdBreakCache.load(variantID: variantID) {
                breaks = cached
            } else {
                guard let words = try await words(for: input, episodeActor: episodeActor, episodeURL: episodeURL) else {
                    return false
                }
                let sentences = AdSentenceBuilder.sentences(from: words)
                guard sentences.isEmpty == false else { return false }
                let started = Date()
                let candidates = try await AdBreakFinder.find(
                    in: sentences,
                    classifier: FoundationModelAdClassifier()
                )
                breaks = AdBreakTiming.breaks(for: candidates, sentences: sentences)
                AppDiagnostics.log("ad_detection_finished breaks=\(breaks.count) sentences=\(sentences.count) seconds=\(Int(Date().timeIntervalSince(started)))")
                // The file may have been replaced while it was being analyzed.
                guard AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: input.fileURL) == variantID else {
                    return false
                }
                DetectedAdBreakCache.save(breaks, variantID: variantID)
            }
            try Task.checkCancellation()
            let didChange = await episodeActor.materializeDetectedAdvertisementChapters(
                for: episodeURL,
                breaks: breaks,
                audioVariantID: variantID
            )
            if didChange {
                await Player.shared.refreshChaptersAfterTranscriptGapUpdate(for: episodeURL)
            }
            return didChange
        } catch is CancellationError {
            return false
        } catch {
            let nsError = error as NSError
            AppDiagnostics.log("ad_detection_failed error_domain=\(nsError.domain) error_code=\(nsError.code)")
            return false
        }
#else
        return false
#endif
    }

    private func words(
        for input: EpisodeActor.AdvertisementDetectionInput,
        episodeActor: EpisodeActor,
        episodeURL: URL
    ) async throws -> [AdTimedWord]? {
        let fileURL = input.fileURL
        let fingerprint = try await Task.detached(priority: .utility) {
            try TranscriptMediaFingerprint.make(for: fileURL)
        }.value
        let saved = await episodeActor.generatedTranscriptWords(
            for: episodeURL,
            mediaFingerprint: fingerprint
        )
        if saved.isEmpty == false { return saved }

        // A publisher transcript is timed against the publisher's audio, which
        // doesn't contain the inserted ads. Listen to this file instead.
        guard let results = try await TranscriptionManager.shared.transcribeClip(
            audioURL: fileURL,
            language: input.language,
            diagnosticPurpose: "ad_detection",
            usesCheckpoint: true
        ) else { return nil }
        return results.flatMap { result in
            Self.words(
                text: result.text,
                start: result.range.start.seconds,
                end: result.range.end.seconds,
                spans: result.timedSpans
            )
        }
    }

    static func words(
        text: String,
        start: TimeInterval,
        end: TimeInterval?,
        spans: [TranscriptTimedSpan]?
    ) -> [AdTimedWord] {
        let string = text as NSString
        let words = (spans ?? []).compactMap { span -> AdTimedWord? in
            guard span.location >= 0, span.length > 0,
                  span.location + span.length <= string.length else { return nil }
            let word = string.substring(with: NSRange(location: span.location, length: span.length))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard word.isEmpty == false, span.endTime > span.startTime else { return nil }
            return AdTimedWord(text: word, start: span.startTime, end: span.endTime)
        }
        if words.isEmpty == false { return words }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false, let end, end > start else { return [] }
        return [AdTimedWord(text: trimmed, start: start, end: end)]
    }
}

enum DetectedAdBreakCache {
    /// Bump to re-analyze every episode after a change to the detection itself.
    static let version = 1

    static var directory: URL {
        URL.cachesDirectory.appending(path: "AdDetection/Breaks", directoryHint: .isDirectory)
    }

    static func fileURL(variantID: String) -> URL {
        directory.appending(path: "\(StableIdentityKey.make(variantID, String(version))).json")
    }

    static func load(variantID: String) -> [DetectedAdBreak]? {
        guard let data = try? Data(contentsOf: fileURL(variantID: variantID)) else { return nil }
        return try? JSONDecoder().decode([DetectedAdBreak].self, from: data)
    }

    static func save(_ breaks: [DetectedAdBreak], variantID: String) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(breaks).write(to: fileURL(variantID: variantID), options: .atomic)
        } catch {
            AppDiagnostics.log("ad_detection_cache_write_failed")
        }
    }
}
