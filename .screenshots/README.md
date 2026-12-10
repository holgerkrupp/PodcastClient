# UpNext App Store screenshots

Input for [ScreenshotTool](https://github.com/holgerkrupp/ScreenshotTool), contract version 1.

## Supported matrix

| Locales | Display classes | Orientation | Scenarios |
| --- | --- | --- | --- |
| en-US, de-DE, fr-FR | iPhone Dynamic Island, medium | portrait | inbox, queue, library, player, chapters, transcript |

iPad is not supported: the app has no native iPad target (`TARGETED_DEVICE_FAMILY` is `1,6`).

## Screens

A scenario in `manifest.json` names an `entryPoint`, the screen the app opens. ScreenshotTool's
screen list edits the scenarios and offers the declared `entryPoints`:

| Entry point | Shows |
| --- | --- |
| `inbox`, `queue`, `library` | The tab; `library` is scrolled to the shows |
| `player` | Full player with show notes |
| `player-chapters` | Chapter list, one sponsor chapter switched off (`skipped` in the fixture) |
| `player-transcript` | Transcript with the current word highlighted (`transcript` in the fixture) |

A new entry point needs a case in `ScreenshotScenario` (`ScreenshotMode.swift`), its route and
readiness identifier `screenshot.ready.<entryPoint>`, and a line in `entryPoints`; a test checks
that the two lists match.

## How it works

- Scheme `UpNext-Screenshots`, build configuration `Screenshots` (compile condition
  `SCREENSHOT_MODE`, bundle identifier `de.holgerkrupp.PodcastClient.screenshots`, no
  entitlements). Debug and Release contain none of the screenshot code.
- With `-screenshot-mode` in a simulator, the app starts from `fixtures/<locale>/library.json`
  with in-memory stores and never runs the normal launch path (CloudKit, feed refresh,
  background tasks). HTTP, HTTPS and WebSocket requests from `URLSession` fail and are
  counted; the capture test fails if the count is not zero. The blocker does not see traffic
  from `WKWebView`, `AVPlayer` or background sessions; the fixtures give them nothing remote.
- Without `-screenshot-mode` this build shows a placeholder only.
- An unknown entry point shows `screenshot.error` and fails the capture.
- Readiness: `screenshot.ready.<entryPoint>`, published after any scrolling the screen needs.

All fixture content and artwork is invented. Episode dates are relative (`ageHours`), so
"yesterday" stays "yesterday". Some app strings are not translated into German or French and
appear in English in those screenshots.

## Capture one screenshot without ScreenshotTool

Use a simulator you can afford to modify. `TEST_RUNNER_` hands each value to the UI test.

```bash
TEST_RUNNER_SCREENSHOT_CONTRACT_VERSION=1 \
TEST_RUNNER_SCREENSHOT_SCENARIO_ID=inbox \
TEST_RUNNER_SCREENSHOT_ENTRY_POINT=inbox \
TEST_RUNNER_SCREENSHOT_LOCALE=en-US \
TEST_RUNNER_SCREENSHOT_APPLE_LANGUAGE=en \
TEST_RUNNER_SCREENSHOT_APPLE_LOCALE=en_US \
TEST_RUNNER_SCREENSHOT_DISPLAY_CLASS=iphone-dynamic-island-medium \
TEST_RUNNER_SCREENSHOT_ORIENTATION=portrait \
TEST_RUNNER_SCREENSHOT_FIXTURE_DIR="$PWD/.screenshots/fixtures" \
xcodebuild test -project "Up Next.xcodeproj" -scheme UpNext-Screenshots \
  -destination "platform=iOS Simulator,name=iPhone 18 Pro" \
  -only-testing:UpNextUITests/ScreenshotScenarioTests/testCaptureScenario \
  -resultBundlePath /tmp/upnext-screenshot.xcresult
```

## Tests

- `UpNextTests/ScreenshotModeTests` and `UpNextUITests/ScreenshotModeUITests`, Screenshots
  configuration.
- Release ignores the screenshot arguments (the other unit tests only compile in Debug, hence
  the exclusion):

```bash
xcodebuild test -project "Up Next.xcodeproj" -scheme UpNext-Screenshots -configuration Release \
  'EXCLUDED_SOURCE_FILE_NAMES=*/UpNextTests/*.swift' \
  -destination "platform=iOS Simulator,name=iPhone 18 Pro" \
  -only-testing:UpNextUITests/ScreenshotModeUITests
```
