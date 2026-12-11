import UIKit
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

    func testStoredCoverServesSmallerRequestsWithoutNetwork() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/\(UUID().uuidString).jpg"))
        let data = try XCTUnwrap(Self.coverData(side: 512))
        await ArtworkDiskCache.shared.store(data, for: url, variant: .image(maxPixelSize: 512))

        let image = await ImageLoaderAndCache.loadPersistedUIImage(from: url, maxPixelSize: 256)

        XCTAssertEqual(image?.cgImage?.width, 256)
    }

    func testStoredProtectedCoverIsScopedToItsProfile() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/\(UUID().uuidString).jpg"))
        let data = try XCTUnwrap(Self.coverData(side: 64))
        await ArtworkDiskCache.shared.store(data, for: url, variant: .image(maxPixelSize: 512), profileID: "private")

        let anonymous = await ImageLoaderAndCache.loadPersistedUIImage(from: url, maxPixelSize: 512)
        let owner = await ImageLoaderAndCache.loadPersistedUIImage(from: url, maxPixelSize: 512, profileID: "private")

        XCTAssertNil(anonymous)
        XCTAssertNotNil(owner)
    }

    func testPublicFeedProfileUsesThePublicArtworkCache() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/feed.xml"))

        XCTAssertNil(SharedImageRepository.artworkProfile(.make(for: url, kind: .publicFeed)))
        XCTAssertNotNil(SharedImageRepository.artworkProfile(.make(for: url, kind: .privateURL)))
    }

    private static func coverData(side: CGFloat) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
            .jpegData(withCompressionQuality: 0.8) { context in
                UIColor.orange.setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
    }
}
