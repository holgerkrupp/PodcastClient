#!/usr/bin/swift

import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let catalogURL = root.appending(path: "Scripts/app-icon-catalog.json")
let iconRoot = root.appending(path: "Raul")
let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [String: Any]
let catalog = manifest["icons"] as! [[String: Any]]

func referencedImages(_ value: Any, into result: inout Set<String>) {
    if let object = value as? [String: Any] {
        if let image = object["image-name"] as? String { result.insert(image) }
        for child in object.values { referencedImages(child, into: &result) }
    } else if let array = value as? [Any] {
        for child in array { referencedImages(child, into: &result) }
    }
}

var optimized = 0
for definition in catalog {
    guard let id = definition["id"] as? String else { continue }
    guard definition["stripes"] as? Bool != true else { continue }
    let iconURL = iconRoot.appending(path: "AppIcon-\(id).icon")
    let jsonURL = iconURL.appending(path: "icon.json")
    guard FileManager.default.fileExists(atPath: jsonURL.path) else { continue }
    var metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as! [String: Any]
    var groups = metadata["groups"] as! [[String: Any]]
    guard groups.count >= 3 else { continue }

    // Group 1 is the hidden six-slice dark play treatment from the striped
    // template. Non-striped icons use the normal play layer in group 0.
    groups.remove(at: 1)
    var backgroundGroup = groups[1]
    if var layers = backgroundGroup["layers"] as? [[String: Any]], layers.count > 1 {
        layers = [layers[0]] + layers.dropFirst().filter { ($0["image-name"] as? String) != "Untitled 2.svg" }
        backgroundGroup["layers"] = layers
        groups[1] = backgroundGroup
    }
    metadata["groups"] = groups

    var used = Set<String>()
    referencedImages(metadata, into: &used)
    let assetsURL = iconURL.appending(path: "Assets")
    for asset in try FileManager.default.contentsOfDirectory(at: assetsURL, includingPropertiesForKeys: nil) {
        if asset.pathExtension.lowercased() == "svg" && used.contains(asset.lastPathComponent) == false {
            try FileManager.default.removeItem(at: asset)
        }
    }
    let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: jsonURL)
    optimized += 1
}

print("Optimized \(optimized) non-striped generated icon bundles.")
