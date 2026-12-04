import SwiftData
import XCTest
@testable import UpNext

/// Inline transcript overlay (#520): incremental live captions, bounded caption
/// wrapping and the display-only overlay state.
final class InlineTranscriptOverlayTests: XCTestCase {

    // Groups of four cues separated by a pause longer than the compact
    // maximum silence, so every group becomes its own compact segment.
    private func cue(_ index: Int, text: String? = nil, id: UUID = UUID()) -> LiveTranscriptState.Cue {
        let start = Double(index) * 2 + Double(index / 4) * 3
        return LiveTranscriptState.Cue(
            id: id,
            text: text ?? "Cue \(index) is short.",
            start: start,
            end: start + 1.5,
            spans: []
        )
    }

    private func sources(_ cues: [LiveTranscriptState.Cue]) -> [TranscriptSegmentSource] {
        LiveTranscriptController.mergedSources(final: cues, tentative: [])
    }

    private let layout = CaptionLayout(width: 320, height: 80, fontSize: 17)

    private func timingDocument(episodeID: String = "episode") throws -> TranscriptDocumentSnapshot {
        let lines = [TranscriptSegmentSource(
            text: "A publisher caption with exact word evidence.",
            startTime: 0,
            endTime: 4,
            sourceRawValue: CachedTranscriptSource.publisher.rawValue
        )]
        return try XCTUnwrap(TranscriptDocumentSnapshot.resolve(episodeID: episodeID, storedLines: lines))
    }

    @MainActor
    private func timingSource(
        episodeURL: URL,
        mediaURL: URL,
        episodeID: String = "episode"
    ) throws -> PublisherTimingUpgradeLoader.Source {
        PublisherTimingUpgradeLoader.Source(
            episodeURL: episodeURL,
            episodeID: episodeID,
            localMediaURL: mediaURL,
            document: try timingDocument(episodeID: episodeID),
            options: .compact
        )
    }

    // MARK: Incremental segments

    func testAppendingLiveCuesReusesClosedSegmentsAndMatchesFullRebuild() {
        var accumulator = InlineSegmentAccumulator()
        var cues: [LiveTranscriptState.Cue] = []

        for index in 0..<200 {
            cues.append(cue(index))
            let previous = accumulator.segments
            let update = accumulator.update(with: sources(cues))

            XCTAssertTrue(update.changed)
            // Only the trailing segment may be regrouped for an appended cue.
            XCTAssertGreaterThanOrEqual(update.reusedSegments, max(0, previous.count - 1))
            XCTAssertLessThanOrEqual(update.rebuiltSegments, 2)
            XCTAssertEqual(Array(accumulator.segments.prefix(update.reusedSegments)),
                           Array(previous.prefix(update.reusedSegments)))
            XCTAssertEqual(accumulator.segments,
                           TranscriptSegmentBuilder.makeSegments(fromSorted: sources(cues), options: .compact))
        }
        XCTAssertEqual(accumulator.segments.count, 50)
    }

    func testUnchangedSourcesAreANoOp() {
        var accumulator = InlineSegmentAccumulator()
        let cues = (0..<12).map { cue($0) }
        accumulator.update(with: sources(cues))

        let update = accumulator.update(with: sources(cues))

        XCTAssertFalse(update.changed)
        XCTAssertEqual(update.rebuiltSegments, 0)
    }

    func testRevisingTrailingCueRegroupsOnlyTheTail() {
        var accumulator = InlineSegmentAccumulator()
        var cues = (0..<40).map { cue($0) }
        accumulator.update(with: sources(cues))
        let before = accumulator.segments

        let last = cues.count - 1
        cues[last] = cue(last, text: "A revised final caption.", id: cues[last].id)
        let update = accumulator.update(with: sources(cues))

        XCTAssertEqual(update.reusedSegments, before.count - 1)
        XCTAssertEqual(update.rebuiltSegments, 1)
        XCTAssertEqual(accumulator.segments.last?.id, before.last?.id, "segment identity is stable")
        XCTAssertEqual(accumulator.segments,
                       TranscriptSegmentBuilder.makeSegments(fromSorted: sources(cues), options: .compact))
    }

    func testInsertingEarlierCueAfterSeekMatchesFullRebuild() {
        var accumulator = InlineSegmentAccumulator()
        var cues = (0..<40).map { cue($0) }
        cues.remove(at: 9)
        accumulator.update(with: sources(cues))

        cues.insert(cue(9), at: 9)
        let update = accumulator.update(with: sources(cues))

        XCTAssertGreaterThanOrEqual(update.reusedSegments, 1)
        XCTAssertEqual(accumulator.segments,
                       TranscriptSegmentBuilder.makeSegments(fromSorted: sources(cues), options: .compact))
    }

    func testSpeakersAreTrackedIncrementally() {
        var accumulator = InlineSegmentAccumulator()
        let lines = [
            TranscriptSegmentSource(speaker: "Dave", text: "Hello.", startTime: 0, endTime: 1),
            TranscriptSegmentSource(speaker: "Ann", text: "Hi.", startTime: 1, endTime: 2)
        ]
        accumulator.update(with: lines)
        XCTAssertEqual(accumulator.speakers, ["Ann", "Dave"])

        accumulator.update(with: Array(lines.prefix(1)))
        XCTAssertEqual(accumulator.speakers, ["Dave"])
    }

    // MARK: Bounded caption window

    func testWindowWrapsOnlyNearbySegmentsAndMatchesFullCaptions() {
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<2000).map { cue($0) }))
        let segments = accumulator.segments
        XCTAssertEqual(segments.count, 500)

        var window = InlineCaptionWindow()
        window.materialize(segments: segments, center: 250, radius: 3, layout: layout)

        XCTAssertEqual(window.wrappedSegmentCount, 7, "a long transcript must not be wrapped in full")
        XCTAssertEqual(window.range, 247..<254)
        let reference = InlineCaptionBuilder.makeCaptions(from: Array(segments[247..<255]), layout: layout)
        let windowIDs = Set(segments[247..<254].map(\.id))
        // Captions keep their source segment's line IDs; the first is the segment ID.
        XCTAssertEqual(window.captions, reference.filter { caption in
            caption.segment.lineIDs.first.map(windowIDs.contains) ?? false
        })
        XCTAssertEqual(window.captionSegments, window.captions.map(\.segment))
    }

    func testAppendingLiveCueRewrapsOnlyTheTrailingSegment() {
        var accumulator = InlineSegmentAccumulator()
        var cues = (0..<40).map { cue($0) }
        accumulator.update(with: sources(cues))
        var window = InlineCaptionWindow()
        window.materialize(segments: accumulator.segments, center: accumulator.segments.count - 1,
                           radius: InlineCaptionWindow.browseRadius, layout: layout)
        let wrappedBefore = window.wrappedSegmentCount

        cues.append(cue(40))
        accumulator.update(with: sources(cues))
        window.materialize(segments: accumulator.segments, center: accumulator.segments.count - 1,
                           radius: InlineCaptionWindow.browseRadius, layout: layout)

        // The new segment plus its predecessor, whose successor start changed.
        XCTAssertLessThanOrEqual(window.wrappedSegmentCount - wrappedBefore, 2)
        let lower = window.range.lowerBound
        let reference = InlineCaptionBuilder.makeCaptions(from: Array(accumulator.segments[lower...]), layout: layout)
        XCTAssertEqual(window.captions, reference)
    }

    func testLayoutChangeRewrapsTheWindow() {
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<20).map { cue($0) }))
        var window = InlineCaptionWindow()
        window.materialize(segments: accumulator.segments, center: 0, radius: 20, layout: layout)
        let narrow = CaptionLayout(width: 160, height: 80, fontSize: 17)

        window.materialize(segments: accumulator.segments, center: 0, radius: 20, layout: narrow)

        XCTAssertEqual(window.wrappedSegmentCount, 10)
        XCTAssertEqual(window.captions, InlineCaptionBuilder.makeCaptions(from: accumulator.segments, layout: narrow))
    }

    func testDerivedCaptionsRetainSourceRangesAndRebaseVerifiedWords() {
        let source = TranscriptSegment(
            id: UUID(), speaker: nil, text: "alpha beta gamma", startTime: 0, endTime: 20,
            lineIDs: [], timedSpans: [])
        let captions = InlineCaptionBuilder.captions(
            for: source, nextStart: nil, layout: CaptionLayout(width: 90, height: 80, fontSize: 17))
        XCTAssertGreaterThan(captions.count, 1)

        let sourceText = source.text as NSString
        for caption in captions {
            XCTAssertEqual(caption.sourceSegmentID, source.id)
            XCTAssertEqual(sourceText.substring(with: caption.sourceRange), caption.segment.text)
            XCTAssertEqual(caption.sourceRange.length, caption.segment.text.utf16.count)
        }

        let alpha = sourceText.range(of: "alpha")
        let beta = sourceText.range(of: "beta")
        let evidence = [source.id: [
            TranscriptTimedSpan(location: alpha.location, length: alpha.length, startTime: 12.125, endTime: 12.875),
            TranscriptTimedSpan(location: beta.location, length: beta.length, startTime: 13.25, endTime: 13.75)
        ]]
        let rebased = InlineCaptionBuilder.rebaseEnhancedWords(evidence, onto: captions)
        XCTAssertEqual(rebased.values.flatMap { $0 }.map { $0.startTime }.sorted(), [12.125, 13.25])

        for (captionID, spans) in rebased {
            let caption = captions.first { $0.id == captionID }
            XCTAssertNotNil(caption)
            XCTAssertTrue(spans.allSatisfy { $0.location >= 0 && $0.length <= (caption?.segment.text.utf16.count ?? 0) })
        }
    }

    func testRebaseDropsCrossingWordsAndComposedCharacterSplits() {
        let source = TranscriptSegment(
            id: UUID(), speaker: nil, text: "alpha beta", startTime: 0, endTime: 4,
            lineIDs: [], timedSpans: [])
        let first = TranscriptSegment(
            id: UUID(), speaker: nil, text: "alpha", startTime: 0, endTime: 2,
            lineIDs: [], timedSpans: [])
        let firstCaption = PlaybackCaption(
            segment: first, lines: [NSRange(location: 0, length: 5)],
            sourceSegmentID: source.id, sourceRange: NSRange(location: 0, length: 5))
        let crossing = TranscriptTimedSpan(location: 4, length: 4, startTime: 1, endTime: 2)
        XCTAssertTrue(InlineCaptionBuilder.rebaseEnhancedWords(
            [source.id: [crossing]], onto: [firstCaption]).isEmpty)

        let composed = "cafe\u{301} now"
        let composedSource = TranscriptSegment(
            id: UUID(), speaker: nil, text: composed, startTime: 0, endTime: 4,
            lineIDs: [], timedSpans: [])
        let composedCaption = PlaybackCaption(
            segment: composedSource,
            lines: [NSRange(location: 0, length: composed.utf16.count)])
        let splitComposedCharacter = TranscriptTimedSpan(location: 3, length: 1, startTime: 1, endTime: 2)
        XCTAssertTrue(InlineCaptionBuilder.rebaseEnhancedWords(
            [composedSource.id: [splitComposedCharacter]], onto: [composedCaption]).isEmpty)
    }

    func testSpeakerHeadersMatchTurnChanges() {
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: [
            TranscriptSegmentSource(speaker: "Dave", text: "Hello there.", startTime: 0, endTime: 1),
            TranscriptSegmentSource(speaker: "Ann", text: "Hi.", startTime: 1, endTime: 2),
            TranscriptSegmentSource(speaker: "Ann", text: "Long pause before this.", startTime: 10, endTime: 11)
        ])
        var window = InlineCaptionWindow()
        window.materialize(segments: accumulator.segments, center: 0, radius: 10, layout: layout)

        XCTAssertEqual(accumulator.segments.count, 3)
        let headers = window.captions.filter { window.speakerHeaderIDs.contains($0.id) }.map(\.segment.speaker)
        XCTAssertEqual(headers, ["Dave", "Ann"])
    }

    func testSegmentIndexLookupClampsToTranscript() {
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<12).map { cue($0) }))
        let segments = accumulator.segments

        XCTAssertEqual(InlineCaptionWindow.segmentIndex(in: segments, at: -5), 0)
        XCTAssertEqual(InlineCaptionWindow.segmentIndex(in: segments, at: segments[1].startTime + 0.1), 1)
        XCTAssertEqual(InlineCaptionWindow.segmentIndex(in: segments, at: 10_000), segments.count - 1)
    }

    // MARK: #533 late playback and recovery seams

    /// TranscriptView keeps its center resolver private. This is the pure
    /// contract it consumes when baseline cue timing is allowed: a late first
    /// playhead can recenter an already-mounted bounded follow window without
    /// requiring a verified synchronization timeline.
    func testLateInitialPlaybackSelectsBoundedBaselineCaptionWindow() {
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<200).map { cue($0) }))
        let segments = accumulator.segments
        let late = segments.count - 2
        let playhead = segments[late].startTime + 0.1

        guard case .caption(let snapshot) = InlineTranscriptState.make(
            kind: .document,
            episodeURL: URL(string: "https://example.com/baseline.mp3")!,
            revision: 1,
            accumulator: accumulator,
            usesPublisherAlignment: false
        ) else { return XCTFail("expected baseline captions") }
        XCTAssertTrue(snapshot.canFollowPlayback)
        XCTAssertFalse(snapshot.usesPublisherAlignment)

        var window = InlineCaptionWindow()
        window.materialize(
            segments: segments,
            center: 0,
            radius: InlineCaptionWindow.followRadius,
            layout: layout
        )
        XCTAssertNotEqual(window.center, late)

        let center = InlineCaptionWindow.segmentIndex(in: segments, at: playhead)
        window.materialize(
            segments: segments,
            center: center,
            radius: InlineCaptionWindow.followRadius,
            layout: layout
        )

        XCTAssertEqual(center, late)
        XCTAssertEqual(window.center, late)
        XCTAssertTrue(window.range.contains(late))
        XCTAssertLessThanOrEqual(window.range.count, InlineCaptionWindow.followRadius * 2 + 1)
        XCTAssertLessThan(window.range.count, segments.count)
    }

    /// Exact word evidence can arrive for a paused playhead after the initial
    /// bounded request. The loader accepts that result through its existing
    /// token seam; a coordinator/UI test is intentionally not invented here.
    @MainActor
    func testPausedRecoveryAcceptsExactEvidenceOutsideInitialTimingWindow() throws {
        let episodeURL = URL(string: "https://example.com/late-evidence.mp3")!
        let initialPlayhead = 12.0
        let lateWordID = UUID()
        let lateWord = TranscriptTimedSpan(
            location: 0, length: 5, startTime: 900, endTime: 901
        )
        let loader = PublisherTimingUpgradeLoader(load: { _, _ in nil })
        let source = try timingSource(
            episodeURL: episodeURL,
            mediaURL: URL(fileURLWithPath: "/tmp/late-evidence.mp3")
        )

        loader.configure(source, playhead: initialPlayhead)
        let token = try XCTUnwrap(loader.currentToken)
        XCTAssertFalse(PublisherTimingUpgradeLoader.window(around: initialPlayhead).contains(lateWord.startTime))
        XCTAssertTrue(PublisherTimingUpgradeLoader.needsReload(loadedWindow: 0..<162, playhead: lateWord.startTime))

        // No playhead advance represents the paused state; exact evidence is
        // still recoverable when it is delivered outside the first window.
        loader.receive([lateWordID: [lateWord]], for: token)

        XCTAssertEqual(loader.words.words[lateWordID], [lateWord])
        XCTAssertEqual(loader.words.revision, 1)
    }

    @MainActor
    func testTimingLoaderDropsEvidenceAcrossMediaAndEpisodeSwitches() throws {
        let firstEpisode = URL(string: "https://example.com/first.mp3")!
        let secondEpisode = URL(string: "https://example.com/second.mp3")!
        let firstMedia = URL(fileURLWithPath: "/tmp/first.mp3")
        let replacementMedia = URL(fileURLWithPath: "/tmp/first-replacement.mp3")
        let secondMedia = URL(fileURLWithPath: "/tmp/second.mp3")
        let word = TranscriptTimedSpan(location: 0, length: 5, startTime: 10, endTime: 11)
        let firstID = UUID()
        let replacementID = UUID()
        let secondID = UUID()
        let loader = PublisherTimingUpgradeLoader(load: { _, _ in nil })

        loader.configure(try timingSource(episodeURL: firstEpisode, mediaURL: firstMedia), playhead: 10)
        let firstToken = try XCTUnwrap(loader.currentToken)
        loader.configure(
            try timingSource(episodeURL: firstEpisode, mediaURL: replacementMedia),
            playhead: 10
        )
        XCTAssertFalse(loader.isCurrent(firstToken))
        loader.receive([firstID: [word]], for: firstToken)
        XCTAssertTrue(loader.words.words.isEmpty)

        let replacementToken = try XCTUnwrap(loader.currentToken)
        loader.configure(try timingSource(episodeURL: secondEpisode, mediaURL: secondMedia), playhead: 10)
        XCTAssertFalse(loader.isCurrent(replacementToken))
        loader.receive([replacementID: [word]], for: replacementToken)
        XCTAssertTrue(loader.words.words.isEmpty)

        let secondToken = try XCTUnwrap(loader.currentToken)
        loader.receive([secondID: [word]], for: secondToken)
        XCTAssertEqual(loader.words.words[secondID], [word])
    }

    @MainActor
    func testConfirmedAndUncertainMappedGapsDoNotActivateUnrelatedCaptions() throws {
        let firstID = UUID()
        let secondID = UUID()
        let segments = [
            TranscriptSegment(
                id: firstID, speaker: nil, text: "Before the break.", startTime: 0, endTime: 60,
                lineIDs: [firstID], timedSpans: []
            ),
            TranscriptSegment(
                id: secondID, speaker: nil, text: "Unrelated later caption.", startTime: 60, endTime: 120,
                lineIDs: [secondID], timedSpans: []
            )
        ]
        let exactWord = TranscriptTimedSpan(location: 0, length: 9, startTime: 45, endTime: 61)
        let enhanced = TranscriptPlaybackTracker.EnhancedWordIndex(
            [secondID: [exactWord]], segments: segments
        )

        let confirmedAd = try XCTUnwrap(TranscriptSynchronizationTimeline(
            anchors: [
                .init(transcriptTime: 0, audioTime: 0, confidence: 1),
                .init(transcriptTime: 60, audioTime: 135, confidence: 1)
            ],
            gaps: [.init(audioStart: 60, audioEnd: 135, transcriptTime: 60)]
        ))
        let uncertainMapping = try XCTUnwrap(TranscriptSynchronizationTimeline(
            anchors: [
                .init(transcriptTime: 0, audioTime: 0, confidence: 1),
                .init(transcriptTime: 90, audioTime: 120, confidence: 1)
            ],
            gaps: [.init(audioStart: 30, audioEnd: 60, transcriptTime: 30, transcriptEnd: 60)]
        ))

        for (timeline, audioTime) in [(confirmedAd, 60.0), (uncertainMapping, 45.0)] {
            XCTAssertNil(timeline.transcriptTime(forAudioTime: audioTime))
            let active = TranscriptPlaybackTracker.lookup(
                segments: segments,
                at: timeline.transcriptTime(forAudioTime: audioTime) ?? .nan,
                audioTime: audioTime,
                enhancedWords: enhanced,
                isAudioVerified: { _ in false }
            )
            XCTAssertNil(active, "an unrelated caption must not leak through a mapped gap")
        }
    }

    @MainActor
    func testSharedPlayheadResolutionKeepsBaselineAndGapStatesDistinct() throws {
        let store = TranscriptSynchronizationStore.shared
        let episodeURL = URL(string: "https://example.com/resolution.mp3")!
        store.setEnabled(true)
        store.clearActiveTimelines()
        defer {
            store.clearActiveTimelines()
            store.setEnabled(false)
        }

        XCTAssertEqual(
            store.resolvePlayhead(audioTime: 2825, episodeURL: episodeURL, useAlignment: true),
            .permittedBaselineCue(transcriptTime: 2825)
        )

        let confirmedInsertion = try XCTUnwrap(TranscriptSynchronizationTimeline(
            anchors: [
                .init(transcriptTime: 60, audioTime: 60, confidence: 1),
                .init(transcriptTime: 120, audioTime: 195, confidence: 1)
            ],
            gaps: [.init(audioStart: 60, audioEnd: 135, transcriptTime: 60)]
        ))
        store.install(confirmedInsertion, episodeURL: episodeURL,
                      mediaFingerprint: "media", transcriptRevision: "revision")
        XCTAssertEqual(
            store.resolvePlayhead(audioTime: 90, episodeURL: episodeURL, useAlignment: true),
            .confirmedInsertionGap
        )

        let uncertain = try XCTUnwrap(TranscriptSynchronizationTimeline(
            anchors: [
                .init(transcriptTime: 0, audioTime: 0, confidence: 1),
                .init(transcriptTime: 90, audioTime: 120, confidence: 1)
            ],
            gaps: [.init(audioStart: 30, audioEnd: 60, transcriptTime: 30, transcriptEnd: 60)]
        ))
        store.install(uncertain, episodeURL: episodeURL,
                      mediaFingerprint: "media", transcriptRevision: "revision")
        XCTAssertEqual(
            store.resolvePlayhead(audioTime: 45, episodeURL: episodeURL, useAlignment: true),
            .uncertainMappedInterval
        )
    }

    func testManualBrowseWindowStaysPutUntilFollowRecentersIt() {
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<80).map { cue($0) }))
        let segments = accumulator.segments
        let initialCenter = 2
        let lateCenter = segments.count - 2
        var window = InlineCaptionWindow()
        window.materialize(
            segments: segments,
            center: initialCenter,
            radius: InlineCaptionWindow.browseRadius,
            layout: layout
        )
        let browsedRange = window.range

        // Manual browsing passes the current window center back to the pure
        // materializer; playback ticks must not recenter it while Follow is off.
        window.materialize(
            segments: segments,
            center: window.center,
            radius: InlineCaptionWindow.browseRadius,
            layout: layout
        )
        XCTAssertEqual(window.range, browsedRange)
        XCTAssertNotEqual(window.center, lateCenter)

        // Tapping Follow switches to the late playhead and the compact radius.
        window.materialize(
            segments: segments,
            center: lateCenter,
            radius: InlineCaptionWindow.followRadius,
            layout: layout
        )
        XCTAssertEqual(window.center, lateCenter)
        XCTAssertLessThanOrEqual(window.range.count, InlineCaptionWindow.followRadius * 2 + 1)
    }

    @MainActor
    func testCueOnlyAndNoWordTimingSelectCaptionWithoutHighlight() {
        let id = UUID()
        let cueOnly = TranscriptTimedSpan(location: 0, length: 5, startTime: 0, endTime: 2, cueLevel: true)
        let segment = TranscriptSegment(
            id: id, speaker: nil, text: "Hello world.", startTime: 0, endTime: 4,
            lineIDs: [id], timedSpans: [cueOnly]
        )

        let cueActive = TranscriptPlaybackTracker.lookup(segments: [segment], at: 1)
        XCTAssertEqual(cueActive?.segmentID, id)
        XCTAssertNil(cueActive?.location)
        XCTAssertNil(cueActive?.length)
        XCTAssertNil(cueActive?.quality)

        let noWord = TranscriptPlaybackTracker.lookup(segments: [segment], at: 3)
        XCTAssertEqual(noWord?.segmentID, id)
        XCTAssertNil(noWord?.location)
        XCTAssertNil(noWord?.length)
        XCTAssertNil(noWord?.quality)

        let enhancedIndex = TranscriptPlaybackTracker.EnhancedWordIndex(
            [id: [cueOnly]], segments: [segment]
        )
        XCTAssertTrue(enhancedIndex.isEmpty, "cue-only spans are not word highlight evidence")
    }

    // MARK: Live value cues

    func testLiveSourcesMergeTentativeCuesWithoutSortingOrModels() {
        let finals = (0..<6).map { cue($0) }
        let tentative = [cue(7), cue(2, text: "tentative overlap")]

        let merged: [TranscriptSegmentSource] = LiveTranscriptController.mergedSources(final: finals, tentative: tentative)

        let reference = (finals + tentative).sorted { $0.start < $1.start }
        XCTAssertEqual(merged.map(\.id), reference.map(\.id))
        XCTAssertTrue(merged.allSatisfy { $0.sourceRawValue == CachedTranscriptSource.localAI.rawValue })
    }

    // MARK: Overlay state

    func testOverlayStateDerivation() {
        let url = URL(string: "https://example.com/episode.mp3")!
        var filled = InlineSegmentAccumulator()
        filled.update(with: sources((0..<4).map { cue($0) }))
        let empty = InlineSegmentAccumulator()

        XCTAssertEqual(InlineTranscriptState.make(kind: nil, episodeURL: url, revision: 1,
                                                  accumulator: empty, usesPublisherAlignment: false),
                       .status(.noTranscript))
        XCTAssertEqual(InlineTranscriptState.make(kind: .live, episodeURL: url, revision: 1,
                                                  accumulator: empty, usesPublisherAlignment: false),
                       .status(.liveStarting))
        XCTAssertEqual(InlineTranscriptState.make(kind: .savedPartial, episodeURL: url, revision: 1,
                                                  accumulator: empty, usesPublisherAlignment: false),
                       .status(.noTranscript))

        guard case .caption(let document) = InlineTranscriptState.make(
            kind: .document, episodeURL: url, revision: 2, accumulator: filled, usesPublisherAlignment: true
        ) else { return XCTFail("expected captions") }
        XCTAssertTrue(document.canFollowPlayback)
        XCTAssertTrue(document.usesPublisherAlignment)
        XCTAssertEqual(document.segments, filled.segments)

        guard case .caption(let live) = InlineTranscriptState.make(
            kind: .live, episodeURL: url, revision: 3, accumulator: filled, usesPublisherAlignment: true
        ) else { return XCTFail("expected captions") }
        XCTAssertTrue(live.canFollowPlayback)
        XCTAssertFalse(live.usesPublisherAlignment, "live captions are on the audio clock")

        guard case .caption(let partial) = InlineTranscriptState.make(
            kind: .savedPartial, episodeURL: url, revision: 4, accumulator: filled, usesPublisherAlignment: false
        ) else { return XCTFail("expected captions") }
        XCTAssertFalse(partial.canFollowPlayback)
    }

    @MainActor
    func testPresenterStartsInPreparingStateWithoutTranscriptWork() {
        let presenter = InlineTranscriptPresenter()
        XCTAssertEqual(presenter.state, .preparing)
    }

    // MARK: Reopen cache (#495)

    @MainActor
    func testReopenCacheIsBoundedAndInvalidatedByReferenceChanges() {
        let cache = InlineCaptionDocumentCache()
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<8).map { cue($0) }))
        let urls = (0..<3).map { URL(string: "https://example.com/\($0).mp3")! }

        for url in urls { cache.store(accumulator, usesPublisherAlignment: true, for: url) }
        XCTAssertNil(cache.entry(for: urls[0]), "oldest entry is evicted")
        XCTAssertEqual(cache.entry(for: urls[2])?.accumulator.segments, accumulator.segments)
        XCTAssertEqual(cache.entry(for: urls[2])?.usesPublisherAlignment, true)

        NotificationCenter.default.post(
            name: .episodeReferencesDidChange,
            object: nil,
            userInfo: [EpisodeReferenceNotificationKey.episodeURL: urls[2]]
        )
        XCTAssertNil(cache.entry(for: urls[2]), "a changed transcript is not reused")
        XCTAssertNotNil(cache.entry(for: urls[1]))
    }

    // MARK: Automatic live transcription policy (#494)

    func testAutomaticLiveWorkYieldsToLowPowerAndHeat() {
        XCTAssertNil(LiveTranscriptController.automaticWorkBlocker(lowPower: false, thermal: .nominal))
        XCTAssertNil(LiveTranscriptController.automaticWorkBlocker(lowPower: false, thermal: .fair))
        XCTAssertEqual(LiveTranscriptController.automaticWorkBlocker(lowPower: true, thermal: .nominal), .lowPower)
        XCTAssertEqual(LiveTranscriptController.automaticWorkBlocker(lowPower: false, thermal: .serious), .thermal)
        XCTAssertEqual(LiveTranscriptController.automaticWorkBlocker(lowPower: false, thermal: .critical), .thermal)
    }

    func testLiveLookaheadScalesWithPlaybackRate() {
        XCTAssertEqual(LiveTranscriptController.lookahead(playbackRate: 1), 14)
        XCTAssertEqual(LiveTranscriptController.lookahead(playbackRate: 0.75), 14, "never plans less than at 1x")
        XCTAssertEqual(LiveTranscriptController.lookahead(playbackRate: 2.5), 35)
        XCTAssertEqual(LiveTranscriptController.lookahead(playbackRate: 10), 42, "bounded")
        XCTAssertEqual(LiveTranscriptController.lookahead(playbackRate: .nan), 14)
    }

    // MARK: Publisher timing enrichment policy (#490)

    func testEnrichmentLookaheadScalesWithRateAndIsBounded() {
        XCTAssertEqual(OptionalSpeechWorkPolicy.enrichmentLookahead(playbackRate: 1), 30)
        XCTAssertEqual(OptionalSpeechWorkPolicy.enrichmentLookahead(playbackRate: 0.5), 30)
        XCTAssertEqual(OptionalSpeechWorkPolicy.enrichmentLookahead(playbackRate: 2.5), 75)
        XCTAssertEqual(OptionalSpeechWorkPolicy.enrichmentLookahead(playbackRate: 5), 90)
    }

    func testEnrichmentWindowsStartAtPlayheadAndStayContiguous() {
        let centers = OptionalSpeechWorkPolicy.enrichmentWindowCenters(
            audioTime: 100, mediaDuration: 3600, playbackRate: 1
        )
        // 100 s lies in the window starting at 98 s.
        XCTAssertEqual(centers.first, 101.5)
        let ahead = centers.filter { $0 >= 101.5 }
        XCTAssertEqual(ahead, ahead.sorted())
        XCTAssertTrue(zip(ahead, ahead.dropFirst()).allSatisfy { $1 - $0 == 7 }, "no holes ahead")
        XCTAssertGreaterThanOrEqual(ahead.last! + 3.5, 130, "covers the 30 s lookahead")
        XCTAssertEqual(centers.last, 94.5, "the short behind window comes last")

        let fast = OptionalSpeechWorkPolicy.enrichmentWindowCenters(audioTime: 100, mediaDuration: 3600, playbackRate: 2.5)
        XCTAssertGreaterThan(fast.count, centers.count)
    }

    func testEnrichmentWindowsStayInsideTheMedia() {
        let start = OptionalSpeechWorkPolicy.enrichmentWindowCenters(audioTime: 0, mediaDuration: 60, playbackRate: 1)
        XCTAssertEqual(start.first, 3.5)
        XCTAssertTrue(start.allSatisfy { $0 >= 3.5 && $0 <= 56.5 })

        let end = OptionalSpeechWorkPolicy.enrichmentWindowCenters(audioTime: 58, mediaDuration: 60, playbackRate: 1)
        XCTAssertEqual(Set(end).count, end.count, "clamped windows are deduplicated")
        XCTAssertTrue(end.allSatisfy { $0 <= 56.5 })
        XCTAssertTrue(OptionalSpeechWorkPolicy.enrichmentWindowCenters(audioTime: .nan, mediaDuration: 60, playbackRate: 1).isEmpty)
    }

    func testOptionalSpeechWorkYieldsToPressure() {
        XCTAssertNil(OptionalSpeechWorkPolicy.blocker(lowPower: false, thermal: .fair))
        XCTAssertEqual(OptionalSpeechWorkPolicy.blocker(lowPower: true, thermal: .nominal), .lowPower)
        XCTAssertEqual(OptionalSpeechWorkPolicy.blocker(lowPower: false, thermal: .serious), .thermal)
    }

    // MARK: #493 overlay transitions, reopen cache and Speech policy

    private func libraryContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Podcast.self, PodcastMetaData.self, Episode.self, EpisodeMetaData.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
    }

    @MainActor
    func testPresenterWithoutEpisodeShowsMissingStatusImmediately() throws {
        let presenter = InlineTranscriptPresenter()
        var requested = false
        presenter.show(episodeURL: nil, container: try libraryContainer()) { requested = true; return nil }
        XCTAssertEqual(presenter.state, .status(.noTranscript))
        XCTAssertFalse(requested, "no episode never requests live transcription")
        presenter.stop()
    }

    /// #495 before #494: a reopened overlay paints cached captions in the
    /// caller's frame, before any load or live auto-start can run.
    @MainActor
    func testReopenedOverlayPaintsCachedCaptionsInTheSameFrame() throws {
        let url = URL(string: "https://example.com/\(UUID().uuidString).mp3")!
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<8).map { cue($0) }))
        InlineCaptionDocumentCache.shared.store(accumulator, usesPublisherAlignment: true, for: url)
        defer { InlineCaptionDocumentCache.shared.invalidate(episodeURL: url) }

        let presenter = InlineTranscriptPresenter()
        var requested = false
        presenter.show(episodeURL: url, container: try libraryContainer()) { requested = true; return nil }
        guard case .caption(let snapshot) = presenter.state else {
            presenter.stop()
            return XCTFail("expected cached captions on the first frame")
        }
        XCTAssertEqual(snapshot.kind, .document)
        XCTAssertEqual(snapshot.segments, accumulator.segments)
        XCTAssertTrue(snapshot.usesPublisherAlignment)
        XCTAssertFalse(requested)
        presenter.stop()

        let uncached = InlineTranscriptPresenter()
        uncached.show(episodeURL: URL(string: "https://example.com/\(UUID().uuidString).mp3")!,
                      container: try libraryContainer())
        XCTAssertEqual(uncached.state, .preparing, "a cold open shows status before heavy work")
        uncached.stop()
    }

    @MainActor
    func testCachedReopenRetainsLateCaptionWindowInput() throws {
        let url = URL(string: "https://example.com/late-cache-\(UUID().uuidString).mp3")!
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<200).map { cue($0) }))
        InlineCaptionDocumentCache.shared.store(accumulator, usesPublisherAlignment: false, for: url)
        defer { InlineCaptionDocumentCache.shared.invalidate(episodeURL: url) }

        let presenter = InlineTranscriptPresenter()
        presenter.show(episodeURL: url, container: try libraryContainer())
        guard case .caption(let snapshot) = presenter.state else {
            presenter.stop()
            return XCTFail("expected cached captions on reopen")
        }

        let late = snapshot.segments.count - 2
        var window = InlineCaptionWindow()
        window.materialize(
            segments: snapshot.segments,
            center: late,
            radius: InlineCaptionWindow.followRadius,
            layout: layout
        )
        XCTAssertEqual(window.center, late)
        XCTAssertLessThan(window.range.count, snapshot.segments.count)
        presenter.stop()
    }

    @MainActor
    func testReopenCacheRefreshesRecencyAndGlobalChangeClearsAll() {
        let cache = InlineCaptionDocumentCache()
        var accumulator = InlineSegmentAccumulator()
        accumulator.update(with: sources((0..<4).map { cue($0) }))
        let urls = (0..<3).map { URL(string: "https://example.com/recency-\($0).mp3")! }

        cache.store(accumulator, usesPublisherAlignment: false, for: urls[0])
        cache.store(accumulator, usesPublisherAlignment: false, for: urls[1])
        cache.store(accumulator, usesPublisherAlignment: false, for: urls[0]) // Reopened.
        cache.store(accumulator, usesPublisherAlignment: false, for: urls[2])
        XCTAssertNotNil(cache.entry(for: urls[0]), "the recently reopened overlay survives")
        XCTAssertNil(cache.entry(for: urls[1]))

        NotificationCenter.default.post(name: .episodeReferencesDidChange, object: nil, userInfo: nil)
        XCTAssertNil(cache.entry(for: urls[0]))
        XCTAssertNil(cache.entry(for: urls[2]))
    }

    func testSeekSettleDelayCoalescesSkipBursts() {
        // Repeated 30 s skips restart Speech once, after the playhead settles.
        XCTAssertGreaterThanOrEqual(OptionalSpeechWorkPolicy.seekSettleDelay, .milliseconds(400))
        XCTAssertLessThanOrEqual(OptionalSpeechWorkPolicy.seekSettleDelay, .milliseconds(600))
    }

    func testOptionalSpeechWorkCoversListeningTimeAtEverySupportedRate() {
        for (rate, lookahead) in [(Float(1), 30.0), (1.5, 45), (2, 60), (2.5, 75)] {
            XCTAssertEqual(OptionalSpeechWorkPolicy.enrichmentLookahead(playbackRate: rate), lookahead)
            let centers = OptionalSpeechWorkPolicy.enrichmentWindowCenters(
                audioTime: 600, mediaDuration: 7_200, playbackRate: rate)
            let window = OptionalSpeechWorkPolicy.enrichmentWindow
            XCTAssertGreaterThanOrEqual(centers.max()! + window / 2, 600 + lookahead, "rate \(rate)")
            XCTAssertLessThanOrEqual(centers.min()! - window / 2, 600 - OptionalSpeechWorkPolicy.enrichmentBehind)
            XCTAssertLessThanOrEqual(centers.count, 16, "bounded per pass")
        }
        // A ±30 min seek plans an entirely new set of windows.
        let here = Set(OptionalSpeechWorkPolicy.enrichmentWindowCenters(audioTime: 1_800, mediaDuration: 7_200, playbackRate: 1))
        for target in [0.0, 3_600] {
            let there = Set(OptionalSpeechWorkPolicy.enrichmentWindowCenters(audioTime: target, mediaDuration: 7_200, playbackRate: 1))
            XCTAssertTrue(here.isDisjoint(with: there))
        }
        for (rate, lookahead) in [(Float(1), 14.0), (1.5, 21), (2, 28), (2.5, 35)] {
            XCTAssertEqual(LiveTranscriptController.lookahead(playbackRate: rate), lookahead)
        }
    }

    @MainActor
    func testAutomaticLiveStartSkipsAnEpisodeThatIsNotPlaying() async throws {
        let container = try libraryContainer()
        let episode = Episode(guid: "auto-start", title: "Not playing",
                              url: URL(string: "https://example.com/\(UUID().uuidString).mp3")!, duration: 60)
        container.mainContext.insert(episode)
        let skip = await LiveTranscriptController.shared.startAutomaticallyIfAppropriate(
            episode: episode, container: container)
        XCTAssertEqual(skip, .notCurrentEpisode)
        XCTAssertFalse(LiveTranscriptController.shared.isActive(for: episode))
    }
}
