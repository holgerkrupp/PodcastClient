import SwiftData
import XCTest
@testable import UpNext

final class SearchMatchingTests: XCTestCase {
    private func matcher(_ query: String) throws -> SearchTextMatcher {
        try XCTUnwrap(SearchTextMatcher(query: query))
    }

    private func highlighted(_ snippet: SearchSnippet) -> [String] {
        let characters = Array(snippet.text)
        return snippet.highlights.map { String(characters[$0]) }
    }

    func testEmptyQueryIsRejected() {
        XCTAssertNil(SearchTextMatcher(query: "  \n "))
    }

    func testGermanSharpSMatchesBothDirections() throws {
        let toSharp = try XCTUnwrap(matcher("strasse").match(in: "Die Straße"))
        XCTAssertEqual(highlighted(toSharp.snippet), ["Straße"])
        let fromSharp = try XCTUnwrap(matcher("straße").match(in: "Die STRASSE"))
        XCTAssertEqual(highlighted(fromSharp.snippet), ["STRASSE"])
    }

    func testDiacriticsAndDecomposedAccents() throws {
        let decomposed = "Cafe\u{301} Mu\u{308}ller"
        XCTAssertTrue(try matcher("café").matches(decomposed))
        let result = try XCTUnwrap(matcher("muller").match(in: decomposed))
        XCTAssertEqual(highlighted(result.snippet), ["Müller"])
        XCTAssertTrue(try matcher("Mu\u{308}ller").matches("Müller"))
    }

    func testTypographicPunctuation() throws {
        let result = try XCTUnwrap(matcher("don't").match(in: "We don’t know"))
        XCTAssertEqual(highlighted(result.snippet), ["don’t"])
    }

    func testQuality() throws {
        let velvet = try matcher("velvet")
        XCTAssertEqual(velvet.match(in: "Velvet")?.quality, .exact)
        XCTAssertEqual(velvet.match(in: "Velvet Underground")?.quality, .prefix)
        XCTAssertEqual(velvet.match(in: "The Velvet")?.quality, .wordPrefix)
        XCTAssertEqual(velvet.match(in: "Redvelvet")?.quality, .substring)
        XCTAssertEqual(velvet.match(in: "Redvelvet and velvet")?.quality, .wordPrefix)
        XCTAssertNil(velvet.match(in: "Silk"))
    }

    func testSnippetWindowHighlightsAllOccurrences() throws {
        let text = String(repeating: "👩‍👩‍👧 filler\n", count: 40)
            + "velvet and\nVELVET "
            + String(repeating: "tail ", count: 80)
        let snippet = try XCTUnwrap(matcher("velvet").match(in: text)).snippet
        XCTAssertTrue(snippet.text.hasPrefix("…"))
        XCTAssertTrue(snippet.text.hasSuffix("…"))
        XCTAssertFalse(snippet.text.contains("\n"))
        XCTAssertLessThanOrEqual(snippet.text.count, 142)
        XCTAssertEqual(highlighted(snippet), ["velvet", "VELVET"])
    }

    func testMarkupOnlyTermsDoNotMatch() throws {
        let html = #"<p class="velvet"><a href="https://example.com/velvet">Silk</a></p>"#
        let visible = SearchTextMatcher.visibleText(fromMarkup: html)
        XCTAssertEqual(visible, "Silk")
        XCTAssertFalse(try matcher("velvet").matches(visible))
    }

    func testEntitiesMatchVisibleText() throws {
        let visible = SearchTextMatcher.visibleText(fromMarkup: "<b>M&uuml;ller</b> &amp; S&ouml;hne")
        XCTAssertEqual(visible, "Müller & Söhne")
        XCTAssertTrue(try matcher("müller & söhne").matches(visible))
        XCTAssertTrue(try matcher("Müller").storeQueryVariants.contains("M&uuml;ller"))
        XCTAssertTrue(try matcher("A & B").storeQueryVariants.contains("A &amp; B"))
    }

    func testStoreVariantsStartWithQueryAndStaySmall() throws {
        let variants = try matcher("Fuß's & Co").storeQueryVariants
        XCTAssertEqual(variants.first, "Fuß's & Co")
        XCTAssertLessThanOrEqual(variants.count, 4)
        XCTAssertTrue(variants.contains("Fuss's & Co"))
    }

    func testPrivateURLsAreRedacted() throws {
        let visible = SearchTextMatcher.visibleText(
            fromMarkup: "Feed: https://example.com/rss?token=sekrit end"
        )
        XCTAssertFalse(visible.contains("sekrit"))
        XCTAssertFalse(try matcher("sekrit").matches("https://example.com/rss?token=sekrit"))
    }

    // MARK: - Assembler

    func testAssemblerDeduplicatesAndIsDeterministic() throws {
        let identifier = try makeIdentifier()
        func podcast(_ key: String) -> SearchPodcastSummary {
            SearchPodcastSummary(persistentID: identifier, key: key, title: key, author: nil, imageURL: nil)
        }
        func episode(_ key: String, _ date: TimeInterval) -> SearchEpisodeSummary {
            SearchEpisodeSummary(
                persistentID: identifier, key: key, title: key,
                publishDate: Date(timeIntervalSince1970: date), url: nil, imageURL: nil
            )
        }
        func evidence(_ id: String, _ field: SearchMatchField) -> SearchEvidence {
            SearchEvidence(
                id: id, field: field, quality: .substring,
                snippet: SearchSnippet(text: id, highlights: [])
            )
        }

        let hits = [
            LibrarySearchHit(podcast: podcast("B"), episode: episode("old", 1), evidence: [evidence("t", .episodeTitle)]),
            LibrarySearchHit(podcast: podcast("B"), episode: episode("new", 2), evidence: [evidence("t", .episodeTitle)]),
            LibrarySearchHit(podcast: podcast("B"), episode: episode("old", 1), evidence: [evidence("n", .showNotes)]),
            LibrarySearchHit(podcast: podcast("B"), episode: episode("old", 1), evidence: [evidence("t", .episodeTitle)]),
            LibrarySearchHit(podcast: podcast("A"), episode: nil, evidence: [evidence("d", .podcastDescription)])
        ]
        var forward = LibrarySearchAssembler()
        forward.add(hits)
        var backward = LibrarySearchAssembler()
        for hit in hits.reversed() {
            backward.add([hit])
        }

        XCTAssertEqual(forward.groups, backward.groups)
        XCTAssertEqual(forward.groups.map(\.id), ["B", "A"])
        XCTAssertEqual(forward.groups[0].episodes.map(\.id), ["new", "old"])
        XCTAssertEqual(forward.groups[0].episodes[1].evidence.map(\.id), ["t", "n"])
    }

    private func makeIdentifier() throws -> PersistentIdentifier {
        let container = try ModelContainer(
            for: SearchMatchingTestRow.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let row = SearchMatchingTestRow()
        context.insert(row)
        try context.save()
        return row.persistentModelID
    }
}

@Model
final class SearchMatchingTestRow {
    var name = ""
    init() {}
}
