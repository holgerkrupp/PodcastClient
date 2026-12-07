import XCTest
@testable import UpNext

final class CrashBreadcrumbFileStoreTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "CrashBreadcrumbFileStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        fileURL = directory.appending(path: "Diagnostics/CrashBreadcrumbs.json")
        suiteName = "CrashBreadcrumbFileStoreTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeStore() -> CrashBreadcrumbs {
        CrashBreadcrumbs(
            fileURL: fileURL,
            legacyDefaults: defaults,
            minimumWriteInterval: 0,
            legacyRemovalDelay: 0
        )
    }

    func testPersistsAndReloadsWithoutUsingUserDefaults() throws {
        let store = makeStore()
        store.record("first")
        store.record("second", details: "reason=test")
        store.waitForPersistenceForTesting()

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)))
        XCTAssertNil(defaults.object(forKey: CrashBreadcrumbs.legacyDefaultsKey))

        let reloaded = makeStore()
        reloaded.waitForPersistenceForTesting()
        let events = reloaded.recent(80)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events[0].hasSuffix(" | first"))
        XCTAssertTrue(events[1].hasSuffix(" | second | reason=test"))
    }

    func testRingStaysBoundedOnDiskAndInMemory() throws {
        let store = makeStore()
        for index in 0..<200 { store.record("event-\(index)") }
        store.waitForPersistenceForTesting()
        XCTAssertEqual(store.recent(1_000).count, store.maxEntries)

        let data = try Data(contentsOf: fileURL)
        let file = try JSONDecoder().decode(CrashBreadcrumbs.StoredFile.self, from: data)
        XCTAssertEqual(file.version, CrashBreadcrumbs.StoredFile.currentVersion)
        XCTAssertEqual(file.events.count, store.maxEntries)
        XCTAssertTrue(file.events.last?.hasSuffix("event-199") == true)
        XCTAssertTrue(file.events.first?.hasSuffix("event-120") == true)
    }

    func testMigratesLegacyDefaultsOnceAndRemovesKey() throws {
        defaults.set(["old-1", "old-2"], forKey: CrashBreadcrumbs.legacyDefaultsKey)

        let store = makeStore()
        store.record("new")
        store.waitForPersistenceForTesting()
        // The key removal is queued after the first write.
        store.waitForPersistenceForTesting()

        XCTAssertEqual(store.recent(3).count, 3)
        XCTAssertEqual(Array(store.recent(3).prefix(2)), ["old-1", "old-2"])
        XCTAssertNil(defaults.object(forKey: CrashBreadcrumbs.legacyDefaultsKey))

        let reloaded = makeStore()
        reloaded.waitForPersistenceForTesting()
        XCTAssertEqual(reloaded.recent(80).count, 3)
    }

    func testClearPersistsEmptyRing() throws {
        let store = makeStore()
        store.record("event")
        store.waitForPersistenceForTesting()
        store.clear()
        store.waitForPersistenceForTesting()

        let reloaded = makeStore()
        reloaded.waitForPersistenceForTesting()
        XCTAssertEqual(reloaded.recent(80), [])
    }
}
