# Up Next: Platform support

**Repository type:** Native app.

The main Xcode project contains iPhone/iPad and Mac build settings, plus separate Watch and TV settings. Treat extensions and CarPlay as separate capabilities; a configuration alone is not distribution evidence.

## Build settings observed in source

These are values found in checked-in configurations, not a release matrix. They can differ by target/configuration. Use the actual build settings for the app, extension, package or test under change.

- [project.pbxproj](../Up%20Next.xcodeproj/project.pbxproj): `SDKROOT = macosx`, `SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"`, `TARGETED_DEVICE_FAMILY = "1,6"`, `SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx"`, `TARGETED_DEVICE_FAMILY = 1`, `TARGETED_DEVICE_FAMILY = "1,2"`, `SDKROOT = appletvos`, `SUPPORTED_PLATFORMS = "appletvos appletvsimulator"`, `TARGETED_DEVICE_FAMILY = 3`, `SDKROOT = watchos`, `SUPPORTED_PLATFORMS = "watchos watchsimulator"`, `TARGETED_DEVICE_FAMILY = 4`, `MACOSX_DEPLOYMENT_TARGET = 26.0`, `IPHONEOS_DEPLOYMENT_TARGET = 26.0`, `MACOSX_DEPLOYMENT_TARGET = 15.2`, `TVOS_DEPLOYMENT_TARGET = 26.0`, `WATCHOS_DEPLOYMENT_TARGET = 26.0`.

## Source of truth

- [Version.xcconfig](../Config/Version.xcconfig)
- [project.pbxproj](../Up%20Next.xcodeproj/project.pbxproj)
- [PlayNextWidget.xcscheme](../Up%20Next.xcodeproj/xcshareddata/xcschemes/PlayNextWidget.xcscheme)
- [UpNext-Screenshots.xcscheme](../Up%20Next.xcodeproj/xcshareddata/xcschemes/UpNext-Screenshots.xcscheme)
- [UpNext.xcscheme](../Up%20Next.xcodeproj/xcshareddata/xcschemes/UpNext.xcscheme)
- [UpNextWatch.xcscheme](../Up%20Next.xcodeproj/xcshareddata/xcschemes/UpNextWatch.xcscheme)
- [README.md](../README.md)

Do not raise or lower minimum versions, add device families, or imply shipping support as part of a documentation-only change. Gate newer APIs by availability when needed and test a fallback on the oldest supported destination. Only mark an integration supported after checking the relevant target and runtime.
