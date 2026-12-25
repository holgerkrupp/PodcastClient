import XCTest

/// ScreenshotTool contract v1. See `.screenshots/README.md`.
final class ScreenshotScenarioTests: XCTestCase {
    @MainActor
    func testCaptureScenario() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let scenario = environment["SCREENSHOT_SCENARIO_ID"] else {
            throw XCTSkip("Set SCREENSHOT_SCENARIO_ID (and the other contract values) to capture.")
        }
        func value(_ key: String) throws -> String {
            try XCTUnwrap(environment[key], "Missing \(key)")
        }
        XCTAssertEqual(try value("SCREENSHOT_CONTRACT_VERSION"), "1", "Unsupported contract version")
        // The screen to open; the scenario ID only names the output.
        let entryPoint = environment["SCREENSHOT_ENTRY_POINT"].flatMap { $0.isEmpty ? nil : $0 } ?? scenario
        let locale = try value("SCREENSHOT_LOCALE")
        let displayClass = try value("SCREENSHOT_DISPLAY_CLASS")
        let orientation = try value("SCREENSHOT_ORIENTATION")

        continueAfterFailure = false
        try capture(
            scenario: scenario,
            entryPoint: entryPoint,
            locale: locale,
            language: try value("SCREENSHOT_APPLE_LANGUAGE"),
            appleLocale: try value("SCREENSHOT_APPLE_LOCALE"),
            displayClass: displayClass,
            orientation: orientation,
            fixtureDirectory: try value("SCREENSHOT_FIXTURE_DIR")
        )
    }

    /// Captures several screens and languages in one test run; used by `.screenshots/capture.py`.
    /// Both lists are comma-separated. A failed screen is reported and the rest still run.
    @MainActor
    func testCaptureMatrix() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let scenarios = environment["SCREENSHOT_MATRIX_SCENARIOS"],
              let locales = environment["SCREENSHOT_MATRIX_LOCALES"] else {
            throw XCTSkip("Set SCREENSHOT_MATRIX_SCENARIOS and SCREENSHOT_MATRIX_LOCALES to capture.")
        }
        let displayClass = try XCTUnwrap(environment["SCREENSHOT_DISPLAY_CLASS"])
        let orientation = environment["SCREENSHOT_ORIENTATION"] ?? "portrait"
        let fixtureDirectory = try XCTUnwrap(environment["SCREENSHOT_FIXTURE_DIR"])
        continueAfterFailure = true
        for locale in locales.split(separator: ",").map(String.init) {
            for scenario in scenarios.split(separator: ",").map(String.init) {
                do {
                    try capture(
                        scenario: scenario,
                        entryPoint: scenario,
                        locale: locale,
                        language: String(locale.prefix(2)),
                        appleLocale: locale.replacing("-", with: "_"),
                        displayClass: displayClass,
                        orientation: orientation,
                        fixtureDirectory: fixtureDirectory
                    )
                } catch {
                    XCTFail("\(locale) \(scenario): \(error)")
                }
            }
        }
    }

    @MainActor
    private func capture(scenario: String, entryPoint: String, locale: String, language: String, appleLocale: String,
                         displayClass: String, orientation: String, fixtureDirectory: String) throws {
        XCUIDevice.shared.orientation = orientation == "landscape" ? .landscapeLeft : .portrait
        let app = ScreenshotApp.launch(
            scenario: scenario,
            entryPoint: entryPoint,
            locale: locale,
            language: language,
            appleLocale: appleLocale,
            fixtureDirectory: fixtureDirectory
        )

        _ = try ScreenshotApp.waitForReadiness(of: entryPoint, in: app)
        // The marker withdraws while late rows still load their artwork, so check it a second time.
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "late rows")], timeout: 3)
        let marker = try ScreenshotApp.waitForReadiness(of: entryPoint, in: app)
        let screenshot = try ScreenshotApp.stableScreenshot()
        XCTAssertEqual(marker.value as? String, "network=0", "The app attempted network requests")

        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "screenshot--\(scenario)--\(locale)--\(displayClass)--\(orientation)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
enum ScreenshotApp {
    static func launch(scenario: String, entryPoint: String, locale: String, language: String, appleLocale: String,
                       fixtureDirectory: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-mode", "-AppleLanguages", "(\(language))", "-AppleLocale", appleLocale]
        app.launchEnvironment = [
            "SCREENSHOT_CONTRACT_VERSION": "1",
            "SCREENSHOT_SCENARIO_ID": scenario,
            "SCREENSHOT_ENTRY_POINT": entryPoint,
            "SCREENSHOT_LOCALE": locale,
            "SCREENSHOT_FIXTURE_DIR": fixtureDirectory,
        ]
        app.launch()
        return app
    }

    static func waitForReadiness(of scenario: String, in app: XCUIApplication, timeout: TimeInterval = 30) throws -> XCUIElement {
        let marker = app.descendants(matching: .any)["screenshot.ready.\(scenario)"]
        let error = app.descendants(matching: .any)["screenshot.error"]
        let found = expectation(timeout: timeout) { marker.exists || error.exists }
        if error.exists {
            throw Failure("Screenshot mode failed: \(error.label)")
        }
        guard found, marker.exists else {
            throw Failure("'screenshot.ready.\(scenario)' did not appear within \(Int(timeout)) s.\n\(app.debugDescription)")
        }
        return marker
    }

    /// Readiness says the content exists; this waits until presentation animations and artwork
    /// have settled, i.e. two consecutive frames are identical.
    static func stableScreenshot(timeout: TimeInterval = 20) throws -> XCUIScreenshot {
        var previous = XCUIScreen.main.screenshot()
        var identicalFrames = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "next frame")], timeout: 0.5)
            let next = XCUIScreen.main.screenshot()
            identicalFrames = next.pngRepresentation == previous.pngRepresentation ? identicalFrames + 1 : 0
            previous = next
            if identicalFrames == 2 { return next }
        }
        throw Failure("The screen did not stop changing within \(Int(timeout)) s.")
    }

    private static func expectation(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "poll")], timeout: 0.2)
        }
        return condition()
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
