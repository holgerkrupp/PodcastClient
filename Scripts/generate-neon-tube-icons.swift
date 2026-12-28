#!/usr/bin/swift

import Foundation

private struct NeonDefinition: Codable {
    let id: String
    let title: String
    let tubeColors: [String]
    let background: [String]
}

private struct Arguments {
    let outputRoot: URL
    let selectedIDs: Set<String>?
    let force: Bool
}

private enum GeneratorError: Error, CustomStringConvertible {
    case usage(String)
    case invalid(String)

    var description: String {
        switch self {
        case .usage(let message), .invalid(let message): message
        }
    }
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let definitionsURL = root.appending(path: "Scripts/neon-tube-definitions.json")
let geometryURL = root.appending(path: "Scripts/icon-sources/neon-tube-geometry.svg")
let canonicalPlayURL = root.appending(path: "Raul/AppIcon.icon/Assets/play.svg")
let templateURL = root.appending(path: "Raul/AppIcon-sunset.icon/icon.json")

private func parseArguments(_ arguments: [String]) throws -> Arguments {
    var outputRoot = root.appending(path: "Raul")
    var selectedIDs: Set<String>?
    var force = false
    var index = 0

    while index < arguments.count {
        switch arguments[index] {
        case "--output-root":
            index += 1
            guard index < arguments.count else {
                throw GeneratorError.usage("Missing value for --output-root")
            }
            outputRoot = URL(fileURLWithPath: arguments[index], relativeTo: root).standardizedFileURL
        case "--id":
            index += 1
            guard index < arguments.count else {
                throw GeneratorError.usage("Missing value for --id")
            }
            selectedIDs = (selectedIDs ?? []).union([arguments[index]])
        case "--all":
            selectedIDs = nil
        case "--force":
            force = true
        case "--help", "-h":
            throw GeneratorError.usage("""
            Usage: swift Scripts/generate-neon-tube-icons.swift [--all | --id ID ...] [--output-root PATH] [--force]

            The default output root is Raul. Existing icon packages are never overwritten unless --force is supplied.
            """)
        default:
            throw GeneratorError.usage("Unknown argument: \(arguments[index])")
        }
        index += 1
    }

    return Arguments(outputRoot: outputRoot, selectedIDs: selectedIDs, force: force)
}

func readText(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

func extractGeometry(from svg: String) throws -> (transform: String, path: String) {
    let pattern = #"<g\s+transform="([^"]+)">\s*<path\s+d="([^"]+)""#
    let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    let range = NSRange(svg.startIndex..<svg.endIndex, in: svg)
    guard let match = regex.firstMatch(in: svg, options: [], range: range), match.numberOfRanges == 3,
          let transformRange = Range(match.range(at: 1), in: svg),
          let pathRange = Range(match.range(at: 2), in: svg) else {
        throw GeneratorError.invalid("Could not extract the canonical play geometry from an SVG source.")
    }
    return (String(svg[transformRange]), String(svg[pathRange]))
}

func verifyGeometry() throws -> (transform: String, path: String) {
    let canonical = try extractGeometry(from: readText(canonicalPlayURL))
    let shared = try extractGeometry(from: readText(geometryURL))
    guard canonical.transform == shared.transform, canonical.path == shared.path else {
        throw GeneratorError.invalid("Scripts/icon-sources/neon-tube-geometry.svg is out of sync with Raul/AppIcon.icon/Assets/play.svg.")
    }
    return shared
}

func hexComponents(_ hex: String) throws -> (Double, Double, Double) {
    let raw = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    guard raw.count == 6, let value = Int(raw, radix: 16) else {
        throw GeneratorError.invalid("Invalid six-digit hex color: \(hex)")
    }
    return (
        Double((value >> 16) & 0xff) / 255,
        Double((value >> 8) & 0xff) / 255,
        Double(value & 0xff) / 255
    )
}

func hex(_ components: (Double, Double, Double)) -> String {
    let values = [components.0, components.1, components.2].map { Int(($0 * 255).rounded()).clamped(to: 0...255) }
    return String(format: "#%02X%02X%02X", values[0], values[1], values[2])
}

func mix(_ first: String, _ second: String, amount: Double) throws -> String {
    let a = try hexComponents(first)
    let b = try hexComponents(second)
    return hex((
        a.0 + (b.0 - a.0) * amount,
        a.1 + (b.1 - a.1) * amount,
        a.2 + (b.2 - a.2) * amount
    ))
}

func iconColor(_ color: String) throws -> String {
    let components = try hexComponents(color)
    return String(format: "srgb:%.5f,%.5f,%.5f,1.00000", components.0, components.1, components.2)
}

func svgGradientStops(_ colors: [String], lighten amount: Double = 0) throws -> String {
    guard !colors.isEmpty else { throw GeneratorError.invalid("A neon tube must have at least one color.") }
    let stops = colors.count == 1 ? [colors[0], colors[0]] : colors
    return try stops.enumerated().map { index, color in
        let offset = stops.count == 1 ? 0 : Double(index) / Double(stops.count - 1)
        let rendered = amount == 0 ? color : try mix(color, "#FFFFFF", amount: amount)
        return String(format: "    <stop offset=\"%.5f\" stop-color=\"%@\"/>", offset, rendered)
    }.joined(separator: "\n")
}

func neonSVG(
    geometry: (transform: String, path: String),
    colors: [String],
    layer: String
) throws -> String {
    let gradientStops: String
    let strokeWidth: String
    let extra: String

    switch layer {
    case "ambient":
        gradientStops = try svgGradientStops(colors, lighten: 0.05)
        strokeWidth = "128"
        extra = " opacity=\"0.13\""
    case "outer-glow":
        gradientStops = try svgGradientStops(colors)
        strokeWidth = "88"
        extra = " opacity=\"0.19\""
    case "inner-glow":
        gradientStops = try svgGradientStops(colors, lighten: 0.35)
        strokeWidth = "48"
        extra = " opacity=\"0.42\""
    case "tube":
        gradientStops = try svgGradientStops(colors)
        strokeWidth = "28"
        extra = " opacity=\"0.98\""
    case "core":
        gradientStops = try svgGradientStops(colors, lighten: 0.82)
        strokeWidth = "10"
        extra = " opacity=\"0.98\""
    default:
        throw GeneratorError.invalid("Unknown neon layer: \(layer)")
    }

    return """
    <?xml version="1.0" encoding="UTF-8" standalone="no"?>
    <svg width="100%" height="100%" viewBox="0 0 1024 1024" version="1.1"
         xmlns="http://www.w3.org/2000/svg">
      <defs>
        <linearGradient id="neon-\(layer)" x1="0%" y1="0%" x2="100%" y2="0%">
    \(gradientStops)
        </linearGradient>
      </defs>
      <g transform="\(geometry.transform)">
        <path d="\(geometry.path)" fill="none" stroke="url(#neon-\(layer))"
              stroke-width="\(strokeWidth)" stroke-linecap="round" stroke-linejoin="round"\(extra)/>
      </g>
    </svg>
    """
}

func fillSpecializations(_ value: Any, dark: Any? = nil) -> [[String: Any]] {
    [["value": value], ["appearance": "dark", "value": dark ?? value]]
}

func copy(_ source: URL, _ destination: URL) throws {
    if FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.removeItem(at: destination)
    }
    try FileManager.default.copyItem(at: source, to: destination)
}

func write(_ text: String, to url: URL) throws {
    try text.data(using: .utf8)!.write(to: url)
}

func makeLayer(template: [String: Any], name: String, imageName: String, opacity: Double, position: [String: Any]) -> [String: Any] {
    var layer = template
    layer["name"] = name
    layer["image-name"] = imageName
    layer["hidden"] = false
    layer["glass"] = false
    layer["position"] = position
    layer["opacity-specializations"] = fillSpecializations(opacity, dark: opacity)
    layer["fill-specializations"] = fillSpecializations("automatic")
    layer["blend-mode-specializations"] = fillSpecializations("normal")
    return layer
}

private func generate(_ definition: NeonDefinition, into outputRoot: URL, geometry: (transform: String, path: String), template: [String: Any], force: Bool) throws {
    guard definition.tubeColors.count >= 1, definition.background.count >= 2 else {
        throw GeneratorError.invalid("\(definition.id) needs at least one tube color and two background colors.")
    }

    let destination = outputRoot.appending(path: "AppIcon-\(definition.id).icon")
    if FileManager.default.fileExists(atPath: destination.path) {
        guard force else { throw GeneratorError.invalid("Refusing to overwrite existing package: \(destination.path). Use --force to replace it.") }
        try FileManager.default.removeItem(at: destination)
    }

    let assets = destination.appending(path: "Assets")
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

    let layerNames = ["ambient", "outer-glow", "inner-glow", "tube", "core"]
    for layerName in layerNames {
        try write(try neonSVG(geometry: geometry, colors: definition.tubeColors, layer: layerName),
                  to: assets.appending(path: "neon-\(layerName).svg"))
    }
    try copy(root.appending(path: "Raul/AppIcon-sunset.icon/Assets/Untitled 2.svg"),
             assets.appending(path: "Untitled 2.svg"))

    let templateGroups = template["groups"] as! [[String: Any]]
    var groups = templateGroups
    let foregroundTemplate = templateGroups[0]
    let foregroundLayerTemplate = (foregroundTemplate["layers"] as! [[String: Any]])[0]
    let foregroundPosition = foregroundLayerTemplate["position"] as! [String: Any]
    let foregroundLayers: [[String: Any]] = [
        makeLayer(template: foregroundLayerTemplate, name: "neon-ambient", imageName: "neon-ambient.svg", opacity: 0.65, position: foregroundPosition),
        makeLayer(template: foregroundLayerTemplate, name: "neon-outer-glow", imageName: "neon-outer-glow.svg", opacity: 0.72, position: foregroundPosition),
        makeLayer(template: foregroundLayerTemplate, name: "neon-inner-glow", imageName: "neon-inner-glow.svg", opacity: 0.86, position: foregroundPosition),
        makeLayer(template: foregroundLayerTemplate, name: "neon-tube", imageName: "neon-tube.svg", opacity: 1, position: foregroundPosition),
        makeLayer(template: foregroundLayerTemplate, name: "neon-core", imageName: "neon-core.svg", opacity: 1, position: foregroundPosition)
    ]
    var foreground = foregroundTemplate
    foreground["layers"] = foregroundLayers
    groups[0] = foreground

    let backgroundTemplate = templateGroups[1]
    let backgroundLayerTemplate = (backgroundTemplate["layers"] as! [[String: Any]])[0]
    var backgroundLayer = backgroundLayerTemplate
    backgroundLayer["name"] = "neon-background"
    backgroundLayer["image-name"] = "Untitled 2.svg"
    backgroundLayer["hidden"] = false
    backgroundLayer["glass"] = false
    backgroundLayer["fill-specializations"] = fillSpecializations(
        ["linear-gradient": try definition.background.map(iconColor)],
        dark: ["linear-gradient": try definition.background.map(iconColor)]
    )
    backgroundLayer["opacity-specializations"] = fillSpecializations(1.0, dark: 1.0)
    var background = backgroundTemplate
    background["layers"] = [backgroundLayer]
    groups[1] = background

    var icon = template
    icon["groups"] = groups
    try JSONSerialization.data(withJSONObject: icon, options: [.prettyPrinted, .sortedKeys])
        .write(to: destination.appending(path: "icon.json"))
    print("Generated \(definition.title) at \(destination.path)")
}

extension Int {
    fileprivate func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

do {
    let arguments = try parseArguments(Array(CommandLine.arguments.dropFirst()))
    let definitions = try JSONDecoder().decode([NeonDefinition].self, from: Data(contentsOf: definitionsURL))
    let selected = definitions.filter { arguments.selectedIDs == nil || arguments.selectedIDs!.contains($0.id) }
    guard !selected.isEmpty else { throw GeneratorError.invalid("No matching neon definitions were selected.") }
    if let requested = arguments.selectedIDs {
        let known = Set(definitions.map(\.id))
        let missing = requested.subtracting(known)
        guard missing.isEmpty else { throw GeneratorError.invalid("Unknown neon IDs: \(missing.sorted().joined(separator: ", "))") }
    }
    let geometry = try verifyGeometry()
    let template = try JSONSerialization.jsonObject(with: Data(contentsOf: templateURL)) as! [String: Any]
    try FileManager.default.createDirectory(at: arguments.outputRoot, withIntermediateDirectories: true)
    for definition in selected {
        try generate(definition, into: arguments.outputRoot, geometry: geometry, template: template, force: arguments.force)
    }
    print("Generated \(selected.count) neon tube icon package(s).")
} catch {
    FileHandle.standardError.write(Data("Error: \(error)\n".utf8))
    exit(1)
}
