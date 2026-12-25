# UpNext App Store screenshots

Input for [ScreenshotTool](https://github.com/holgerkrupp/ScreenshotTool), contract version 1.

## Supported matrix

| Locales | Display classes | Orientation | Scenarios |
| --- | --- | --- | --- |
| en-US, de-DE, fr-FR | iPhone Dynamic Island, medium; iPad 13" | portrait | inbox, queue, library, player, chapters, transcript |

ScreenshotTool covers iPhone and iPad. For every other device use `capture.py` (below).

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
readiness identifier `screenshot.ready.<entryPoint>`, and a line in `entryPoints`. No test checks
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

## Capture all devices

`capture.py` writes `<out>/<device>/<locale>/NN-screen.png`. `output/` is ignored by git.
Build with the `Screenshots` configuration into a folder outside the repository:

| Command | Build | Screens |
| --- | --- | --- |
| `ios --build DERIVED_DATA` | scheme `UpNext-Screenshots`, `build-for-testing`, iOS Simulator | as in the manifest |
| `tv --app APP` | scheme `UpNext`, tvOS Simulator | up-next, library, podcast, episode, player |
| `vision --app APP` | scheme `UpNext`, visionOS Simulator | queue, inbox, library, player |
| `watch --app APP` | scheme `UpNextWatch`, watchOS Simulator | player, playlist, inbox |
| `mac --app APP` | scheme `UpNext`, macOS, `CODE_SIGNING_ALLOWED=NO` | queue, inbox, library, player |

```bash
python3 .screenshots/capture.py ios --build "$TMPDIR/PodcastClient/dd-ios" \
  --out .screenshots/output/test iphone-18-pro=SIMULATOR_UDID
```

- Use simulators you can afford to modify: the iOS run changes their language and restarts them.
- iOS checks readiness and that nothing used the network. The other platforms only wait until
  the picture stops changing, so look at the images.
- TV and Watch read the fixtures from a server on `localhost:8765` that the script starts.
- The Mac app runs as a sandboxed copy with its own container. The Mac must be unlocked with the
  display on, and the terminal needs the Screen Recording permission.
- The Watch simulator shows the real time.
- If the Mac has no working audio output (seen while it was locked), the visionOS simulator restarts
  its window server every half minute. The script retries, but may still miss a picture.

## Tests

- `UpNextUITests/ScreenshotModeUITests`, Screenshots configuration.
- Release ignores the screenshot arguments (the other unit tests only compile in Debug, hence
  the exclusion):

```bash
xcodebuild test -project "Up Next.xcodeproj" -scheme UpNext-Screenshots -configuration Release \
  'EXCLUDED_SOURCE_FILE_NAMES=*/UpNextTests/*.swift' \
  -destination "platform=iOS Simulator,name=iPhone 18 Pro" \
  -only-testing:UpNextUITests/ScreenshotModeUITests
```
