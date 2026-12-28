import XCTest
@testable import UpNext

final class DailyFeedCheckTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func hoursAgo(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3_600) }

    func testFeedIsDueOnceItsLastSuccessIsNearlyADayOld() {
        typealias Priority = PodcastBackgroundRefreshPriority
        XCTAssertTrue(Priority.isDailyCheckDue(lastSuccess: nil, lastAttempt: nil, now: now))
        XCTAssertTrue(Priority.isDailyCheckDue(lastSuccess: hoursAgo(21), lastAttempt: hoursAgo(21), now: now))
        XCTAssertFalse(Priority.isDailyCheckDue(lastSuccess: hoursAgo(2), lastAttempt: hoursAgo(2), now: now))
        // A failing feed must not claim a slot in every run.
        XCTAssertFalse(Priority.isDailyCheckDue(lastSuccess: hoursAgo(90), lastAttempt: hoursAgo(1), now: now))
        XCTAssertTrue(Priority.isDailyCheckDue(lastSuccess: hoursAgo(90), lastAttempt: hoursAgo(5), now: now))
    }

    func testDueFeedsAndUrgentFeedsShareEveryRun() {
        XCTAssertEqual(PodcastBackgroundRefreshPriority.alternating([1, 2, 3, 4], [10, 20]), [1, 10, 2, 20, 3, 4])
        XCTAssertEqual(PodcastBackgroundRefreshPriority.alternating([], [10, 20]), [10, 20])
    }
}
