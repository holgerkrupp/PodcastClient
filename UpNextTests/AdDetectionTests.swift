import XCTest
@testable import UpNext

final class AdDetectionTests: XCTestCase {
    func testSentencesSplitAtPunctuationAndLongPauses() {
        let words = [
            word("Hello", 0, 0.4), word("there.", 0.4, 0.9),
            word("This", 1.0, 1.3), word("is", 1.3, 1.5),
            word("brought", 3.0, 3.4), word("to", 3.4, 3.5), word("you", 3.5, 3.8)
        ]

        let sentences = AdSentenceBuilder.sentences(from: words)

        XCTAssertEqual(sentences.map(\.text), ["Hello there.", "This is", "brought to you"])
        XCTAssertEqual(sentences[2].start, 3.0)
        XCTAssertEqual(sentences[2].end, 3.8)
    }

    func testWordsComeFromTimedSpans() {
        let words = EpisodeAdDetection.words(
            text: "Grüße euch",
            start: 10,
            end: 12,
            spans: [
                TranscriptTimedSpan(location: 0, length: 5, startTime: 10.1, endTime: 10.6),
                TranscriptTimedSpan(location: 6, length: 4, startTime: 10.7, endTime: 11.2),
                TranscriptTimedSpan(location: 8, length: 40, startTime: 11.3, endTime: 11.9)
            ]
        )

        XCTAssertEqual(words, [word("Grüße", 10.1, 10.6), word("euch", 10.7, 11.2)])
    }

    func testWindowsCoverEverySentenceAndOverlap() {
        let sentences = (0..<200).map { index in
            AdSentence(text: String(repeating: "x", count: 100), start: Double(index), end: Double(index) + 0.9)
        }

        let windows = AdBreakFinder.windows(for: sentences)

        XCTAssertGreaterThan(windows.count, 1)
        XCTAssertEqual(windows.first?.lowerBound, 0)
        XCTAssertEqual(windows.last?.upperBound, 200)
        for (left, right) in zip(windows, windows.dropFirst()) {
            XCTAssertLessThan(right.lowerBound, left.upperBound)
        }
    }

    func testFinderReportsBreakAndTrimsHostLeadIn() async throws {
        let sentences = makeSentences(count: 40)
        let classifier = StubClassifier(ad: 10...16, showTalk: ["s10"], confirms: true)

        let found = try await AdBreakFinder.find(in: sentences, classifier: classifier)

        XCTAssertEqual(found, [AdBreakCandidate(sentences: 11...16, isConfident: true)])
    }

    func testFinderDropsImplausiblyLongBreaks() async throws {
        let sentences = makeSentences(count: 40, secondsPerSentence: 30)
        let classifier = StubClassifier(ad: 2...30, showTalk: [], confirms: true)

        let found = try await AdBreakFinder.find(in: sentences, classifier: classifier)

        XCTAssertTrue(found.isEmpty)
    }

    func testUnconfirmedBreakIsKeptButMarked() async throws {
        let sentences = makeSentences(count: 40)
        let classifier = StubClassifier(ad: 10...16, showTalk: [], confirms: false)

        let found = try await AdBreakFinder.find(in: sentences, classifier: classifier)

        XCTAssertEqual(found.map(\.isConfident), [false])
    }

    func testBreakTimesStayInsideTheSurroundingPauses() {
        let sentences = [
            AdSentence(text: "show", start: 0, end: 9.8),
            AdSentence(text: "ad one", start: 10.0, end: 20),
            AdSentence(text: "ad two", start: 20.5, end: 40),
            AdSentence(text: "show again", start: 42, end: 50)
        ]

        let breaks = AdBreakTiming.breaks(
            for: [AdBreakCandidate(sentences: 1...2, isConfident: true)],
            sentences: sentences
        )

        XCTAssertEqual(breaks.count, 1)
        XCTAssertEqual(breaks[0].start, 9.9, accuracy: 0.001)
        XCTAssertEqual(breaks[0].end, 40.3, accuracy: 0.001)
    }

    func testUnconfirmedAdvertisementIsNotSkippedByKeywordRules() {
        let confirmed = Marker(start: 10, title: Marker.advertisementTitle, type: .ai, duration: 30)
        let unconfirmed = Marker(start: 100, title: Marker.unconfirmedAdvertisementTitle, type: .ai, duration: 30)

        _ = ChapterSkipKeywordPolicy.apply(
            [skipKey(keyWord: "advertisement", keyOperator: .Contains)],
            to: [confirmed, unconfirmed]
        )

        XCTAssertFalse(confirmed.shouldPlay)
        XCTAssertTrue(unconfirmed.shouldPlay)
    }

    private func word(_ text: String, _ start: Double, _ end: Double) -> AdTimedWord {
        AdTimedWord(text: text, start: start, end: end)
    }

    private func makeSentences(count: Int, secondsPerSentence: Double = 4) -> [AdSentence] {
        (0..<count).map { index in
            AdSentence(
                text: "s\(index)",
                start: Double(index) * secondsPerSentence,
                end: Double(index) * secondsPerSentence + secondsPerSentence - 0.5
            )
        }
    }

    private struct StubClassifier: AdSentenceClassifying {
        let ad: ClosedRange<Int>
        let showTalk: Set<String>
        let confirms: Bool

        func advertisingRanges(in sentences: [String]) async throws -> [ClosedRange<Int>] {
            let indices = sentences.indices.filter { index in
                Int(sentences[index].dropFirst()).map(ad.contains) ?? false
            }
            guard let first = indices.first, let last = indices.last else { return [] }
            return [first...last]
        }

        func breakBounds(in sentences: [String], around hint: ClosedRange<Int>) async throws -> ClosedRange<Int>? {
            hint
        }

        func isShowTalk(_ sentence: String, followedBy next: String) async throws -> Bool {
            showTalk.contains(sentence)
        }

        func isAdvertising(passage: String) async throws -> Bool {
            confirms
        }
    }
}
