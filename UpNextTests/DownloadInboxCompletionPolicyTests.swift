import XCTest
@testable import UpNext

final class DownloadInboxCompletionPolicyTests: XCTestCase {
    func testPolicyDefaultsOffAndPersistsLocally() {
        let defaults = UserDefaults.standard
        let key = DownloadInboxCompletionPolicy.userDefaultsKey
        let previous = defaults.object(forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        defaults.removeObject(forKey: key)
        XCTAssertFalse(DownloadInboxCompletionPolicy.removesInboxMembership)

        defaults.set(true, forKey: key)
        XCTAssertTrue(DownloadInboxCompletionPolicy.removesInboxMembership)
    }
}
