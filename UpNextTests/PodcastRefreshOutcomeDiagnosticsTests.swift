import XCTest
@testable import UpNext

final class PodcastRefreshOutcomeDiagnosticsTests: XCTestCase {
    func testImportOutcomeSurvivesValidatorInvalidation() async {
        let url = URL(string: "https://example.com/\(UUID().uuidString)/feed.xml")!
        let store = PodcastHTTPValidatorStore()
        await store.recordRefreshOutcome(for: url, profile: nil, outcome: "partial", skipReason: "page_limit")
        await store.invalidate(for: url, profile: nil)
        let partial = await store.refreshOutcome(for: url, profile: nil)
        XCTAssertEqual(partial, "Import incomplete — page limit")
        await store.recordRefreshOutcome(for: url, profile: nil, outcome: "unchanged", skipReason: "http_304")
        let unchanged = await store.refreshOutcome(for: url, profile: nil)
        XCTAssertEqual(unchanged, "HTTP check unchanged — http 304")
        await store.recordRefreshOutcome(for: url, profile: nil, outcome: "committed")
        let committed = await store.refreshOutcome(for: url, profile: nil)
        XCTAssertEqual(committed, "Feed imported")
    }

    func testDiagnosticsRejectServerTextAndCredentialBearingReasons() async {
        let url = URL(string: "https://example.com/\(UUID().uuidString)/feed.xml")!
        let store = PodcastHTTPValidatorStore()
        await store.recordRefreshOutcome(
            for: url, profile: nil, outcome: "failed",
            skipReason: "https://user:secret@example.com/feed?token=private"
        )
        let outcome = await store.refreshOutcome(for: url, profile: nil)
        XCTAssertEqual(outcome, "Refresh failed")
    }
}
