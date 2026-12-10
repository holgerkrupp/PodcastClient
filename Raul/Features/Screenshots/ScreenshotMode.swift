// Screenshot-only code (ScreenshotTool contract v1, #557). Everything in this folder is compiled
// only in the `Screenshots` build configuration. See `.screenshots/README.md`.
#if SCREENSHOT_MODE
import Foundation
import SwiftUI

enum ScreenshotMode {
    static let launchArgument = "-screenshot-mode"

    /// Simulator only: a screenshot build on a device behaves like the normal app.
    static var isRequested: Bool {
#if targetEnvironment(simulator)
        CommandLine.arguments.contains(launchArgument)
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
            "Unknown screenshot scenario '\(id)'. Known: \(ScreenshotScenario.allCases.map(\.rawValue).joined(separator: ", "))."
        case .unsupportedContractVersion(let version): "Unsupported screenshot contract version '\(version)'."
        case .missingEnvironment(let key): "Missing environment value \(key)."
        case .invalidFixture(let reason): "Invalid screenshot fixture: \(reason)"
        }
    }
}

enum ScreenshotScenario: String, CaseIterable {
    case inbox
    case queue
    case player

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
        scenario = try ScreenshotScenario(id: try value("SCREENSHOT_SCENARIO_ID"))
        locale = try value("SCREENSHOT_LOCALE")
        fixtureDirectory = URL(fileURLWithPath: try value("SCREENSHOT_FIXTURE_DIR"), isDirectory: true)
    }
}
#endif
