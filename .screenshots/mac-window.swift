// Helper for `capture.py mac`.
//   list PID              prints "id width height" for each on-screen window of the process
//   compose IN OUT W H    centres a window picture on an opaque W x H background
import AppKit

let arguments = CommandLine.arguments
switch arguments[1] {
case "list":
    let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in windows where window[kCGWindowOwnerPID as String] as? Int == Int(arguments[2]) {
        guard window[kCGWindowLayer as String] as? Int == 0, window[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = window[kCGWindowBounds as String] as? [String: Double],
              let width = bounds["Width"], let height = bounds["Height"], width > 300, height > 300 else { continue }
        print(window[kCGWindowNumber as String] as? Int ?? 0, Int(width), Int(height))
    }
case "compose":
    guard let source = NSImage(contentsOfFile: arguments[2])?.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let width = Int(arguments[4]), let height = Int(arguments[5]),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { exit(1) }
    let colors = [CGColor(red: 0.98, green: 0.72, blue: 0.40, alpha: 1), CGColor(red: 0.86, green: 0.36, blue: 0.33, alpha: 1)]
    let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: CGPoint(x: width, y: 0), options: [])
    let scale = min(1, Double(width) * 0.92 / Double(source.width), Double(height) * 0.92 / Double(source.height))
    let size = CGSize(width: Double(source.width) * scale, height: Double(source.height) * scale)
    context.interpolationQuality = .high
    context.setShadow(offset: CGSize(width: 0, height: -20), blur: 60, color: CGColor(gray: 0, alpha: 0.35))
    context.draw(source, in: CGRect(x: (Double(width) - size.width) / 2, y: (Double(height) - size.height) / 2,
                                    width: size.width, height: size.height))
    let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: URL(fileURLWithPath: arguments[3]))
default:
    exit(2)
}
