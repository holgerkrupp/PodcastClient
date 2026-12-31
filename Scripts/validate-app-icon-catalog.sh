#!/bin/bash
# Validate the app-icon catalog, Icon Composer bundles, previews, and Xcode wiring.
#
# This is intentionally a non-destructive check. It parses source assets and project
# settings but does not run actool or write a build product. Use generate-icon-previews.sh
# to regenerate previews, and keep its temporary compilation output outside the repository.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${PYTHON:-python3}"

exec "$PYTHON" - "$ROOT" <<'PY'
from __future__ import annotations

import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


root = Path(sys.argv[1])
catalog_path = root / "Scripts/app-icon-catalog.json"
icon_root = root / "Raul"
preview_root = icon_root / "Assets.xcassets/iconPreviews"
archive_root = root / "AppIconArchive"
archive_icon_root = archive_root / "Icons"
archive_preview_root = archive_root / "Previews"
project_path = root / "Up Next.xcodeproj/project.pbxproj"
shared_source_root = root / "Scripts/icon-sources"
runtime_catalog_path = root / "Raul/Features/Settings/Services/AppIconCatalog.swift"

errors: list[str] = []


def error(message: str) -> None:
    errors.append(message)


def load_json(path: Path, description: str):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        error(f"{description}: missing {path.relative_to(root)}")
    except (OSError, json.JSONDecodeError) as exc:
        error(f"{description}: cannot read {path.relative_to(root)} ({exc})")
    return None


def collect_image_names(value: object, result: set[str]) -> None:
    if isinstance(value, dict):
        image_name = value.get("image-name")
        if isinstance(image_name, str):
            result.add(image_name)
        for child in value.values():
            collect_image_names(child, result)
    elif isinstance(value, list):
        for child in value:
            collect_image_names(child, result)


def collect_play_positions(value: object, result: list[dict]) -> None:
    if isinstance(value, dict):
        if value.get("image-name") in {
            "play.svg",
            "play-pixel.svg",
            "synthwave-play-outline.svg",
            "synthwave-segmented-play.svg",
            "neon-tube.svg",
        } and isinstance(value.get("position"), dict):
            result.append(value["position"])
        for child in value.values():
            collect_play_positions(child, result)
    elif isinstance(value, list):
        for child in value:
            collect_play_positions(child, result)


def collect_layers(value: object, result: list[dict]) -> None:
    if isinstance(value, dict):
        if isinstance(value.get("name"), str):
            result.append(value)
        for child in value.values():
            collect_layers(child, result)
    elif isinstance(value, list):
        for child in value:
            collect_layers(child, result)


def extract_svg_geometry(path: Path) -> tuple[str, str]:
    root = ET.fromstring(path.read_bytes())
    group = next(
        (
            element for element in root.iter()
            if element.tag.rsplit("}", 1)[-1] == "g" and isinstance(element.get("transform"), str)
        ),
        None,
    )
    path_element = next(
        (
            element for element in root.iter()
            if element.tag.rsplit("}", 1)[-1] == "path" and isinstance(element.get("d"), str)
        ),
        None,
    )
    if group is None or path_element is None:
        raise ValueError("missing transformed path geometry")
    return group.attrib["transform"], path_element.attrib["d"]


def approximately_equal(actual: object, expected: float) -> bool:
    # Icon Composer may round a stored point coordinate (the existing Trans icon
    # stores -355.9 instead of -355.8828125). Keep the tolerance far below a
    # visible pixel while accepting that harmless serialization difference.
    return isinstance(actual, (int, float)) and abs(float(actual) - expected) <= 0.02


def play_position_matches(position: dict) -> bool:
    translation = position.get("translation-in-points")
    return (
        approximately_equal(position.get("scale"), 0.7)
        and isinstance(translation, list)
        and len(translation) == 2
        and approximately_equal(translation[0], -355.8828125)
        and approximately_equal(translation[1], -516.03125)
    )


legacy_alternates = {
    "AppIcon-blue",
    "AppIcon-green",
    "AppIcon-orange",
    "AppIcon-purple",
    "AppIcon-red",
    "AppIcon-yellow",
    "AppIcon-pride",
    "AppIcon-trans",
    "AppIcon-progress",
}

neon_ids = {
    "neon-pink",
    "neon-cyan",
    "neon-lime",
    "neon-orange",
    "neon-violet",
    "neon-red",
    "miami-nights",
    "electric-sunset",
    "radioactive",
    "ultraviolet",
    "rainbow-tube",
    "ice-and-fire",
}
neon_subcategories = {
    **{identifier: "classic-neon" for identifier in (
        "neon-pink", "neon-cyan", "neon-lime", "neon-orange", "neon-violet", "neon-red"
    )},
    **{identifier: "multicolor-neon" for identifier in (
        "miami-nights", "electric-sunset", "radioactive", "ultraviolet", "rainbow-tube", "ice-and-fire"
    )},
}
neon_bundle_names = {f"AppIcon-{identifier}" for identifier in neon_ids}
neon_layer_names = {
    "neon-background",
    "neon-ambient",
    "neon-outer-glow",
    "neon-inner-glow",
    "neon-tube",
    "neon-core",
}
neon_geometry_layer_names = neon_layer_names - {"neon-background"}

catalog = load_json(catalog_path, "catalog")
catalog_names: set[str] = set()
pixel_catalog_names: set[str] = set()
# Catalog entries with "playSymbol": false deliberately show another motif.
no_play_names: set[str] = set()
catalog_ids: set[str] = set()
active_names: set[str] = {"AppIcon"}
if isinstance(catalog, dict):
    active_alternates = catalog.get("activeAlternateIconNames")
    catalog = catalog.get("icons")
    if not isinstance(active_alternates, list) or not all(isinstance(name, str) for name in active_alternates):
        error("catalog: activeAlternateIconNames must be a string array")
    else:
        active_names.update(active_alternates)
if isinstance(catalog, list):
    for index, entry in enumerate(catalog):
        prefix = f"catalog entry {index + 1}"
        if not isinstance(entry, dict):
            error(f"{prefix}: expected an object")
            continue
        identifier = entry.get("id")
        if not isinstance(identifier, str) or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", identifier):
            error(f"{prefix}: id must be a unique lowercase kebab-case string")
            continue
        if identifier in catalog_ids:
            error(f"catalog: duplicate id {identifier}")
        catalog_ids.add(identifier)
        bundle_name = f"AppIcon-{identifier}"
        catalog_names.add(bundle_name)
        if entry.get("category") == "pixel-gaming" or entry.get("pixelated") is True:
            pixel_catalog_names.add(bundle_name)
        if entry.get("playSymbol") is False:
            no_play_names.add(bundle_name)
        if not isinstance(entry.get("title"), str) or not entry["title"]:
            error(f"catalog {identifier}: missing title")
        if not isinstance(entry.get("category"), str) or not entry["category"]:
            error(f"catalog {identifier}: missing category")
        if not isinstance(entry.get("sortOrder"), int):
            error(f"catalog {identifier}: missing integer sortOrder")
else:
    error("catalog: expected an object containing an icons array")

if isinstance(catalog, list):
    neon_entries = {
        entry.get("id"): entry
        for entry in catalog
        if isinstance(entry, dict)
        and isinstance(entry.get("id"), str)
        and entry.get("category") == "neon-tubes"
    }
    if set(neon_entries) != neon_ids:
        error(
            "catalog: Neon Tubes IDs differ from the required collection; "
            f"missing={sorted(neon_ids - set(neon_entries))}, "
            f"extra={sorted(set(neon_entries) - neon_ids)}"
        )
    for identifier, subcategory in neon_subcategories.items():
        entry = neon_entries.get(identifier)
        if entry is None:
            continue
        if entry.get("subcategory") != subcategory:
            error(
                f"catalog {identifier}: expected Neon Tubes subcategory "
                f"{subcategory}, found {entry.get('subcategory')!r}"
            )
        if entry.get("neonTube") is not True:
            error(f"catalog {identifier}: neonTube must be true")

try:
    runtime_catalog_text = runtime_catalog_path.read_text()
    runtime_ids = set(re.findall(r'\bid:\s*"([A-Za-z0-9-]+)"', runtime_catalog_text))
    if 'static let primaryID = "primary"' not in runtime_catalog_text:
        error("runtime catalog: missing primary icon identifier")
    expected_runtime_ids = active_names - {"AppIcon"}
    if runtime_ids != expected_runtime_ids:
        error(
            "runtime catalog: picker metadata differs from Scripts/app-icon-catalog.json; "
            f"missing={sorted(expected_runtime_ids - runtime_ids)}, "
            f"extra={sorted(runtime_ids - expected_runtime_ids)}"
        )
except OSError as exc:
    error(f"runtime catalog: cannot read {runtime_catalog_path.relative_to(root)} ({exc})")


project_text = ""
try:
    project_text = project_path.read_text()
except OSError as exc:
    error(f"project: cannot read {project_path.relative_to(root)} ({exc})")
if "Scripts/icon-sources/" in project_text:
    error("project: shared icon sources must remain outside runtime resource references")

setting_pattern = re.compile(
    r"^\s*ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES\s*=\s*\"([^\"]*)\";\s*$",
    re.MULTILINE,
)
setting_values = [match.group(1).split() for match in setting_pattern.finditer(project_text)]
registered = set(setting_values[0]) if setting_values else set()
if not setting_values:
    error("project: no iOS/iPadOS alternate-icon build setting was found")
else:
    if any(value != setting_values[0] for value in setting_values[1:]):
        error("project: non-empty alternate-icon build settings do not agree")
    if len(registered) != len(setting_values[0]):
        error("project: alternate-icon build setting contains duplicate names")

if registered != active_names - {"AppIcon"}:
    active_alternate_names = active_names - {"AppIcon"}
    error(
        "project: registered alternates differ from the active catalog; "
        f"missing={sorted(active_alternate_names - registered)}, "
        f"extra={sorted(registered - active_names)}"
    )

for sdk, value in re.findall(
    r'"ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES\[sdk=([^]]+)\]"\s*=\s*"([^"]*)";',
    project_text,
):
    if sdk in {"appletv*", "xr*"} and value:
        error(f"project: {sdk} alternate-icon override must remain empty")

active_icon_paths = sorted(path for path in icon_root.glob("*.icon") if path.is_dir())
archived_icon_paths = sorted(path for path in archive_icon_root.glob("*.icon") if path.is_dir())
icon_paths = active_icon_paths + archived_icon_paths
icon_names = {path.stem for path in icon_paths}
if len(active_icon_paths) != len(active_names):
    error(
        "assets: active Icon Composer bundle count differs from the active catalog; "
        f"expected {len(active_names)}, found {len(active_icon_paths)}"
    )
expected_names = {"AppIcon", *registered, *catalog_names}
if icon_names != expected_names:
    error(
        "assets: .icon bundles and project registration differ; "
        f"missing={sorted(expected_names - icon_names)}, "
        f"unregistered={sorted(icon_names - expected_names)}"
    )

active_catalog_names = catalog_names & active_names
if active_catalog_names - registered:
    error(f"catalog: active catalog bundles are unregistered {sorted(active_catalog_names - registered)}")
if registered - legacy_alternates - catalog_names:
    error(
        "catalog: registered non-legacy icons are missing catalog entries "
        f"{sorted(registered - legacy_alternates - catalog_names)}"
    )
active_bundle_names = {path.stem for path in active_icon_paths}
if active_bundle_names != active_names:
    error(
        "assets: active Raul bundles differ from the active catalog; "
        f"missing={sorted(active_names - active_bundle_names)}, "
        f"extra={sorted(active_bundle_names - active_names)}"
    )
expected_archived_names = catalog_names - active_names
actual_archived_names = {path.stem for path in archived_icon_paths}
if actual_archived_names != expected_archived_names:
    error(
        "archive: archived bundles differ from the catalog; "
        f"missing={sorted(expected_archived_names - actual_archived_names)}, "
        f"extra={sorted(actual_archived_names - expected_archived_names)}"
    )
active_preview_names = {
    path.stem.removesuffix(".imageset")
    for path in preview_root.glob("*.imageset")
    if path.is_dir()
}
archived_preview_names = {
    path.stem.removesuffix(".imageset")
    for path in archive_preview_root.glob("*.imageset")
    if path.is_dir()
}
if active_preview_names != active_names:
    error(
        "previews: active preview sets differ from the active catalog; "
        f"missing={sorted(active_names - active_preview_names)}, "
        f"extra={sorted(active_preview_names - active_names)}"
    )
if archived_preview_names != expected_archived_names:
    error(
        "previews: archived preview sets differ from the archived catalog; "
        f"missing={sorted(expected_archived_names - archived_preview_names)}, "
        f"extra={sorted(archived_preview_names - expected_archived_names)}"
    )

canonical_svg = icon_root / "AppIcon.icon/Assets/play.svg"
canonical_bytes = None
canonical_geometry = None
try:
    canonical_bytes = canonical_svg.read_bytes()
    canonical_root = ET.fromstring(canonical_bytes)
    view_box = [float(value) for value in canonical_root.attrib.get("viewBox", "").split()]
    if view_box != [0.0, 0.0, 1024.0, 1024.0]:
        error("canonical play.svg: expected viewBox 0 0 1024 1024")
    canonical_geometry = extract_svg_geometry(canonical_svg)
except FileNotFoundError:
    error("canonical play.svg: missing Raul/AppIcon.icon/Assets/play.svg")
except (OSError, ET.ParseError, ValueError) as exc:
    error(f"canonical play.svg: cannot parse geometry ({exc})")

shared_neon_geometry = None
shared_neon_geometry_path = shared_source_root / "neon-tube-geometry.svg"
try:
    shared_neon_geometry = extract_svg_geometry(shared_neon_geometry_path)
    if canonical_geometry is not None and shared_neon_geometry != canonical_geometry:
        error("shared neon geometry: transform/path differs from the canonical play.svg")
except FileNotFoundError:
    error("shared neon geometry: missing Scripts/icon-sources/neon-tube-geometry.svg")
except (OSError, ET.ParseError, ValueError) as exc:
    error(f"shared neon geometry: cannot parse geometry ({exc})")


pixel_source_bytes = None
pixel_source_cells: set[tuple[int, int]] = set()


def validate_pixel_source(asset: Path, bundle_name: str) -> None:
    global pixel_source_bytes, pixel_source_cells
    try:
        source_bytes = asset.read_bytes()
        source_root = ET.fromstring(source_bytes)
        view_box = [float(value) for value in source_root.attrib.get("viewBox", "").split()]
        if view_box != [0.0, 0.0, 1024.0, 1024.0]:
            error(f"{bundle_name}: play-pixel.svg must use viewBox 0 0 1024 1024")
        rects = []
        for element in source_root.iter():
            if element.tag.rsplit("}", 1)[-1] != "rect":
                continue
            values = tuple(int(element.attrib[key]) for key in ("x", "y", "width", "height"))
            if values[2:] != (64, 64) or values[0] % 64 != 32 or values[1] % 64 != 32:
                error(f"{bundle_name}: play-pixel.svg contains a non-64-point pixel cell")
            rects.append(values)
        cells = {(x, y) for x, y, _, _ in rects}
        if len(rects) != 51 or len(cells) != len(rects):
            error(f"{bundle_name}: play-pixel.svg must contain 51 unique pixel cells")
        if any((x, 960 - y) not in cells for x, y in cells):
            error(f"{bundle_name}: play-pixel.svg is not symmetric around its horizontal center")
        if pixel_source_bytes is None:
            pixel_source_bytes = source_bytes
            pixel_source_cells = cells
        elif source_bytes != pixel_source_bytes or cells != pixel_source_cells:
            error(f"{bundle_name}: play-pixel.svg differs from the shared pixel play source")
    except (OSError, ET.ParseError, KeyError, ValueError) as exc:
        error(f"{bundle_name}: cannot validate play-pixel.svg ({exc})")


for bundle in icon_paths:
    name = bundle.stem
    metadata_path = bundle / "icon.json"
    metadata = load_json(metadata_path, f"{name}: icon.json")
    assets_path = bundle / "Assets"
    if not assets_path.is_dir():
        error(f"{name}: missing Assets directory")
    if not isinstance(metadata, (dict, list)):
        continue

    image_names: set[str] = set()
    collect_image_names(metadata, image_names)
    layers: list[dict] = []
    collect_layers(metadata, layers)
    play_names = image_names.intersection({
        "play.svg",
        "play-pixel.svg",
        "synthwave-play-outline.svg",
        "synthwave-segmented-play.svg",
        "neon-tube.svg",
    })
    if name in no_play_names:
        if play_names:
            error(f"{name}: catalog says playSymbol is false, but icon.json references {sorted(play_names)}")
    elif len(play_names) != 1:
        error(f"{name}: icon.json must reference exactly one approved play source")
    elif ("play-pixel.svg" in play_names) != (name in pixel_catalog_names):
        error(f"{name}: play-pixel.svg is reserved for pixel-gaming catalog entries")

    if name in neon_bundle_names:
        named_layers = {
            layer.get("name"): layer
            for layer in layers
            if isinstance(layer.get("name"), str)
        }
        if set(named_layers) != neon_layer_names:
            error(
                f"{name}: Neon Tube layers differ from the required set; "
                f"missing={sorted(neon_layer_names - set(named_layers))}, "
                f"extra={sorted(set(named_layers) - neon_layer_names)}"
            )
        for layer_name in neon_layer_names:
            layer = named_layers.get(layer_name)
            if layer is None:
                continue
            image_name = layer.get("image-name")
            if not isinstance(image_name, str) or not (assets_path / image_name).is_file():
                error(f"{name}: {layer_name} references a missing asset")
            if layer_name in neon_geometry_layer_names and not play_position_matches(layer.get("position", {})):
                error(f"{name}: {layer_name} does not use the canonical play position")

    for image_name in sorted(image_names):
        asset = assets_path / image_name
        if not asset.is_file():
            error(f"{name}: icon.json references missing Assets/{image_name}")
            continue
        if asset.suffix.lower() == ".svg":
            try:
                ET.parse(asset)
            except (OSError, ET.ParseError) as exc:
                error(f"{name}: malformed SVG Assets/{image_name} ({exc})")
            if image_name == "play-pixel.svg":
                validate_pixel_source(asset, name)
            if image_name.startswith(("synthwave-", "retro-")):
                shared_source = shared_source_root / image_name
                if not shared_source.is_file():
                    error(f"{name}: shared source Scripts/icon-sources/{image_name} is missing")
                else:
                    try:
                        if asset.read_bytes() != shared_source.read_bytes():
                            error(f"{name}: Assets/{image_name} differs from its shared source")
                    except OSError as exc:
                        error(f"{name}: cannot compare Assets/{image_name} with its shared source ({exc})")
            if name in neon_bundle_names and image_name.startswith("neon-") and image_name != "neon-background.svg":
                try:
                    neon_geometry = extract_svg_geometry(asset)
                    if shared_neon_geometry is not None and neon_geometry != shared_neon_geometry:
                        error(f"{name}: {image_name} geometry differs from the shared neon geometry")
                except (OSError, ET.ParseError, ValueError) as exc:
                    error(f"{name}: cannot parse neon geometry in Assets/{image_name} ({exc})")

    play_asset = assets_path / "play.svg"
    if "play.svg" in play_names and canonical_bytes is not None and play_asset.is_file():
        try:
            if play_asset.read_bytes() != canonical_bytes:
                error(f"{name}: Assets/play.svg differs from the canonical play geometry")
        except OSError as exc:
            error(f"{name}: cannot read Assets/play.svg ({exc})")

    positions: list[dict] = []
    collect_play_positions(metadata, positions)
    if name not in no_play_names and not any(play_position_matches(position) for position in positions):
        error(
            f"{name}: play layer geometry must use scale 0.7 and "
            "translation [-355.8828125, -516.03125]"
        )

    imageset_root = preview_root if name in active_names else archive_preview_root
    imageset = imageset_root / f"{name}.imageset"
    contents_path = imageset / "Contents.json"
    contents = load_json(contents_path, f"{name}: preview imageset")
    if not isinstance(contents, dict):
        continue
    images = contents.get("images")
    if not isinstance(images, list):
        error(f"{name}: preview Contents.json has no images array")
        continue
    light_file = None
    dark_file = None
    for image in images:
        if not isinstance(image, dict) or not isinstance(image.get("filename"), str):
            continue
        appearances = image.get("appearances", [])
        if any(
            isinstance(appearance, dict)
            and appearance.get("appearance") == "luminosity"
            and appearance.get("value") == "dark"
            for appearance in appearances
            if isinstance(appearances, list)
        ):
            dark_file = image["filename"]
        elif not appearances:
            light_file = image["filename"]
    for appearance, filename in (("light", light_file), ("dark", dark_file)):
        if not filename:
            error(f"{name}: preview imageset is missing a {appearance} image")
        elif not (imageset / filename).is_file():
            error(f"{name}: preview is missing {filename}")


if errors:
    print("App icon catalog validation failed:", file=sys.stderr)
    for message in sorted(errors):
        print(f"- {message}", file=sys.stderr)
    sys.exit(1)

print(
    f"Validated {len(icon_names)} Icon Composer bundles, "
    f"{len(registered)} registered alternates, "
    f"{len(catalog_ids)} catalog entries, and light/dark previews."
)
PY
