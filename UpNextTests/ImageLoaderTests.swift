import XCTest
@testable import UpNext

final class ImageLoaderTests: XCTestCase {
    func testCancelledArtworkWaiterDoesNotRunAfterPermitIsReleased() async throws {
        let limiter = ArtworkLoadConcurrencyLimiter(maximumConcurrentLoads: 1)

        let first = Task {
            try await limiter.withPermit {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        let canceled = Task {
            try await limiter.withPermit {
                XCTFail("A canceled artwork waiter must not start work")
            }
        }
        canceled.cancel()

        do {
            try await canceled.value
            XCTFail("Expected the canceled waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        try await first.value
        try await limiter.withPermit { }
    }
}
