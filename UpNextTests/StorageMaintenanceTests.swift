import SwiftData
import XCTest
@testable import UpNext

final class StorageMaintenanceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "StorageMaintenanceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeLibrary(bookmarks: Int) throws -> (URL, ModelContainer) {
        let url = directory.appending(path: "SharedDatabase.sqlite")
        let container = try ModelContainerManager.makeLegacyContainer(storageURL: url)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let image = Data(repeating: 7, count: 100_000)
        for index in 0..<bookmarks {
            context.insert(Bookmark(start: Double(index), title: "\(index)", type: .bookmark, imageData: image))
        }
        try context.save()
        return (url, container)
    }

    private func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.size] as? Int)
    }

    func testPruningKeepsRecentHistoryAndRemovesOldHistory() throws {
        let (_, container) = try makeLibrary(bookmarks: 3)
        let context = ModelContext(container)
        let all = HistoryDescriptor<DefaultHistoryTransaction>()
        let before = try context.fetchHistory(all).count
        XCTAssertGreaterThan(before, 0)

        try LibraryStorageMaintenance.pruneHistory(in: container)
        XCTAssertEqual(try context.fetchHistory(all).count, before)

        let afterRetention = Date.now.addingTimeInterval(LibraryStorageMaintenance.historyRetention + 60)
        try LibraryStorageMaintenance.pruneHistory(in: container, now: afterRetention)
        XCTAssertEqual(try context.fetchHistory(all).count, 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Bookmark>()), 3)
    }

    func testReclaimShrinksTheFileAndKeepsTheData() throws {
        let (url, container) = try makeLibrary(bookmarks: 400)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        // Clearing values frees their pages without removing any row.
        for bookmark in try context.fetch(FetchDescriptor<Bookmark>()) {
            bookmark.imageData = nil
        }
        try context.save()
        _ = StoreWriteAheadLog.trim(storeURL: url, thresholdBytes: 0)

        let outcome = LibraryStorageMaintenance.reclaimFreeSpace(storeURL: url, minimumBytes: 0)
        XCTAssertTrue(outcome == .completed || outcome == .nothingToDo, "\(outcome)")
        XCTAssertLessThan(try fileSize(url), 5_000_000)

        // The connection that stayed open still reads and writes.
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Bookmark>()), 400)
        context.insert(Bookmark(start: 1, title: "after", type: .bookmark))
        try context.save()
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Bookmark>()), 401)
    }

    func testReclaimLeavesASmallAmountOfFreeSpaceAlone() throws {
        let (url, container) = try makeLibrary(bookmarks: 3)
        XCTAssertEqual(LibraryStorageMaintenance.reclaimFreeSpace(storeURL: url), .nothingToDo)
        withExtendedLifetime(container) {}
    }

    func testOnlyOldExportedClipsAreRemoved() throws {
        func file(_ name: String, age: TimeInterval) throws -> URL {
            let url = directory.appending(path: name)
            try Data([1]).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date.now.addingTimeInterval(-age)], ofItemAtPath: url.path
            )
            return url
        }
        let day = ExportedClipCleanup.maximumAge
        let old = try file("\(UUID().uuidString).mp4", age: day + 60)
        let fresh = try file("\(UUID().uuidString).mp4", age: 60)
        let named = try file("holiday.mp4", age: day + 60)
        let audio = try file("\(UUID().uuidString).mp3", age: day + 60)

        XCTAssertEqual(ExportedClipCleanup.removeStaleClips(in: directory), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        for kept in [fresh, named, audio] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), kept.lastPathComponent)
        }
    }
}
