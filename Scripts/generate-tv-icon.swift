#!/usr/bin/env swift
// Draws the Apple TV app icon (two parallax layers) and Top Shelf images from the
// colours and shapes of Raul/AppIcon.icon. Icon Composer documents cannot target
// tvOS, so re-run this from the repository root after changing that icon:
//
//     swift Scripts/generate-tv-icon.swift

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let catalog = URL(fileURLWithPath: "Raul/TV/TVAssets.xcassets")
let brand = catalog.appending(path: "App Icon & Top Shelf Image.brandassets")
let space = CGColorSpace(name: CGColorSpace.displayP3)!

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [red, green, blue, alpha])!
}

func shade(_ base: CGColor, _ amount: CGFloat) -> CGColor {
    let c = base.components!
    let target: CGFloat = amount > 0 ? 1 : 0
    let mix = abs(amount)
    return color(c[0] + (target - c[0]) * mix, c[1] + (target - c[1]) * mix, c[2] + (target - c[2]) * mix, c[3])
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
}

/// Top to bottom, with the lower edge of each stripe in the icon's 1024 point canvas.
let stripes: [(CGColor, CGFloat)] = [
    (color(0.468, 0.723, 0.337), 136),
    (color(0.952, 0.732, 0.293), 317),
    (color(0.900, 0.534, 0.234), 501),
    (color(0.811, 0.285, 0.270), 685),
    (color(0.545, 0.259, 0.574), 867),
    (color(0.303, 0.642, 0.878), 1024)
]

func drawStripes(_ context: CGContext, _ size: CGSize) {
    var top: CGFloat = 0
    for (base, bottom) in stripes {
        let low = (size.height * (1 - bottom / 1024)).rounded()
        let high = (size.height * (1 - top / 1024)).rounded()
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: low, width: size.width, height: high - low))
        context.drawLinearGradient(
            gradient([shade(base, 0.18), base, shade(base, -0.06)]),
            start: CGPoint(x: 0, y: high), end: CGPoint(x: 0, y: low), options: []
        )
        context.restoreGState()
        top = bottom
    }
}

func drawTriangle(_ context: CGContext, _ size: CGSize) {
    // Smaller than in the square icon so the focus parallax never clips it.
    let scale = size.height / 1024 * 0.9
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: size.width / 2 + (x - 512) * scale, y: size.height / 2 + (502 - y) * scale)
    }
    let corners = [point(204, 156), point(888, 502), point(204, 848)]
    let path = CGMutablePath()
    path.move(to: point(204, 502))
    for index in 0..<3 {
        path.addArc(tangent1End: corners[index], tangent2End: corners[(index + 1) % 3], radius: 30 * scale)
    }
    path.closeSubpath()

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -18 * scale), blur: 46 * scale, color: color(0, 0, 0, 0.35))
    context.addPath(path)
    context.setFillColor(color(0.25, 0.92, 0.93, 0.9))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(path)
    context.clip()
    context.clear(path.boundingBox)
    context.drawLinearGradient(
        gradient([color(0.22, 0.98, 0.94, 0.94), color(0.20, 0.84, 0.84, 0.92), color(0.08, 0.66, 0.82, 0.94)]),
        start: point(300, 156), end: point(520, 848), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // Glass rim.
    context.addPath(path)
    context.setStrokeColor(color(1, 1, 1, 0.5))
    context.setLineWidth(16 * scale)
    context.strokePath()
    context.restoreGState()
}

func write(_ url: URL, width: Int, height: Int, opaque: Bool, _ draw: (CGContext, CGSize) -> Void) throws {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue)!
    draw(context, CGSize(width: width, height: height))
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

func writeJSON(_ folder: URL, _ contents: [String: Any]) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var contents = contents
    contents["info"] = ["author": "xcode", "version": 1] as [String: Any]
    let data = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: folder.appending(path: "Contents.json"))
}

func imageSet(_ folder: URL, width: Int, height: Int, scales: [Int], opaque: Bool,
              _ draw: (CGContext, CGSize) -> Void) throws {
    try writeJSON(folder, ["images": scales.map {
        ["filename": "\($0)x.png", "idiom": "tv", "scale": "\($0)x"]
    }])
    for scale in scales {
        try write(folder.appending(path: "\(scale)x.png"), width: width * scale, height: height * scale,
                  opaque: opaque, draw)
    }
}

func imageStack(_ name: String, width: Int, height: Int, scales: [Int]) throws {
    let stack = brand.appending(path: "\(name).imagestack")
    try writeJSON(stack, ["layers": [["filename": "Front.imagestacklayer"], ["filename": "Back.imagestacklayer"]]])
    for (layer, opaque, draw) in [("Front", false, drawTriangle), ("Back", true, drawStripes)] {
        let folder = stack.appending(path: "\(layer).imagestacklayer")
        try writeJSON(folder, [:])
        try imageSet(folder.appending(path: "Content.imageset"), width: width, height: height,
                     scales: scales, opaque: opaque, draw)
    }
}

try writeJSON(catalog, [:])
try writeJSON(brand, ["assets": [
    ["filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"],
    ["filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"],
    ["filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"],
    ["filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"]
]])
try imageStack("App Icon", width: 400, height: 240, scales: [1, 2])
try imageStack("App Icon - App Store", width: 1280, height: 768, scales: [1])
for (name, width) in [("Top Shelf Image", 1920), ("Top Shelf Image Wide", 2320)] {
    try imageSet(brand.appending(path: "\(name).imageset"), width: width, height: 720, scales: [1, 2], opaque: true) {
        drawStripes($0, $1)
        drawTriangle($0, $1)
    }
}
print("Wrote \(catalog.path)")
