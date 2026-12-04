import XCTest
import CoreMedia
import SwiftData
@testable import UpNext

final class LiveTranscriptStateTests: XCTestCase {
    func testCoverageMergesAndRepeatedFinalsAreIdempotent() {
        var state = LiveTranscriptState(mediaFingerprint: "media")
        let cue = LiveTranscriptState.Cue(id: UUID(), text: "Hello", start: 1, end: 2, spans: [])
        state.append(cues: [cue], coverage: .init(start: 0, end: 7))
        state.append(cues: [cue], coverage: .init(start: 7, end: 14))
        state.append(cues: [], coverage: .init(start: 20, end: 27))
        XCTAssertEqual(state.cues.count, 1)
        XCTAssertEqual(state.coverage, [.init(start: 0, end: 14), .init(start: 20, end: 27)])
        XCTAssertTrue(state.contains(13))
        XCTAssertFalse(state.contains(15))
        let revised = LiveTranscriptState.Cue(id: UUID(), text: "Hello again", start: 1.05, end: 2.05, spans: [])
        state.append(cues: [revised], coverage: .init(start: 0, end: 7))
        XCTAssertEqual(state.cues.count, 1)
        XCTAssertEqual(state.cues[0].id, cue.id)
        XCTAssertEqual(state.cues[0].text, "Hello again")
    }

    @MainActor
    func testFinalizedCoverageSurvivesReopeningLocalStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Library.sqlite")
        let episodeURL = URL(string: "https://example.com/live.mp3")!
        do {
            let container = try ModelContainerManager.makeLegacyContainer(storageURL: storeURL)
            let context = ModelContext(container)
            context.insert(Episode(title: "Example", url: episodeURL))
            try context.save()
            let actor = LiveTranscriptStoreActor(modelContainer: container)
            let cue = LiveTranscriptState.Cue(id: UUID(), text: "Saved speech", start: 1, end: 2, spans: [])
            let saved = try await actor.append(episodeURL: episodeURL, fingerprint: "media", windows: [
                .init(coverage: .init(start: 0, end: 7), cues: [cue])
            ])
            XCTAssertEqual(saved, .saved)
        }
        let reopened = try ModelContainerManager.makeLegacyContainer(storageURL: storeURL)
        let state = try await LiveTranscriptStoreActor(modelContainer: reopened).load(episodeURL: episodeURL)
        XCTAssertEqual(state?.cues.first?.text, "Saved speech")
        XCTAssertEqual(state?.coverage, [.init(start: 0, end: 7)])
    }

    @MainActor
    func testFailedWriteDoesNotEraseEarlierCoverage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Library.sqlite")
        let episodeURL = URL(string: "https://example.com/live-read-only.mp3")!
        do {
            let container = try ModelContainerManager.makeLegacyContainer(storageURL: storeURL)
            let context = ModelContext(container)
            context.insert(Episode(title: "Example", url: episodeURL))
            try context.save()
            let actor = LiveTranscriptStoreActor(modelContainer: container)
            _ = try await actor.append(episodeURL: episodeURL, fingerprint: "media", windows: [
                .init(coverage: .init(start: 0, end: 7), cues: [.init(id: UUID(), text: "Saved", start: 1, end: 2, spans: [])])
            ])
        }
        do {
            let readOnly = try ModelContainerManager.makeLegacyContainer(allowsSave: false, storageURL: storeURL)
            let actor = LiveTranscriptStoreActor(modelContainer: readOnly)
            do {
                _ = try await actor.append(episodeURL: episodeURL, fingerprint: "media", windows: [
                    .init(coverage: .init(start: 7, end: 14), cues: [.init(id: UUID(), text: "Pending", start: 8, end: 9, spans: [])])
                ])
                XCTFail("A read-only store must reject the write")
            } catch { }
        }
        let reopened = try ModelContainerManager.makeLegacyContainer(storageURL: storeURL)
        let state = try await LiveTranscriptStoreActor(modelContainer: reopened).load(episodeURL: episodeURL)
        XCTAssertEqual(state?.cues.map(\.text), ["Saved"])
        XCTAssertEqual(state?.coverage, [.init(start: 0, end: 7)])
    }

    func testAppendMatchesRevisionsWithinTolerance() {
        var state = LiveTranscriptState(mediaFingerprint: "m")
        let first = LiveTranscriptState.Cue(id: UUID(), text: "a", start: 1, end: 2, spans: [])
        let other = LiveTranscriptState.Cue(id: UUID(), text: "b", start: 3, end: 4, spans: [])
        state.append(cues: [first, other], coverage: .init(start: 0, end: 7))
        let revision = LiveTranscriptState.Cue(id: UUID(), text: "a2", start: 1.1, end: 2.1, spans: [])
        state.append(cues: [revision], coverage: .init(start: 0, end: 7))
        XCTAssertEqual(state.cues.map(\.text), ["a2", "b"])
        XCTAssertEqual(state.cues.first?.id, first.id)
    }

    // MARK: - #460 live window robustness

    private func result(_ text: String, _ start: Double, _ end: Double,
                        spans: [TranscriptTimedSpan] = []) -> AITranscripts.TimedResult {
        AITranscripts.TimedResult(
            range: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                               end: CMTime(seconds: end, preferredTimescale: 600)),
            text: text, timedSpans: spans)
    }

    func testInvalidResultDoesNotDiscardValidNeighbors() {
        let output = LiveTranscriptController.windowCues(from: [
            result("Hello", 0.2, 1.5),
            result("   ", 1.5, 1.6),          // blank final: ignored
            result("bad", 3, 3),              // zero length: rejected
            result("far", 2, 30),             // outside the window: rejected
            result("world", 2, 4)
        ], windowStart: 70, windowDuration: 7)
        XCTAssertEqual(output.cues.map(\.text), ["Hello", "world"])
        XCTAssertEqual(output.blank, 1)
        XCTAssertEqual(output.rejected, 2)
        XCTAssertEqual(output.cues[0].start, 70.2, accuracy: 0.001)
        XCTAssertEqual(output.cues[1].end, 74, accuracy: 0.001)
    }

    func testBoundaryRoundingIsClampedIntoCoverage() {
        let output = LiveTranscriptController.windowCues(from: [
            result("start", -0.1, 1),
            result("end", 6, 7.3)
        ], windowStart: 14, windowDuration: 7)
        XCTAssertEqual(output.rejected, 0)
        XCTAssertEqual(output.cues.first?.start ?? -1, 14, accuracy: 0.001)
        XCTAssertEqual(output.cues.last?.end ?? -1, 21, accuracy: 0.001)
        // Clamped cues are accepted by the persisted state for that window.
        var state = LiveTranscriptState(mediaFingerprint: "media")
        state.append(cues: output.cues, coverage: .init(start: 14, end: 21))
        XCTAssertEqual(state.cues.count, 2)
    }

    func testSilentWindowIsCoverageNotFailure() {
        let output = LiveTranscriptController.windowCues(from: [result(" ", 0, 7)], windowStart: 0, windowDuration: 7)
        XCTAssertTrue(output.cues.isEmpty)
        XCTAssertEqual(output.rejected, 0)
        XCTAssertEqual(output.blank, 1)
    }

    func testUntrustworthyWordTimingFallsBackToCueTiming() {
        let good = TranscriptTimedSpan(location: 0, length: 5, startTime: 1, endTime: 1.5)
        let bad = TranscriptTimedSpan(location: 6, length: 5, startTime: 1.6, endTime: 9)
        let output = LiveTranscriptController.windowCues(from: [
            result("Hello world", 1, 2, spans: [good, bad]),
            result("Fine", 3, 4, spans: [TranscriptTimedSpan(location: 0, length: 4, startTime: 3, endTime: 4)])
        ], windowStart: 7, windowDuration: 7)
        XCTAssertEqual(output.cues.count, 2)
        XCTAssertTrue(output.cues[0].spans.isEmpty)
        XCTAssertEqual(output.cues[1].spans.first?.startTime ?? -1, 10, accuracy: 0.001)
    }

    @MainActor
    func testStaleOrCorruptPartialIsRetiredForNewMedia() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let episodeURL = URL(string: "https://example.com/redownload.mp3")!
        let container = try ModelContainerManager.makeLegacyContainer(storageURL: directory.appendingPathComponent("Library.sqlite"))
        let context = ModelContext(container)
        let episode = Episode(title: "Example", url: episodeURL)
        context.insert(episode)
        try context.save()
        let actor = LiveTranscriptStoreActor(modelContainer: container)
        let cue = LiveTranscriptState.Cue(id: UUID(), text: "Old speech", start: 1, end: 2, spans: [])
        _ = try await actor.append(episodeURL: episodeURL, fingerprint: "old", windows: [
            .init(coverage: .init(start: 0, end: 7), cues: [cue])
        ])

        let same = try await actor.beginSession(episodeURL: episodeURL, fingerprint: "old")
        XCTAssertEqual(same.outcome, .resumed)
        XCTAssertEqual(same.state.cues.count, 1)

        let redownload = try await actor.beginSession(episodeURL: episodeURL, fingerprint: "new")
        XCTAssertEqual(redownload.outcome, .retiredStale)
        XCTAssertTrue(redownload.state.cues.isEmpty)
        // A queued save from the old media can no longer overwrite the new session.
        let late = try await actor.append(episodeURL: episodeURL, fingerprint: "old", windows: [
            .init(coverage: .init(start: 0, end: 7), cues: [cue])
        ])
        XCTAssertEqual(late, .stale)
        let current = try await actor.append(episodeURL: episodeURL, fingerprint: "new", windows: [
            .init(coverage: .init(start: 0, end: 7), cues: [cue])
        ])
        XCTAssertEqual(current, .saved)

        episode.liveTranscriptData = Data("not json".utf8)
        try context.save()
        let freshActor = LiveTranscriptStoreActor(modelContainer: container)
        let corrupt = try await freshActor.beginSession(episodeURL: episodeURL, fingerprint: "new")
        XCTAssertEqual(corrupt.outcome, .retiredCorrupt)
        let reloaded = try await freshActor.load(episodeURL: episodeURL)
        XCTAssertEqual(reloaded?.mediaFingerprint, "new")
    }
}
