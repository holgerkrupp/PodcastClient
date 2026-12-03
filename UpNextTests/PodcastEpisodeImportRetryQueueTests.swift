import Foundation
import SwiftData
import XCTest
@testable import UpNext

final class PodcastEpisodeImportRetryQueueTests: XCTestCase {
    func testFailureClassificationSeparatesAuthenticationPermanentAndTransient() {
        XCTAssertEqual(
            PodcastEpisodeImportRetryQueue.disposition(for: PodcastParserError.couldNotLoad(
                URL(string: "https://example.com/feed.xml")!,
                statusCode: 429
            )),
            .retryable
        )
        XCTAssertEqual(
            PodcastEpisodeImportRetryQueue.disposition(for: PodcastParserError.couldNotLoad(
                URL(string: "https://example.com/feed.xml")!,
                statusCode: 403
            )),
            .authentication
        )
        XCTAssertEqual(
            PodcastEpisodeImportRetryQueue.disposition(for: PodcastParserError.notAPodcastFeed),
            .permanent
        )
        XCTAssertEqual(
            PodcastEpisodeImportRetryQueue.disposition(for: CancellationError()),
            .cancelled
        )
    }

    func testBackoffGrowsExponentiallyAndHasACap() {
        XCTAssertEqual(PodcastEpisodeImportRetryQueue.backoffSeconds(attempt: 1), 30)
        XCTAssertEqual(PodcastEpisodeImportRetryQueue.backoffSeconds(attempt: 2), 60)
        XCTAssertEqual(PodcastEpisodeImportRetryQueue.backoffSeconds(attempt: 3), 120)
        XCTAssertEqual(PodcastEpisodeImportRetryQueue.backoffSeconds(attempt: 12), 6 * 60 * 60)
    }

    func testPagedCheckpointSurvivesQueueRecreation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "PodcastRetryQueueTests/\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = directory.appending(path: "retries.json")
        let feed = URL(string: "https://example.com/feed.xml")!
        let continuation = URL(string: "https://example.com/feed.xml?page=2&token=secret-value")!
        let safeContinuation = URL(string: "https://example.com/feed.xml?page=2")!

        await PodcastEpisodeImportRetryQueue(storageURL: storage)
            .checkpoint(feedURL: feed, resumeURL: continuation)
        let restored = PodcastEpisodeImportRetryQueue(storageURL: storage)
        let savedURL = await restored.pendingResumeURL(for: feed)
        XCTAssertEqual(savedURL, safeContinuation)
        XCTAssertFalse(try String(contentsOf: storage, encoding: .utf8).contains("secret-value"))

        await restored.remove(feedURL: feed)
        let afterRemoval = await PodcastEpisodeImportRetryQueue(storageURL: storage)
            .pendingResumeURL(for: feed)
        XCTAssertNil(afterRemoval)
    }
    @MainActor
    func testSkippedMissingSubscriptionDoesNotCompletePendingImport() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "PodcastRetryQueueTests/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainerManager.makeLegacyContainer(
            storageURL: directory.appendingPathComponent("SharedDatabase.sqlite")
        )
        let feed = URL(string: "https://example.invalid/missing-subscription.xml")!
        let queue = PodcastEpisodeImportRetryQueue(storageURL: directory.appendingPathComponent("retries.json"))
        await queue.enqueue(feedURL: feed)
        await queue.processDue(modelContainer: container, force: true)
        let pending = await queue.hasPendingImport(for: feed)
        XCTAssertTrue(pending, "A skipped HTTP/import operation cannot complete durable import work")
        let diagnostic = await queue.diagnosticSummary(for: feed)
        XCTAssertTrue(diagnostic?.contains("1") == true)
        XCTAssertFalse(diagnostic?.contains("example.invalid") == true)
        await queue.removeAll()
    }

    func testAuthenticationPauseAndCheckpointDiagnosticsArePrivate() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "PodcastRetryQueueTests/\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PodcastEpisodeImportRetryQueue(storageURL: directory.appendingPathComponent("retries.json"))
        let feed = URL(string: "https://example.com/feed.xml?token=fixture-secret")!
        await queue.enqueue(feedURL: feed, error: PodcastParserError.couldNotLoad(feed, statusCode: 401))
        let diagnostic = await queue.diagnosticSummary(for: feed)
        XCTAssertNotNil(diagnostic)
        XCTAssertFalse(diagnostic?.contains("fixture-secret") == true)
        let pending = await queue.hasPendingImport(for: feed)
        XCTAssertTrue(pending)
    }

    func testCancelledAttemptDoesNotErasePendingContinuation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "PodcastRetryQueueTests/\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = PodcastEpisodeImportRetryQueue(storageURL: directory.appendingPathComponent("retries.json"))
        let feed = URL(string: "https://example.com/feed.xml")!
        let continuation = URL(string: "https://example.com/feed.xml?page=2")!
        await queue.checkpoint(feedURL: feed, resumeURL: continuation)
        await queue.enqueue(feedURL: feed, error: CancellationError())
        let saved = await queue.pendingResumeURL(for: feed)
        XCTAssertEqual(saved, continuation)
    }

}
