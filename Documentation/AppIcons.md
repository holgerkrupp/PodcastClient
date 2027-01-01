# Up Next app icons

This project uses Apple Icon Composer `.icon` bundles. The 28 currently shipped
bundles live in `Raul/`: the primary bundle is `Raul/AppIcon.icon`, and alternate
icons are named `AppIcon-<stable-id>.icon`. The remaining archived `.icon` bundles and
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
4. Add or update the matching picker metadata/localization in
   `Raul/Features/Settings/Services/AppIconCatalog.swift`. The picker metadata
   must use the same stable `AppIcon-<id>` identifier as the bundle and preview.

The active collection currently contains 28 icons across Classic, Pride, Seasons,
Gradients, Neon & Retro, VCR Glitch, Retro Art, and
Podcasting. All other designs remain available as
archived source material and are not selectable or shipped.

For a standard gradient or striped icon, add its catalog entry first and run:

```sh
swift Scripts/generate-icon-variants.swift
```

This creates a missing bundle from the existing gradient or stripe template. For
a custom layered design, duplicate an existing `.icon` bundle and edit its
`icon.json` and local SVG layers. The VCR Glitch examples use:

```sh
swift Scripts/generate-vcr-glitch-icons.swift
```

The Retro Art icons (Retro Ribbon, Synthwave Horizon, Solar Ribbon) are plain
layered SVGs with no generator. Edit the source in `Scripts/icon-sources/`, copy
it into the bundle's `Assets/`, and regenerate the preview. In
Synthwave Horizon the play symbol sets behind the `-ground` layer, and the
`-slats` layer repeats the sky of the background SVG, so change the sky in both.

The Podcasting icons (Studio Mic, On Air, Headphones, Cassette, Podcast Feed) show an object
instead of the play symbol. Their catalog entries set `"playSymbol": false`, which
exempts them from the play-symbol checks. Edit their SVG layers directly in the
bundle. Draw shapes as closed outlines, not strokes: Icon Composer fills the
inside of an open stroke when a layer has its own fill.

Podcast Feed is adapted from the 2006 podcast logo by Alina Marquardt and is
licensed under CC BY-SA 2.0, not MIT. Keep the credit in the icon picker (the
`credit` value in `AppIconCatalog.swift`) and in `THIRD_PARTY_NOTICES.md` for as
long as the icon ships.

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

It checks unique catalog IDs, the active catalog, preservation of all repository
bundles, every `icon.json` image reference and SVG,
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
Icon Composer `solid` fills. Historical measurements are 552,979,096 bytes
(about 553.0 MB) for the 112-icon compile and 74,435,240 bytes (about 74.4 MB)
for the earlier 14-icon compile. These are uncompressed `actool` measurements;
rerun the command above after changing the active catalog to measure the current
28-icon result. Final compressed and device-thinned application sizes depend on
the release archive and device.

The full Release app build was previously blocked by an unrelated missing
`ESADesignKit_ESADesignKit.bundle` while building `PlayNextWidget`; therefore a
complete application-bundle before/after delta was not measured there.
