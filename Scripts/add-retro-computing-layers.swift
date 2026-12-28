#!/usr/bin/swift

import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconRoot = root.appending(path: "Raul")
let sourceRoot = root.appending(path: "Scripts/icon-sources")

let layerPlan: [String: [String]] = [
    "system-7": ["retro-titlebar.svg", "retro-bevel.svg"],
    "platinum": ["retro-bevel.svg", "retro-titlebar.svg"],
    "imac-flower-power": ["retro-plastic.svg", "retro-pinstripe.svg"],
    "aqua-2001": ["retro-pinstripe.svg", "retro-plastic.svg"],
    "brushed-metal": ["retro-pinstripe.svg", "retro-bevel.svg"],
    "black-cube": ["retro-bevel.svg", "retro-plastic.svg"],
    "workspace": ["retro-bevel.svg", "retro-titlebar.svg"],
    "display-postscript": ["retro-dither.svg", "retro-bevel.svg"],
    "dos-prompt": ["retro-titlebar.svg", "retro-bevel.svg"],
    "dos-shell": ["retro-titlebar.svg", "retro-bevel.svg"],
    "chicago": ["retro-titlebar.svg", "retro-bevel.svg"],
    "classic-button": ["retro-bevel.svg"],
    "mp3-classic": ["retro-bevel.svg", "retro-spectrum.svg"]
]

for (id, sources) in layerPlan {
    let iconURL = iconRoot.appending(path: "AppIcon-\(id).icon")
    let assetsURL = iconURL.appending(path: "Assets")
    for source in sources {
        let sourceURL = sourceRoot.appending(path: source)
        let destination = assetsURL.appending(path: source)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: sourceURL, to: destination)
    }

    let jsonURL = iconURL.appending(path: "icon.json")
    var rootObject = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as! [String: Any]
    var groups = rootObject["groups"] as! [[String: Any]]
    var layers = groups[2]["layers"] as! [[String: Any]]
    guard let template = layers.first else { continue }
    for source in sources {
        var layer = template
        layer["name"] = source.replacing(".svg", with: "")
        layer["image-name"] = source
        layer["hidden"] = false
        layer["opacity"] = 0.84
        layer["opacity-specializations"] = [["value": 0.84], ["appearance": "dark", "value": 0.84]]
        layer["fill-specializations"] = [["value": "automatic"], ["appearance": "dark", "value": "automatic"]]
        layers.append(layer)
    }
    groups[2]["layers"] = layers
    rootObject["groups"] = groups
    let data = try JSONSerialization.data(withJSONObject: rootObject, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: jsonURL)
}

print("Added reusable retro computing layers to \(layerPlan.count) icons.")
