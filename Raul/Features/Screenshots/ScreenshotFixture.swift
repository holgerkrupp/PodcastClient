#if SCREENSHOT_MODE
import Foundation

struct ScreenshotFixture: Decodable, Equatable {
    struct Chapter: Decodable, Equatable {
        var title: String
        var startSeconds: Double
        /// Switched off, so playback skips it.
        var skipped: Bool?
    }

    struct TranscriptLine: Decodable, Equatable {
        var speaker: String?
        var text: String
        var startSeconds: Double
        var endSeconds: Double
    }

    struct Episode: Decodable, Equatable {
        var id: String
        var title: String
        var summary: String
        /// The episode's own cover; without it the podcast's cover is shown.
        var artworkFile: String?
        var durationSeconds: Double
        /// Relative to launch time, so "2 days ago" labels stay the same on every run.
        var ageHours: Double
        var inbox: Bool?
        var queuePosition: Int?
        var playPositionSeconds: Double?
        var current: Bool?
        var downloaded: Bool?
        var chapters: [Chapter]?
        var transcript: [TranscriptLine]?
    }

    struct Podcast: Decodable, Equatable {
        var id: String
        var title: String
        var author: String
        var summary: String
        var artworkFile: String
        var episodes: [Episode]
    }

    var locale: String
    var podcasts: [Podcast]

    /// Accepts ScreenshotTool's staged directory (`fixture.json`) and the checked-in tree
    /// (`<locale>/library.json`). Media paths are relative to `directory` in both layouts.
    static func load(from directory: URL, locale: String) throws -> ScreenshotFixture {
        let staged = directory.appending(path: "fixture.json")
        let url = FileManager.default.fileExists(atPath: staged.path)
            ? staged
            : directory.appending(path: "\(locale)/library.json")
        let fixture: ScreenshotFixture
        do {
            fixture = try JSONDecoder().decode(ScreenshotFixture.self, from: Data(contentsOf: url))
        } catch {
            throw ScreenshotError.invalidFixture("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        guard fixture.locale == locale else {
            throw ScreenshotError.invalidFixture("fixture is for '\(fixture.locale)', requested '\(locale)'")
        }
        for podcast in fixture.podcasts {
            _ = try mediaURL(podcast.artworkFile, in: directory)
            for file in podcast.episodes.compactMap(\.artworkFile) {
                _ = try mediaURL(file, in: directory)
            }
        }
        guard fixture.podcasts.flatMap(\.episodes).filter({ $0.current == true }).count == 1 else {
            throw ScreenshotError.invalidFixture("exactly one episode must be marked current")
        }
        return fixture
    }

    static func mediaURL(_ relativePath: String, in directory: URL) throws -> URL {
        let url = directory.appending(path: relativePath).standardizedFileURL
        guard relativePath.split(separator: "/").contains("..") == false,
              relativePath.hasPrefix("/") == false,
              FileManager.default.fileExists(atPath: url.path) else {
            throw ScreenshotError.invalidFixture("missing or unsafe media '\(relativePath)'")
        }
        return url
    }
}
#endif
