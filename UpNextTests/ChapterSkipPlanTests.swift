import XCTest
@testable import UpNext

final class ChapterSkipPlanTests: XCTestCase {
    func testPlaybackProjectionMatchesIssueExample() throws {
        let skips = [
            PlaybackTimeCalculator.Interval(start: 15 * 60, end: 20 * 60)!,
            PlaybackTimeCalculator.Interval(start: 20 * 60, end: 25 * 60)!
        ]

        let projection = try XCTUnwrap(PlaybackTimeCalculator.project(
            duration: 60 * 60,
            position: 20 * 60,
            skippedIntervals: skips,
            accountForSkips: true,
            playbackRate: 1.5,
            accountForPlaybackRate: true
        ))

        XCTAssertEqual(projection.total, 2_000, accuracy: 0.001)
        XCTAssertEqual(projection.elapsed, 600, accuracy: 0.001)
        XCTAssertEqual(projection.remaining, 1_400, accuracy: 0.001)
        XCTAssertEqual(projection.progress, 0.3, accuracy: 0.001)
    }

    func testProjectionMergesAndClipsIntervals() throws {
        let intervals = [
            PlaybackTimeCalculator.Interval(start: -10, end: 20)!,
            PlaybackTimeCalculator.Interval(start: 20, end: 40)!,
            PlaybackTimeCalculator.Interval(start: 35, end: 120)!
        ]
        let normalized = PlaybackTimeCalculator.normalize(intervals, duration: 100)
        XCTAssertEqual(normalized, [PlaybackTimeCalculator.Interval(start: 0, end: 100)!])
    }

    func testRateDoesNotChangePassiveProgressAndPositionInsideSkipDoesNotJump() throws {
        let skip = [PlaybackTimeCalculator.Interval(start: 10, end: 20)!]
        let projection = try XCTUnwrap(PlaybackTimeCalculator.project(
            duration: 100,
            position: 15,
            skippedIntervals: skip,
            accountForSkips: true,
            playbackRate: 2,
            accountForPlaybackRate: true
        ))
        // 0-10 has played, 10-15 lies inside the skip: 10 of 90 playable seconds.
        XCTAssertEqual(projection.progress, 10.0 / 90.0, accuracy: 0.001)
        XCTAssertEqual(projection.elapsed, 5, accuracy: 0.001)
    }

    func testConsecutiveSkippedChaptersBecomeOneImmediateSeek() throws {
        let firstID = UUID()
        let secondID = UUID()
        let plan = ChapterSkipPlan(entries: [
            .init(id: nil, start: 0, shouldPlay: true),
            .init(id: firstID, start: 10, shouldPlay: false),
            .init(id: secondID, start: 20, shouldPlay: false),
            .init(id: nil, start: 35, shouldPlay: true)
        ])

        XCTAssertEqual(plan.boundaryTimes, [10])
        let segment = try XCTUnwrap(plan.segment(at: 10))
        XCTAssertEqual(segment.resumeAt, 35)
        XCTAssertEqual(segment.chapterIDs, [firstID, secondID])
        XCTAssertNotNil(plan.segment(at: 34.99))
        XCTAssertNil(plan.segment(at: 35))
    }

    func testChangingSelectionsBuildsDifferentBoundariesAndTargets() throws {
        let selected = ChapterSkipPlan(entries: [
            .init(id: nil, start: 0, shouldPlay: true),
            .init(id: nil, start: 10, shouldPlay: false),
            .init(id: nil, start: 20, shouldPlay: true)
        ])
        let deselected = ChapterSkipPlan(entries: [
            .init(id: nil, start: 0, shouldPlay: true),
            .init(id: nil, start: 10, shouldPlay: false),
            .init(id: nil, start: 20, shouldPlay: false)
        ])

        XCTAssertEqual(try XCTUnwrap(selected.segment(at: 10)).resumeAt, 20)
        XCTAssertNil(try XCTUnwrap(deselected.segment(at: 10)).resumeAt)
    }

    func testInvalidChapterStartsAreIgnoredAndEntriesAreSorted() {
        let plan = ChapterSkipPlan(entries: [
            .init(id: nil, start: 30, shouldPlay: false),
            .init(id: nil, start: .nan, shouldPlay: false),
            .init(id: nil, start: 10, shouldPlay: false),
            .init(id: nil, start: 20, shouldPlay: true)
        ])

        XCTAssertEqual(plan.boundaryTimes, [10, 30])
        XCTAssertEqual(plan.segment(at: 10)?.resumeAt, 20)
        XCTAssertNil(plan.segment(at: 30)?.resumeAt)
    }

    func testAutomaticTranscriptGapSkippingLeavesOtherChaptersAlone() throws {
        let gapID = UUID()
        let regularID = UUID()
        let plan = ChapterSkipPlan(
            entries: [
                .init(id: nil, start: 0, shouldPlay: true),
                .init(id: gapID, start: 60, shouldPlay: true, endTime: 90, isTranscriptGap: true),
                .init(id: regularID, start: 120, shouldPlay: true)
            ],
            automaticallySkipTranscriptGaps: true
        )

        let segment = try XCTUnwrap(plan.segment(at: 60))
        XCTAssertEqual(segment.resumeAt, 90)
        XCTAssertEqual(segment.chapterIDs, [gapID])
        XCTAssertNil(plan.segment(at: 120))
    }

    func testDerivedIntervalUsesVerifiedEndInsteadOfDistantPublisherChapter() throws {
        let gapID = UUID()
        let plan = ChapterSkipPlan(
            entries: [
                .init(id: nil, start: 0, shouldPlay: true),
                .init(id: gapID, start: 60, shouldPlay: false, endTime: 90, isDerived: true),
                .init(id: nil, start: 600, shouldPlay: true)
            ]
        )

        let segment = try XCTUnwrap(plan.segment(at: 60))
        XCTAssertEqual(segment.resumeAt, 90)
        XCTAssertTrue(segment.isExplicitlyBounded)
        XCTAssertNotNil(plan.segment(at: 89.99))
        XCTAssertNil(plan.segment(at: 90))
    }

    func testDerivedIntervalWithoutEndCannotSkipOrFinishEpisode() {
        let plan = ChapterSkipPlan(
            entries: [
                .init(id: nil, start: 0, shouldPlay: true),
                .init(id: UUID(), start: 60, shouldPlay: false, isDerived: true),
                .init(id: nil, start: 600, shouldPlay: true)
            ]
        )

        XCTAssertNil(plan.segment(at: 60))
        XCTAssertTrue(plan.boundaryTimes.isEmpty)
    }

    func testEnabledEditorialBridgeStopsDerivedIntervalBeforeIt() throws {
        let plan = ChapterSkipPlan(
            entries: [
                .init(id: nil, start: 0, shouldPlay: true),
                .init(id: UUID(), start: 60, shouldPlay: false, endTime: 200, isDerived: true),
                .init(id: nil, start: 120, shouldPlay: true),
                .init(id: nil, start: 600, shouldPlay: true)
            ]
        )

        XCTAssertEqual(try XCTUnwrap(plan.segment(at: 60)).resumeAt, 120)
        XCTAssertNil(plan.segment(at: 120))
    }

    func testOverlappingDerivedIntervalsCoalesceWithoutUsingNextChapter() throws {
        let firstID = UUID()
        let secondID = UUID()
        let plan = ChapterSkipPlan(entries: [
            .init(id: nil, start: 0, shouldPlay: true),
            .init(id: firstID, start: 60, shouldPlay: false, endTime: 90, isDerived: true),
            .init(id: secondID, start: 89.9, shouldPlay: false, endTime: 120, isDerived: true),
            .init(id: nil, start: 600, shouldPlay: true)
        ])

        let segment = try XCTUnwrap(plan.segment(at: 60))
        XCTAssertEqual(segment.resumeAt, 120)
        XCTAssertEqual(segment.chapterIDs, [firstID, secondID])
    }

    func testMarkerEndRequiresConsistentEndTimeAndDuration() {
        let marker = Marker(start: 60, title: "Advertisement", type: .ai, duration: 30)
        XCTAssertEqual(marker.verifiedEndTime, 90)

        marker.endTime = 100
        XCTAssertNil(marker.verifiedEndTime)
        XCTAssertNil(marker.end)
    }

    func testPlaybackProjectionDropsStaleDerivedVariantButKeepsPublisherChapter() {
        let episodeURL = URL(string: "https://example.com/episode.mp3")!
        let episode = Episode(title: "Variant", url: episodeURL)
        let currentVariant = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: episodeURL)

        let publisher = Marker(start: 0, title: "Discussion", type: .podlove)
        let staleGap = Marker(start: 60, title: "Likely ad break", type: .transcriptGap, duration: 30)
        staleGap.analysisVariantID = "old-variant"
        let currentGap = Marker(start: 120, title: "Likely ad break", type: .transcriptGap, duration: 30)
        currentGap.analysisVariantID = currentVariant
        episode.chapters = [publisher, staleGap, currentGap]

        XCTAssertFalse(episode.preferredChapters.contains { $0 === staleGap })
        XCTAssertTrue(episode.chaptersForPlayback(mediaVariantID: currentVariant).contains { $0 === currentGap })
        XCTAssertFalse(episode.chaptersForPlayback(mediaVariantID: currentVariant).contains { $0 === staleGap })
    }

    func testPlaybackProjectionWithdrawsAdvertisementWhenDetectionIsDisabled() {
        let episodeURL = URL(string: "https://example.com/episode.mp3")!
        let episode = Episode(title: "Disabled", url: episodeURL)
        let currentVariant = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: episodeURL)
        let advertisement = Marker(start: 60, title: "Advertisement", type: .ai, duration: 30)
        advertisement.analysisVariantID = currentVariant
        episode.chapters = [advertisement]

        XCTAssertTrue(episode.chaptersForPlayback(mediaVariantID: currentVariant).contains { $0 === advertisement })
        XCTAssertFalse(episode.chaptersForPlayback(
            mediaVariantID: currentVariant,
            includeDetectedAdvertisements: false
        ).contains { $0 === advertisement })
    }
}
