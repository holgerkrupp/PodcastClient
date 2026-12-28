import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum AppIconPlatform: String, Hashable, Sendable {
    case iOS
}

enum AppIconCategory: String, CaseIterable, Hashable, Identifiable, Sendable {
    case classic
    case solidColors
    case gradients
    case retro
    case neonRetro = "neon-retro"
    case pixelGaming = "pixel-gaming"
    case retroComputing = "retro-computing"
    case neonTubes = "neon-tubes"
    case metallic
    case multicolor
    case pride
    case seasons

    var id: Self { self }

    var title: String {
        switch self {
        case .classic: String(localized: "Classic")
        case .solidColors: String(localized: "Solid Colors")
        case .gradients: String(localized: "Gradients")
        case .retro: String(localized: "Retro")
        case .neonRetro: String(localized: "Neon & Retro")
        case .pixelGaming: String(localized: "Pixel Gaming")
        case .retroComputing: String(localized: "Retro Computing")
        case .neonTubes: String(localized: "Neon Tubes")
        case .metallic: String(localized: "Metallic & Special Finishes")
        case .multicolor: String(localized: "Multicolor")
        case .pride: String(localized: "Pride")
        case .seasons: String(localized: "Seasons")
        }
    }

    var systemImage: String {
        switch self {
        case .classic: "app"
        case .solidColors: "circle.fill"
        case .gradients: "circle.lefthalf.filled"
        case .retro: "desktopcomputer"
        case .neonRetro: "bolt.horizontal.circle.fill"
        case .pixelGaming: "gamecontroller.fill"
        case .retroComputing: "desktopcomputer"
        case .neonTubes: "lightbulb.max.fill"
        case .metallic: "sparkles"
        case .multicolor: "paintpalette.fill"
        case .pride: "rainbow"
        case .seasons: "calendar"
        }
    }
}

enum AppIconSubcategory: String, CaseIterable, Hashable, Identifiable, Sendable {
    case winter
    case spring
    case summer
    case autumn
    case neon1980s = "1980s"
    case neon1990s = "1990s"
    case neon2000s = "2000s"
    case synthwaveOutrun = "synthwave-outrun"
    case imacColors = "imac-colors"
    case classicApple = "classic-apple"
    case nextInspired = "next-inspired"
    case dosInspired = "dos-inspired"
    case windows95Inspired = "windows-95-inspired"
    case classicMediaPlayers = "classic-media-players"
    case classicNeon = "classic-neon"
    case multicolorNeon = "multicolor-neon"

    var id: Self { self }

    var title: String {
        switch self {
        case .winter: String(localized: "Winter")
        case .spring: String(localized: "Spring")
        case .summer: String(localized: "Summer")
        case .autumn: String(localized: "Autumn")
        case .neon1980s: String(localized: "1980s")
        case .neon1990s: String(localized: "1990s")
        case .neon2000s: String(localized: "2000s")
        case .synthwaveOutrun: String(localized: "Synthwave & Outrun")
        case .imacColors: String(localized: "iMac Colors")
        case .classicApple: String(localized: "Classic Apple")
        case .nextInspired: String(localized: "NeXT-inspired")
        case .dosInspired: String(localized: "DOS-inspired")
        case .windows95Inspired: String(localized: "Windows 95-inspired")
        case .classicMediaPlayers: String(localized: "Classic Media Players")
        case .classicNeon: String(localized: "Classic Neon")
        case .multicolorNeon: String(localized: "Multicolor Neon")
        }
    }

    var systemImage: String {
        switch self {
        case .winter: "snowflake"
        case .spring: "leaf"
        case .summer: "sun.max"
        case .autumn: "leaf.fill"
        case .neon1980s: "sparkles"
        case .neon1990s: "bolt.fill"
        case .neon2000s: "rectangle.grid.2x2.fill"
        case .synthwaveOutrun: "waveform.path.ecg"
        case .imacColors: "paintpalette.fill"
        case .classicApple: "apple.terminal"
        case .nextInspired: "cube.fill"
        case .dosInspired: "terminal.fill"
        case .windows95Inspired: "rectangle.on.rectangle"
        case .classicMediaPlayers: "play.rectangle.fill"
        case .classicNeon: "lightbulb.fill"
        case .multicolorNeon: "rainbow"
        }
    }

    var category: AppIconCategory {
        switch self {
        case .winter, .spring, .summer, .autumn:
            .seasons
        case .neon1980s, .neon1990s, .neon2000s, .synthwaveOutrun:
            .neonRetro
        case .imacColors, .classicApple, .nextInspired, .dosInspired, .windows95Inspired, .classicMediaPlayers:
            .retroComputing
        case .classicNeon, .multicolorNeon:
            .neonTubes
        }
    }
}

struct AlternateAppIcon: Identifiable, Hashable, Sendable {
    let id: String
    let iconName: String?
    let title: String
    let category: AppIconCategory
    let subcategory: AppIconSubcategory?
    let previewAssetName: String
    let sortOrder: Int
    let supportedPlatforms: Set<AppIconPlatform>

    static let primaryID = "primary"
    static let favoritesStorageKey = "AppIcon.favoriteIDs"

    var searchableText: String {
        [title, category.title, subcategory?.title].compactMap { $0 }.joined(separator: " ")
    }

    static var allCases: [AlternateAppIcon] {
        AppIconCatalog.icons
    }

    @MainActor
    static var currentIdentifier: String {
#if canImport(UIKit)
        UIApplication.shared.alternateIconName ?? primaryID
#else
        primaryID
#endif
    }

    init?(id: String) {
        guard let icon = Self.allCases.first(where: { $0.id == id }) else { return nil }
        self = icon
    }

    fileprivate init(
        id: String,
        iconName: String?,
        title: String,
        category: AppIconCategory,
        subcategory: AppIconSubcategory? = nil,
        sortOrder: Int,
        supportedPlatforms: Set<AppIconPlatform> = [.iOS]
    ) {
        self.id = id
        self.iconName = iconName
        self.title = title
        self.category = category
        self.subcategory = subcategory
        self.previewAssetName = "iconPreviews/\(iconName ?? "AppIcon")"
        self.sortOrder = sortOrder
        self.supportedPlatforms = supportedPlatforms
    }
}

enum AppIconCatalog {
    static let icons: [AlternateAppIcon] = [
        AlternateAppIcon(
            id: AlternateAppIcon.primaryID,
            iconName: nil,
            title: String(localized: "6 Colors"),
            category: .classic,
            sortOrder: 0
        ),
        AlternateAppIcon(
            id: "AppIcon-progress",
            iconName: "AppIcon-progress",
            title: String(localized: "Progress"),
            category: .classic,
            sortOrder: 1
        ),

        AlternateAppIcon(id: "AppIcon-green", iconName: "AppIcon-green", title: String(localized: "Green"), category: .solidColors, sortOrder: 10),
        AlternateAppIcon(id: "AppIcon-yellow", iconName: "AppIcon-yellow", title: String(localized: "Yellow"), category: .solidColors, sortOrder: 11),
        AlternateAppIcon(id: "AppIcon-orange", iconName: "AppIcon-orange", title: String(localized: "Orange"), category: .solidColors, sortOrder: 12),
        AlternateAppIcon(id: "AppIcon-red", iconName: "AppIcon-red", title: String(localized: "Red"), category: .solidColors, sortOrder: 13),
        AlternateAppIcon(id: "AppIcon-purple", iconName: "AppIcon-purple", title: String(localized: "Purple"), category: .solidColors, sortOrder: 14),
        AlternateAppIcon(id: "AppIcon-blue", iconName: "AppIcon-blue", title: String(localized: "Blue"), category: .solidColors, sortOrder: 15),

        AlternateAppIcon(id: "AppIcon-sunset", iconName: "AppIcon-sunset", title: String(localized: "Sunset"), category: .gradients, sortOrder: 20),
        AlternateAppIcon(id: "AppIcon-midnight", iconName: "AppIcon-midnight", title: String(localized: "Midnight"), category: .gradients, sortOrder: 21),
        AlternateAppIcon(id: "AppIcon-aurora", iconName: "AppIcon-aurora", title: String(localized: "Aurora"), category: .gradients, sortOrder: 22),
        AlternateAppIcon(id: "AppIcon-ocean", iconName: "AppIcon-ocean", title: String(localized: "Ocean"), category: .gradients, sortOrder: 23),
        AlternateAppIcon(id: "AppIcon-rose-gold", iconName: "AppIcon-rose-gold", title: String(localized: "Rose Gold"), category: .gradients, sortOrder: 24),
        AlternateAppIcon(id: "AppIcon-lavender", iconName: "AppIcon-lavender", title: String(localized: "Lavender"), category: .gradients, sortOrder: 25),

        AlternateAppIcon(id: "AppIcon-macintosh", iconName: "AppIcon-macintosh", title: String(localized: "Macintosh"), category: .retro, sortOrder: 30),
        AlternateAppIcon(id: "AppIcon-bondi-blue", iconName: "AppIcon-bondi-blue", title: String(localized: "Bondi Blue"), category: .retro, sortOrder: 31),
        AlternateAppIcon(id: "AppIcon-ipod", iconName: "AppIcon-ipod", title: String(localized: "iPod"), category: .retro, sortOrder: 32),
        AlternateAppIcon(id: "AppIcon-amber-crt", iconName: "AppIcon-amber-crt", title: String(localized: "Amber CRT"), category: .retro, sortOrder: 33),
        AlternateAppIcon(id: "AppIcon-green-crt", iconName: "AppIcon-green-crt", title: String(localized: "Green CRT"), category: .retro, sortOrder: 34),
        AlternateAppIcon(id: "AppIcon-space-gray", iconName: "AppIcon-space-gray", title: String(localized: "Space Gray"), category: .retro, sortOrder: 35),

        AlternateAppIcon(id: "AppIcon-arcade", iconName: "AppIcon-arcade", title: String(localized: "Arcade"), category: .neonRetro, subcategory: .neon1980s, sortOrder: 36),
        AlternateAppIcon(id: "AppIcon-bubblegum", iconName: "AppIcon-bubblegum", title: String(localized: "Bubblegum"), category: .neonRetro, subcategory: .neon1980s, sortOrder: 37),
        AlternateAppIcon(id: "AppIcon-cyber-aqua", iconName: "AppIcon-cyber-aqua", title: String(localized: "Cyber Aqua"), category: .neonRetro, subcategory: .neon1980s, sortOrder: 38),
        AlternateAppIcon(id: "AppIcon-cyber-pink", iconName: "AppIcon-cyber-pink", title: String(localized: "Cyber Pink"), category: .neonRetro, subcategory: .neon1980s, sortOrder: 39),
        AlternateAppIcon(id: "AppIcon-electric-blue", iconName: "AppIcon-electric-blue", title: String(localized: "Electric Blue"), category: .neonRetro, subcategory: .neon1980s, sortOrder: 40),
        AlternateAppIcon(id: "AppIcon-hot-pink", iconName: "AppIcon-hot-pink", title: String(localized: "Hot Pink"), category: .neonRetro, subcategory: .neon1980s, sortOrder: 41),
        AlternateAppIcon(id: "AppIcon-acid", iconName: "AppIcon-acid", title: String(localized: "Acid"), category: .neonRetro, subcategory: .neon1990s, sortOrder: 42),
        AlternateAppIcon(id: "AppIcon-atomic-purple", iconName: "AppIcon-atomic-purple", title: String(localized: "Atomic Purple"), category: .neonRetro, subcategory: .neon1990s, sortOrder: 43),
        AlternateAppIcon(id: "AppIcon-digital-lime", iconName: "AppIcon-digital-lime", title: String(localized: "Digital Lime"), category: .neonRetro, subcategory: .neon1990s, sortOrder: 44),
        AlternateAppIcon(id: "AppIcon-extreme", iconName: "AppIcon-extreme", title: String(localized: "Extreme"), category: .neonRetro, subcategory: .neon1990s, sortOrder: 45),
        AlternateAppIcon(id: "AppIcon-rave", iconName: "AppIcon-rave", title: String(localized: "Rave"), category: .neonRetro, subcategory: .neon1990s, sortOrder: 46),
        AlternateAppIcon(id: "AppIcon-slime", iconName: "AppIcon-slime", title: String(localized: "Slime"), category: .neonRetro, subcategory: .neon1990s, sortOrder: 47),
        AlternateAppIcon(id: "AppIcon-laser-grid", iconName: "AppIcon-laser-grid", title: String(localized: "Laser Grid"), category: .neonRetro, subcategory: .neon2000s, sortOrder: 48),
        AlternateAppIcon(id: "AppIcon-miami-vice", iconName: "AppIcon-miami-vice", title: String(localized: "Miami Vice"), category: .neonRetro, subcategory: .neon2000s, sortOrder: 49),
        AlternateAppIcon(id: "AppIcon-outrun", iconName: "AppIcon-outrun", title: String(localized: "Outrun"), category: .neonRetro, subcategory: .neon2000s, sortOrder: 50),
        AlternateAppIcon(id: "AppIcon-super-splash", iconName: "AppIcon-super-splash", title: String(localized: "Super Splash"), category: .neonRetro, subcategory: .neon2000s, sortOrder: 51),
        AlternateAppIcon(id: "AppIcon-toxic-orange", iconName: "AppIcon-toxic-orange", title: String(localized: "Toxic Orange"), category: .neonRetro, subcategory: .neon2000s, sortOrder: 52),
        AlternateAppIcon(id: "AppIcon-y2k-chrome", iconName: "AppIcon-y2k-chrome", title: String(localized: "Y2K Chrome"), category: .neonRetro, subcategory: .neon2000s, sortOrder: 53),
        AlternateAppIcon(id: "AppIcon-outrun-sunset", iconName: "AppIcon-outrun-sunset", title: String(localized: "Outrun Sunset"), category: .neonRetro, subcategory: .synthwaveOutrun, sortOrder: 58),
        AlternateAppIcon(id: "AppIcon-neon-horizon", iconName: "AppIcon-neon-horizon", title: String(localized: "Neon Horizon"), category: .neonRetro, subcategory: .synthwaveOutrun, sortOrder: 59),
        AlternateAppIcon(id: "AppIcon-laser-drive", iconName: "AppIcon-laser-drive", title: String(localized: "Laser Drive"), category: .neonRetro, subcategory: .synthwaveOutrun, sortOrder: 60),
        AlternateAppIcon(id: "AppIcon-retro-chrome", iconName: "AppIcon-retro-chrome", title: String(localized: "Retro Chrome"), category: .neonRetro, subcategory: .synthwaveOutrun, sortOrder: 61),
        AlternateAppIcon(id: "AppIcon-vector-valley", iconName: "AppIcon-vector-valley", title: String(localized: "Vector Valley"), category: .neonRetro, subcategory: .synthwaveOutrun, sortOrder: 62),
        AlternateAppIcon(id: "AppIcon-pixel-outrun", iconName: "AppIcon-pixel-outrun", title: String(localized: "Pixel Outrun"), category: .neonRetro, subcategory: .synthwaveOutrun, sortOrder: 63),

        AlternateAppIcon(id: "AppIcon-dmg", iconName: "AppIcon-dmg", title: String(localized: "DMG"), category: .pixelGaming, sortOrder: 54),
        AlternateAppIcon(id: "AppIcon-pixel-rainbow", iconName: "AppIcon-pixel-rainbow", title: String(localized: "Pixel Rainbow"), category: .pixelGaming, sortOrder: 55),
        AlternateAppIcon(id: "AppIcon-cga", iconName: "AppIcon-cga", title: String(localized: "CGA"), category: .pixelGaming, sortOrder: 56),
        AlternateAppIcon(id: "AppIcon-virtual-red", iconName: "AppIcon-virtual-red", title: String(localized: "Virtual Red"), category: .pixelGaming, sortOrder: 57),

        AlternateAppIcon(id: "AppIcon-blueberry", iconName: "AppIcon-blueberry", title: String(localized: "Blueberry"), category: .retroComputing, subcategory: .imacColors, sortOrder: 120),
        AlternateAppIcon(id: "AppIcon-grape", iconName: "AppIcon-grape", title: String(localized: "Grape"), category: .retroComputing, subcategory: .imacColors, sortOrder: 121),
        AlternateAppIcon(id: "AppIcon-lime", iconName: "AppIcon-lime", title: String(localized: "Lime"), category: .retroComputing, subcategory: .imacColors, sortOrder: 122),
        AlternateAppIcon(id: "AppIcon-strawberry", iconName: "AppIcon-strawberry", title: String(localized: "Strawberry"), category: .retroComputing, subcategory: .imacColors, sortOrder: 123),
        AlternateAppIcon(id: "AppIcon-tangerine", iconName: "AppIcon-tangerine", title: String(localized: "Tangerine"), category: .retroComputing, subcategory: .imacColors, sortOrder: 124),
        AlternateAppIcon(id: "AppIcon-apple-ii", iconName: "AppIcon-apple-ii", title: String(localized: "Apple II"), category: .retroComputing, subcategory: .classicApple, sortOrder: 125),
        AlternateAppIcon(id: "AppIcon-aqua-2001", iconName: "AppIcon-aqua-2001", title: String(localized: "Aqua 2001"), category: .retroComputing, subcategory: .classicApple, sortOrder: 126),
        AlternateAppIcon(id: "AppIcon-classic-button", iconName: "AppIcon-classic-button", title: String(localized: "Classic Button"), category: .retroComputing, subcategory: .windows95Inspired, sortOrder: 127),
        AlternateAppIcon(id: "AppIcon-imac-flower-power", iconName: "AppIcon-imac-flower-power", title: String(localized: "iMac Flower Power"), category: .retroComputing, subcategory: .classicApple, sortOrder: 128),
        AlternateAppIcon(id: "AppIcon-imac-graphite", iconName: "AppIcon-imac-graphite", title: String(localized: "iMac Graphite"), category: .retroComputing, subcategory: .classicApple, sortOrder: 129),
        AlternateAppIcon(id: "AppIcon-macintosh-1984", iconName: "AppIcon-macintosh-1984", title: String(localized: "Macintosh 1984"), category: .retroComputing, subcategory: .classicApple, sortOrder: 130),
        AlternateAppIcon(id: "AppIcon-system-7", iconName: "AppIcon-system-7", title: String(localized: "System 7"), category: .retroComputing, subcategory: .classicApple, sortOrder: 131),
        AlternateAppIcon(id: "AppIcon-black-cube", iconName: "AppIcon-black-cube", title: String(localized: "Black Cube"), category: .retroComputing, subcategory: .nextInspired, sortOrder: 132),
        AlternateAppIcon(id: "AppIcon-brushed-metal", iconName: "AppIcon-brushed-metal", title: String(localized: "Brushed Metal"), category: .retroComputing, subcategory: .classicApple, sortOrder: 133),
        AlternateAppIcon(id: "AppIcon-display-postscript", iconName: "AppIcon-display-postscript", title: String(localized: "Display PostScript"), category: .retroComputing, subcategory: .nextInspired, sortOrder: 134),
        AlternateAppIcon(id: "AppIcon-next-color", iconName: "AppIcon-next-color", title: String(localized: "NeXT Color"), category: .retroComputing, subcategory: .nextInspired, sortOrder: 135),
        AlternateAppIcon(id: "AppIcon-platinum", iconName: "AppIcon-platinum", title: String(localized: "Platinum"), category: .retroComputing, subcategory: .classicApple, sortOrder: 136),
        AlternateAppIcon(id: "AppIcon-dos-prompt", iconName: "AppIcon-dos-prompt", title: String(localized: "DOS Prompt"), category: .retroComputing, subcategory: .dosInspired, sortOrder: 137),
        AlternateAppIcon(id: "AppIcon-dos-shell", iconName: "AppIcon-dos-shell", title: String(localized: "DOS Shell"), category: .retroComputing, subcategory: .dosInspired, sortOrder: 138),
        AlternateAppIcon(id: "AppIcon-ega", iconName: "AppIcon-ega", title: String(localized: "EGA"), category: .retroComputing, subcategory: .dosInspired, sortOrder: 139),
        AlternateAppIcon(id: "AppIcon-turbo-blue", iconName: "AppIcon-turbo-blue", title: String(localized: "Turbo Blue"), category: .retroComputing, subcategory: .dosInspired, sortOrder: 140),
        AlternateAppIcon(id: "AppIcon-vga-flag", iconName: "AppIcon-vga-flag", title: String(localized: "VGA Flag"), category: .retroComputing, subcategory: .windows95Inspired, sortOrder: 141),
        AlternateAppIcon(id: "AppIcon-chicago", iconName: "AppIcon-chicago", title: String(localized: "Chicago"), category: .retroComputing, subcategory: .windows95Inspired, sortOrder: 142),
        AlternateAppIcon(id: "AppIcon-high-contrast", iconName: "AppIcon-high-contrast", title: String(localized: "High Contrast"), category: .retroComputing, subcategory: .windows95Inspired, sortOrder: 143),
        AlternateAppIcon(id: "AppIcon-hotdog-stand", iconName: "AppIcon-hotdog-stand", title: String(localized: "Hotdog Stand"), category: .retroComputing, subcategory: .windows95Inspired, sortOrder: 144),
        AlternateAppIcon(id: "AppIcon-workspace", iconName: "AppIcon-workspace", title: String(localized: "Workspace"), category: .retroComputing, subcategory: .nextInspired, sortOrder: 145),
        AlternateAppIcon(id: "AppIcon-mp3-classic", iconName: "AppIcon-mp3-classic", title: String(localized: "MP3 Classic"), category: .retroComputing, subcategory: .classicMediaPlayers, sortOrder: 146),

        AlternateAppIcon(id: "AppIcon-gold", iconName: "AppIcon-gold", title: String(localized: "Gold"), category: .metallic, sortOrder: 70),
        AlternateAppIcon(id: "AppIcon-silver", iconName: "AppIcon-silver", title: String(localized: "Silver"), category: .metallic, sortOrder: 71),
        AlternateAppIcon(id: "AppIcon-copper", iconName: "AppIcon-copper", title: String(localized: "Copper"), category: .metallic, sortOrder: 72),
        AlternateAppIcon(id: "AppIcon-titanium", iconName: "AppIcon-titanium", title: String(localized: "Titanium"), category: .metallic, sortOrder: 73),
        AlternateAppIcon(id: "AppIcon-black-on-black", iconName: "AppIcon-black-on-black", title: String(localized: "Black on Black"), category: .metallic, sortOrder: 74),
        AlternateAppIcon(id: "AppIcon-pearlescent", iconName: "AppIcon-pearlescent", title: String(localized: "Pearlescent"), category: .metallic, sortOrder: 75),

        AlternateAppIcon(id: "AppIcon-pastel-rainbow", iconName: "AppIcon-pastel-rainbow", title: String(localized: "Pastel Rainbow"), category: .multicolor, sortOrder: 80),
        AlternateAppIcon(id: "AppIcon-synthwave", iconName: "AppIcon-synthwave", title: String(localized: "Synthwave"), category: .multicolor, sortOrder: 81),
        AlternateAppIcon(id: "AppIcon-ocean-layers", iconName: "AppIcon-ocean-layers", title: String(localized: "Ocean Layers"), category: .multicolor, sortOrder: 82),
        AlternateAppIcon(id: "AppIcon-bisexual-pride", iconName: "AppIcon-bisexual-pride", title: String(localized: "Bisexual Pride"), category: .pride, sortOrder: 90),
        AlternateAppIcon(id: "AppIcon-nonbinary-pride", iconName: "AppIcon-nonbinary-pride", title: String(localized: "Nonbinary Pride"), category: .pride, sortOrder: 91),
        AlternateAppIcon(id: "AppIcon-pride", iconName: "AppIcon-pride", title: String(localized: "Pride"), category: .pride, sortOrder: 92),
        AlternateAppIcon(id: "AppIcon-trans", iconName: "AppIcon-trans", title: String(localized: "Trans"), category: .pride, sortOrder: 93),

        AlternateAppIcon(
            id: "AppIcon-winter-frost",
            iconName: "AppIcon-winter-frost",
            title: String(localized: "Winter Frost"),
            category: .seasons,
            subcategory: .winter,
            sortOrder: 100
        ),
        AlternateAppIcon(
            id: "AppIcon-snowfall",
            iconName: "AppIcon-snowfall",
            title: String(localized: "Snowfall"),
            category: .seasons,
            subcategory: .winter,
            sortOrder: 101
        ),
        AlternateAppIcon(
            id: "AppIcon-polar-night",
            iconName: "AppIcon-polar-night",
            title: String(localized: "Polar Night"),
            category: .seasons,
            subcategory: .winter,
            sortOrder: 102
        ),
        AlternateAppIcon(
            id: "AppIcon-cherry-blossom",
            iconName: "AppIcon-cherry-blossom",
            title: String(localized: "Cherry Blossom"),
            category: .seasons,
            subcategory: .spring,
            sortOrder: 103
        ),
        AlternateAppIcon(
            id: "AppIcon-spring-meadow",
            iconName: "AppIcon-spring-meadow",
            title: String(localized: "Spring Meadow"),
            category: .seasons,
            subcategory: .spring,
            sortOrder: 104
        ),
        AlternateAppIcon(
            id: "AppIcon-april-rain",
            iconName: "AppIcon-april-rain",
            title: String(localized: "April Rain"),
            category: .seasons,
            subcategory: .spring,
            sortOrder: 105
        ),
        AlternateAppIcon(
            id: "AppIcon-summer-beach",
            iconName: "AppIcon-summer-beach",
            title: String(localized: "Summer Beach"),
            category: .seasons,
            subcategory: .summer,
            sortOrder: 106
        ),
        AlternateAppIcon(
            id: "AppIcon-tropical",
            iconName: "AppIcon-tropical",
            title: String(localized: "Tropical"),
            category: .seasons,
            subcategory: .summer,
            sortOrder: 107
        ),
        AlternateAppIcon(
            id: "AppIcon-watermelon",
            iconName: "AppIcon-watermelon",
            title: String(localized: "Watermelon"),
            category: .seasons,
            subcategory: .summer,
            sortOrder: 108
        ),
        AlternateAppIcon(
            id: "AppIcon-autumn-leaves",
            iconName: "AppIcon-autumn-leaves",
            title: String(localized: "Autumn Leaves"),
            category: .seasons,
            subcategory: .autumn,
            sortOrder: 109
        ),
        AlternateAppIcon(
            id: "AppIcon-pumpkin",
            iconName: "AppIcon-pumpkin",
            title: String(localized: "Pumpkin"),
            category: .seasons,
            subcategory: .autumn,
            sortOrder: 110
        ),
        AlternateAppIcon(
            id: "AppIcon-forest",
            iconName: "AppIcon-forest",
            title: String(localized: "Forest"),
            category: .seasons,
            subcategory: .autumn,
            sortOrder: 111
        ),

        AlternateAppIcon(id: "AppIcon-neon-pink", iconName: "AppIcon-neon-pink", title: String(localized: "Neon Pink"), category: .neonTubes, subcategory: .classicNeon, sortOrder: 147),
        AlternateAppIcon(id: "AppIcon-neon-cyan", iconName: "AppIcon-neon-cyan", title: String(localized: "Neon Cyan"), category: .neonTubes, subcategory: .classicNeon, sortOrder: 148),
        AlternateAppIcon(id: "AppIcon-neon-lime", iconName: "AppIcon-neon-lime", title: String(localized: "Neon Lime"), category: .neonTubes, subcategory: .classicNeon, sortOrder: 149),
        AlternateAppIcon(id: "AppIcon-neon-orange", iconName: "AppIcon-neon-orange", title: String(localized: "Neon Orange"), category: .neonTubes, subcategory: .classicNeon, sortOrder: 150),
        AlternateAppIcon(id: "AppIcon-neon-violet", iconName: "AppIcon-neon-violet", title: String(localized: "Neon Violet"), category: .neonTubes, subcategory: .classicNeon, sortOrder: 151),
        AlternateAppIcon(id: "AppIcon-neon-red", iconName: "AppIcon-neon-red", title: String(localized: "Neon Red"), category: .neonTubes, subcategory: .classicNeon, sortOrder: 152),
        AlternateAppIcon(id: "AppIcon-miami-nights", iconName: "AppIcon-miami-nights", title: String(localized: "Miami Nights"), category: .neonTubes, subcategory: .multicolorNeon, sortOrder: 153),
        AlternateAppIcon(id: "AppIcon-electric-sunset", iconName: "AppIcon-electric-sunset", title: String(localized: "Electric Sunset"), category: .neonTubes, subcategory: .multicolorNeon, sortOrder: 154),
        AlternateAppIcon(id: "AppIcon-radioactive", iconName: "AppIcon-radioactive", title: String(localized: "Radioactive"), category: .neonTubes, subcategory: .multicolorNeon, sortOrder: 155),
        AlternateAppIcon(id: "AppIcon-ultraviolet", iconName: "AppIcon-ultraviolet", title: String(localized: "Ultraviolet"), category: .neonTubes, subcategory: .multicolorNeon, sortOrder: 156),
        AlternateAppIcon(id: "AppIcon-rainbow-tube", iconName: "AppIcon-rainbow-tube", title: String(localized: "Rainbow Tube"), category: .neonTubes, subcategory: .multicolorNeon, sortOrder: 157),
        AlternateAppIcon(id: "AppIcon-ice-and-fire", iconName: "AppIcon-ice-and-fire", title: String(localized: "Ice & Fire"), category: .neonTubes, subcategory: .multicolorNeon, sortOrder: 158)
    ].sorted { $0.sortOrder < $1.sortOrder }
}
