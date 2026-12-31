#!/usr/bin/swift

import Foundation

struct VCRIcon {
    let id: String
    let title: String
    let background: [String]
    let channelA: String
    let channelB: String
    let sortOrder: Int
}

let definitions = [
    VCRIcon(id: "vcr-bleed", title: "VCR Bleed", background: ["#160B20", "#05050B"], channelA: "#FF255F", channelB: "#20E8FF", sortOrder: 10),
    VCRIcon(id: "vhs-magenta", title: "VHS Magenta", background: ["#1C071A", "#05050F"], channelA: "#FF18D0", channelB: "#4D6BFF", sortOrder: 20),
    VCRIcon(id: "tape-burn", title: "Tape Burn", background: ["#1A1208", "#070A05"], channelA: "#FF7A18", channelB: "#B4FF3C", sortOrder: 30)
]

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let fileManager = FileManager.default
let templateURL = root.appending(path: "Raul/AppIcon-blue.icon")
let sourceAssetsURL = templateURL.appending(path: "Assets")
let iconRoot = root.appending(path: "Raul")
let glitchBarsURL = root.appending(path: "Scripts/icon-sources/vcr-glitch-bars.svg")

func color(_ hex: String) -> String {
    let raw = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    let value = Int(raw, radix: 16) ?? 0
    let red = Double((value >> 16) & 0xff) / 255
    let green = Double((value >> 8) & 0xff) / 255
    let blue = Double(value & 0xff) / 255
    return String(format: "srgb:%.5f,%.5f,%.5f,1.00000", red, green, blue)
}

func fill(_ colors: [String]) -> [String: Any] {
    let stops = colors.count > 1 ? [colors[0], colors[colors.count - 1]] : [colors.first ?? "#000000", colors.first ?? "#000000"]
    let encoded = stops.map(color)
    return encoded[0] == encoded[1] ? ["solid": encoded[0]] : ["linear-gradient": encoded]
}

func setFill(_ layer: inout [String: Any], light: [String], dark: [String]) {
    layer["fill-specializations"] = [
        ["value": fill(light)],
        ["appearance": "dark", "value": fill(dark)]
    ]
}

func position(x: Double) -> [String: Any] {
    [
        "scale": 0.7,
        "translation-in-points": [x, -516.03125]
    ]
}

func playLayer(template: [String: Any], name: String, colors: [String], x: Double, opacity: Double, glass: Bool) -> [String: Any] {
    var layer = template
    layer["name"] = name
    layer["image-name"] = "play.svg"
    layer["glass"] = glass
    layer["position"] = position(x: x)
    layer["opacity-specializations"] = [
        ["value": opacity],
        ["appearance": "dark", "value": min(1, opacity + 0.08)]
    ]
    setFill(&layer, light: colors, dark: colors)
    return layer
}

let templateJSON = try JSONSerialization.jsonObject(
    with: Data(contentsOf: templateURL.appending(path: "icon.json"))
) as! [String: Any]
let templateGroups = templateJSON["groups"] as! [[String: Any]]
let templatePlayLayer = (templateGroups[0]["layers"] as! [[String: Any]])[0]
let templateBackgroundLayer = (templateGroups[2]["layers"] as! [[String: Any]])[0]

for definition in definitions {
    let destination = iconRoot.appending(path: "AppIcon-\(definition.id).icon")
    let destinationAssets = destination.appending(path: "Assets")
    if fileManager.fileExists(atPath: destination.path) { continue }
    try fileManager.createDirectory(at: destinationAssets, withIntermediateDirectories: true)

    for source in try fileManager.contentsOfDirectory(at: sourceAssetsURL, includingPropertiesForKeys: nil) {
        try fileManager.copyItem(at: source, to: destinationAssets.appending(path: source.lastPathComponent))
    }
    try fileManager.copyItem(at: glitchBarsURL, to: destinationAssets.appending(path: "vcr-glitch-bars.svg"))

    var object = templateJSON
    var groups = templateGroups

    var playGroup = groups[0]
    playGroup["layers"] = [
        playLayer(template: templatePlayLayer, name: "vcr-channel-a", colors: [definition.channelA], x: -367.8828125, opacity: 0.82, glass: false),
        playLayer(template: templatePlayLayer, name: "vcr-channel-b", colors: [definition.channelB], x: -343.8828125, opacity: 0.82, glass: false),
        playLayer(template: templatePlayLayer, name: "play", colors: ["#FFFFFF"], x: -355.8828125, opacity: 1, glass: true)
    ]
    groups[0] = playGroup

    var backgroundGroup = groups[2]
    var background = templateBackgroundLayer
    background["name"] = "vcr-background"
    background["image-name"] = "Untitled 2.svg"
    setFill(&background, light: definition.background, dark: definition.background)
    background["opacity-specializations"] = [["value": 1], ["appearance": "dark", "value": 1]]

    var glitchBars = templateBackgroundLayer
    glitchBars["name"] = "vcr-glitch-bars"
    glitchBars["image-name"] = "vcr-glitch-bars.svg"
    setFill(&glitchBars, light: ["#FFFFFF"], dark: ["#FFFFFF"])
    glitchBars["opacity-specializations"] = [["value": 0.38], ["appearance": "dark", "value": 0.5]]
    var backgroundLayers = backgroundGroup["layers"] as! [[String: Any]]
    backgroundLayers = [background, glitchBars]
    backgroundGroup["layers"] = backgroundLayers
    groups[2] = backgroundGroup
    object["groups"] = groups

    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: destination.appending(path: "icon.json"))
}

print("Generated \(definitions.count) VCR glitch icon bundles.")
