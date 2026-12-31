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
    /// visionOS has no navigation subtitle, so it gets a line below the title.
    func platformNavigationSubtitle(_ subtitle: String) -> some View {
#if os(iOS) || os(macOS)
        return navigationSubtitle(subtitle)
#elseif os(visionOS)
        return safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
            if subtitle.isEmpty == false {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 4)
            }
        }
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
    /// Highlights a tappable view that is not a button when people look at it.
    /// Other platforms have no such highlight.
    func platformLookHighlight() -> some View {
#if os(visionOS)
        return contentShape(.hoverEffect, .rect(cornerRadius: 12)).hoverEffect()
#else
        return self
#endif
    }
}

extension View {
    /// Adds a Done button to sheet content that people otherwise close by
    /// swiping down. Sheets on macOS and visionOS have no swipe or
    /// tap-outside dismissal, so without a button they can't be closed at all.
    /// Escape works as well.
    func platformSheetDoneButton() -> some View {
#if os(macOS) || os(visionOS)
        return modifier(SheetDoneButtonModifier())
#else
        return self
#endif
    }

    /// The same button for sheet content without a navigation stack of its own.
    /// visionOS shows toolbar items only inside one.
    @ViewBuilder
    func platformSheetDoneButtonInStack(title: LocalizedStringKey) -> some View {
#if os(visionOS)
        NavigationStack {
            navigationTitle(title)
                .platformSheetDoneButton()
        }
#else
        platformSheetDoneButton()
#endif
    }
}

#if os(macOS) || os(visionOS)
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
