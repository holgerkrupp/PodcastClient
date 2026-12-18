import Foundation
import Observation
import AVFoundation
import CryptoKit
import SwiftData
import Speech
import OSLog

struct TranscriptSynchronizationAnchor: Codable, Hashable, Sendable {
    let transcriptTime: TimeInterval
    let audioTime: TimeInterval
    let confidence: Double
}

struct TranscriptAudioGap: Codable, Hashable, Sendable {
    let audioStart: TimeInterval
    let audioEnd: TimeInterval
    let transcriptTime: TimeInterval
    /// When set, speech between these transcript times has not been matched.
    /// Do not interpolate or seek inside that interval.
    var transcriptEnd: TimeInterval? = nil
}

/// A monotonic, piecewise mapping between publisher-caption time and played-audio time.
/// Transcript rows remain untouched; a gap maps to no active caption instead of advancing early.
struct TranscriptSynchronizationTimeline: Codable, Hashable, Sendable {
    let anchors: [TranscriptSynchronizationAnchor]
    let gaps: [TranscriptAudioGap]

    init?(anchors: [TranscriptSynchronizationAnchor], gaps: [TranscriptAudioGap] = []) {
        let ordered = anchors.sorted { $0.transcriptTime < $1.transcriptTime }
        guard ordered.count >= 2,
              ordered.allSatisfy({
                  $0.transcriptTime.isFinite && $0.audioTime.isFinite
                      && $0.transcriptTime >= 0 && $0.audioTime >= 0
                      && $0.confidence.isFinite && (0...1).contains($0.confidence)
              }) else { return nil }
        let orderedGaps = gaps.sorted { $0.audioStart < $1.audioStart }
        guard orderedGaps.allSatisfy({
            $0.audioStart.isFinite && $0.audioEnd.isFinite && $0.transcriptTime.isFinite
                && $0.audioStart >= 0 && $0.audioEnd > $0.audioStart && $0.transcriptTime >= 0
        }), zip(orderedGaps, orderedGaps.dropFirst()).allSatisfy({ $0.audioEnd <= $1.audioStart }) else {
            return nil
        }
        guard orderedGaps.allSatisfy({ gap in
            gap.transcriptEnd.map { $0.isFinite && $0 > gap.transcriptTime } ?? true
        }) else { return nil }
        let points = ordered.map { ($0.audioTime, $0.transcriptTime) }
            + orderedGaps.flatMap { [($0.audioStart, $0.transcriptTime), ($0.audioEnd, $0.transcriptEnd ?? $0.transcriptTime)] }
        let audioOrdered = points.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        guard zip(audioOrdered, audioOrdered.dropFirst()).allSatisfy({ left, right in
            left.1 <= right.1 && (left.0 != right.0 || left.1 == right.1)
        }) else { return nil }
        for pair in zip(ordered, ordered.dropFirst()) {
            let transcriptDelta = pair.1.transcriptTime - pair.0.transcriptTime
            let audioDelta = pair.1.audioTime - pair.0.audioTime
            guard transcriptDelta > 0, audioDelta > 0 else { return nil }
            let inserted = orderedGaps.filter {
                $0.audioStart >= pair.0.audioTime && $0.audioEnd <= pair.1.audioTime
            }.reduce(0.0) { $0 + $1.audioEnd - $1.audioStart }
            let uncertainTranscript = orderedGaps.filter {
                $0.audioStart >= pair.0.audioTime && $0.audioEnd <= pair.1.audioTime
            }.reduce(0.0) { $0 + (($1.transcriptEnd ?? $1.transcriptTime) - $1.transcriptTime) }
            let effectiveTranscript = transcriptDelta - uncertainTranscript
            if abs(effectiveTranscript) < 0.001 {
                guard abs(audioDelta - inserted) < 0.001 else { return nil }
                continue
            }
            guard effectiveTranscript > 0 else { return nil }
            let slope = (audioDelta - inserted) / effectiveTranscript
            guard (0.25...4).contains(slope) else { return nil }
        }
        self.anchors = ordered
        self.gaps = orderedGaps
    }

    func transcriptTime(forAudioTime time: TimeInterval) -> TimeInterval? {
        guard time.isFinite, time >= 0,
              let first = anchors.first, let last = anchors.last,
              time >= first.audioTime, time <= last.audioTime,
              gaps.contains(where: { time >= $0.audioStart && time < $0.audioEnd }) == false else {
            return nil
        }
        let points = anchors.map { ($0.audioTime, $0.transcriptTime) }
            + gaps.flatMap { [($0.audioStart, $0.transcriptTime), ($0.audioEnd, $0.transcriptEnd ?? $0.transcriptTime)] }
        return interpolate(time, points: points)
    }

    func audioTime(forTranscriptTime time: TimeInterval) -> TimeInterval? {
        guard time.isFinite, time >= 0, let first = anchors.first, let last = anchors.last,
              time >= first.transcriptTime, time <= last.transcriptTime else { return nil }
        if gaps.contains(where: { gap in
            guard let end = gap.transcriptEnd else { return false }
            return time > gap.transcriptTime && time < end
        }) { return nil }
        // A seek exactly at an insertion belongs to the speech after the gap.
        if let gap = gaps.last(where: { $0.transcriptEnd == nil && $0.transcriptTime == time }) {
            return gap.audioEnd
        }
        let points = anchors.map { ($0.transcriptTime, $0.audioTime) }
            + gaps.flatMap { [($0.transcriptTime, $0.audioStart), ($0.transcriptEnd ?? $0.transcriptTime, $0.audioEnd)] }
        return interpolate(time, points: points)
    }

    private func interpolate(
        _ value: TimeInterval,
        points: [(TimeInterval, TimeInterval)]
    ) -> TimeInterval {
        let ordered = points.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        guard let first = ordered.first, let last = ordered.last else { return value }
        if value <= first.0 {
            return value + first.1 - first.0
        }
        if value >= last.0 {
            return value + last.1 - last.0
        }
        for (left, right) in zip(ordered, ordered.dropFirst()) {
            guard value >= left.0, value <= right.0, right.0 > left.0 else { continue }
            let fraction = (value - left.0) / (right.0 - left.0)
            return left.1 + fraction * (right.1 - left.1)
        }
        return value
    }
}

struct TranscriptAlignmentCandidate: Codable, Hashable, Sendable {
    let id: String
    let transcriptTime: TimeInterval
    let text: String
    let source: CachedTranscriptSource?
    let endTime: TimeInterval?
    let timedSpans: [TranscriptTimedSpan]?

    init(
        id: String = "",
        transcriptTime: TimeInterval,
        text: String,
        source: CachedTranscriptSource?,
        endTime: TimeInterval? = nil,
        timedSpans: [TranscriptTimedSpan]? = nil
    ) {
        self.id = id
        self.transcriptTime = transcriptTime
        self.text = text
        self.source = source
        self.endTime = endTime
        self.timedSpans = timedSpans
    }
}

enum TranscriptGapInference {
    /// Sparse phrase samples can confirm an offset change but cannot identify
    /// the exact insertion boundaries. Hide the unmatched interval until more
    /// evidence is available instead of stretching speech across it.
    static func infer(from anchors: [TranscriptSynchronizationAnchor]) -> [TranscriptAudioGap]? {
        let ordered = anchors.sorted { $0.transcriptTime < $1.transcriptTime }
        guard ordered.count >= 2 else { return nil }
        func offset(_ anchor: TranscriptSynchronizationAnchor) -> Double { anchor.audioTime - anchor.transcriptTime }
        var gaps: [TranscriptAudioGap] = []
        for index in 0..<(ordered.count - 1) {
            let left = ordered[index], right = ordered[index + 1]
            let jump = offset(right) - offset(left)
            guard jump >= 3 else { continue }
            guard index > 0, index + 2 < ordered.count,
                  [ordered[index - 1], left, right, ordered[index + 2]].allSatisfy({ $0.confidence >= 0.82 }),
                  abs(offset(ordered[index - 1]) - offset(left)) <= 1.5,
                  abs(offset(ordered[index + 2]) - offset(right)) <= 1.5 else { return nil }
            gaps.append(TranscriptAudioGap(audioStart: left.audioTime, audioEnd: right.audioTime,
                                           transcriptTime: left.transcriptTime, transcriptEnd: right.transcriptTime))
        }
        return gaps
    }
}

enum TranscriptSynchronizationRevision {
    static func make(candidates: [TranscriptAlignmentCandidate]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(candidates) else { return nil }
        var versioned = Data("alignment-v2:".utf8)
        versioned.append(data)
        return SHA256.hash(data: versioned).map { String(format: "%02x", $0) }.joined()
    }
}

struct TranscriptSynchronizationInput: Sendable {
    let episodeID: String
    let episodeURL: URL
    let localMediaURL: URL
    let language: String?
    let transcriptRevision: String
    let candidates: [TranscriptAlignmentCandidate]
}

/// The canonical transcript snapshot is immutable and value based, so it can
/// safely be reused between playback ticks without retaining SwiftData models.
/// The media variant and revision are part of the key; callers invalidate the
/// small cache when the owning container or transcript changes.
struct TranscriptSynchronizationInputCacheKey: Hashable, Sendable {
    let episodeID: String
    let episodeURL: URL
    let mediaVariantID: String
    let transcriptRevision: String
}

/// Why the library could not provide a publisher transcript input. Stable
/// reasons describe the current library/media state and are cached until a
/// relevant change (transcript import/edit, download, media replacement,
/// library replacement) or expiry; transient failures retry after a short
/// backoff (#547).
enum TranscriptSynchronizationInputUnavailableReason: String, Sendable, CaseIterable {
    case episodeMissing
    case missingLocalMedia
    case insufficientPublisherLines
    case nonPublisherLines
    case invalidDocument
    case fetchFailed

    var isTransient: Bool { self == .fetchFailed }
}

enum TranscriptSynchronizationInputResult: Sendable {
    case available(TranscriptSynchronizationInput)
    case unavailable(TranscriptSynchronizationInputUnavailableReason)

    var input: TranscriptSynchronizationInput? {
        if case .available(let input) = self { return input }
        return nil
    }
}

/// The outcome of a cache lookup. `miss` carries the cache generation that a
/// subsequent `recordInputResult` must present, so a fetch that raced an
/// invalidation can never repopulate the cache with a stale result.
enum TranscriptSynchronizationInputLookup: Sendable {
    case hit(TranscriptSynchronizationInput)
    case knownUnavailable(TranscriptSynchronizationInputUnavailableReason)
    case miss(generation: UInt64)
}

/// Aggregate, identifier-free counters for input preparation diagnostics.
struct TranscriptSynchronizationInputCounters: Equatable, Sendable {
    var noOpInvalidations = 0
    var relevantInvalidations = 0
    var positiveHits = 0
    var negativeHits = 0
    var databaseFetches = 0
    var staleResultsDiscarded = 0
}

/// Classifies `NSPersistentStoreRemoteChange` notifications for transcript
/// input invalidation. Transcript lines live only in the local library, so a
/// change reported for a store that is known not to be the library (the
/// CloudKit-backed UserState store, or the historical migration inputs) can
/// never change an input. Anything else, including a missing store URL, is
/// treated as a possible library change.
enum TranscriptSynchronizationRemoteChange: Equatable, Sendable {
    case unrelatedStore
    case possibleLibraryChange

    private static let nonLibraryStoreNames: Set<String> = [
        "UserState.sqlite", "PodcastCache.sqlite", "LibraryRuntime.sqlite"
    ]

    static func classify(storeURL: URL?) -> Self {
        guard let name = storeURL?.lastPathComponent, nonLibraryStoreNames.contains(name) else {
            return .possibleLibraryChange
        }
        return .unrelatedStore
    }

    static func classify(userInfo: [AnyHashable: Any]?) -> Self {
        // NSPersistentStoreURLKey ("storeURL") is set by Core Data on remote
        // change notifications; avoid importing Core Data just for the key.
        classify(storeURL: userInfo?["storeURL"] as? URL)
    }
}

/// The single bounded decision about what the current audio playhead can
/// prove.  Callers may use a permitted cue for text visibility, but only
/// exact word evidence (or native word spans on a verified cue) may produce a
/// word highlight.  In particular, an absent timeline is not an uncertain
/// interval and a confirmed insertion is not a cue from either side of it.
enum TranscriptPlayheadResolution: Equatable, Sendable {
    case exactAudioClockWord
    case verifiedMappedCue(transcriptTime: TimeInterval)
    case permittedBaselineCue(transcriptTime: TimeInterval)
    case confirmedInsertionGap
    case uncertainMappedInterval
    case noUsablePlayhead

    var transcriptTime: TimeInterval? {
        switch self {
        case .verifiedMappedCue(let time), .permittedBaselineCue(let time): return time
        case .exactAudioClockWord, .confirmedInsertionGap, .uncertainMappedInterval,
             .noUsablePlayhead: return nil
        }
    }

    var permitsCaption: Bool {
        switch self {
        case .exactAudioClockWord, .verifiedMappedCue, .permittedBaselineCue: return true
        case .confirmedInsertionGap, .uncertainMappedInterval, .noUsablePlayhead: return false
        }
    }
}

/// One index per publisher revision. Matching uses the original line text so UTF-16
/// ranges can be consumed by both the player and clip export without rebasing here.
struct TranscriptSynchronizationWordIndex {
    // Keep word boundaries identical to PublisherTranscriptWordMatcher, including contractions.
    private static let words = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:['’][\p{L}\p{M}\p{N}]+)*"#
    )
    private let segments: [TranscriptSegment]
    private let lines: [UUID: (segment: Int, firstToken: Int)]
    private let matcherIndex: PublisherTranscriptWordMatcher.Index?

    init?(candidates: [TranscriptAlignmentCandidate], publisherLanguage: String = "en") {
        var segments: [TranscriptSegment] = []
        var lines: [UUID: (segment: Int, firstToken: Int)] = [:]
        var token = 0
        for cue in candidates {
            guard !Task.isCancelled, cue.source == .publisher, let id = UUID(uuidString: cue.id),
                  lines[id] == nil, cue.transcriptTime.isFinite, cue.transcriptTime >= 0,
                  cue.transcriptTime >= (segments.last?.startTime ?? 0) else { return nil }
            lines[id] = (segments.count, token)
            segments.append(TranscriptSegment(id: id, speaker: nil, text: cue.text,
                startTime: cue.transcriptTime, endTime: cue.endTime, lineIDs: [id], timedSpans: cue.timedSpans ?? []))
            token += Self.words.numberOfMatches(in: cue.text, range: NSRange(location: 0, length: cue.text.utf16.count))
        }
        self.segments = segments
        self.lines = lines
        let language = Locale(identifier: publisherLanguage).language.languageCode?.identifier ?? publisherLanguage
        self.matcherIndex = PublisherTranscriptWordMatcher.Index(segments: segments, language: language)
    }

    func mappings(results: [AITranscripts.TimedResult], sample: Range<TimeInterval>,
                  expected: TimeInterval, publisherLanguage: String, speechLanguage: String)
        -> [PublisherTranscriptTimingOverlay.Mapping] {
        var words: [PublisherTranscriptWordMatcher.SpeechWord] = []
        for result in results {
            for span in result.timedSpans where span.cueLevel != true {
                guard words.count < 48, span.location >= 0, span.length > 0,
                      span.location <= result.text.utf16.count,
                      span.length <= result.text.utf16.count - span.location,
                      let range = Range(NSRange(location: span.location, length: span.length), in: result.text),
                      span.startTime.isFinite, span.endTime.isFinite,
                      span.startTime >= 0, span.endTime > span.startTime,
                      sample.lowerBound + span.endTime <= sample.upperBound else { return [] }
                words.append(.init(text: String(result.text[range]), audioStart: sample.lowerBound + span.startTime,
                                   audioEnd: sample.lowerBound + span.endTime))
            }
        }
        let matches: [PublisherWordTimingMatch]
        if let matcherIndex,
           let publisherCode = Locale(identifier: publisherLanguage).language.languageCode?.identifier,
           publisherCode == matcherIndex.language,
           publisherCode == Locale(identifier: speechLanguage).language.languageCode?.identifier {
            matches = PublisherTranscriptWordMatcher.match(words: words, index: matcherIndex,
                                                           expectedTranscriptTime: expected)
        } else {
            matches = PublisherTranscriptWordMatcher.match(words: words, segments: segments,
                expectedTranscriptTime: expected, publisherLanguage: publisherLanguage, speechLanguage: speechLanguage)
        }
        return matches.compactMap { match -> PublisherTranscriptTimingOverlay.Mapping? in
                guard match.confidence >= 0.82, let line = lines[match.segmentID] else { return nil }
                let prefix = NSRange(location: 0, length: match.textRange.lowerBound)
                let index = line.firstToken + Self.words.numberOfMatches(in: segments[line.segment].text, range: prefix)
                return .init(tokenIndex: index, lineID: match.segmentID, location: match.textRange.lowerBound,
                             length: match.textRange.count, audioStart: match.audioStart, audioEnd: match.audioEnd,
                             confidence: match.confidence)
            }
    }

    /// Cache lookup returns audio-ordered mappings. A pair of words on either
    /// side of an insertion is not evidence for the intervening audio.
    static func covers(_ range: Range<TimeInterval>, mappings: [PublisherTranscriptTimingOverlay.Mapping]) -> Bool {
        var covered = range.lowerBound
        for word in mappings {
            guard word.audioStart <= covered else { break }
            covered = max(covered, word.audioEnd)
            if covered >= range.upperBound { return true }
        }
        return false
    }

    /// Turns a verified local word match back into a conservative synchronization
    /// anchor. Native publisher spans provide a precise transcript clock; a cue
    /// without native spans contributes only its existing cue start. No word
    /// timestamp is synthesized from text position.
    func anchor(
        from mappings: [PublisherTranscriptTimingOverlay.Mapping], near audioTime: TimeInterval
    ) -> TranscriptSynchronizationAnchor? {
        guard audioTime.isFinite,
              let mapping = mappings.min(by: {
                  abs(($0.audioStart + $0.audioEnd) / 2 - audioTime)
                      < abs(($1.audioStart + $1.audioEnd) / 2 - audioTime)
              }),
              let line = lines[mapping.lineID], line.segment < segments.count else { return nil }
        let segment = segments[line.segment]
        let nativeTime = segment.timedSpans.first {
            $0.cueLevel != true && $0.location >= mapping.location
                && $0.location + $0.length <= mapping.location + mapping.length
                && $0.startTime.isFinite && $0.endTime > $0.startTime
        }?.startTime
        let transcriptTime = nativeTime ?? segment.startTime
        guard transcriptTime.isFinite, transcriptTime >= 0 else { return nil }
        return TranscriptSynchronizationAnchor(
            transcriptTime: transcriptTime,
            audioTime: mapping.audioStart,
            confidence: mapping.confidence
        )
    }
}

enum TranscriptAlignmentMatchOutcome: Equatable, Sendable {
    case matched(TranscriptSynchronizationAnchor)
    case insufficientEvidence
    case ambiguous
    case searchBudgetExhausted
}

/// A window is retried according to the result, not merely according to the
/// fact that Speech was invoked. Cancellation is intentionally not represented
/// here: cancelled work never completes an attempt.
enum TranscriptSynchronizationAttemptOutcome: String, Equatable, Sendable {
    case mapped
    case cacheHit
    case cacheStored
    case insufficientEvidence
    case confirmedUnmatched
    case ambiguous
    case searchBudgetExhausted
    case transientFailure
}

struct TranscriptAlignmentMatcher {
    struct Index: Sendable {
        fileprivate struct Entry: Sendable {
            let candidate: TranscriptAlignmentCandidate
            let tokens: [String]
        }
        fileprivate let entries: [Entry]
        fileprivate let episodeEntries: [String: [Int]]

        init(candidates: [TranscriptAlignmentCandidate]) {
            let publisher = candidates
                .filter { $0.source == .publisher && $0.transcriptTime.isFinite && $0.transcriptTime >= 0 }
                .sorted { $0.transcriptTime < $1.transcriptTime }
            let individual = publisher.map { Entry(candidate: $0, tokens: normalizedTokens($0.text) ?? []) }
            var passages: [Entry] = []
            passages.reserveCapacity(min(12_000, publisher.count * 2))
            let maximumPassageCues = 6
            let maximumPassageTokens = 64
            let maximumPassageEntries = 12_000
            for start in publisher.indices {
                guard passages.count < maximumPassageEntries else { break }
                var textParts: [String] = []
                var tokens: [String] = []
                for end in start..<min(publisher.count, start + maximumPassageCues) {
                    let next = publisher[end]
                    let nextTokens = normalizedTokens(next.text) ?? []
                    guard tokens.count + nextTokens.count <= maximumPassageTokens else { break }
                    textParts.append(next.text)
                    tokens.append(contentsOf: nextTokens)
                    guard end > start, informativeTokenCount(tokens) >= 3 else { continue }
                    passages.append(Entry(
                        candidate: TranscriptAlignmentCandidate(
                            id: "passage-\(start)-\(end)",
                            transcriptTime: publisher[start].transcriptTime,
                            text: textParts.joined(separator: " "),
                            source: .publisher,
                            endTime: publisher[end].endTime
                        ),
                        tokens: tokens
                    ))
                }
            }
            let indexed = (individual + passages).sorted {
                $0.candidate.transcriptTime < $1.candidate.transcriptTime
            }
            entries = indexed
            var postings: [String: [Int]] = [:]
            for (index, entry) in indexed.enumerated() {
                for token in Set(entry.tokens) where token.count > 2 && !commonWords.contains(token) {
                    postings[token, default: []].append(index)
                }
            }
            episodeEntries = postings
        }
    }

    /// Prefer nearby rows, then widen the bounded search for large insertions.
    /// Ambiguous matches are never rescued by widening the search.
    static func match(
        recognizedText: String,
        actualAudioTime: TimeInterval,
        candidates: [TranscriptAlignmentCandidate],
        expectedTranscriptTime: TimeInterval
    ) -> TranscriptSynchronizationAnchor? {
        if case .matched(let result) = matchOutcome(recognizedText: recognizedText,
            actualAudioTime: actualAudioTime, index: Index(candidates: candidates),
            expectedTranscriptTime: expectedTranscriptTime) { return result }
        return nil
    }

    static func matchOutcome(
        recognizedText: String,
        actualAudioTime: TimeInterval,
        candidates: [TranscriptAlignmentCandidate],
        expectedTranscriptTime: TimeInterval
    ) -> TranscriptAlignmentMatchOutcome {
        matchOutcome(recognizedText: recognizedText, actualAudioTime: actualAudioTime,
                     index: Index(candidates: candidates), expectedTranscriptTime: expectedTranscriptTime)
    }

    static func matchOutcome(
        recognizedText: String,
        actualAudioTime: TimeInterval,
        index: Index,
        expectedTranscriptTime: TimeInterval
    ) -> TranscriptAlignmentMatchOutcome {
        guard actualAudioTime.isFinite, actualAudioTime >= 0,
              expectedTranscriptTime.isFinite,
              let observed = normalizedTokens(recognizedText),
              informativeTokenCount(observed) >= 3 else { return .insufficientEvidence }

        func ranked(within radius: TimeInterval) -> (values: [(TranscriptAlignmentCandidate, Double)], budget: Bool) {
            var low = 0
            var high = index.entries.count
            let lower = expectedTranscriptTime - radius
            let upper = expectedTranscriptTime + radius
            while low < high {
                let mid = (low + high) / 2
                if index.entries[mid].candidate.transcriptTime < lower { low = mid + 1 } else { high = mid }
            }
            var values: [(TranscriptAlignmentCandidate, Double)] = []
            var exhausted = false
            var cursor = low
            while cursor < index.entries.count {
                let entry = index.entries[cursor]
                guard entry.candidate.transcriptTime <= upper else { break }
                guard values.count < 256 else { exhausted = true; break }
                if informativeTokenCount(entry.tokens) >= 3 {
                    values.append((entry.candidate, tokenSimilarity(observed, entry.tokens)))
                }
                cursor += 1
            }
            return (values.sorted { $0.1 > $1.1 }, exhausted)
        }

        var eligible = ranked(within: 90)
        if eligible.values.first?.1 ?? 0 < 0.78 {
            eligible = ranked(within: 600)
            if eligible.values.first?.1 ?? 0 < 0.78 {
                var candidateIndexes = Set<Int>()
                for token in Set(observed) where token.count > 2 && !commonWords.contains(token) {
                    candidateIndexes.formUnion(index.episodeEntries[token] ?? [])
                    if candidateIndexes.count > 512 { break }
                }
                let budgetExhausted = candidateIndexes.count > 512
                let values = candidateIndexes.prefix(512).compactMap { candidateIndex -> (TranscriptAlignmentCandidate, Double)? in
                    guard candidateIndex < index.entries.count else { return nil }
                    let entry = index.entries[candidateIndex]
                    return (entry.candidate, tokenSimilarity(observed, entry.tokens))
                }.sorted { $0.1 > $1.1 }
                if !values.isEmpty { eligible = (values, budgetExhausted) }
            }
        }
        guard let best = eligible.values.first, best.1 >= 0.78 else {
            return eligible.budget ? .searchBudgetExhausted : .insufficientEvidence
        }
        if eligible.values.count > 1, best.1 - eligible.values[1].1 < 0.08 { return .ambiguous }
        return .matched(TranscriptSynchronizationAnchor(
            transcriptTime: best.0.transcriptTime,
            audioTime: actualAudioTime,
            confidence: best.1
        ))
    }

    private static func normalizedTokens(_ text: String) -> [String]? {
        let tokens = text.lowercased().components(
            separatedBy: CharacterSet.alphanumerics.inverted
        ).filter { $0.isEmpty == false }
        return tokens.isEmpty ? nil : tokens
    }

    private static func informativeTokenCount(_ tokens: [String]) -> Int {
        Set(tokens.filter { $0.count > 2 && !commonWords.contains($0) }).count
    }

    private static func tokenSimilarity(_ left: [String], _ right: [String]) -> Double {
        let leftSet = Set(left)
        let rightSet = Set(right)
        let intersection = leftSet.intersection(rightSet).count
        guard intersection > 0 else { return 0 }
        let overlap = Double(intersection) / Double(max(leftSet.count, rightSet.count))
        let ordered = Double(longestCommonSubsequence(left, right)) / Double(max(left.count, right.count))
        return overlap * 0.55 + ordered * 0.45
    }

    private static func longestCommonSubsequence(_ left: [String], _ right: [String]) -> Int {
        var previous = Array(repeating: 0, count: right.count + 1)
        for lhs in left {
            var current = Array(repeating: 0, count: right.count + 1)
            for (index, rhs) in right.enumerated() {
                current[index + 1] = lhs == rhs
                    ? previous[index] + 1
                    : max(previous[index + 1], current[index])
            }
            previous = current
        }
        return previous[right.count]
    }

    private static let commonWords: Set<String> = [
        "the", "and", "that", "this", "with", "you", "for", "are", "was", "have", "from",
        "but", "not", "what", "when", "where", "your", "our", "they", "them", "then"
    ]
}

/// Main-actor snapshot used synchronously by transcript views and seek controls.
/// Disabling it drops active mappings in the same turn; cached data can be reloaded later.
/// Shared rules for optional, automatic Speech work: live transcription
/// started by the inline overlay (#494) and publisher timing enrichment (#490).
enum OptionalSpeechWorkPolicy {
    /// How long the playhead must stay put after a seek or skip before new
    /// analysis starts. Bursts of skips coalesce into the final position.
    static let seekSettleDelay: Duration = .milliseconds(500)

    enum Blocker: String, Equatable, Sendable { case lowPower, thermal }

    static func blocker(
        lowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) -> Blocker? {
        if lowPower { return .lowPower }
        if thermal == .serious || thermal == .critical { return .thermal }
        return nil
    }

    /// Audio analyzed behind the playhead for on-screen enrichment; context
    /// for recovery, deliberately not scaled with speed.
    static let enrichmentBehind: TimeInterval = 5
    static let enrichmentWindow: TimeInterval = 7

    /// Audio analyzed ahead of the playhead: 30 s of listening time, so faster
    /// playback plans proportionally further, capped to bound CPU and memory.
    static func enrichmentLookahead(playbackRate: Float) -> TimeInterval {
        let rate = playbackRate.isFinite ? Double(playbackRate) : 1
        return min(90, 30 * max(1, rate))
    }

    /// Contiguous 7-second window centers around the playhead, nearest the
    /// playhead first, then ahead, then the short window behind. Windows the
    /// word-timing cache already covers are skipped by the caller.
    static func enrichmentWindowCenters(
        audioTime: TimeInterval,
        mediaDuration: TimeInterval,
        playbackRate: Float
    ) -> [TimeInterval] {
        guard audioTime.isFinite, mediaDuration.isFinite, mediaDuration > 0 else { return [] }
        let window = enrichmentWindow
        let lastCenter = max(mediaDuration - window / 2, window / 2)
        func center(_ index: Int) -> TimeInterval {
            min(max(Double(index) * window + window / 2, window / 2), lastCenter)
        }
        let current = Int(floor(max(0, audioTime) / window))
        let ahead = Int(ceil(enrichmentLookahead(playbackRate: playbackRate) / window))
        let behind = Int(ceil(enrichmentBehind / window))
        var centers: [TimeInterval] = []
        for index in Array(current...(current + ahead)) + (max(0, current - behind)..<current).reversed() {
            let value = center(index)
            if !centers.contains(where: { abs($0 - value) < 1 }) { centers.append(value) }
        }
        return centers
    }
}

@MainActor
@Observable
final class TranscriptSynchronizationStore {
    static let shared = TranscriptSynchronizationStore()

    /// The On-device transcript enhancements setting: also align in the
    /// background and whenever a publisher episode plays.
    private(set) var isEnabled = false
    /// Publisher transcripts currently on screen, by episode (#490). While one
    /// is visible its playing episode is enriched automatically, whatever the
    /// setting says.
    private var timingDemand: [URL: Int] = [:]
    private struct Entry {
        let mediaFingerprint: String
        let transcriptRevision: String
        let timeline: TranscriptSynchronizationTimeline
    }
    private var timelinesByEpisodeKey: [String: Entry] = [:]

    private init() {}

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled == false, timingDemand.isEmpty {
            timelinesByEpisodeKey.removeAll()
            postTimingChange()
        }
    }

    /// Verified timelines apply when the setting is on or a publisher
    /// transcript is on screen.
    var isActive: Bool { isEnabled || !timingDemand.isEmpty }

    func hasTimingDemand(for episodeURL: URL?) -> Bool {
        guard let episodeURL else { return false }
        return timingDemand[episodeURL, default: 0] > 0
    }

    /// A publisher transcript for `episodeURL` became visible.
    func beginTimingDemand(for episodeURL: URL) {
        timingDemand[episodeURL, default: 0] += 1
        guard timingDemand[episodeURL] == 1 else { return }
        Player.shared.transcriptTimingDemandDidChange(for: episodeURL)
        postTimingChange(for: episodeURL)
    }

    /// The transcript went away. Without the setting, in-flight analysis
    /// stops; cached coverage stays for the next time it is shown.
    func endTimingDemand(for episodeURL: URL) {
        guard let count = timingDemand[episodeURL] else { return }
        if count > 1 { timingDemand[episodeURL] = count - 1; return }
        timingDemand.removeValue(forKey: episodeURL)
        if !isEnabled, !hasTimingDemand(for: Player.shared.currentEpisodeURL) {
            Player.shared.transcriptTimingDemandDidChange(for: episodeURL)
            postTimingChange(for: episodeURL)
            Task { await TranscriptSynchronizationService.shared.cancelAll() }
        }
    }

    func install(
        _ timeline: TranscriptSynchronizationTimeline,
        episodeURL: URL,
        mediaFingerprint: String,
        transcriptRevision: String
    ) {
        timelinesByEpisodeKey[episodeURL.absoluteString] = Entry(
            mediaFingerprint: mediaFingerprint,
            transcriptRevision: transcriptRevision,
            timeline: timeline
        )
        postTimingChange(for: episodeURL)
    }

    func timeline(
        for episodeURL: URL,
        mediaFingerprint: String,
        transcriptRevision: String
    ) -> TranscriptSynchronizationTimeline? {
        guard let entry = timelinesByEpisodeKey[episodeURL.absoluteString],
              entry.mediaFingerprint == mediaFingerprint,
              entry.transcriptRevision == transcriptRevision else { return nil }
        return entry.timeline
    }

    /// Returns the currently installed timing proof together with the exact
    /// media and publisher-transcript identities it was verified against.
    /// Consumers doing derived analysis must carry all three values forward.
    func verifiedTimingEvidence(
        for episodeURL: URL?
    ) -> (timeline: TranscriptSynchronizationTimeline, mediaFingerprint: String, transcriptRevision: String)? {
        guard let episodeURL,
              let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else { return nil }
        return (entry.timeline, entry.mediaFingerprint, entry.transcriptRevision)
    }

    func clearActiveTimelines() {
        timelinesByEpisodeKey.removeAll()
        postTimingChange()
    }

    func removeTimeline(for episodeURL: URL) {
        guard timelinesByEpisodeKey.removeValue(forKey: episodeURL.absoluteString) != nil else { return }
        postTimingChange(for: episodeURL)
    }

    func hasVerifiedTimeline(for episodeURL: URL?) -> Bool {
        guard isActive, let episodeURL else { return false }
        return timelinesByEpisodeKey[episodeURL.absoluteString] != nil
    }

    func isUnverifiedAudioTime(_ time: TimeInterval, episodeURL: URL?) -> Bool {
        guard isActive, time.isFinite, let episodeURL,
              let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else { return false }
        guard let first = entry.timeline.anchors.first, let last = entry.timeline.anchors.last else { return true }
        if time < first.audioTime || time > last.audioTime { return true }
        return entry.timeline.gaps.contains {
            $0.transcriptEnd != nil && time >= $0.audioStart && time < $0.audioEnd
        }
    }

    /// Exact Speech word evidence may extend beyond the coarse anchor range,
    /// but it may never be used inside a known inserted-audio interval.
    /// Unlike `isUnverifiedAudioTime`, being outside the anchor range is not a
    /// rejection here: the exact word is the evidence that resolves coverage.
    func isAudioClockWordAllowed(_ time: TimeInterval, episodeURL: URL?) -> Bool {
        guard isActive, time.isFinite, let episodeURL,
              let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else { return time.isFinite }
        return !entry.timeline.gaps.contains { time >= $0.audioStart && time < $0.audioEnd }
    }

    func isAudioIntervalWithoutGap(_ range: Range<TimeInterval>, episodeURL: URL?) -> Bool {
        guard isActive, !range.isEmpty, range.lowerBound.isFinite, range.upperBound.isFinite,
              let episodeURL, let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else { return true }
        return !entry.timeline.gaps.contains {
            $0.audioStart < range.upperBound && $0.audioEnd > range.lowerBound
        }
    }

    func transcriptTime(forAudioTime time: TimeInterval, episodeURL: URL?) -> TimeInterval? {
        guard isActive, let episodeURL,
              let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else { return time }
        return entry.timeline.transcriptTime(forAudioTime: time)
    }

    func audioTime(forTranscriptTime time: TimeInterval, episodeURL: URL?) -> TimeInterval? {
        guard isActive, let episodeURL,
              let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else { return time }
        return entry.timeline.audioTime(forTranscriptTime: time)
    }

    /// Resolves one audio-clock playhead without doing I/O or consulting any
    /// mutable transcript model.  `exactAudioClockWord` is supplied only by a
    /// caller that already validated the word against the current episode,
    /// media and transcript revision.  Optional identity values let callers
    /// reject a cached timeline before it can influence the result.  A timeline
    /// that exists but cannot map this audio time is deliberately different
    /// from no applicable timeline: the former suppresses a misleading cue,
    /// while the latter preserves ordinary baseline caption behavior.
    func resolvePlayhead(
        audioTime: TimeInterval,
        episodeURL: URL?,
        useAlignment: Bool,
        exactAudioClockWord: Bool = false,
        mediaFingerprint: String? = nil,
        transcriptRevision: String? = nil
    ) -> TranscriptPlayheadResolution {
        guard audioTime.isFinite, audioTime >= 0 else { return .noUsablePlayhead }

        if useAlignment == false {
            return .permittedBaselineCue(transcriptTime: audioTime)
        }

        guard let episodeURL, isActive,
              let entry = timelinesByEpisodeKey[episodeURL.absoluteString] else {
            return exactAudioClockWord ? .exactAudioClockWord
                : .permittedBaselineCue(transcriptTime: audioTime)
        }
        guard (mediaFingerprint == nil || mediaFingerprint == entry.mediaFingerprint),
              (transcriptRevision == nil || transcriptRevision == entry.transcriptRevision) else {
            return exactAudioClockWord ? .exactAudioClockWord
                : .permittedBaselineCue(transcriptTime: audioTime)
        }

        if exactAudioClockWord && isAudioClockWordAllowed(audioTime, episodeURL: episodeURL) {
            return .exactAudioClockWord
        }
        if let transcriptTime = entry.timeline.transcriptTime(forAudioTime: audioTime) {
            return .verifiedMappedCue(transcriptTime: transcriptTime)
        }
        if entry.timeline.gaps.contains(where: {
            $0.transcriptEnd == nil && audioTime >= $0.audioStart && audioTime < $0.audioEnd
        }) {
            return .confirmedInsertionGap
        }
        return .uncertainMappedInterval
    }

    private func postTimingChange(for episodeURL: URL? = nil) {
        var userInfo: [AnyHashable: Any]?
        if let episodeURL {
            userInfo = [PublisherTimingEvidenceLoader.episodeURLKey: episodeURL]
        }
        NotificationCenter.default.post(name: .publisherTranscriptTimingDidChange, object: nil,
                                        userInfo: userInfo)
    }
}

@ModelActor
actor TranscriptAlignmentStoreActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "TranscriptAlignmentStoreActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func enqueue(episodeURL: URL) {
        let url = episodeURL.absoluteString
        let jobID = StableIdentityKey.make("publisher-transcript-sync", url)
        var descriptor = FetchDescriptor<CachedTranscriptSynchronizationJob>(
            predicate: #Predicate { $0.id == jobID }
        )
        descriptor.fetchLimit = 1
        guard (try? modelContext.fetch(descriptor).first) == nil else { return }
        modelContext.insert(CachedTranscriptSynchronizationJob(id: jobID, episodeURL: url))
        try? modelContext.save()
    }

    func pendingJobs(limit: Int) -> [URL] {
        var descriptor = FetchDescriptor<CachedTranscriptSynchronizationJob>(
            sortBy: [SortDescriptor(\.enqueuedAt)]
        )
        descriptor.fetchLimit = max(limit, 0)
        return ((try? modelContext.fetch(descriptor)) ?? []).compactMap { URL(string: $0.episodeURL) }
    }

    func removeJob(for episodeURL: URL) {
        let url = episodeURL.absoluteString
        let jobID = StableIdentityKey.make("publisher-transcript-sync", url)
        let descriptor = FetchDescriptor<CachedTranscriptSynchronizationJob>(
            predicate: #Predicate { $0.id == jobID }
        )
        for job in (try? modelContext.fetch(descriptor)) ?? [] {
            modelContext.delete(job)
        }
        try? modelContext.save()
    }

    func hasPendingJobs() -> Bool {
        var descriptor = FetchDescriptor<CachedTranscriptSynchronizationJob>()
        descriptor.fetchLimit = 1
        return ((try? modelContext.fetchCount(descriptor)) ?? 0) > 0
    }

    func clearPendingJobs() {
        let descriptor = FetchDescriptor<CachedTranscriptSynchronizationJob>()
        for job in (try? modelContext.fetch(descriptor)) ?? [] {
            modelContext.delete(job)
        }
        try? modelContext.save()
    }

    func load(
        episodeID: String,
        mediaFingerprint: String,
        transcriptRevision: String
    ) -> TranscriptSynchronizationTimeline? {
        let key = StableIdentityKey.make(episodeID, mediaFingerprint, transcriptRevision)
        var descriptor = FetchDescriptor<CachedTranscriptAlignment>(
            predicate: #Predicate { $0.id == key }
        )
        descriptor.fetchLimit = 1
        guard let row = try? modelContext.fetch(descriptor).first,
              let anchorData = row.anchorsJSON.data(using: .utf8),
              let anchors = try? JSONDecoder().decode([TranscriptSynchronizationAnchor].self, from: anchorData),
              let gapData = row.gapsJSON.data(using: .utf8),
              let gaps = try? JSONDecoder().decode([TranscriptAudioGap].self, from: gapData) else {
            return nil
        }
        return TranscriptSynchronizationTimeline(anchors: anchors, gaps: gaps)
    }

    func invalidateOtherRevisions(episodeID: String) {
        let episodeKey = episodeID
        let descriptor = FetchDescriptor<CachedTranscriptAlignment>(
            predicate: #Predicate { $0.episodeID == episodeKey }
        )
        for stale in (try? modelContext.fetch(descriptor)) ?? [] {
            modelContext.delete(stale)
        }
        try? modelContext.save()
    }

    func save(
        _ timeline: TranscriptSynchronizationTimeline,
        episodeID: String,
        episodeURL: URL,
        mediaFingerprint: String,
        transcriptRevision: String
    ) {
        let key = StableIdentityKey.make(episodeID, mediaFingerprint, transcriptRevision)
        let episodeKey = episodeID
        let staleDescriptor = FetchDescriptor<CachedTranscriptAlignment>(
            predicate: #Predicate { $0.episodeID == episodeKey && $0.id != key }
        )
        for stale in (try? modelContext.fetch(staleDescriptor)) ?? [] {
            modelContext.delete(stale)
        }

        let rowDescriptor = FetchDescriptor<CachedTranscriptAlignment>(
            predicate: #Predicate { $0.id == key }
        )
        let row = (try? modelContext.fetch(rowDescriptor).first)
            ?? CachedTranscriptAlignment(
                id: key,
                episodeID: episodeID,
                episodeURL: episodeURL.absoluteString,
                mediaFingerprint: mediaFingerprint,
                transcriptRevision: transcriptRevision,
                anchorsJSON: "[]",
                gapsJSON: "[]"
            )
        if row.modelContext == nil { modelContext.insert(row) }
        row.episodeURL = episodeURL.absoluteString
        row.mediaFingerprint = mediaFingerprint
        row.transcriptRevision = transcriptRevision
        row.anchorsJSON = Self.jsonString(timeline.anchors)
        row.gapsJSON = Self.jsonString(timeline.gaps)
        row.updatedAt = .now
        try? modelContext.save()
    }

    private static func jsonString<T: Encodable>(_ value: T) -> String {
        (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}

/// Compatibility name for existing test fixtures; production callers use the
/// SharedDatabase-backed `TranscriptAlignmentStoreActor` above.
typealias TranscriptAlignmentCacheActor = TranscriptAlignmentStoreActor

actor TranscriptSynchronizationService {
    static let shared = TranscriptSynchronizationService()

    struct PlaybackRequest {
        let episodeID: String
        let mediaURL: URL
        let size: Int?
        let modifiedAt: Date?
        let revision: String
        let audioTime: TimeInterval

        func canReuse(_ previous: Self, running: Bool) -> Bool {
            guard episodeID == previous.episodeID, mediaURL == previous.mediaURL,
                  size == previous.size, modifiedAt == previous.modifiedAt, revision == previous.revision else { return false }
            let delta = audioTime - previous.audioTime
            return running ? abs(delta) < 48 : (0..<15).contains(delta)
        }
    }

    private var isEnabled = false
    private var active: (id: UUID, task: Task<Int, Never>)?
    private var lastRequest: PlaybackRequest?
    private var wordIndex: (key: PublisherTranscriptTimingOverlay.Key, index: TranscriptSynchronizationWordIndex?)?
    private var alignmentIndex: (revision: String, language: String, index: TranscriptAlignmentMatcher.Index)?
    /// Keyed by kind + path; reused while the file's size and modification date are unchanged.
    private var cachedFingerprints: [String: (size: Int64, modifiedAt: Date?, digest: String)] = [:]
    /// Playback windows already sent to Speech for this transcript and media,
    /// matched or not, so ads and music are not re-analyzed on every pass.
    private struct WindowAttempt {
        let outcome: TranscriptSynchronizationAttemptOutcome
        let attemptedAt: Date
        let evidenceGeneration: Int
        let attemptCount: Int
    }
    private var attemptedWindows: (key: PublisherTranscriptTimingOverlay.Key, attempts: [Int: WindowAttempt])?
    private var evidenceGeneration = 0
    private var speechResults: (key: PublisherTranscriptTimingOverlay.Key, values: [Int: [AITranscripts.TimedResult]])?
    private struct CachedInput {
        let key: TranscriptSynchronizationInputCacheKey
        let input: TranscriptSynchronizationInput
        let estimatedBytes: Int
    }
    private static let maximumCachedInputs = 3
    private static let maximumCachedInputBytes = 4 * 1_024 * 1_024
    private var cachedInputs: [TranscriptSynchronizationInputCacheKey: CachedInput] = [:]
    private var cachedInputOrder: [TranscriptSynchronizationInputCacheKey] = []
    private var cachedInputBytes = 0

    /// Negative cache for unavailable inputs, keyed by episode and exact
    /// installed media variant (which already encodes file path, size and
    /// modification date, so media replacement changes the key).
    private struct UnavailableKey: Hashable {
        let episodeURL: URL
        let mediaVariantID: String
    }
    private struct UnavailableEntry {
        let reason: TranscriptSynchronizationInputUnavailableReason
        let expiresAt: Date
        let transientFailures: Int
    }
    private static let maximumUnavailableEntries = 8
    /// Stable absence is still re-checked occasionally so a transcript that
    /// arrived through a path without a change notification is picked up.
    private static let stableUnavailableLifetime: TimeInterval = 10 * 60
    /// Missing episode/media can resolve as soon as the library catches up
    /// with the player, so it gets a shorter lifetime than missing lines.
    private static let pendingLibraryUnavailableLifetime: TimeInterval = 60
    private static let transientBaseBackoff: TimeInterval = 30
    private static let transientMaximumBackoff: TimeInterval = 240
    private var unavailableInputs: [UnavailableKey: UnavailableEntry] = [:]
    /// Bumped by every invalidation (even of an empty cache), so a fetch that
    /// started before the invalidation cannot write its result afterwards.
    private var inputCacheGeneration: UInt64 = 0
    private(set) var inputCounters = TranscriptSynchronizationInputCounters()

    private enum SampleOutcome {
        case anchor(TranscriptSynchronizationAnchor)
        case mapped
        case insufficientEvidence
        case ambiguous
        case searchBudgetExhausted
        case transientFailure
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled { cancelAll() }
    }

    func cancelAll() {
        active?.task.cancel()
        lastRequest = nil
        wordIndex = nil
        alignmentIndex = nil
        attemptedWindows = nil
        speechResults = nil
        evidenceGeneration += 1
    }

    /// Returns the newest canonical input for the exact installed media
    /// variant. This lookup never opens SwiftData and is intentionally bounded
    /// so a long transcript cannot become an unbounded player cache.
    func cachedInput(
        for episodeURL: URL,
        mediaVariantID: String,
        localMediaURL: URL
    ) -> TranscriptSynchronizationInput? {
        cachedInputEntry(for: episodeURL, mediaVariantID: mediaVariantID, localMediaURL: localMediaURL)?.input
    }

    private func cachedInputEntry(
        for episodeURL: URL,
        mediaVariantID: String,
        localMediaURL: URL
    ) -> CachedInput? {
        cachedInputOrder.reversed().compactMap({ cachedInputs[$0] }).first(where: {
            $0.key.episodeURL == episodeURL
                && $0.key.mediaVariantID == mediaVariantID
                && $0.input.localMediaURL.standardizedFileURL == localMediaURL.standardizedFileURL
        })
    }

    /// One cache decision per preparation tick, without touching SwiftData:
    /// a positive hit, a still-valid known absence (no database read), or a
    /// miss carrying the generation the caller must present when recording
    /// the fetched result.
    func lookupInput(
        for episodeURL: URL,
        mediaVariantID: String,
        localMediaURL: URL,
        now: Date = .now
    ) -> TranscriptSynchronizationInputLookup {
        if let entry = cachedInputEntry(for: episodeURL, mediaVariantID: mediaVariantID, localMediaURL: localMediaURL) {
            inputCounters.positiveHits += 1
            return .hit(entry.input)
        }
        let key = UnavailableKey(episodeURL: episodeURL, mediaVariantID: mediaVariantID)
        if let unavailable = unavailableInputs[key] {
            if unavailable.expiresAt > now {
                inputCounters.negativeHits += 1
                return .knownUnavailable(unavailable.reason)
            }
            // Expired transient entries keep their failure count for backoff
            // until a result is recorded; expired stable entries are dropped.
            if unavailable.reason.isTransient == false {
                unavailableInputs.removeValue(forKey: key)
            }
        }
        return .miss(generation: inputCacheGeneration)
    }

    /// Records a database result obtained after `lookupInput` returned
    /// `.miss(generation:)`. Returns `false` (and caches nothing) when any
    /// invalidation happened in between, so a late completion can never
    /// repopulate an invalidated cache or resurrect a superseded revision.
    @discardableResult
    func recordInputResult(
        _ result: TranscriptSynchronizationInputResult,
        episodeURL: URL,
        mediaVariantID: String,
        generation: UInt64,
        now: Date = .now
    ) -> Bool {
        inputCounters.databaseFetches += 1
        guard generation == inputCacheGeneration else {
            inputCounters.staleResultsDiscarded += 1
            logInputCounters(event: "stale_result_discarded")
            return false
        }
        let key = UnavailableKey(episodeURL: episodeURL, mediaVariantID: mediaVariantID)
        switch result {
        case .available(let input):
            unavailableInputs.removeValue(forKey: key)
            cacheInput(input, mediaVariantID: mediaVariantID)
            logInputCounters(event: "fetch_available")
        case .unavailable(let reason):
            let previousFailures = unavailableInputs[key].map {
                $0.reason.isTransient ? $0.transientFailures : 0
            } ?? 0
            let failures = reason.isTransient ? previousFailures + 1 : 0
            let lifetime: TimeInterval
            switch reason {
            case .fetchFailed:
                lifetime = min(
                    Self.transientMaximumBackoff,
                    Self.transientBaseBackoff * pow(2, Double(max(0, failures - 1)))
                )
            case .episodeMissing, .missingLocalMedia:
                lifetime = Self.pendingLibraryUnavailableLifetime
            case .insufficientPublisherLines, .nonPublisherLines, .invalidDocument:
                lifetime = Self.stableUnavailableLifetime
            }
            unavailableInputs[key] = UnavailableEntry(
                reason: reason,
                expiresAt: now.addingTimeInterval(lifetime),
                transientFailures: failures
            )
            trimUnavailableInputs(now: now)
            logInputCounters(event: "fetch_unavailable reason=\(reason.rawValue)")
        }
        return true
    }

    private func trimUnavailableInputs(now: Date) {
        guard unavailableInputs.count > Self.maximumUnavailableEntries else { return }
        unavailableInputs = unavailableInputs.filter { $0.value.expiresAt > now || $0.value.reason.isTransient }
        while unavailableInputs.count > Self.maximumUnavailableEntries,
              let oldest = unavailableInputs.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
            unavailableInputs.removeValue(forKey: oldest)
        }
    }

    func cacheInput(_ input: TranscriptSynchronizationInput, mediaVariantID: String) {
        let key = TranscriptSynchronizationInputCacheKey(
            episodeID: input.episodeID,
            episodeURL: input.episodeURL,
            mediaVariantID: mediaVariantID,
            transcriptRevision: input.transcriptRevision
        )
        let estimatedBytes = Self.estimatedInputBytes(input)
        guard estimatedBytes <= Self.maximumCachedInputBytes else {
            AppDiagnostics.log("transcript_sync_input_cache_skip reason=oversized")
            return
        }

        // Only the newest revision of an episode/variant is ever looked up.
        let superseded = cachedInputOrder.filter {
            $0.episodeURL == key.episodeURL && $0.mediaVariantID == key.mediaVariantID
        }
        for oldKey in superseded {
            if let previous = cachedInputs.removeValue(forKey: oldKey) {
                cachedInputBytes -= previous.estimatedBytes
            }
        }
        cachedInputOrder.removeAll { superseded.contains($0) }
        let entry = CachedInput(key: key, input: input, estimatedBytes: estimatedBytes)
        cachedInputs[key] = entry
        cachedInputOrder.append(key)
        cachedInputBytes += estimatedBytes
        while cachedInputOrder.count > Self.maximumCachedInputs || cachedInputBytes > Self.maximumCachedInputBytes {
            guard let oldest = cachedInputOrder.first else { break }
            cachedInputOrder.removeFirst()
            if let removed = cachedInputs.removeValue(forKey: oldest) {
                cachedInputBytes -= removed.estimatedBytes
            }
        }
        AppDiagnostics.log("transcript_sync_input_cache_store entries=\(cachedInputOrder.count)")
    }

    /// Invalidates positive and negative inputs, for one episode or (with a
    /// nil URL) everything. The generation always advances so in-flight
    /// fetches cannot write afterwards; clearing an already empty cache is a
    /// silent no-op that is only counted.
    func invalidateInputCache(for episodeURL: URL? = nil, reason: String = "container") {
        inputCacheGeneration &+= 1
        let removedPositive: Int
        let removedNegative: Int
        if let episodeURL {
            let keys = cachedInputOrder.filter { $0.episodeURL == episodeURL }
            for key in keys {
                if let removed = cachedInputs.removeValue(forKey: key) {
                    cachedInputBytes -= removed.estimatedBytes
                }
            }
            cachedInputOrder.removeAll { $0.episodeURL == episodeURL }
            removedPositive = keys.count
            let negativeKeys = unavailableInputs.keys.filter { $0.episodeURL == episodeURL }
            negativeKeys.forEach { unavailableInputs.removeValue(forKey: $0) }
            removedNegative = negativeKeys.count
        } else {
            removedPositive = cachedInputOrder.count
            removedNegative = unavailableInputs.count
            if removedPositive > 0 || removedNegative > 0 {
                cachedInputs.removeAll()
                cachedInputOrder.removeAll()
                cachedInputBytes = 0
                unavailableInputs.removeAll()
            }
        }
        guard removedPositive > 0 || removedNegative > 0 else {
            inputCounters.noOpInvalidations += 1
            return
        }
        inputCounters.relevantInvalidations += 1
        logInputCounters(
            event: "invalidated reason=\(reason) scope=\(episodeURL == nil ? "all" : "episode") positive=\(removedPositive) negative=\(removedNegative)"
        )
    }

    /// A remote store change that cannot affect transcript inputs (for
    /// example a CloudKit import into UserState). Counted, never logged.
    func recordIgnoredRemoteChange() {
        inputCounters.noOpInvalidations += 1
    }

    private func logInputCounters(event: String) {
        let counters = inputCounters
        AppDiagnostics.log(
            "transcript_sync_input_cache \(event) noop_invalidations=\(counters.noOpInvalidations) relevant_invalidations=\(counters.relevantInvalidations) positive_hits=\(counters.positiveHits) negative_hits=\(counters.negativeHits) db_fetches=\(counters.databaseFetches) stale_discarded=\(counters.staleResultsDiscarded)"
        )
    }

    private static func estimatedInputBytes(_ input: TranscriptSynchronizationInput) -> Int {
        input.candidates.reduce(128) { total, candidate in
            total
                + candidate.id.utf8.count
                + candidate.text.utf8.count
                + (candidate.source.map { String(describing: $0).utf8.count } ?? 0)
                + (candidate.timedSpans?.count ?? 0) * 48
        }
    }

    /// - Parameters:
    ///   - onScreen: A publisher transcript for this episode is visible, so
    ///     analyze contiguous windows around the playhead for word timing even
    ///     when the setting is off (#490).
    ///   - playbackRate: Scales the on-screen lookahead.
    func schedule(
        input: TranscriptSynchronizationInput,
        audioTime: TimeInterval,
        onScreen: Bool = false,
        playbackRate: Float = 1,
        libraryContainer: ModelContainer,
        episodeActor: EpisodeActor?,
        settingsActor: PodcastSettingsModelActor?
    ) {
        guard isEnabled || onScreen,
              OptionalSpeechWorkPolicy.blocker() == nil,
              audioTime.isFinite, audioTime >= 0,
              input.candidates.count >= 3,
              input.localMediaURL.isFileURL,
              input.candidates.allSatisfy({ $0.source == .publisher }) else { return }

        let values = try? input.localMediaURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let request = PlaybackRequest(episodeID: input.episodeID, mediaURL: input.localMediaURL,
            size: values?.fileSize, modifiedAt: values?.contentModificationDate,
            revision: input.transcriptRevision, audioTime: audioTime)
        if let lastRequest, request.canReuse(lastRequest, running: active != nil) { return }
        lastRequest = request
        // Cancelling the previous job is immediate; the replacement waits for
        // the playhead to settle so a burst of skips starts Speech only once.
        startJob { jobID in
            try? await Task.sleep(for: OptionalSpeechWorkPolicy.seekSettleDelay)
            guard !Task.isCancelled else { return 0 }
            let alignmentStore = TranscriptAlignmentStoreActor(modelContainer: libraryContainer)
            return await self.run(input: input, audioTime: audioTime, alignmentStore: alignmentStore, jobID: jobID,
                                  onScreen: onScreen, playbackRate: playbackRate,
                                  episodeActor: episodeActor, settingsActor: settingsActor) ? 1 : 0
        }
    }

    func runQueuedBackgroundJobs(
        libraryContainer: ModelContainer,
        episodeLimit: Int
    ) async -> Int {
        guard isEnabled, episodeLimit > 0 else { return 0 }
        if let active, !active.task.isCancelled { return 0 }
        lastRequest = nil
        let task = startJob { jobID in
            return await self.processQueuedBackgroundJobs(
                libraryContainer: libraryContainer,
                episodeLimit: episodeLimit,
                jobID: jobID
            )
        }
        return await task.value
    }

    private func processQueuedBackgroundJobs(
        libraryContainer: ModelContainer,
        episodeLimit: Int,
        jobID: UUID
    ) async -> Int {
        let queue = TranscriptAlignmentStoreActor(modelContainer: libraryContainer)
        let episodeActor = await EpisodeActor.makeOffMain(modelContainer: libraryContainer)
        let settingsActor = PodcastSettingsModelActor(modelContainer: libraryContainer)
        let pendingURLs = await queue.pendingJobs(limit: episodeLimit)
        var completedCount = 0

        for episodeURL in pendingURLs {
            guard isEnabled, Task.isCancelled == false else { break }
            guard let input = await episodeActor.transcriptSynchronizationInput(for: episodeURL) else {
                // No downloaded publisher transcript is available. Playback
                // analysis remains a fallback if one is imported later.
                await queue.removeJob(for: episodeURL)
                continue
            }

            let completed = await run(
                input: input,
                audioTime: 0,
                alignmentStore: queue,
                jobID: jobID,
                sampleAcrossEpisode: true,
                episodeActor: episodeActor,
                settingsActor: settingsActor
            )
            guard Task.isCancelled == false else { break }
            if completed {
                await queue.removeJob(for: episodeURL)
                completedCount += 1
            }
        }
        return completedCount
    }

    /// Drain the old analyzer (including its cancellation cleanup) before
    /// starting another. A stale completion cannot clear its replacement.
    @discardableResult
    private func startJob(_ work: @escaping @Sendable (UUID) async -> Int) -> Task<Int, Never> {
        let previous = active?.task
        previous?.cancel()
        let id = UUID()
        let task = Task {
            _ = await previous?.value
            let result = Task.isCancelled ? 0 : await work(id)
            if active?.id == id { active = nil }
            return result
        }
        active = (id, task)
        return task
    }

    /// Full-file digest. Saved alignment records and gap chapters are keyed by it.
    private func mediaFingerprint(for url: URL) throws -> String {
        try cachedFingerprint(for: url, bounded: false)
    }

    /// Bounded digest (size + first/middle/last 64 KiB) for the disposable timing overlay cache.
    private func overlayMediaFingerprint(for url: URL) throws -> String {
        try cachedFingerprint(for: url, bounded: true)
    }

    /// Bounded overlay-cache fingerprint, reusing the size/mtime cache. Used by
    /// ``PublisherTimingEvidenceLoader`` so playback UI reads the same cache key.
    func boundedFingerprint(for url: URL) throws -> String {
        try overlayMediaFingerprint(for: url)
    }

    /// The full-file digest only when it was already computed for the unchanged file.
    /// Never hashes, so callers can use it for optional, cheap lookups.
    func cachedFullFingerprint(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let fileSize = values.fileSize,
              let cached = cachedFingerprints["full:" + url.standardizedFileURL.path],
              cached.size == Int64(fileSize), cached.modifiedAt == values.contentModificationDate else { return nil }
        return cached.digest
    }

    private func cachedFingerprint(for url: URL, bounded: Bool) throws -> String {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let fileSize = values.fileSize else { throw TranscriptAudioSnippetError.invalidFormat }
        let key = (bounded ? "bounded:" : "full:") + url.standardizedFileURL.path
        if let cached = cachedFingerprints[key],
           cached.size == Int64(fileSize),
           cached.modifiedAt == values.contentModificationDate {
            return cached.digest
        }
        let digest = try bounded ? TranscriptMediaFingerprint.makeBounded(for: url) : TranscriptMediaFingerprint.make(for: url)
        cachedFingerprints[key] = (Int64(fileSize), values.contentModificationDate, digest)
        return digest
    }

    private func run(
        input: TranscriptSynchronizationInput,
        audioTime: TimeInterval,
        alignmentStore: TranscriptAlignmentStoreActor,
        jobID: UUID,
        sampleAcrossEpisode: Bool = false,
        onScreen: Bool = false,
        playbackRate: Float = 1,
        episodeActor: EpisodeActor? = nil,
        settingsActor: PodcastSettingsModelActor? = nil
    ) async -> Bool {
        do {
            guard active?.id == jobID else { return false }
            try Task.checkCancellation()
            let fingerprint = try mediaFingerprint(for: input.localMediaURL)
            // The disposable overlay cache uses the bounded fingerprint; alignment records keep the full digest.
            let overlayKey = try sampleAcrossEpisode ? nil : PublisherTranscriptTimingOverlay.Key(
                episodeID: input.episodeID, mediaFingerprint: overlayMediaFingerprint(for: input.localMediaURL),
                transcriptRevision: input.transcriptRevision)
            let language = Locale(identifier: input.language ?? AITranscripts.defaultSpeechLanguageIdentifier)
                .language.languageCode?.identifier ?? (input.language ?? "")
            if alignmentIndex?.revision != input.transcriptRevision || alignmentIndex?.language != language {
                alignmentIndex = (input.transcriptRevision, language,
                                  TranscriptAlignmentMatcher.Index(candidates: input.candidates))
            }
            let existing = await alignmentStore.load(
                episodeID: input.episodeID,
                mediaFingerprint: fingerprint,
                transcriptRevision: input.transcriptRevision
            )
            try Task.checkCancellation()
            if let existing {
                await MainActor.run {
                    guard !Task.isCancelled, Player.shared.isPlayingTranscriptMedia(episodeURL: input.episodeURL, localMediaURL: input.localMediaURL) else { return }
                    TranscriptSynchronizationStore.shared.install(
                        existing,
                        episodeURL: input.episodeURL,
                        mediaFingerprint: fingerprint,
                        transcriptRevision: input.transcriptRevision
                    )
                }
                await materializeGapChaptersIfEnabled(
                    existing,
                    input: input,
                    fingerprint: fingerprint,
                    episodeActor: episodeActor,
                    settingsActor: settingsActor
                )
                if sampleAcrossEpisode,
                   let duration = try? TranscriptAudioSampler.duration(of: input.localMediaURL),
                   let first = existing.anchors.first, let last = existing.anchors.last,
                   first.audioTime <= 30, last.audioTime >= duration - 30,
                   existing.gaps.allSatisfy({ gap in gap.transcriptEnd.map { $0 - gap.transcriptTime <= 7 } ?? true }) {
                    return true
                }
            } else {
                await alignmentStore.invalidateOtherRevisions(episodeID: input.episodeID)
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    TranscriptSynchronizationStore.shared.removeTimeline(for: input.episodeURL)
                }
            }

            // Synchronization must never download speech assets as a side effect.
            guard let installedLocale = await AITranscripts.installedLocale(matching: input.language) else {
                return false
            }
            let duration = try TranscriptAudioSampler.duration(of: input.localMediaURL)
            let sampleCenters: [TimeInterval]
            if sampleAcrossEpisode {
                let sampleCount = min(18, max(3, Int(ceil(duration / 180))))
                sampleCenters = (0..<sampleCount).map { index in
                    duration * Double(index) / Double(max(sampleCount - 1, 1))
                }
            } else if onScreen {
                sampleCenters = OptionalSpeechWorkPolicy.enrichmentWindowCenters(
                    audioTime: audioTime, mediaDuration: duration, playbackRate: playbackRate)
            } else {
                sampleCenters = [audioTime - 48, audioTime - 24, audioTime, audioTime + 24, audioTime + 48]
                    .map { min(max($0, 0), max(duration - 7, 0)) }
                    .reduce(into: []) { result, center in
                        if !result.contains(where: { abs($0 - center) < 1 }) { result.append(center) }
                    }
            }
            var observedAnchors: [TranscriptSynchronizationAnchor] = []
            var jobAnchors = existing?.anchors ?? []

            func currentJobTimeline() -> TranscriptSynchronizationTimeline? {
                let anchors = Self.merge([], jobAnchors)
                return TranscriptSynchronizationTimeline(anchors: anchors, gaps: TranscriptGapInference.infer(from: anchors) ?? [])
            }

            func sample(at center: TimeInterval, alignment: TranscriptSynchronizationTimeline?) async throws -> SampleOutcome {
                try await sampleAnchor(input: input, center: center, locale: installedLocale, existing: alignment,
                                       mediaDuration: duration, overlayKey: overlayKey, jobID: jobID)
            }
            for center in sampleCenters {
                guard active?.id == jobID else { return false }
                try Task.checkCancellation()
                if case .anchor(let anchor) = try await sample(at: center, alignment: currentJobTimeline()) {
                    observedAnchors.append(anchor)
                    jobAnchors = Self.merge(jobAnchors, [anchor])
                }
            }
            try Task.checkCancellation()

            var combined = Self.merge(existing?.anchors ?? [], observedAnchors)
            // Narrow a corroborated offset transition with a few more bounded
            // samples. Unmatched audio remains explicitly unverified.
            if let preliminaryGaps = TranscriptGapInference.infer(from: combined) {
                var budget = 4
                for gap in preliminaryGaps where budget > 0 {
                    guard let transcriptEnd = gap.transcriptEnd else { continue }
                    var low = gap.audioStart, high = gap.audioEnd
                    let leftOffset = gap.audioStart - gap.transcriptTime
                    let rightOffset = gap.audioEnd - transcriptEnd
                    for fraction in [0.5, 0.25, 0.75, 0.125] where budget > 0 && high - low > 7 {
                        let center = low + (high - low) * fraction
                        budget -= 1
                        try Task.checkCancellation()
                        guard case .anchor(let anchor) = try await sample(at: center, alignment: currentJobTimeline()),
                              anchor.confidence >= 0.9,
                              anchor.transcriptTime > gap.transcriptTime,
                              anchor.transcriptTime < transcriptEnd else { continue }
                        let offset = anchor.audioTime - anchor.transcriptTime
                        if abs(offset - leftOffset) <= 1.5 {
                            low = max(low, anchor.audioTime)
                        } else if abs(offset - rightOffset) <= 1.5 {
                            high = min(high, anchor.audioTime)
                        } else { continue }
                        observedAnchors.append(anchor)
                        jobAnchors = Self.merge(jobAnchors, [anchor])
                    }
                }
                combined = Self.merge(existing?.anchors ?? [], observedAnchors)
            }
            try Task.checkCancellation()
            if observedAnchors.isEmpty, existing != nil, !sampleAcrossEpisode { return true }
            guard combined.count >= 3,
                  combined.map(\.confidence).reduce(0, +) / Double(combined.count) >= 0.82,
                  let gaps = TranscriptGapInference.infer(from: combined),
                  let timeline = TranscriptSynchronizationTimeline(
                    anchors: combined,
                    gaps: gaps
                  ) else { return false }

            guard active?.id == jobID else { return false }
            await alignmentStore.save(
                timeline,
                episodeID: input.episodeID,
                episodeURL: input.episodeURL,
                mediaFingerprint: fingerprint,
                transcriptRevision: input.transcriptRevision
            )
            await MainActor.run {
                guard !Task.isCancelled, Player.shared.isPlayingTranscriptMedia(episodeURL: input.episodeURL, localMediaURL: input.localMediaURL) else { return }
                TranscriptSynchronizationStore.shared.install(
                    timeline,
                    episodeURL: input.episodeURL,
                    mediaFingerprint: fingerprint,
                    transcriptRevision: input.transcriptRevision
                )
            }
            await materializeGapChaptersIfEnabled(
                timeline,
                input: input,
                fingerprint: fingerprint,
                episodeActor: episodeActor,
                settingsActor: settingsActor
            )
            if sampleAcrossEpisode, let first = timeline.anchors.first, let last = timeline.anchors.last {
                return first.audioTime <= 30 && last.audioTime >= duration - 30
                    && timeline.gaps.allSatisfy { gap in gap.transcriptEnd.map { $0 - gap.transcriptTime <= 7 } ?? true }
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            AppDiagnostics.log("Publisher transcript synchronization failed: \(error.localizedDescription)")
            return false
        }
    }

    private func sampleAnchor(input: TranscriptSynchronizationInput, center: TimeInterval, locale: String,
                              existing: TranscriptSynchronizationTimeline?, mediaDuration: TimeInterval,
                              overlayKey: PublisherTranscriptTimingOverlay.Key?, jobID: UUID) async throws -> SampleOutcome {
        guard active?.id == jobID else { throw CancellationError() }
        try Task.checkCancellation()
        if let overlayKey {
            // Optional work: yield at a window boundary under Low Power Mode or
            // heat. Publisher text and cue/coarse timing stay usable.
            guard OptionalSpeechWorkPolicy.blocker() == nil else { throw CancellationError() }
            guard await MainActor.run(body: {
                Player.shared.isPlaying && Player.shared.isPlayingTranscriptMedia(
                    episodeURL: input.episodeURL, localMediaURL: input.localMediaURL)
            }) else { throw CancellationError() }
            let window = TranscriptAudioSampler.window(center: center, duration: 7, mediaDuration: mediaDuration)
            let windowStart = Int((window.lowerBound * 2).rounded())
            if attemptedWindows?.key != overlayKey { attemptedWindows = (overlayKey, [:]) }
            if let previous = attemptedWindows?.attempts[windowStart],
               !Self.shouldRetry(previous, now: .now, evidenceGeneration: evidenceGeneration) { return .insufficientEvidence }
            // Reuse cached word timing. Without a timeline yet there is no gap
            // to narrow, so covered audio needs no anchor either.
            let timelineCovers = existing.map { existing in
                existing.transcriptTime(forAudioTime: window.lowerBound) != nil
                    && existing.transcriptTime(forAudioTime: window.upperBound) != nil
                    && !existing.gaps.contains(where: { ($0.audioStart..<$0.audioEnd).overlaps(window) })
            } ?? true
            if timelineCovers,
               let cached = try? await PublisherTranscriptTimingOverlayCache.shared.mappings(for: overlayKey, in: window),
               TranscriptSynchronizationWordIndex.covers(window, mappings: cached) {
                recordAttempt(.cacheHit, key: overlayKey, start: windowStart)
                return .mapped
            }
        }
        try Task.checkCancellation()
        let window = TranscriptAudioSampler.window(center: center, duration: 7, mediaDuration: mediaDuration)
        let cacheKey = overlayKey.map { _ in Int((window.lowerBound * 2).rounded()) }
        let cachedResults = overlayKey.flatMap { key in
            cacheKey.flatMap { speechResults?.key == key ? speechResults?.values[$0] : nil }
        }
        let results: [AITranscripts.TimedResult]
        if let cachedResults {
            results = cachedResults
        } else {
            guard let snippet = try? TranscriptAudioSampler.writeSnippet(from: input.localMediaURL, centeredAt: center, duration: 7) else {
                if let overlayKey, let cacheKey { recordAttempt(.transientFailure, key: overlayKey, start: cacheKey) }
                return .transientFailure
            }
            defer { try? FileManager.default.removeItem(at: snippet.url.deletingLastPathComponent()) }
            let transcriber = await AITranscripts(url: snippet.url, language: locale, maxSnippetDurationSeconds: 7,
                maxWordsPerSnippet: 30, analyzerPriority: .utility, allowModelDownload: false,
                modelRetention: .lingering, diagnosticPurpose: "publisher_sync", usesTimeCodedInput: overlayKey != nil)
            guard let recognized = try? await transcriber.transcribe(), !recognized.isEmpty else {
                try Task.checkCancellation()
                if let overlayKey, let cacheKey { recordAttempt(.insufficientEvidence, key: overlayKey, start: cacheKey) }
                return .insufficientEvidence
            }
            results = Array(recognized.prefix(48))
            if let overlayKey, let cacheKey {
                var values = speechResults?.key == overlayKey ? speechResults?.values ?? [:] : [:]
                values[cacheKey] = results
                while values.count > 8, let oldest = values.keys.min() {
                    values.removeValue(forKey: oldest)
                }
                speechResults = (overlayKey, values)
            }
        }
        let firstOffset = results.map { CMTimeGetSeconds($0.range.start) }.filter(\.isFinite).min() ?? 0
        let actualTime = window.lowerBound + firstOffset
        let expected = existing?.transcriptTime(forAudioTime: actualTime) ?? actualTime
        let alignmentOutcome: TranscriptAlignmentMatchOutcome
        if let index = alignmentIndex?.index {
            alignmentOutcome = TranscriptAlignmentMatcher.matchOutcome(
                recognizedText: results.map(\.text).joined(separator: " "), actualAudioTime: actualTime,
                index: index, expectedTranscriptTime: expected)
        } else {
            alignmentOutcome = .insufficientEvidence
        }
        var anchor: TranscriptSynchronizationAnchor?
        if case .matched(let value) = alignmentOutcome { anchor = value } else { anchor = nil }
        try Task.checkCancellation()
        var didMapWords = false
        if let overlayKey, results.contains(where: { !$0.timedSpans.isEmpty }) {
            guard try overlayMediaFingerprint(for: input.localMediaURL) == overlayKey.mediaFingerprint else {
                throw CancellationError()
            }
            if wordIndex?.key != overlayKey {
                wordIndex = (overlayKey, TranscriptSynchronizationWordIndex(
                    candidates: input.candidates,
                    publisherLanguage: input.language ?? AITranscripts.defaultSpeechLanguageIdentifier
                ))
            }
            let mappings = wordIndex?.index?.mappings(results: results,
                sample: window,
                expected: anchor?.transcriptTime ?? expected,
                publisherLanguage: input.language ?? AITranscripts.defaultSpeechLanguageIdentifier,
                speechLanguage: locale) ?? []
            try Task.checkCancellation()
            if !mappings.isEmpty {
                // Exact audio-clock evidence is stronger than a cue-level
                // anchor, including when the coarse matcher was uncertain.
                anchor = wordIndex?.index?.anchor(from: mappings, near: actualTime) ?? anchor
                if (try? await PublisherTranscriptTimingOverlayCache.shared.merge(mappings, for: overlayKey)) == true {
                    didMapWords = true
                    evidenceGeneration += 1
                    let episodeURL = input.episodeURL
                    await MainActor.run {
                        NotificationCenter.default.post(name: .publisherTranscriptTimingDidChange, object: nil,
                                                        userInfo: [PublisherTimingEvidenceLoader.episodeURLKey: episodeURL])
                    }
                }
            }
        }
        if let overlayKey, let cacheKey {
            let outcome: TranscriptSynchronizationAttemptOutcome
            switch alignmentOutcome {
            case .matched: outcome = didMapWords ? .cacheStored : (anchor != nil ? .mapped : .insufficientEvidence)
            case .insufficientEvidence:
                outcome = didMapWords ? .cacheStored
                    : (Self.hasInformativeRecognition(results) ? .confirmedUnmatched : .insufficientEvidence)
            case .ambiguous: outcome = didMapWords ? .cacheStored : .ambiguous
            case .searchBudgetExhausted: outcome = didMapWords ? .cacheStored : .searchBudgetExhausted
            }
            recordAttempt(outcome, key: overlayKey, start: cacheKey)
        }
        if let anchor { evidenceGeneration += 1; return .anchor(anchor) }
        if didMapWords { return .mapped }
        switch alignmentOutcome {
        case .matched: return .insufficientEvidence
        case .insufficientEvidence: return .insufficientEvidence
        case .ambiguous: return .ambiguous
        case .searchBudgetExhausted: return .searchBudgetExhausted
        }
    }

    private func recordAttempt(_ outcome: TranscriptSynchronizationAttemptOutcome,
                               key: PublisherTranscriptTimingOverlay.Key, start: Int) {
        guard !Task.isCancelled else { return }
        if attemptedWindows?.key != key { attemptedWindows = (key, [:]) }
        let previous = attemptedWindows?.attempts[start]
        let attemptCount = previous?.evidenceGeneration == evidenceGeneration
            ? (previous?.attemptCount ?? 0) + 1 : 1
        attemptedWindows?.attempts[start] = WindowAttempt(
            outcome: outcome, attemptedAt: .now, evidenceGeneration: evidenceGeneration,
            attemptCount: attemptCount)
        if var values = speechResults, values.key == key {
            while values.values.count > 8, let oldest = values.values.keys.min() {
                values.values.removeValue(forKey: oldest)
            }
            speechResults = values
        }
    }

    private static func shouldRetry(_ attempt: WindowAttempt, now: Date, evidenceGeneration: Int) -> Bool {
        if evidenceGeneration > attempt.evidenceGeneration { return true }
        guard attempt.attemptCount < 3 else { return false }
        let cooldown: TimeInterval
        switch attempt.outcome {
        case .mapped, .cacheHit, .cacheStored: cooldown = 90
        case .insufficientEvidence: cooldown = 30
        case .confirmedUnmatched: cooldown = 120
        case .ambiguous: cooldown = 120
        case .searchBudgetExhausted: cooldown = 45
        case .transientFailure: cooldown = 15
        }
        return now.timeIntervalSince(attempt.attemptedAt) >= cooldown
    }

    /// A bounded recognition result with several distinct words is useful
    /// negative evidence for this window, but it is not an advertisement or a
    /// published gap. The outcome only controls retry backoff; no user-visible
    /// state is written from it.
    private static func hasInformativeRecognition(_ results: [AITranscripts.TimedResult]) -> Bool {
        let tokens = results
            .flatMap { $0.text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted) }
            .filter { $0.count > 2 }
        return Set(tokens).count >= 3
    }

    private func materializeGapChaptersIfEnabled(
        _ timeline: TranscriptSynchronizationTimeline,
        input: TranscriptSynchronizationInput,
        fingerprint: String,
        episodeActor: EpisodeActor?,
        settingsActor: PodcastSettingsModelActor?
    ) async {
        guard !Task.isCancelled, await settingsActor?.getCreateTranscriptGapChaptersEnabled() == true, !Task.isCancelled,
              let episodeActor else { return }
        let updated = await episodeActor.updateTranscriptGapChapters(
            for: input.episodeURL,
            gaps: timeline.gaps,
            audioVariantID: fingerprint
        )
        if updated {
            await MainActor.run {
                Player.shared.refreshChaptersAfterTranscriptGapUpdate(for: input.episodeURL)
            }
        }
    }

    private static func merge(
        _ existing: [TranscriptSynchronizationAnchor],
        _ incoming: [TranscriptSynchronizationAnchor]
    ) -> [TranscriptSynchronizationAnchor] {
        var bestByTranscriptTime: [Int: TranscriptSynchronizationAnchor] = [:]
        for anchor in existing + incoming {
            let key = Int((anchor.transcriptTime * 2).rounded())
            if let current = bestByTranscriptTime[key], current.confidence >= anchor.confidence { continue }
            bestByTranscriptTime[key] = anchor
        }
        let ordered = bestByTranscriptTime.values.sorted { $0.transcriptTime < $1.transcriptTime }
        var monotonic: [TranscriptSynchronizationAnchor] = []
        for anchor in ordered {
            if let last = monotonic.last,
               anchor.audioTime <= last.audioTime || anchor.transcriptTime <= last.transcriptTime {
                continue
            }
            monotonic.append(anchor)
        }
        return monotonic
    }

}

enum TranscriptAudioSnippetError: Error {
    case invalidFormat
    case bufferAllocationFailed
    case emptySample
    case durationLimitExceeded
}

enum TranscriptAudioSampler {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PodcastClient", category: "TranscriptionIO")
    private static let maximumSnippetDuration: TimeInterval = 7

    struct Snippet: Sendable {
        let url: URL
        let startTime: TimeInterval
        var duration: TimeInterval? = nil // Known for PCM samples produced by writeSnippet.
    }

    static func window(center: TimeInterval, duration: TimeInterval, mediaDuration: TimeInterval) -> Range<TimeInterval> {
        let length = min(duration, mediaDuration)
        let start = min(max(center - length / 2, 0), mediaDuration - length)
        return start..<(start + length)
    }

    static func duration(of url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { throw TranscriptAudioSnippetError.invalidFormat }
        return Double(file.length) / sampleRate
    }

    static func writeSnippet(
        from sourceURL: URL,
        centeredAt center: TimeInterval,
        duration: TimeInterval = 7
    ) throws -> Snippet {
        let source = try AVAudioFile(forReading: sourceURL)
        var didSeek = false
        return try writeSnippet(using: source, length: source.length, centeredAt: center, duration: duration, didSeek: &didSeek)
    }

    /// Writes one bounded window from an already open file. `length` is the
    /// caller's cached `source.length`: reading it again on a compressed file
    /// (MP3) can rescan the packet table, which is what made per-window opens
    /// expensive (#541). The file position is only moved when the window does
    /// not start where the previous read ended. Checks cancellation around the
    /// synchronous framework calls and never leaves a temporary file behind
    /// when it throws.
    static func writeSnippet(
        using source: AVAudioFile,
        length: AVAudioFramePosition,
        centeredAt center: TimeInterval,
        duration: TimeInterval,
        didSeek: inout Bool
    ) throws -> Snippet {
        try Task.checkCancellation()
        let format = source.processingFormat
        guard format.sampleRate > 0, length > 0 else {
            throw TranscriptAudioSnippetError.invalidFormat
        }
        guard duration.isFinite, duration > 0, duration <= maximumSnippetDuration else {
            throw TranscriptAudioSnippetError.durationLimitExceeded
        }
        let totalDuration = Double(length) / format.sampleRate
        let actualDuration = min(duration, totalDuration)
        guard actualDuration > 0 else { throw TranscriptAudioSnippetError.invalidFormat }
        let startTime = window(center: center, duration: duration, mediaDuration: totalDuration).lowerBound
        let startFrame = AVAudioFramePosition((startTime * format.sampleRate).rounded(.down))
        let frameCount = AVAudioFrameCount(max(1, actualDuration * format.sampleRate))
        let estimatedPCMBytes = Int64(frameCount) * Int64(format.channelCount) * Int64(MemoryLayout<Float>.size)
        // The sampler is intentionally bounded to one seven-second float PCM buffer.
        // Refuse malformed media formats rather than allocating an unexpectedly large buffer.
        guard estimatedPCMBytes <= 16 * 1_024 * 1_024 else {
            throw TranscriptAudioSnippetError.bufferAllocationFailed
        }
        if source.framePosition != startFrame {
            source.framePosition = startFrame
            didSeek = true
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw TranscriptAudioSnippetError.bufferAllocationFailed
        }
        try source.read(into: buffer, frameCount: frameCount)
        try Task.checkCancellation()
        guard buffer.frameLength > 0 else { throw TranscriptAudioSnippetError.emptySample }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "TranscriptSync-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sampleURL = folder.appendingPathComponent("sample.caf")
        do {
            // Speech needs 16 kHz mono at most. The source format wrote up to about
            // 2.5 MB per snippet, or 44 MB of temporary files per episode.
            let outputRate = min(format.sampleRate, 16_000)
            guard let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: outputRate,
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: format, to: outputFormat),
               let converted = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: AVAudioFrameCount(ceil(Double(buffer.frameLength) * outputRate / format.sampleRate) + 1_024)
               ) else {
                throw TranscriptAudioSnippetError.invalidFormat
            }
            var didSupplyInput = false
            var conversionError: NSError?
            let status = converter.convert(to: converted, error: &conversionError) { _, inputStatus in
                guard didSupplyInput == false else {
                    // One-shot conversion: end of stream drains the resampler's
                    // buffered tail instead of silently dropping it.
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                didSupplyInput = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if let conversionError { throw conversionError }
            guard status != .error, converted.frameLength > 0 else { throw TranscriptAudioSnippetError.invalidFormat }
            let output = try AVAudioFile(
                forWriting: sampleURL,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: outputRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try output.write(from: converted)
            // A result nobody will consume is removed by the catch below.
            try Task.checkCancellation()
            Self.logger.info("publisher_sync_snippet_written duration_seconds=\(Double(buffer.frameLength) / format.sampleRate, format: .fixed(precision: 2)) estimated_pcm_bytes=\(estimatedPCMBytes)")
            return Snippet(url: sampleURL, startTime: Double(startFrame) / format.sampleRate,
                           duration: Double(buffer.frameLength) / format.sampleRate)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

/// Session-owned sampler for live transcription (#541). Opens the media file
/// once, caches its length and format, and reads consecutive windows from the
/// same `AVAudioFile` so AudioToolbox keeps the packet table it already
/// scanned. All file I/O runs on this actor, never on the main actor; callers
/// await it structurally, so cancelling the caller's task is seen by the
/// cancellation checks around each synchronous read. A single synchronous
/// AudioToolbox call cannot be interrupted, so lifecycle code must not wait
/// for the worker that owns the reader.
actor TranscriptAudioWindowReader {
    struct Stats: Sendable, Equatable {
        var opens = 0
        var windowsRead = 0
        var seeks = 0
        var cancellations = 0
    }

    private static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "PodcastClient", category: "TranscriptionIO")

    let url: URL
    private var file: AVAudioFile?
    private var length: AVAudioFramePosition?
    private(set) var stats = Stats()

    init(url: URL) {
        self.url = url
    }

    /// Opens the file if needed; validates that it is readable audio.
    func open() throws {
        _ = try source()
    }

    /// Validated media duration in seconds. The first call reads `length`
    /// (an MP3 packet scan); later calls reuse the cached value.
    func duration() throws -> TimeInterval {
        let (file, length) = try sourceAndLength()
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0, length > 0 else { throw TranscriptAudioSnippetError.invalidFormat }
        return Double(length) / sampleRate
    }

    /// Same window and offset semantics as `TranscriptAudioSampler.writeSnippet(from:centeredAt:duration:)`.
    func writeSnippet(centeredAt center: TimeInterval, duration: TimeInterval) throws -> TranscriptAudioSampler.Snippet {
        do {
            let (file, length) = try sourceAndLength()
            let state = Self.signposter.beginInterval("sample_window")
            defer { Self.signposter.endInterval("sample_window", state) }
            var didSeek = false
            let snippet = try TranscriptAudioSampler.writeSnippet(using: file, length: length, centeredAt: center,
                                                                  duration: duration, didSeek: &didSeek)
            stats.windowsRead += 1
            if didSeek { stats.seeks += 1 }
            return snippet
        } catch is CancellationError {
            stats.cancellations += 1
            throw CancellationError()
        }
    }

    private func source() throws -> AVAudioFile {
        if let file { return file }
        try Task.checkCancellation()
        let opened = try AVAudioFile(forReading: url)
        stats.opens += 1
        try Task.checkCancellation()
        file = opened
        return opened
    }

    private func sourceAndLength() throws -> (AVAudioFile, AVAudioFramePosition) {
        let file = try source()
        if let length { return (file, length) }
        try Task.checkCancellation()
        let state = Self.signposter.beginInterval("read_length")
        let measured = file.length
        Self.signposter.endInterval("read_length", state)
        length = measured
        try Task.checkCancellation()
        return (file, measured)
    }
}

enum TranscriptMediaFingerprint {
    static func make(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            guard chunk.isEmpty == false else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static let boundedVersionPrefix = "v2:"
    static let boundedSampleLength = 64 * 1024

    /// Fast cache identity for disposable caches, not a security boundary: SHA-256 over
    /// the file size plus the first, middle and last 64 KiB. Files up to 192 KiB are hashed
    /// once in full. The "v2:" prefix keeps it distinct from a full-file `make(for:)` digest.
    /// Throws for missing or empty files.
    static func makeBounded(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let sample = UInt64(boundedSampleLength)
        let ranges: [(offset: UInt64, length: UInt64)]
        if size <= sample * 3 {
            ranges = [(0, size)]
        } else {
            ranges = [(0, sample), ((size - sample) / 2, sample), (size - sample, sample)]
        }
        var hasher = SHA256()
        hasher.update(data: Data("fingerprint-v2\n".utf8))
        withUnsafeBytes(of: size.bigEndian) { hasher.update(bufferPointer: $0) }
        for range in ranges {
            try Task.checkCancellation()
            try handle.seek(toOffset: range.offset)
            var remaining = range.length
            while remaining > 0 {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: Int(remaining)) ?? Data()
                // The file shrank while reading; never publish a partial identity.
                guard !chunk.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                hasher.update(data: chunk)
                remaining -= UInt64(chunk.count)
            }
        }
        return boundedVersionPrefix + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
