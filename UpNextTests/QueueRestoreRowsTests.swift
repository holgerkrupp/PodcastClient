import XCTest
@testable import UpNext

final class QueueRestoreRowsTests: XCTestCase {
    private func member(_ id: String, local: Bool) -> PlaylistRestoreMember {
        PlaylistRestoreMember(id: id, localKey: local ? id : nil)
    }

    func testSavedRowsStillRepresentAnUnresolvedEmptyQueueAfterFirstRestoreSettles() {
        XCTAssertTrue(QueueRestoreRows.showsSavedMembers(isRestoring: true, localCount: nil))
        XCTAssertTrue(QueueRestoreRows.showsSavedMembers(isRestoring: true, localCount: 2))
        XCTAssertTrue(QueueRestoreRows.showsSavedMembers(isRestoring: false, localCount: 0))
        XCTAssertFalse(QueueRestoreRows.showsSavedMembers(isRestoring: false, localCount: 2))
        XCTAssertFalse(QueueRestoreRows.showsSavedMembers(isRestoring: false, localCount: nil))
    }

    func testAnEmptyProjectionWaitsForItsSavedMembershipRead() {
        XCTAssertTrue(QueueRestoreRows.isCheckingEmptyPlaylist(localCount: 0, hasCheckedMembers: false))
        XCTAssertFalse(QueueRestoreRows.isCheckingEmptyPlaylist(localCount: 0, hasCheckedMembers: true))
        XCTAssertFalse(QueueRestoreRows.isCheckingEmptyPlaylist(localCount: 3, hasCheckedMembers: false))
    }

    func testPlaceholdersKeepSavedOrderBetweenLocalRows() {
        let rows = QueueRestoreRows.merge(
            localKeys: ["b", "d", "new"],
            members: [
                member("a", local: false), member("b", local: true),
                member("c", local: false), member("d", local: true),
                member("e", local: false)
            ]
        )
        XCTAssertEqual(rows, [
            .placeholder(member("a", local: false)), .local(0),
            .placeholder(member("c", local: false)), .local(1),
            .placeholder(member("e", local: false)), .local(2)
        ])
    }

    func testStaleFactsNeverDropOrDuplicateLocalRows() {
        // "a" was removed since the facts were read, "b" has arrived since.
        let rows = QueueRestoreRows.merge(
            localKeys: ["c", "b"],
            members: [member("a", local: true), member("b", local: false), member("c", local: true)]
        )
        XCTAssertEqual(rows, [.local(0), .local(1)])
    }

    func testMovesAreTranslatedToLocalOffsets() {
        let rows: [QueueRestoreRow] = [
            .local(0), .placeholder(member("p", local: false)), .local(1), .local(2)
        ]
        let move = QueueRestoreRows.localMove(rows, from: 3, to: 1)
        XCTAssertEqual(move?.source, 2)
        XCTAssertEqual(move?.destination, 1)
        XCTAssertEqual(QueueRestoreRows.localMove(rows, from: 0, to: 4)?.destination, 3)
        XCTAssertNil(QueueRestoreRows.localMove(rows, from: 1, to: 0))
    }
}
