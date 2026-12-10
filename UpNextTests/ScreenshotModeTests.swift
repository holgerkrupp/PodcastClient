#if SCREENSHOT_MODE
import Foundation
import SwiftData
import Testing
@testable import UpNext

@MainActor
@Suite(.serialized)
struct ScreenshotModeTests {
    nonisolated static let locales = ["en-US", "de-DE", "fr-FR"]

    static var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".screenshots/fixtures", directoryHint: .isDirectory)
    }

    @Test func unknownScenarioFails() {
        #expect(throws: ScreenshotError.unknownScenario("home")) { try ScreenshotScenario(id: "home") }
        #expect(throws: ScreenshotError.unknownScenario("home")) {
            try ScreenshotRequest(environment: ["SCREENSHOT_SCENARIO_ID": "home"])
        }
        #expect(throws: ScreenshotError.unsupportedContractVersion("2")) {
            try ScreenshotRequest(environment: ["SCREENSHOT_CONTRACT_VERSION": "2"])
        }
    }

    @Test func entryPointChoosesTheScreen() throws {
        let environment = ["SCREENSHOT_SCENARIO_ID": "chapters-wide", "SCREENSHOT_ENTRY_POINT": "player-chapters",
                           "SCREENSHOT_LOCALE": "en-US", "SCREENSHOT_FIXTURE_DIR": "/tmp"]
        #expect(try ScreenshotRequest(environment: environment).scenario == .playerChapters)
        #expect(throws: ScreenshotError.unknownScenario("chapters-wide")) {
            try ScreenshotRequest(environment: environment.filter { $0.key != "SCREENSHOT_ENTRY_POINT" })
        }
    }

    /// ScreenshotTool offers exactly the entry points the manifest declares.
    @Test func manifestDeclaresTheScreensThisBuildHas() throws {
        struct Manifest: Decodable {
            struct EntryPoint: Decodable { var id: String }
            struct Scenario: Decodable {
                struct Readiness: Decodable { var accessibilityIdentifier: String }
                var entryPoint: String
                var readiness: Readiness
            }
            var entryPoints: [EntryPoint]
            var scenarios: [Scenario]
        }
        let url = Self.fixtures.deletingLastPathComponent().appending(path: "manifest.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        #expect(Set(manifest.entryPoints.map(\.id)) == Set(ScreenshotScenario.allCases.map(\.rawValue)))
        for scenario in manifest.scenarios {
            #expect(scenario.readiness.accessibilityIdentifier == "screenshot.ready.\(scenario.entryPoint)")
        }
    }

    @Test func missingFixtureFails() {
        #expect(throws: ScreenshotError.self) { try ScreenshotFixture.load(from: Self.fixtures, locale: "it-IT") }
    }

    @Test(arguments: locales)
    func localeProducesTheSameLibraryEveryTime(locale: String) throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func snapshot() throws -> [String] {
            let fixture = try ScreenshotFixture.load(from: Self.fixtures, locale: locale)
            let library = try ScreenshotStore.build(fixture: fixture, directory: Self.fixtures, now: now)
            let episodes = try library.runtime.mainContext.fetch(
                FetchDescriptor<Episode>(sortBy: [SortDescriptor(\.guid)]))
            return episodes.map { episode in
                [episode.podcast?.title ?? "", episode.title, "\(episode.publishDate?.timeIntervalSince1970 ?? 0)",
                 "\(episode.metaData?.isInbox == true)", "\(episode.playlist?.first?.order ?? -1)",
                 "\(episode.chapters?.count ?? 0)", "\(episode.transcriptLines?.count ?? 0)", "\(episode.metaData?.playPosition ?? 0)"].joined(separator: "|")
            }
        }
        let first = try snapshot()
        #expect(first.count == 9)
        #expect(try snapshot() == first)
    }

    @Test func localesHaveDistinctContent() throws {
        let titles = try Self.locales.map { locale in
            Set(try ScreenshotFixture.load(from: Self.fixtures, locale: locale)
                .podcasts.flatMap { [$0.title] + $0.episodes.map(\.title) })
        }
        #expect(titles[0].isDisjoint(with: titles[1]))
        #expect(titles[0].isDisjoint(with: titles[2]))
        #expect(titles[1].isDisjoint(with: titles[2]))
    }

    /// The user's library lives in the normal app's container and App Group. This build can
    /// reach neither, and the fixture stores never touch disk.
    @Test func screenshotBuildCannotReachTheNormalStore() throws {
        #expect(Bundle.main.bundleIdentifier?.hasSuffix(".screenshots") == true)
        #expect(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ModelContainerManager.appGroupID) == nil)
        let fixture = try ScreenshotFixture.load(from: Self.fixtures, locale: "en-US")
        let library = try ScreenshotStore.build(fixture: fixture, directory: Self.fixtures)
        for container in [library.runtime, library.userState] {
            #expect(container.configurations.isEmpty == false)
            let onDisk = container.configurations.filter { $0.isStoredInMemoryOnly == false }
            #expect(onDisk.isEmpty)
        }
    }

    @Test func networkRequestsFailAndAreCounted() async {
        ScreenshotNetworkBlocker.install()
        let sessions = [URLSession.shared,
                        URLSession(configuration: .default),
                        URLSession(configuration: .ephemeral)]
        for session in sessions {
            let before = ScreenshotNetworkBlocker.blockedRequestCount
            await #expect(throws: URLError.self) {
                _ = try await session.data(from: URL(string: "https://example.com/feed.xml")!)
            }
            #expect(ScreenshotNetworkBlocker.blockedRequestCount == before + 1)
        }
    }
}
#endif
