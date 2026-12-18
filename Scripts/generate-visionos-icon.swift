// Renders the visionOS app icon layers from the artwork in Raul/AppIcon.icon.
// visionOS wants a solid image stack, which Icon Composer files don't provide.
// Run from the repository root: swift Scripts/generate-visionos-icon.swift
import AppKit

let size = 1024
let stack = URL(filePath: "Raul/Assets.xcassets/AppIcon-visionOS.solidimagestack")
// Colors of the dark appearance in AppIcon.icon, one per stripe of the triangle.
let stripes: [(name: String, r: CGFloat, g: CGFloat, b: CGFloat)] = [
    ("6", 0.27295, 0.60840, 0.84131), ("5", 0.54248, 0.26025, 0.57910),
    ("4", 0.81348, 0.28467, 0.27124), ("3", 0.90332, 0.53320, 0.23291),
    ("2", 0.95264, 0.73096, 0.29297), ("1", 0.46851, 0.72314, 0.33813),
]
let space = CGColorSpace(name: CGColorSpace.displayP3)!

func context() -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
let bounds = CGRect(x: 0, y: 0, width: size, height: size)

func write(_ image: CGImage, layer: String) throws {
    let layerURL = stack.appending(path: "\(layer).solidimagestacklayer")
    let imageSet = layerURL.appending(path: "Content.imageset")
    try FileManager.default.createDirectory(at: imageSet, withIntermediateDirectories: true)
    let info = "\"info\" : { \"author\" : \"xcode\", \"version\" : 1 }"
    try "{ \(info) }\n".write(to: layerURL.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    try "{ \"images\" : [ { \"filename\" : \"\(layer).png\", \"idiom\" : \"vision\", \"scale\" : \"2x\" } ], \(info) }\n"
        .write(to: imageSet.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    try png.write(to: imageSet.appending(path: "\(layer).png"))
}

let front = context()
for stripe in stripes {
    let svg = NSImage(contentsOfFile: "Raul/AppIcon.icon/Assets/\(stripe.name).svg")!
    var rect = bounds
    let shape = svg.cgImage(forProposedRect: &rect, context: nil, hints: nil)!
    let tinted = context()
    tinted.draw(shape, in: bounds)
    tinted.setBlendMode(.sourceIn)
    tinted.setFillColor(CGColor(colorSpace: space, components: [stripe.r, stripe.g, stripe.b, 1])!)
    tinted.fill(bounds)
    front.draw(tinted.makeImage()!, in: bounds)
}

let back = context()
let gradient = CGGradient(colorsSpace: space, colors: [
    CGColor(colorSpace: space, components: [0.2, 0.2, 0.2, 1])!,
    CGColor(colorSpace: space, components: [0.08, 0.08, 0.08, 1])!,
] as CFArray, locations: nil)!
back.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size), end: .zero, options: [])

try write(front.makeImage()!, layer: "Front")
try write(back.makeImage()!, layer: "Back")
try """
{ "info" : { "author" : "xcode", "version" : 1 },
  "layers" : [ { "filename" : "Front.solidimagestacklayer" }, { "filename" : "Back.solidimagestacklayer" } ] }

""".write(to: stack.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
