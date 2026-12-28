#!/usr/bin/swift

import Foundation

struct IconDefinition: Codable {
    let id: String
    let title: String
    let category: String
    let subcategory: String?
    let background: [String]
    let symbol: [String]
    let stripes: Bool?
    let stripeProportions: [Int]?
    let pixelated: Bool?
    let sortOrder: Int
}

struct IconManifest: Codable {
    let activeAlternateIconNames: [String]
    let icons: [IconDefinition]
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let catalogURL = root.appending(path: "Scripts/app-icon-catalog.json")
let iconsURL = root.appending(path: "Raul")
let manifest = try JSONDecoder().decode(IconManifest.self, from: Data(contentsOf: catalogURL))
let catalog = manifest.icons.filter { manifest.activeAlternateIconNames.contains("AppIcon-\($0.id)") }

func json(_ value: Any) -> [String: Any] {
    value as! [String: Any]
}

func color(_ hex: String) -> String {
    let raw = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    let value = Int(raw, radix: 16) ?? 0
    let red = Double((value >> 16) & 0xff) / 255
    let green = Double((value >> 8) & 0xff) / 255
    let blue = Double(value & 0xff) / 255
    return String(format: "srgb:%.5f,%.5f,%.5f,1.00000", red, green, blue)
}

func gradient(_ colors: [String]) -> [String: Any] {
    let stops = colors.isEmpty ? ["#000000", "#000000"] : colors.count == 1 ? [colors[0], colors[0]] : [colors[0], colors[colors.count - 1]]
    let encodedStops = stops.map(color)
    if encodedStops[0] == encodedStops[1] {
        return ["solid": encodedStops[0]]
    }
    return ["linear-gradient": encodedStops]
}

func fillSpecializations(light: [String], dark: [String]) -> [[String: Any]] {
    [["value": gradient(light)], ["appearance": "dark", "value": gradient(dark)]]
}

func setFills(_ layer: inout [String: Any], light: [String], dark: [String]) {
    layer["fill-specializations"] = fillSpecializations(light: light, dark: dark)
}

func writeJSON(_ object: Any, to url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url)
}

let isStripeIDs = Set(catalog.filter { $0.stripes == true }.map(\.id))
let isPixelatedIDs = Set(catalog.filter { $0.pixelated == true }.map(\.id))
let templates = [
    "gradient": iconsURL.appending(path: "AppIcon-blue.icon"),
    "stripe": iconsURL.appending(path: "AppIcon-pride.icon")
]

for entry in catalog {
    let name = "AppIcon-\(entry.id)"
    let destination = iconsURL.appending(path: "\(name).icon")
    if FileManager.default.fileExists(atPath: destination.path) {
        if isPixelatedIDs.contains(entry.id) {
            let pixelAsset = destination.appending(path: "Assets/play-pixel.svg")
            if FileManager.default.fileExists(atPath: pixelAsset.path) {
                try FileManager.default.removeItem(at: pixelAsset)
            }
            try FileManager.default.copyItem(at: root.appending(path: "Scripts/pixel-play.svg"), to: pixelAsset)
        }
        continue
    }

    let template = templates[isStripeIDs.contains(entry.id) ? "stripe" : "gradient"]!
    try FileManager.default.createDirectory(at: destination.appending(path: "Assets"), withIntermediateDirectories: true)
    let sourceAssets = template.appending(path: "Assets")
    for source in try FileManager.default.contentsOfDirectory(at: sourceAssets, includingPropertiesForKeys: nil) {
        try FileManager.default.copyItem(at: source, to: destination.appending(path: "Assets").appending(path: source.lastPathComponent))
    }

    if isPixelatedIDs.contains(entry.id) {
        let smoothPlay = destination.appending(path: "Assets/play.svg")
        try FileManager.default.removeItem(at: smoothPlay)
        try FileManager.default.copyItem(
            at: root.appending(path: "Scripts/pixel-play.svg"),
            to: destination.appending(path: "Assets/play-pixel.svg")
        )
    }

    let iconJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: template.appending(path: "icon.json"))) as! [String: Any]
    var rootObject = iconJSON
    var groups = rootObject["groups"] as! [[String: Any]]

    var playGroup = groups[0]
    var playLayers = playGroup["layers"] as! [[String: Any]]
    setFills(&playLayers[0], light: entry.symbol, dark: entry.symbol)
    if isPixelatedIDs.contains(entry.id) {
        playLayers[0]["image-name"] = "play-pixel.svg"
        playLayers[0]["name"] = "play-pixel"
    }
    playGroup["layers"] = playLayers
    groups[0] = playGroup

    if isStripeIDs.contains(entry.id) {
        var darkSymbolGroup = groups[1]
        var darkSymbolLayers = darkSymbolGroup["layers"] as! [[String: Any]]
        let darkColors = entry.background
        for (index, layer) in darkSymbolLayers.enumerated() {
            var updated = layer
            let selected = darkColors[min(index, darkColors.count - 1)]
            setFills(&updated, light: [selected], dark: [selected])
            darkSymbolLayers[index] = updated
        }
        darkSymbolGroup["layers"] = darkSymbolLayers
        groups[1] = darkSymbolGroup

        var lightBackgroundGroup = groups[2]
        var lightBackgroundLayers = lightBackgroundGroup["layers"] as! [[String: Any]]
        for (index, layer) in lightBackgroundLayers.enumerated() {
            var updated = layer
            let selected = entry.background[min(index, entry.background.count - 1)]
            setFills(&updated, light: [selected], dark: [selected])
            lightBackgroundLayers[index] = updated
        }
        lightBackgroundGroup["layers"] = lightBackgroundLayers
        groups[2] = lightBackgroundGroup
    } else {
        var backgroundGroup = groups[2]
        var backgroundLayers = backgroundGroup["layers"] as! [[String: Any]]
        var first = backgroundLayers[0]
        setFills(&first, light: entry.background, dark: entry.background)
        backgroundLayers[0] = first
        for index in 1..<backgroundLayers.count {
            var hidden = backgroundLayers[index]
            hidden["hidden"] = true
            backgroundLayers[index] = hidden
        }
        backgroundGroup["layers"] = backgroundLayers
        groups[2] = backgroundGroup
    }

    rootObject["groups"] = groups
    try writeJSON(rootObject, to: destination.appending(path: "icon.json"))
}

print("Generated \(catalog.count) catalog variants where missing.")
