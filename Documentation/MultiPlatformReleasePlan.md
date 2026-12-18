# iPad, Mac and tvOS release plan

Status as of 18 December 2026 (version 2026.46, build 863). Evidence is from
build settings and builds run on this date; nothing here was run on hardware.

## What the project said before this change

| Platform | Main target setting | Result |
| --- | --- | --- |
| iPad | `TARGETED_DEVICE_FAMILY = "1,6"` (no iPad family) | Ran the iPhone app in compatibility mode |
| Mac | `SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"` | Xcode refused every Mac destination |
| tvOS | Separate `UpNextTV` target | Did not compile (shared files it lists had grown new dependencies) |

## Changed in this pass

- `UpNext` now has `TARGETED_DEVICE_FAMILY = "1,2"` and `SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx"` in Debug, Release and Screenshots.
- The Watch app is embedded for iOS only (`platformFilter = ios` on its embed entry and target dependency). A Mac build otherwise fails with "embedded content built for watchOS". The widget and share extension were already iOS-only.
- `UserGuideView` used `.listStyle(.insetGrouped)`, which does not exist on macOS; it now uses `.automatic`.
- The former `UpNextTV` target (since merged into `UpNext`) compiled again: `PodcastNetworkPrivacyPolicy.swift` and `PodcastIdentity.swift` joined its source list, and their SwiftData-model extensions are fenced with `#if !os(tvOS)`.

Verified: `UpNext` builds for iOS Simulator and for macOS (unsigned), `UpNextTV` builds for tvOS Simulator, the full unit-test suite passes apart from the known `StableIdentityTests.testPartialPlaylistImportPreservesEntriesWithoutTombstones`.

## Not verified

- iPad layout: the compact/regular shell (`AppShellViews.swift`) exists but was not looked at on an iPad simulator. Check the sidebar, the full player (hero and pinned controls), Split View / Slide Over sizes, both orientations and the keyboard.
- Mac runtime: the Mac build was unsigned, so CloudKit, push, App Group and Siri were not exercised. Needs a signed run.
- Mac extras: no widget on Mac, no Mac-specific screenshots.

## tvOS app

Apple TV is a platform of the `UpNext` target, not a target of its own: same bundle ID, version and `UpNext` scheme. Its screens live in `Raul/TV/`, each file wrapped in `#if os(tvOS)`. It has its own `Config/Info-tvOS.plist` and `Config/UpNext-tvOS.entitlements`.

On tvOS the target compiles only the files listed in `INCLUDED_SOURCE_FILE_NAMES[sdk=appletv*]` (`EXCLUDED_SOURCE_FILE_NAMES` is `*`), and links no Swift packages. **A new file that the TV app needs must be added to that list.**

The TV app is a playback app.

- **Syncs** through the same CloudKit-backed `UserState` models (`UserStateSchema.models`): subscriptions, Up Next membership and order, episode progress/played state, the playback session, default speed and continuous play.
- **Local data:** no library database. Feeds are fetched and parsed on the Apple TV and held in memory. The UserState store lives in Caches because tvOS has no durable app storage; after a purge it downloads again.
- **Screens:** Up Next with Continue Listening, podcast grid and episode lists, system player (Siri Remote, chapters from the feed, speed), Settings with sync status. German and French.
- **Not in this version:** subscribe/search, downloads, transcripts, ads, statistics, per-podcast settings, password-protected private feeds, further pages of paged feeds, tracking-parameter removal.

Verified: the `UpNext` scheme builds for tvOS Simulator, iOS Simulator (including tests) and macOS, all unsigned. The library logic (queue order, progress and session writes, finished-episode tombstone, re-queue, remote removal and unsubscribe) passed a temporary Mac harness against a local test feed.

Run in the Apple TV simulator (tvOS 27.0) with the DEBUG sample feeds (`UPNEXT_TV_SAMPLE=1`): podcast grid, episode list, playback with cover art, Back button, Continue Listening. The full `UpNextTests` suite passes on an iPhone 17 simulator after the target merge.

**Not verified:** a physical Apple TV, real iCloud sync, a filled Up Next queue on screen, the press-and-hold menu, the Settings tab and German/French layout.

Before submitting:
- Deploy the CloudKit schema to Production (`PlaybackSessionSync` included). Debug builds use the Development environment and will not show App Store data.
- App icon and Top Shelf images are in `Raul/TV/TVAssets.xcassets`, generated from the iPhone icon's colours and shapes with `swift Scripts/generate-tv-icon.swift`. Re-run it after changing `AppIcon.icon`; alternate icons are not offered on Apple TV.
- The bundle ID is shared with iPhone, so the existing App ID (iCloud and Push) covers Apple TV. A signed tvOS build has not been tried.

## Still missing

### Release plumbing (manual, in the developer portal and App Store Connect)
- Add macOS and tvOS to the existing app record (same bundle ID gives a universal purchase).
- Enable the capabilities on the Mac App ID and create a Mac App Store profile: iCloud (CloudKit, CloudDocuments, key-value), Push, App Groups, Siri, Group Activities.
- Screenshots: iPad 13-inch, Mac, and tvOS 1920x1080. The screenshot tool and fixtures currently cover iPhone only.
- Release notes and the User Guide: mention iPad and Mac availability and review the guide topics for Mac-specific wording (menus, windows, keyboard).
- Update `Docs/platforms.md` and the README comparison once the platforms ship.

### Review items
- Mac deployment target is 26.0 (the app target) while the share extension is 15.2; confirm that is intended.
- `UpNextViewHierarchy.md` should be checked for iPad/Mac action locations.
