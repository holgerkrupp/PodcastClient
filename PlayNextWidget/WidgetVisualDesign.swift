import SwiftUI
import CoreGraphics
import ESADesignKit
import ImageIO
import WidgetKit
#if canImport(UIKit)
import UIKit
typealias WidgetPlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias WidgetPlatformImage = NSImage
#endif

struct WidgetDesignPalette {
    let background: Color
    let primary: Color
    let secondary: Color
    let control: Color
    let accent: Color
    /// The sharp cover fills the widget behind the content.
    var showsCover = false
}

private struct WidgetDesignPaletteKey: EnvironmentKey {
    static let defaultValue = WidgetDesignPalette(
        background: WidgetVisualDesign.systemBackground,
        primary: .primary,
        secondary: .secondary,
        control: .primary,
        accent: Color("AccentColor")
    )
}

extension EnvironmentValues {
    var widgetDesignPalette: WidgetDesignPalette {
        get { self[WidgetDesignPaletteKey.self] }
        set { self[WidgetDesignPaletteKey.self] = newValue }
    }
}

enum WidgetVisualDesign {
    static let appGroupID = "group.de.holgerkrupp.PodcastClient"
    static let preferenceKey = "upNext.widgetAppearance.v1"

    private struct AppearanceSnapshot: Decodable {
        let schemaVersion: Int
        let visualStyle: String
        let uniformColorRGB: String?
        /// Missing from older v1 snapshots; use the standard blur.
        let artworkBlurLevel: Int?
    }

    private static var appearance: AppearanceSnapshot? {
        guard let data = UserDefaults(suiteName: appGroupID)?.data(forKey: preferenceKey),
              let value = try? JSONDecoder().decode(AppearanceSnapshot.self, from: data),
              value.schemaVersion == 1 else { return nil }
        return value
    }

    static var selectedStyle: String {
        appearance?.visualStyle ?? "artwork"
    }

    static var artworkBlurLevel: ESAArtworkBlurLevel {
        ESAArtworkBlurLevel(rawValue: appearance?.artworkBlurLevel ?? ESAArtworkBlurLevel.standard.rawValue)
            ?? .standard
    }

    static var systemBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        .clear
        #endif
    }

    /// Decodes no more pixels than needed; widgets have a small memory budget.
    static func artwork(named fileName: String?, maxPixelSize: Int = 600) -> WidgetPlatformImage? {
        guard let fileName,
              let url = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
                .appendingPathComponent(fileName),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
              ] as CFDictionary) else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cgImage, size: .zero)
        #else
        return nil
        #endif
    }

    static func palette(
        style: String,
        artwork: WidgetPlatformImage?,
        colorScheme: ColorScheme
    ) -> WidgetDesignPalette {
        switch style {
        case "uniform":
            let fallback = colorScheme == .light ? "#D4EDE6" : "#1A3B38"
            let rgb = Self.validatedRGB(appearance?.uniformColorRGB) ?? fallback
            let components = Self.rgbComponents(rgb)
            let luminance = components.map(Self.relativeLuminance) ?? 0.04
            let foreground: Color = luminance > 0.179 ? .black : .white
            return WidgetDesignPalette(
                background: Self.color(rgb) ?? systemBackground,
                primary: foreground,
                secondary: foreground,
                control: foreground,
                accent: foreground
            )
        case "adaptiveColor":
            return adaptivePalette(for: artwork, colorScheme: colorScheme)
        default:
            return WidgetDesignPalette(
                background: systemBackground,
                primary: .primary,
                secondary: .secondary,
                control: .primary,
                accent: Color("AccentColor")
            )
        }
    }

    private static func validatedRGB(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard text.count == 6, text.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + text.uppercased()
    }

    private static func rgbComponents(_ value: String) -> (Double, Double, Double)? {
        guard let value = validatedRGB(value), let number = UInt32(value.dropFirst(), radix: 16) else { return nil }
        return (Double((number >> 16) & 255) / 255, Double((number >> 8) & 255) / 255, Double(number & 255) / 255)
    }

    private static func relativeLuminance(_ rgb: (Double, Double, Double)) -> Double {
        func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
    }

    private static func color(_ value: String) -> Color? {
        guard let (red, green, blue) = rgbComponents(value) else { return nil }
        return Color(red: red, green: green, blue: blue)
    }

    private static func adaptivePalette(for artwork: WidgetPlatformImage?, colorScheme: ColorScheme) -> WidgetDesignPalette {
        let (red, green, blue) = artwork.flatMap(averageColor) ?? (0.16, 0.18, 0.22)
        let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let target: Double
        let foreground: Color
        if colorScheme == .light {
            target = max(luminance, 0.84)
            foreground = .black
        } else {
            target = min(luminance, 0.12)
            foreground = .white
        }

        let blend: Double
        if colorScheme == .light {
            blend = luminance >= 1 ? 0 : min(max((target - luminance) / (1 - luminance), 0), 1)
        } else {
            blend = luminance <= 0 ? 0 : min(max(1 - target / luminance, 0), 1)
        }
        let resolved = Color(
            red: red + ((colorScheme == .light ? 1 : 0) - red) * blend,
            green: green + ((colorScheme == .light ? 1 : 0) - green) * blend,
            blue: blue + ((colorScheme == .light ? 1 : 0) - blue) * blend
        )
        return WidgetDesignPalette(
            background: resolved,
            primary: foreground,
            secondary: foreground.opacity(0.84),
            control: foreground,
            accent: Color("AccentColor")
        )
    }

    private static func averageColor(_ image: WidgetPlatformImage) -> (Double, Double, Double)? {
        #if canImport(UIKit)
        guard let cgImage = image.cgImage else { return nil }
        #elseif canImport(AppKit)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        return nil
        #endif
        guard let context = CGContext(
                data: nil,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let pixel = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return (
            Double(pixel[0]) / 255,
            Double(pixel[1]) / 255,
            Double(pixel[2]) / 255
        )
    }

    static func image(_ image: WidgetPlatformImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: image)
        #elseif canImport(AppKit)
        Image(nsImage: image)
        #else
        Image(systemName: "waveform")
        #endif
    }
}

private struct WidgetVisualDesignModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.showsWidgetContainerBackground) private var showsContainerBackground
    @Environment(\.widgetRenderingMode) private var renderingMode
    let style: String
    let artwork: WidgetPlatformImage?
    let showsSharpCover: Bool

    /// False whenever the system drops or tints the background, so the content
    /// keeps its own cover and system colors there.
    private var showsCover: Bool {
        showsSharpCover && style == "artwork" && artwork != nil
            && showsContainerBackground && renderingMode == .fullColor
            && colorSchemeContrast != .increased && !reduceTransparency
    }

    private var palette: WidgetDesignPalette {
        guard showsCover else {
            return WidgetVisualDesign.palette(style: style, artwork: artwork, colorScheme: colorScheme)
        }
        return WidgetDesignPalette(
            background: .black,
            primary: .white,
            secondary: .white.opacity(0.85),
            control: .white,
            accent: Color("AccentColor"),
            showsCover: true
        )
    }

    func body(content: Content) -> some View {
        content
            .foregroundStyle(palette.primary)
            .tint(palette.accent)
            .environment(\.widgetDesignPalette, palette)
            // Keeps gauge tracks and placeholders legible on the dimmed cover.
            .environment(\.colorScheme, showsCover ? .dark : colorScheme)
    }
}

extension View {
    func widgetVisualDesign(style: String, artwork: WidgetPlatformImage?, showsSharpCover: Bool = false) -> some View {
        modifier(WidgetVisualDesignModifier(style: style, artwork: artwork, showsSharpCover: showsSharpCover))
    }
}

struct WidgetVisualDesignBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let style: String
    let artwork: WidgetPlatformImage?
    /// Blurs and frosts the cover like the app's episode rows; otherwise it
    /// stays sharp with a darkened lower part.
    var isFrosted = false

    var body: some View {
        if style != "artwork" {
            WidgetVisualDesign.palette(style: style, artwork: artwork, colorScheme: colorScheme).background
        } else if let artwork, colorSchemeContrast != .increased, !reduceTransparency {
            Color.black
                .overlay {
                    WidgetVisualDesign.image(artwork)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: isFrosted ? WidgetVisualDesign.artworkBlurLevel.rowBlurRadius : 0, opaque: true)
                }
                .overlay { overlay }
                .clipped()
        } else {
            WidgetVisualDesign.systemBackground
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if isFrosted {
            Rectangle().fill(WidgetVisualDesign.artworkBlurLevel.rowMaterial)
        } else {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.2),
                    .init(color: .black.opacity(0.65), location: 0.55),
                    .init(color: .black.opacity(0.88), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}
