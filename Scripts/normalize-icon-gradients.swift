#!/usr/bin/swift

import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let icons = root.appending(path: "Raul")
let fileManager = FileManager.default

func normalize(_ value: Any) -> Any {
    if var object = value as? [String: Any] {
        for key in object.keys {
            if key == "linear-gradient", let colors = object[key] as? [String], !colors.isEmpty {
                let first = colors[0]
                let last = colors[colors.count - 1]
                if colors.allSatisfy({ $0 == first }) {
                    object.removeValue(forKey: "linear-gradient")
                    object["solid"] = first
                } else {
                    object[key] = [first, last]
                }
            } else if let child = object[key] {
                object[key] = normalize(child)
            }
        }
        return object
    }
    if let array = value as? [Any] { return array.map(normalize) }
    return value
}

var changed = 0
for url in try fileManager.contentsOfDirectory(at: icons, includingPropertiesForKeys: nil) where url.pathExtension == "icon" {
    let jsonURL = url.appending(path: "icon.json")
    guard fileManager.fileExists(atPath: jsonURL.path) else { continue }
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL))
    let normalized = normalize(object)
    let data = try JSONSerialization.data(withJSONObject: normalized, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: jsonURL)
    changed += 1
}
print("Normalized gradients in \(changed) icon bundles.")
