#if os(visionOS)
//
//  visionOS has no Liquid Glass API. These stand-ins map the app's glass calls
//  to the platform's own glass so the call sites stay shared with iOS.
//
import SwiftUI

struct Glass {
    static let regular = Glass()
    static let clear = Glass()
    static let identity = Glass(isVisible: false)

    var isVisible = true

    func interactive(_ isInteractive: Bool = true) -> Glass { self }
    func tint(_ color: Color?) -> Glass { self }
}

struct GlassEffectContainer<Content: View>: View {
    private let content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View { content }
}

extension View {
    func glassEffect(_ glass: Glass = .regular, in shape: some InsettableShape = Capsule()) -> some View {
        glassBackgroundEffect(in: shape, displayMode: glass.isVisible ? .always : .never)
    }

    func glassEffectID(_ id: (some Hashable & Sendable)?, in namespace: Namespace.ID) -> some View { self }
}

extension PrimitiveButtonStyle where Self == BorderedButtonStyle {
    static var glass: BorderedButtonStyle { .bordered }
    static func glass(_ glass: Glass) -> BorderedButtonStyle { .bordered }
}

extension PrimitiveButtonStyle where Self == BorderedProminentButtonStyle {
    static var glassProminent: BorderedProminentButtonStyle { .borderedProminent }
}
#endif
