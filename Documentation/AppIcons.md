# Up Next app icons

This project uses Apple Icon Composer `.icon` bundles. The 14 currently shipped
bundles live in `Raul/`: the primary bundle is `Raul/AppIcon.icon`, and alternate
icons are named `AppIcon-<stable-id>.icon`. The remaining 98 `.icon` bundles and
their previews remain intact under `AppIconArchive/` and are repository-only
resources outside the Xcode-synchronized runtime tree.
The play symbol is shared by copying the canonical
`Raul/AppIcon.icon/Assets/play.svg` and preserving its Icon Composer layer
position. Do not bake the system corner mask into an icon or flatten its layers
into a PNG.

Pixel-gaming entries use the shared `Assets/play-pixel.svg` source instead. All
pixelated bundles must keep that source byte-identical, use its 64-point grid,
and preserve its horizontal symmetry so the recognizable play symbol stays
aligned across the collection. The current source contains 51 square cells in
an 11-row, right-facing play mask. Retro and synthwave decorative SVG layers are
kept in `Scripts/icon-sources/` as source-only files and copied into a bundle
only when Icon Composer requires the referenced layer to be local.

## Adding or editing an icon

1. Add or edit the design entry in the `icons` array in
   `Scripts/app-icon-catalog.json`. Use a lowercase kebab-case stable `id`, a
   localized display-name key/title, category, sort order, and palette metadata.
2. Add the bundle name to `activeAlternateIconNames` to ship it, or remove it
   from that array to archive it. Then run
   `swift Scripts/sync-active-app-icons.swift`. This moves the bundle and its
   preview between the runtime and archive directories and updates every active
   alternate-icon build setting.
3. Create or edit `Raul/AppIcon-<id>.icon` using the existing `.icon` bundles as
   templates. Keep background and play-symbol layers separate, retain the
   canonical `play.svg`, and add light/dark specializations only with keys
   already present in an existing Icon Composer asset.
4. Add or update the matching picker metadata/localization. The shipped
   identifiers are preserved: `AppIcon-blue`, `AppIcon-green`, `AppIcon-orange`,
   `AppIcon-purple`, `AppIcon-red`, `AppIcon-yellow`, `AppIcon-pride`,
   `AppIcon-trans`, `AppIcon-progress`, `AppIcon-winter-frost`,
   `AppIcon-cherry-blossom`, `AppIcon-summer-beach`, and
   `AppIcon-autumn-leaves`.

The active collection is exactly 14 icons: 6 Colors plus the six solid-color
alternates in Classic; Pride, Trans and Progress in Pride; and Winter Frost,
Cherry Blossom, Summer Beach and Autumn Leaves in Seasons. All other designs
remain available as archived source material and are not selectable or shipped.

If an archived icon was selected in an older installation, launch reconciliation
detects the unavailable identifier and resets the system icon to the unchanged
default. The picker also reconciles it before displaying the selected icon. The
fallback is quiet and does not show a repeated error dialog.

Generate the Neon Tube bundles from the shared definitions and geometry check:

```sh
swift Scripts/generate-neon-tube-icons.swift --all --output-root Raul
```

Use `--force` only when intentionally replacing the existing Neon Tube
bundles. The definitions live in `Scripts/neon-tube-definitions.json`, and the
generator verifies that `Scripts/icon-sources/neon-tube-geometry.svg` remains
identical to the canonical `Raul/AppIcon.icon/Assets/play.svg` centerline.

## Generating previews

Run:

```sh
./Scripts/generate-icon-previews.sh --force AppIcon-<id>
```

Use `--force` with no name to regenerate every preview, or omit `--force` to
fill only missing imagesets. The script compiles the real `.icon` bundle with
`xcrun actool`, extracts phone light and dark renditions, and writes the
namespaced runtime imageset to
`Raul/Assets.xcassets/iconPreviews/AppIcon-<id>.imageset` for active icons.

The actool `Assets.car`, partial plist, CoreUI extractor, and other intermediate
outputs are created under the system temporary directory and removed on exit;
they are never build products inside the repository. The preview imagesets are
the intentional source resources consumed by the picker. They are generated at
192 px because the picker displays approximately 82-point tiles; this keeps a
2x-quality margin without shipping unnecessary 384 px copies. The generator
targets iOS/iPadOS deployment target 26.0.

## Validation

Run the non-destructive catalog check:

```sh
./Scripts/validate-app-icon-catalog.sh
```

It checks unique catalog IDs, the active 14-icon catalog, preservation of all
112 repository bundles, every `icon.json` image reference and SVG,
canonical play-symbol bytes and geometry (including shared pixel-source parity,
Neon Tube layer names, color-section bundles, and shared geometry parity),
light/dark preview imagesets, and agreement between the project’s
registered alternates and the active/archive directories. It also verifies that
the Apple TV and visionOS alternate-icon overrides remain empty. It does not
write files or compile an asset catalog.

For a toolchain-level compile check, use an external output directory:

```sh
ICON_CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/upnext-icon-check.XXXXXX")"
mkdir -p "$ICON_CHECK_DIR/car"
xcrun actool Raul/*.icon \
  --compile "$ICON_CHECK_DIR/car" \
  --app-icon AppIcon \
  --include-all-app-icons \
  --output-partial-info-plist "$ICON_CHECK_DIR/icon-info.plist" \
  --target-device iphone \
  --minimum-deployment-target 26.0 \
  --platform iphoneos
```

Only the active `Raul/*.icon` bundles are passed to `actool`; archived bundles
are outside the Xcode-synchronized source tree and cannot be discovered by the
target. Remove that temporary directory after inspection. Alternate icon selection is
implemented only where the platform exposes the iOS/iPadOS alternate-icon API;
the macOS picker remains hidden and the Apple TV/visionOS overrides stay empty.

The generator and normalization pass encode identical gradient stops as native
Icon Composer `solid` fills. The previous 112-icon compile measured
552,979,096 bytes (about 553.0 MB) in `Assets.car`. The active 14-icon compile
measured 74,435,240 bytes (about 74.4 MB), saving 478,543,856 bytes (about
86.5%) from the compiled icon catalog. Active picker previews measure about
832 KB. These are uncompressed `actool` measurements; final compressed and
device-thinned application sizes depend on the release archive and device.

The full Release app build was attempted, but the repository currently has an
unrelated missing `ESADesignKit_ESADesignKit.bundle` while building
`PlayNextWidget`; therefore a complete application-bundle before/after delta
could not be measured here. The build log did confirm that the UpNext target's
`actool` inputs contain only the 14 active `.icon` bundles.
