import XCTest
@testable import UpNext

final class GeneratedChapterEngineTests: XCTestCase {
    func testGeneratesSparseEditorialChapters() {
        let proposals = GeneratedChapterEngine.makeProposals(
            editorialCandidates: [
                GeneratedEditorialChapterCandidate(title: "Main topic", start: 600),
                GeneratedEditorialChapterCandidate(title: "Introduction", start: 0),
                GeneratedEditorialChapterCandidate(title: "Too close", start: 700)
            ],
            existingTypes: [],
            audioVariantID: "variant-a"
        )

        XCTAssertEqual(proposals.map(\.title), ["Introduction", "Main topic"])
        XCTAssertEqual(proposals.map(\.audioVariantID), ["variant-a", "variant-a"])
    }

    func testPublisherChaptersRemainAuthoritative() {
        let proposals = GeneratedChapterEngine.makeProposals(
            editorialCandidates: [GeneratedEditorialChapterCandidate(title: "Generated", start: 0)],
            existingTypes: [.podlove],
            audioVariantID: "variant-a"
        )

        XCTAssertTrue(proposals.isEmpty)
    }

    func testLegacyChapterSyncPayloadRemainsDecodable() throws {
        let data = Data(#"[{"duration":5,"startTime":10,"title":"Old chapter"}]"#.utf8)
        let chapters = try JSONDecoder().decode([AIChapterValue].self, from: data)

        XCTAssertEqual(chapters.first?.title, "Old chapter")
        XCTAssertNil(chapters.first?.typeRawValue)
        XCTAssertNil(chapters.first?.analysisVariantID)
    }
}
