# Up Next: Validation guide

## First checks

Check compact and expanded queues and release builds; validate Lock Screen, CarPlay and watch behaviors on their surfaces, not just the simulator.

- Discover schemes with `xcodebuild -list -project 'Up Next.xcodeproj'` on macOS, then build/test the actual affected scheme and destination. Treat a generic compile as different from a device test.
- Checked-in schemes: [PlayNextWidget](../Up%20Next.xcodeproj/xcshareddata/xcschemes/PlayNextWidget.xcscheme), [UpNext](../Up%20Next.xcodeproj/xcshareddata/xcschemes/UpNext.xcscheme), [UpNextWatch](../Up%20Next.xcodeproj/xcshareddata/xcschemes/UpNextWatch.xcscheme).

## Record results

For app or host changes, record the commit, toolchain, scheme/configuration, OS/device, the path tested and whether it passed. Test a representative permission/denial or offline path when the change crosses that boundary. Consider compact width, resizing, VoiceOver, keyboard and localization as appropriate to the surface. Mark simulator-only, unsigned and synthetic checks separately; do not report real hardware, paid transactions or production services as verified unless tested.
