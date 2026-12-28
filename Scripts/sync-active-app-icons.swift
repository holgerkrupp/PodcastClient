#!/usr/bin/swift

import Foundation

struct IconManifest: Decodable {
    let activeAlternateIconNames: [String]
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let manifestURL = root.appending(path: "Scripts/app-icon-catalog.json")
let projectURL = root.appending(path: "Up Next.xcodeproj/project.pbxproj")
let activeRoot = root.appending(path: "Raul")
let archiveRoot = root.appending(path: "AppIconArchive")
let fileManager = FileManager.default

let manifest = try JSONDecoder().decode(
    IconManifest.self,
    from: Data(contentsOf: manifestURL)
)
let activeNames = Set(["AppIcon"] + manifest.activeAlternateIconNames)

func moveBundles(
    from sourceDirectory: URL,
    to archiveDirectory: URL,
    activeDirectory: URL,
    suffix: String
) throws {
    try fileManager.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)

    let sourceItems = (try? fileManager.contentsOfDirectory(
        at: sourceDirectory,
        includingPropertiesForKeys: nil
    )) ?? []
    for item in sourceItems where item.pathExtension == suffix {
        let name = item.deletingPathExtension().lastPathComponent
        guard activeNames.contains(name) == false else { continue }
        let destination = archiveDirectory.appending(path: item.lastPathComponent)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: item, to: destination)
    }

    let archivedItems = (try? fileManager.contentsOfDirectory(
        at: archiveDirectory,
        includingPropertiesForKeys: nil
    )) ?? []
    for item in archivedItems where item.pathExtension == suffix {
        let name = item.deletingPathExtension().lastPathComponent
        guard activeNames.contains(name) else { continue }
        let destination = activeDirectory.appending(path: item.lastPathComponent)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: item, to: destination)
    }
}

try moveBundles(
    from: activeRoot,
    to: archiveRoot.appending(path: "Icons"),
    activeDirectory: activeRoot,
    suffix: "icon"
)
try moveBundles(
    from: activeRoot.appending(path: "Assets.xcassets/iconPreviews"),
    to: archiveRoot.appending(path: "Previews"),
    activeDirectory: activeRoot.appending(path: "Assets.xcassets/iconPreviews"),
    suffix: "imageset"
)

let alternateNames = manifest.activeAlternateIconNames.joined(separator: " ")
var project = try String(contentsOf: projectURL, encoding: .utf8)
let pattern = try NSRegularExpression(
    pattern: #"(?m)^(\s*ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES\s*=\s*)"[^"]*"(;)\s*$"#
)
let range = NSRange(project.startIndex..<project.endIndex, in: project)
let matches = pattern.matches(in: project, range: range)
guard matches.isEmpty == false else {
    throw NSError(domain: "AppIcons", code: 1, userInfo: [NSLocalizedDescriptionKey: "No alternate-icon build settings found"])
}
for match in matches.reversed() {
    let lineRange = match.range
    guard let swiftRange = Range(lineRange, in: project),
          let prefixRange = Range(match.range(at: 1), in: project),
          let suffixRange = Range(match.range(at: 2), in: project) else { continue }
    let prefix = String(project[prefixRange])
    let suffix = String(project[suffixRange])
    project.replaceSubrange(swiftRange, with: "\(prefix)\"\(alternateNames)\"\(suffix)")
}
try project.write(to: projectURL, atomically: true, encoding: .utf8)

print("Synchronized \(activeNames.count) active app icons and updated \(matches.count) build configurations.")
