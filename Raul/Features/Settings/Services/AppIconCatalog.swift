import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum AppIconPlatform: String, Hashable, Sendable {
    case iOS
}

enum AppIconCategory: String, CaseIterable, Hashable, Identifiable, Sendable {
    case classic
    case pride
    case seasons
    case gradients
    case neonRetro = "neon-retro"
    case vcrGlitch = "vcr-glitch"
    case retroArt = "retro-art"
    case podcasting

    var id: Self { self }

    var title: String {
        switch self {
        case .classic: String(localized: "Classic")
        case .pride: String(localized: "Pride")
        case .seasons: String(localized: "Seasons")
        case .gradients: String(localized: "Gradients")
        case .neonRetro: String(localized: "Neon & Retro")
        case .vcrGlitch: String(localized: "VCR Glitch")
        case .retroArt: String(localized: "Retro Art")
        case .podcasting: String(localized: "Podcasting")
        }
    }

    var systemImage: String {
        switch self {
        case .classic: "app"
        case .pride: "rainbow"
        case .seasons: "calendar"
        case .gradients: "circle.lefthalf.filled"
        case .neonRetro: "bolt.horizontal.circle.fill"
        case .vcrGlitch: "waveform.path.ecg"
        case .retroArt: "scribble.variable"
        case .podcasting: "mic.fill"
        }
    }
}

struct AlternateAppIcon: Identifiable, Hashable, Sendable {
    let id: String
    let iconName: String?
    let title: String
    let category: AppIconCategory
    let previewAssetName: String
    let sortOrder: Int
    let supportedPlatforms: Set<AppIconPlatform>
    /// Markdown credit for artwork that is based on someone else's work.
    let credit: String?

    static let primaryID = "primary"
    static let favoritesStorageKey = "AppIcon.favoriteIDs"

    var searchableText: String {
        [title, category.title].joined(separator: " ")
    }

    static var allCases: [AlternateAppIcon] {
        AppIconCatalog.icons
    }

    @MainActor
    static var currentIdentifier: String {
#if canImport(UIKit)
        let current = UIApplication.shared.alternateIconName ?? primaryID
        return allCases.contains(where: { $0.id == current }) ? current : primaryID
#else
        primaryID
#endif
    }

    @MainActor
    static func reconcileCurrentIconIfNeeded() async {
#if canImport(UIKit)
        guard let current = UIApplication.shared.alternateIconName,
              allCases.contains(where: { $0.id == current }) == false else {
            return
        }

        do {
            try await UIApplication.shared.setAlternateIconName(nil)
        } catch {
            AppDiagnostics.log("Failed to restore the default app icon after an unavailable icon update")
        }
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
        sortOrder: Int,
        supportedPlatforms: Set<AppIconPlatform> = [.iOS],
        credit: String? = nil
    ) {
        self.id = id
        self.iconName = iconName
        self.title = title
        self.category = category
        self.previewAssetName = "iconPreviews/\(iconName ?? "AppIcon")"
        self.sortOrder = sortOrder
        self.supportedPlatforms = supportedPlatforms
        self.credit = credit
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
        AlternateAppIcon(id: "AppIcon-green", iconName: "AppIcon-green", title: String(localized: "Green"), category: .classic, sortOrder: 10),
        AlternateAppIcon(id: "AppIcon-yellow", iconName: "AppIcon-yellow", title: String(localized: "Yellow"), category: .classic, sortOrder: 11),
        AlternateAppIcon(id: "AppIcon-orange", iconName: "AppIcon-orange", title: String(localized: "Orange"), category: .classic, sortOrder: 12),
        AlternateAppIcon(id: "AppIcon-red", iconName: "AppIcon-red", title: String(localized: "Red"), category: .classic, sortOrder: 13),
        AlternateAppIcon(id: "AppIcon-purple", iconName: "AppIcon-purple", title: String(localized: "Purple"), category: .classic, sortOrder: 14),
        AlternateAppIcon(id: "AppIcon-blue", iconName: "AppIcon-blue", title: String(localized: "Blue"), category: .classic, sortOrder: 15),

        AlternateAppIcon(id: "AppIcon-pride", iconName: "AppIcon-pride", title: String(localized: "Pride"), category: .pride, sortOrder: 20),
        AlternateAppIcon(id: "AppIcon-trans", iconName: "AppIcon-trans", title: String(localized: "Trans"), category: .pride, sortOrder: 21),
        AlternateAppIcon(id: "AppIcon-progress", iconName: "AppIcon-progress", title: String(localized: "Progress"), category: .pride, sortOrder: 22),

        AlternateAppIcon(id: "AppIcon-winter-frost", iconName: "AppIcon-winter-frost", title: String(localized: "Winter Frost"), category: .seasons, sortOrder: 30),
        AlternateAppIcon(id: "AppIcon-cherry-blossom", iconName: "AppIcon-cherry-blossom", title: String(localized: "Cherry Blossom"), category: .seasons, sortOrder: 31),
        AlternateAppIcon(id: "AppIcon-summer-beach", iconName: "AppIcon-summer-beach", title: String(localized: "Summer Beach"), category: .seasons, sortOrder: 32),
        AlternateAppIcon(id: "AppIcon-autumn-leaves", iconName: "AppIcon-autumn-leaves", title: String(localized: "Autumn Leaves"), category: .seasons, sortOrder: 33),
        AlternateAppIcon(id: "AppIcon-watermelon", iconName: "AppIcon-watermelon", title: String(localized: "Watermelon"), category: .seasons, sortOrder: 34),

        AlternateAppIcon(id: "AppIcon-sunset", iconName: "AppIcon-sunset", title: String(localized: "Sunset"), category: .gradients, sortOrder: 40),
        AlternateAppIcon(id: "AppIcon-vector-valley", iconName: "AppIcon-vector-valley", title: String(localized: "Vector Valley"), category: .neonRetro, sortOrder: 50),

        AlternateAppIcon(id: "AppIcon-vcr-bleed", iconName: "AppIcon-vcr-bleed", title: String(localized: "VCR Bleed"), category: .vcrGlitch, sortOrder: 60),
        AlternateAppIcon(id: "AppIcon-vhs-magenta", iconName: "AppIcon-vhs-magenta", title: String(localized: "VHS Magenta"), category: .vcrGlitch, sortOrder: 61),
        AlternateAppIcon(id: "AppIcon-tape-burn", iconName: "AppIcon-tape-burn", title: String(localized: "Tape Burn"), category: .vcrGlitch, sortOrder: 62),

        AlternateAppIcon(id: "AppIcon-retro-ribbon", iconName: "AppIcon-retro-ribbon", title: String(localized: "Retro Ribbon"), category: .retroArt, sortOrder: 70),
        AlternateAppIcon(id: "AppIcon-synthwave-horizon", iconName: "AppIcon-synthwave-horizon", title: String(localized: "Synthwave Horizon"), category: .retroArt, sortOrder: 71),
        AlternateAppIcon(id: "AppIcon-solar-ribbon", iconName: "AppIcon-solar-ribbon", title: String(localized: "Solar Ribbon"), category: .retroArt, sortOrder: 72),

        AlternateAppIcon(id: "AppIcon-studio-mic", iconName: "AppIcon-studio-mic", title: String(localized: "Studio Mic"), category: .podcasting, sortOrder: 80),
        AlternateAppIcon(id: "AppIcon-on-air", iconName: "AppIcon-on-air", title: String(localized: "On Air"), category: .podcasting, sortOrder: 81),
        AlternateAppIcon(id: "AppIcon-headphones", iconName: "AppIcon-headphones", title: String(localized: "Headphones"), category: .podcasting, sortOrder: 82),
        AlternateAppIcon(id: "AppIcon-cassette", iconName: "AppIcon-cassette", title: String(localized: "Cassette"), category: .podcasting, sortOrder: 83),
        AlternateAppIcon(
            id: "AppIcon-podcast-feed",
            iconName: "AppIcon-podcast-feed",
            title: String(localized: "Podcast Feed"),
            category: .podcasting,
            sortOrder: 84,
            credit: String(localized: "Podcast Feed is based on the 2006 podcast logo by Alina Marquardt, redrawn and modified. Original and adaptation: [CC BY-SA 2.0](https://creativecommons.org/licenses/by-sa/2.0/).")
        )
    ].sorted { $0.sortOrder < $1.sortOrder }
}

#if canImport(UIKit)
private extension UIApplication {
    func setAlternateIconName(_ alternateIconName: String?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            setAlternateIconName(alternateIconName) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
#endif
