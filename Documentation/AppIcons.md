# Up Next app icons

This project uses Apple Icon Composer `.icon` bundles in `Raul/`. The primary
bundle is `Raul/AppIcon.icon`; alternate icons are named `AppIcon-<stable-id>.icon`.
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

1. Add one entry to `Scripts/app-icon-catalog.json`. Use a lowercase kebab-case
   stable `id`, a localized display-name key/title used by the picker, category,
   sort order, and the palette metadata used by the shared generation workflow.
2. Create or edit `Raul/AppIcon-<id>.icon` using the existing `.icon` bundles as
   templates. Keep background and play-symbol layers separate, retain the
   canonical `play.svg`, and add light/dark specializations only with keys
   already present in an existing Icon Composer asset.
3. Register `AppIcon-<id>` in every non-empty
   `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` setting in
   `Up Next.xcodeproj/project.pbxproj`. Do not add it to the empty Apple TV
   (`sdk=appletv*`) or visionOS (`sdk=xr*`) overrides.
4. Add the matching picker metadata/localization in the owning Swift/catalog
   change. Preserve the existing identifiers (`AppIcon-blue`, `AppIcon-green`,
   `AppIcon-orange`, `AppIcon-purple`, `AppIcon-red`, `AppIcon-yellow`,
   `AppIcon-pride`, `AppIcon-trans`, and `AppIcon-progress`) so an installed
   user's selection survives an update.

The collection contains exactly 100 selectable icons, including the unchanged
default icon and all existing alternate identifiers. The 12 seasonal icons are
permanently available in the `seasons` catalog category, grouped by `winter`,
`spring`, `summer`, and `autumn`. Neon & Retro includes 1980s, 1990s, 2000s,
and Synthwave & Outrun subsections. Retro Computing includes iMac Colors,
Classic Apple, NeXT-inspired, DOS-inspired, Windows 95-inspired, and Classic
Media Players. Pixel Gaming contains DMG, Pixel Rainbow, CGA, and Virtual Red.
These choices are not date- or location-driven, and adding them must not change
the current icon.

## Generating previews

Run:

```sh
./Scripts/generate-icon-previews.sh --force AppIcon-<id>
```

Use `--force` with no name to regenerate every preview, or omit `--force` to
fill only missing imagesets. The script compiles the real `.icon` bundle with
`xcrun actool`, extracts phone light and dark renditions, and writes the
namespaced runtime imageset to
`Raul/Assets.xcassets/iconPreviews/AppIcon-<id>.imageset`.

The actool `Assets.car`, partial plist, CoreUI extractor, and other intermediate
outputs are created under the system temporary directory and removed on exit;
they are never build products inside the repository. The preview imagesets are
the intentional source resources consumed by the picker. The generator targets
iOS/iPadOS deployment target 26.0.

## Validation

Run the non-destructive catalog check:

```sh
./Scripts/validate-app-icon-catalog.sh
```

It checks unique catalog IDs, catalog-to-bundle coverage, every `.icon` bundle,
all `icon.json` image references and SVGs, canonical play-symbol bytes and
geometry (including shared pixel-source parity and symmetry), light/dark preview imagesets, and agreement between the project’s
registered alternates and the bundles on disk. It also verifies that the Apple
TV and visionOS alternate-icon overrides remain empty. It does not write files
or compile an asset catalog.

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

Remove that temporary directory after inspection. Alternate icon selection is
implemented only where the platform exposes the iOS/iPadOS alternate-icon API;
the macOS picker remains hidden and the Apple TV/visionOS overrides stay empty.

The 100-icon actool compile measured approximately 519 MB for the compiled
`Assets.car`, compared with approximately 54 MB for the original 10-icon set.
This is a significant asset-catalog increase caused by separate native icon
stacks and should be rechecked before release; the checked-in source and picker
previews add approximately 20 MB.
