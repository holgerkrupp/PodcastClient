import SwiftUI
import XCTest
@testable import UpNext

/// The spoken word used to turn bold. Bold letters are wider, so the text
/// around it moved with every word.
@MainActor
final class SpokenWordHighlightTests: XCTestCase {
    private let segment = TranscriptSegment(
        id: UUID(), speaker: nil,
        text: "Welcome back to the show, today we talk about simple games and the small studios that make them for so many people.",
        startTime: 0, endTime: 10, lineIDs: [], timedSpans: []
    )

    func testHighlightedWordDoesNotMoveTheText() throws {
        let resting = try characterPositions(active: nil)
        XCTAssertGreaterThan(Set(resting.map(\.minY)).count, 2, "The text has to wrap for this check")
        for word in wordRanges {
            let active = TranscriptPlaybackTracker.Active(segmentID: segment.id, location: word.location, length: word.length)
            XCTAssertEqual(try characterPositions(active: active), resting)
        }
    }

    func testHighlightLeavesOutSurroundingSpaces() {
        XCTAssertEqual(SpokenWordHighlight.range(in: "one two three", location: 3, length: 4), NSRange(location: 4, length: 3))
        XCTAssertNil(SpokenWordHighlight.range(in: "one two", location: 3, length: 1))
        XCTAssertNil(SpokenWordHighlight.range(in: "one two", location: 5, length: 9))
    }

    private var wordRanges: [NSRange] {
        segment.text.split(separator: " ").map { NSRange($0.startIndex..<$0.endIndex, in: segment.text) }
    }

    private func characterPositions(active: TranscriptPlaybackTracker.Active?) throws -> [CGRect] {
        let host = UIHostingController(rootView: SelectableTranscriptText(
            segment: segment, active: active, underlineForSearch: false, onSelectionChange: { _ in }
        ).frame(width: 320))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        let textView = try XCTUnwrap(Self.textView(in: host.view))
        return try (0..<segment.text.utf16.count).map {
            textView.caretRect(for: try XCTUnwrap(textView.position(from: textView.beginningOfDocument, offset: $0)))
        }
    }

    private static func textView(in view: UIView) -> UITextView? {
        (view as? UITextView) ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
    }
}
