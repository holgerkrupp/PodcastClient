import XCTest
@testable import UpNext

/// A CloudKit import inside the recency window is deferred, not dropped (#441).
final class StoreSplitImportThrottleTests: XCTestCase {
    func testThrottleReportsRemainingTimeAndThenAllows() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNil(ModelContainerManager.userStateImportThrottleRemaining(
            lastImportAt: nil, now: now, minimumInterval: 600
        ))
        XCTAssertEqual(ModelContainerManager.userStateImportThrottleRemaining(
            lastImportAt: now.addingTimeInterval(-60), now: now, minimumInterval: 600
        ), 540)
        XCTAssertNil(ModelContainerManager.userStateImportThrottleRemaining(
            lastImportAt: now.addingTimeInterval(-600), now: now, minimumInterval: 600
        ))
    }
}
