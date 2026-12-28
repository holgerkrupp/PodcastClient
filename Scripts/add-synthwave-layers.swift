#!/usr/bin/swift

import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconRoot = root.appending(path: "Raul")
let sourceRoot = root.appending(path: "Scripts/icon-sources")

let layerPlan: [String: [String]] = [
    "outrun-sunset": ["synthwave-sunset.svg", "synthwave-grid.svg"],
    "neon-horizon": ["synthwave-sunset.svg", "synthwave-mountains.svg", "synthwave-grid.svg"],
    "laser-drive": ["synthwave-grid.svg"],
    "retro-chrome": ["synthwave-sunset.svg", "synthwave-grid.svg"],
    "vector-valley": ["synthwave-mountains.svg", "synthwave-grid.svg"],
    "pixel-outrun": ["synthwave-sunset.svg", "synthwave-grid.svg"]
]

let specialPlay: [String: String] = [
    "outrun-sunset": "synthwave-segmented-play.svg",
    "laser-drive": "synthwave-play-outline.svg"
]

for (id, sources) in layerPlan {
    let iconURL = iconRoot.appending(path: "AppIcon-\(id).icon")
    let assetsURL = iconURL.appending(path: "Assets")
    for source in sources {
        let sourceURL = sourceRoot.appending(path: source)
        let destination = assetsURL.appending(path: source)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destination)
    }
    if let playSource = specialPlay[id] {
        let sourceURL = sourceRoot.appending(path: playSource)
        let destination = assetsURL.appending(path: playSource)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: sourceURL, to: destination)
    }

    let jsonURL = iconURL.appending(path: "icon.json")
    var rootObject = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as! [String: Any]
    var groups = rootObject["groups"] as! [[String: Any]]
    var playLayers = groups[0]["layers"] as! [[String: Any]]
    if let replacement = specialPlay[id] {
        playLayers[0]["image-name"] = replacement
        playLayers[0]["name"] = "\(id)-play"
    }
    groups[0]["layers"] = playLayers

    var backgroundLayers = groups[2]["layers"] as! [[String: Any]]
    guard let template = backgroundLayers.first else { continue }
    for source in sources {
        var layer = template
        layer["name"] = source.replacing(".svg", with: "")
        layer["image-name"] = source
        layer["hidden"] = false
        layer["opacity"] = 0.88
        layer["opacity-specializations"] = [
            ["value": 0.88],
            ["appearance": "dark", "value": 0.88]
        ]
        layer["fill-specializations"] = [
            ["value": "automatic"],
            ["appearance": "dark", "value": "automatic"]
        ]
        backgroundLayers.append(layer)
    }
    groups[0]["layers"] = playLayers
    groups[2]["layers"] = backgroundLayers
    rootObject["groups"] = groups
    let data = try JSONSerialization.data(withJSONObject: rootObject, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: jsonURL)
}

print("Added shared Synthwave layers to \(layerPlan.count) icons.")
