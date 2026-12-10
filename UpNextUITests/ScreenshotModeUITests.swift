import XCTest

/// Run from the repository checkout in a simulator, which can read the checked-in fixtures.
final class ScreenshotModeUITests: XCTestCase {
    static var fixtureDirectory: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".screenshots/fixtures").path
    }

    /// Only meaningful in the Screenshots configuration.
    @MainActor
    func testUnknownScenarioShowsErrorInsteadOfTheApp() throws {
        try XCTSkipUnless(isScreenshotBuild, "Requires -configuration Screenshots")
        let app = launch(scenario: "does-not-exist")
        XCTAssertThrowsError(try ScreenshotApp.waitForReadiness(of: "does-not-exist", in: app)) { error in
            XCTAssertTrue("\(error)".contains("Unknown screenshot entry point"), "\(error)")
        }
        XCTAssertEqual(app.tabBars.count, 0)
    }

    /// Run with `-configuration Release`.
    @MainActor
    func testReleaseBuildIgnoresScreenshotArguments() throws {
        try XCTSkipIf(isScreenshotBuild, "Requires -configuration Release")
        let app = launch(scenario: "inbox")
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        // A fresh install of the normal app opens onboarding or its tab bar.
        XCTAssertTrue(app.buttons.firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(app.descendants(matching: .any)["screenshot.ready.inbox"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["screenshot.error"].exists)
        XCTAssertFalse(app.staticTexts["Harbor Lights"].exists, "Fixture content must not be loaded")
    }

    /// UI-test targets inherit the project's compile conditions, so this matches the app's build.
    private var isScreenshotBuild: Bool {
#if SCREENSHOT_MODE
        true
#else
        false
#endif
    }

    @MainActor
    private func launch(scenario: String) -> XCUIApplication {
        ScreenshotApp.launch(scenario: scenario, entryPoint: scenario, locale: "en-US", language: "en", appleLocale: "en_US",
                             fixtureDirectory: Self.fixtureDirectory)
    }
}
