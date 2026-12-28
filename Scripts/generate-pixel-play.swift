#!/usr/bin/swift

import Foundation

// The upper half is the only hand-authored geometry. The lower half is mirrored
// programmatically so corresponding steps can never drift apart.
let upperRows = [
    "##.........",
    "###........",
    "####.......",
    "#####......",
    "######....."
]
let centerRow = "###########"
let rows = upperRows + [centerRow] + upperRows.reversed()
precondition(rows.allSatisfy { $0.count == 11 && $0.contains(where: { $0 == "#" }) })

let pixel = 64.0
let origin = (1024.0 - pixel * 11.0) / 2.0
var rectangles: [String] = []
for (row, mask) in rows.enumerated() {
    for (column, value) in mask.enumerated() where value == "#" {
        let x = origin + Double(column) * pixel
        let y = origin + Double(row) * pixel
        let format = #"    <rect x="%.0f" y="%.0f" width="%.0f" height="%.0f"/>"#
        rectangles.append(String(format: format, x, y, pixel, pixel))
    }
}

let svg = """
<?xml version="1.0" encoding="UTF-8" standalone="no"?>
<svg width="100%" height="100%" viewBox="0 0 1024 1024" version="1.1" xmlns="http://www.w3.org/2000/svg" shape-rendering="crispEdges">
  <g>
\(rectangles.joined(separator: "\n"))
  </g>
</svg>
"""

let destination = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: "Scripts/pixel-play.svg")
try svg.data(using: .utf8)!.write(to: destination)
print("Wrote \(rectangles.count) square pixels to \(destination.path)")
