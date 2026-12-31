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
    /// visionOS has no navigation subtitle.
    func platformNavigationSubtitle(_ subtitle: String) -> some View {
#if os(iOS) || os(macOS)
        return navigationSubtitle(subtitle)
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

extension View {
    /// Adds a Done button to sheet content that people otherwise close by
    /// swiping down. macOS sheets have no swipe or click-outside dismissal, so
    /// without a button they can't be closed at all. Escape works as well.
    func platformSheetDoneButton() -> some View {
#if os(macOS)
        return modifier(SheetDoneButtonModifier())
#else
        return self
#endif
    }
}

#if os(macOS)
private struct SheetDoneButtonModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }
}
#endif

extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}
