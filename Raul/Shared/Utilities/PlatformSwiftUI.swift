import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum PlatformSupport {
    static var usesDesktopLayout: Bool {
#if os(macOS) || targetEnvironment(macCatalyst)
        true
#else
        false
#endif
    }

    @MainActor
    static var isPhone: Bool {
#if os(iOS) && !targetEnvironment(macCatalyst)
        UIDevice.current.userInterfaceIdiom == .phone
#else
        false
#endif
    }
}

extension View {
    func platformInlineNavigationTitle() -> some View {
#if os(iOS)
        return navigationBarTitleDisplayMode(.inline)
#else
        return self
#endif
    }
}

extension View {
    /// Tints controls with the primary color. visionOS fills bordered buttons
    /// with their tint, which turns them into blank white shapes.
    func platformPrimaryTint() -> some View {
#if os(visionOS)
        return self
#else
        return tint(.primary)
#endif
    }
}

extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}
