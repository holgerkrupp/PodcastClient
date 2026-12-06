import XCTest
@testable import UpNext

final class WatchSyncTransferPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Progress throttling

    func testProgressPushesAreCoalescedWithinInterval() {
        var throttle = WatchProgressPushThrottle(minimumInterval: 3)
        XCTAssertEqual(throttle.decide(now: t0, force: false), .pushNow)
        throttle.recordPush(at: t0)

        XCTAssertEqual(
            throttle.decide(now: t0.addingTimeInterval(1), force: false),
            .deferUntil(t0.addingTimeInterval(3))
        )
        XCTAssertEqual(throttle.decide(now: t0.addingTimeInterval(3), force: false), .pushNow)
    }

    func testTerminalProgressForcesImmediateFlush() {
        var throttle = WatchProgressPushThrottle(minimumInterval: 3)
        throttle.recordPush(at: t0)
        XCTAssertEqual(throttle.decide(now: t0.addingTimeInterval(0.2), force: true), .pushNow)
    }

    func testManyProgressTicksYieldBoundedPushes() {
        var throttle = WatchProgressPushThrottle(minimumInterval: 3)
        var pushes = 0
        // 100 one-percent ticks over 30 s.
        for tick in 0..<100 {
            let now = t0.addingTimeInterval(Double(tick) * 0.3)
            if throttle.decide(now: now, force: false) == .pushNow {
                throttle.recordPush(at: now)
                pushes += 1
            }
        }
        XCTAssertLessThanOrEqual(pushes, 11)
        XCTAssertGreaterThanOrEqual(pushes, 9)
    }

    // MARK: - Transfer identity, dedupe and stall recovery

    private func info(_ id: String?, queued: TimeInterval?, progress: Double) -> WatchOutstandingTransferInfo {
        WatchOutstandingTransferInfo(episodeID: id, queuedAt: queued, fractionCompleted: progress)
    }

    func testRestartedTransferHasDistinctIdentity() {
        XCTAssertNotEqual(
            WatchTransferIdentity.key(episodeID: "a", queuedAt: 1),
            WatchTransferIdentity.key(episodeID: "a", queuedAt: 2)
        )
    }

    func testDuplicateTransfersForSameEpisodeKeepMostAdvanced() {
        var tracker = WatchTransferStallTracker()
        let now = t0.timeIntervalSince1970
        let plan = WatchTransferReconciler.plan(
            transfers: [
                info("a", queued: now - 10, progress: 0.4),
                info("a", queued: now - 5, progress: 0),
                info("b", queued: now - 5, progress: 0)
            ],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: t0
        )
        XCTAssertEqual(plan.keep, [0, 2])
        XCTAssertEqual(plan.cancel, [1: .duplicate])
    }

    func testLegacyAndOverflowTransfersAreCancelled() {
        var tracker = WatchTransferStallTracker()
        let now = t0.timeIntervalSince1970
        let plan = WatchTransferReconciler.plan(
            transfers: [
                info("legacy", queued: nil, progress: 0.5),
                info("a", queued: now, progress: 0),
                info("b", queued: now, progress: 0),
                info("c", queued: now, progress: 0)
            ],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: t0
        )
        XCTAssertEqual(plan.keep, [1, 2])
        XCTAssertEqual(plan.cancel, [0: .legacy, 3: .overflow])
    }

    func testTransferWithoutEpisodeIDIsLeftAlone() {
        var tracker = WatchTransferStallTracker()
        let plan = WatchTransferReconciler.plan(
            transfers: [info(nil, queued: 1, progress: 0)],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: t0
        )
        XCTAssertTrue(plan.keep.isEmpty)
        XCTAssertTrue(plan.cancel.isEmpty)
    }

    func testNonzeroStalledTransferIsCancelledForRecovery() {
        var tracker = WatchTransferStallTracker()
        let queued = t0.timeIntervalSince1970
        let transfer = [info("a", queued: queued, progress: 0.1)]

        // Observed at 10 %, then never advances.
        var plan = WatchTransferReconciler.plan(transfers: transfer, tracker: &tracker, maximumOutstanding: 2, now: t0)
        XCTAssertEqual(plan.keep, [0])

        plan = WatchTransferReconciler.plan(
            transfers: transfer, tracker: &tracker, maximumOutstanding: 2,
            now: t0.addingTimeInterval(200)
        )
        XCTAssertEqual(plan.keep, [0], "not stalled before the nonzero timeout")

        plan = WatchTransferReconciler.plan(
            transfers: transfer, tracker: &tracker, maximumOutstanding: 2,
            now: t0.addingTimeInterval(301)
        )
        XCTAssertEqual(plan.cancel, [0: .stalled])
    }

    func testHealthySlowTransferIsNeverCancelled() {
        var tracker = WatchTransferStallTracker()
        let queued = t0.timeIntervalSince1970
        // Advances 1 % every 4 minutes for an hour.
        for step in 0..<15 {
            let now = t0.addingTimeInterval(Double(step) * 240)
            let plan = WatchTransferReconciler.plan(
                transfers: [info("slow", queued: queued, progress: 0.01 * Double(step + 1))],
                tracker: &tracker,
                maximumOutstanding: 2,
                now: now
            )
            XCTAssertEqual(plan.keep, [0], "step \(step)")
        }
    }

    func testWaitingTransferIsNotStalledWhileAnotherIsMoving() {
        var tracker = WatchTransferStallTracker()
        let queued = t0.timeIntervalSince1970
        for step in 0..<10 {
            let now = t0.addingTimeInterval(Double(step) * 60)
            let plan = WatchTransferReconciler.plan(
                transfers: [
                    info("moving", queued: queued, progress: 0.05 * Double(step + 1)),
                    info("waiting", queued: queued, progress: 0)
                ],
                tracker: &tracker,
                maximumOutstanding: 2,
                now: now
            )
            XCTAssertEqual(plan.keep, [0, 1], "step \(step)")
        }
    }

    func testZeroProgressTransferStallsAfterQueueTimeout() {
        var tracker = WatchTransferStallTracker()
        let queued = t0.timeIntervalSince1970 - 121
        let plan = WatchTransferReconciler.plan(
            transfers: [info("a", queued: queued, progress: 0)],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: t0
        )
        XCTAssertEqual(plan.cancel, [0: .stalled])
    }

    func testFirstSightingOfMovedTransferGetsFreshWindow() {
        // After a relaunch the tracker has no history; a transfer queued long
        // ago at 50 % must not be cancelled immediately.
        var tracker = WatchTransferStallTracker()
        let plan = WatchTransferReconciler.plan(
            transfers: [info("a", queued: t0.timeIntervalSince1970 - 3_600, progress: 0.5)],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: t0
        )
        XCTAssertEqual(plan.keep, [0])
    }

    func testStallRecoveryIsBounded() {
        var tracker = WatchTransferStallTracker()
        tracker.maximumRecoveriesPerEpisode = 2
        XCTAssertTrue(tracker.recordRecovery(episodeID: "a"))
        XCTAssertFalse(tracker.recordRecovery(episodeID: "a"))
        XCTAssertFalse(tracker.allowsAutomaticRetry(episodeID: "a"))

        // Exhausted: a stalled restart is left to WatchConnectivity.
        let plan = WatchTransferReconciler.plan(
            transfers: [info("a", queued: t0.timeIntervalSince1970 - 500, progress: 0)],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: t0
        )
        XCTAssertEqual(plan.keep, [0])

        tracker.resetRecoveries(episodeID: "a")
        XCTAssertTrue(tracker.allowsAutomaticRetry(episodeID: "a"))
    }

    func testInterruptedThenRestartedTransferIsTrackedIndependently() {
        var tracker = WatchTransferStallTracker()
        let firstQueued = t0.timeIntervalSince1970
        let firstKey = WatchTransferIdentity.key(episodeID: "a", queuedAt: firstQueued)
        tracker.observe(transferKey: firstKey, progress: 0.6, queuedAt: firstQueued, now: t0)

        // Interrupted: the first transfer disappears; a restart starts at 0.
        let restartQueued = firstQueued + 400
        let restartTime = t0.addingTimeInterval(400)
        let plan = WatchTransferReconciler.plan(
            transfers: [info("a", queued: restartQueued, progress: 0)],
            tracker: &tracker,
            maximumOutstanding: 2,
            now: restartTime
        )
        XCTAssertEqual(plan.keep, [0], "restart must not inherit the old transfer's stale clock")
        tracker.prune(keeping: [WatchTransferIdentity.key(episodeID: "a", queuedAt: restartQueued)])
        XCTAssertNil(tracker.records[firstKey])
    }

    // MARK: - Watch-side request dedupe

    func testFallbackRequestIsNotRepeatedOnEverySnapshot() {
        var ledger = WatchFallbackRequestLedger(cooldown: 300)
        XCTAssertTrue(ledger.shouldRequest(episodeID: "a", now: t0))
        for second in 1..<300 {
            XCTAssertFalse(ledger.shouldRequest(episodeID: "a", now: t0.addingTimeInterval(Double(second))))
        }
        XCTAssertTrue(ledger.shouldRequest(episodeID: "a", now: t0.addingTimeInterval(301)))
        XCTAssertTrue(ledger.shouldRequest(episodeID: "b", now: t0.addingTimeInterval(301)))
    }

    func testUserInitiatedOrClearedRequestBypassesCooldown() {
        var ledger = WatchFallbackRequestLedger(cooldown: 300)
        XCTAssertTrue(ledger.shouldRequest(episodeID: "a", now: t0))
        XCTAssertTrue(ledger.shouldRequest(episodeID: "a", now: t0.addingTimeInterval(1), force: true))
        ledger.clear(episodeID: "a")
        XCTAssertTrue(ledger.shouldRequest(episodeID: "a", now: t0.addingTimeInterval(2)))
    }

    // MARK: - Log redaction

    private let secretFragments = ["s3cr3t-user", "hunter2", "tok-ABC123", "private-path-xyz", "frag-9"]
    private var authenticatedURL: String {
        "https://s3cr3t-user:hunter2@feeds.example.com/private-path-xyz/episode.mp3?token=tok-ABC123#frag-9"
    }

    func testDiagnosticIDIsStableOpaqueAndDistinct() {
        let id = WatchSyncLogRedaction.diagnosticID(for: authenticatedURL)
        XCTAssertEqual(id, WatchSyncLogRedaction.diagnosticID(for: authenticatedURL))
        XCTAssertNotEqual(id, WatchSyncLogRedaction.diagnosticID(for: authenticatedURL + "x"))
        XCTAssertTrue(id.hasPrefix("ep-"))
        XCTAssertEqual(id.count, 15)
        for fragment in secretFragments + ["example.com", "feeds"] {
            XCTAssertFalse(id.contains(fragment), fragment)
        }
        XCTAssertEqual(WatchSyncLogRedaction.diagnosticID(for: nil), "ep-none")
    }

    func testNestedErrorDescriptionPrintsNoSecrets() {
        let inner = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorUserAuthenticationRequired,
            userInfo: [
                NSURLErrorFailingURLStringErrorKey: authenticatedURL,
                NSLocalizedDescriptionKey: "Auth failed for \(authenticatedURL)"
            ]
        )
        let middle = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileNoSuchFileError,
            userInfo: [
                NSFilePathErrorKey: "/var/mobile/Containers/Data/private-path-xyz/episode.mp3",
                NSUnderlyingErrorKey: inner
            ]
        )
        let outer = NSError(
            domain: "WCErrorDomain",
            code: 7_014,
            userInfo: [
                NSLocalizedDescriptionKey: "Transfer of \(authenticatedURL) failed",
                NSUnderlyingErrorKey: middle
            ]
        )

        let described = WatchSyncLogRedaction.describe(outer)
        XCTAssertEqual(
            described,
            "WCErrorDomain#7014<-NSCocoaErrorDomain#4<-NSURLErrorDomain#-1013"
        )
        for fragment in secretFragments + ["/var/mobile", "example.com"] {
            XCTAssertFalse(described.contains(fragment), fragment)
        }
        XCTAssertEqual(WatchSyncLogRedaction.describe(nil), "none")
    }

    func testFileDescriptionOmitsNameAndPath() {
        let url = URL(fileURLWithPath: "/var/mobile/private-path-xyz/episode-abcdef.mp3")
        XCTAssertEqual(WatchSyncLogRedaction.describeFile(url), "file.mp3")
        XCTAssertEqual(WatchSyncLogRedaction.describeFile(URL(fileURLWithPath: "/tmp/x.tok-ABC123")), "file")
        XCTAssertEqual(WatchSyncLogRedaction.describeFile(nil), "file")
    }
}
