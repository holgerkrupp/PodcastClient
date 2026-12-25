// Screenshot-only code (ScreenshotTool contract v1, #557). Everything in this folder is compiled
// only in the `Screenshots` build configuration. See `.screenshots/README.md`.
#if SCREENSHOT_MODE
import Foundation
import SwiftUI

enum ScreenshotMode {
    static let launchArgument = "-screenshot-mode"

    /// Simulator only: a screenshot build on a device behaves like the normal app.
    /// On a Mac the build shares the machine with the real app, so it must run in its own sandbox
    /// container (`capture.py mac` signs it that way) and cannot reach the real library.
    static var isRequested: Bool {
#if targetEnvironment(simulator)
        CommandLine.arguments.contains(launchArgument)
#elseif os(macOS)
        CommandLine.arguments.contains(launchArgument)
            && ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"]?.hasSuffix(".screenshots") == true
#else
        false
#endif
    }
}

enum ScreenshotError: Error, Equatable, CustomStringConvertible {
    case unknownScenario(String)
    case unsupportedContractVersion(String)
    case missingEnvironment(String)
    case invalidFixture(String)

    var description: String {
        switch self {
        case .unknownScenario(let id):
            "Unknown screenshot entry point '\(id)'. Known: \(ScreenshotScenario.allCases.map(\.rawValue).joined(separator: ", "))."
        case .unsupportedContractVersion(let version): "Unsupported screenshot contract version '\(version)'."
        case .missingEnvironment(let key): "Missing environment value \(key)."
        case .invalidFixture(let reason): "Invalid screenshot fixture: \(reason)"
        }
    }
}

/// A screen this build can open. `.screenshots/manifest.json` declares the same IDs as
/// `entryPoints`; any number of scenarios can use one.
enum ScreenshotScenario: String, CaseIterable {
    case inbox
    case queue
    case library
    case player
    case playerChapters = "player-chapters"
    case playerTranscript = "player-transcript"

    /// The content sits below the fold, so the screen is not ready before it was scrolled into view.
    var needsScroll: Bool { self == .library || self == .playerChapters || self == .playerTranscript }

    /// Raw value of the player's content tab.
    var playerTab: String {
        switch self {
        case .playerChapters: "chapters"
        case .playerTranscript: "transcript"
        default: "shownotes"
        }
    }

    init(id: String) throws {
        guard let scenario = ScreenshotScenario(rawValue: id) else { throw ScreenshotError.unknownScenario(id) }
        self = scenario
    }
}

struct ScreenshotRequest {
    let scenario: ScreenshotScenario
    let locale: String
    let fixtureDirectory: URL

    init(environment: [String: String]) throws {
        func value(_ key: String) throws -> String {
            guard let value = environment[key], value.isEmpty == false else { throw ScreenshotError.missingEnvironment(key) }
            return value
        }
        if let version = environment["SCREENSHOT_CONTRACT_VERSION"], version != "1" {
            throw ScreenshotError.unsupportedContractVersion(version)
        }
        // Without an entry point the scenario ID names the screen.
        let entryPoint = environment["SCREENSHOT_ENTRY_POINT"].flatMap { $0.isEmpty ? nil : $0 }
        scenario = try ScreenshotScenario(id: try entryPoint ?? value("SCREENSHOT_SCENARIO_ID"))
        locale = try value("SCREENSHOT_LOCALE")
        fixtureDirectory = URL(fileURLWithPath: try value("SCREENSHOT_FIXTURE_DIR"), isDirectory: true)
    }
}
#endif
