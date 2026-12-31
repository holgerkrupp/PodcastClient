//
//  SkipChapter.swift
//  Up Next
//
//  Created by Holger Krupp on 19.05.26.
//
import SwiftUI

struct SkipChapter: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

#if os(visionOS)
    /// Secondary turns nearly white on glass and hides the white knob.
    private static let offColor = Color(white: 0.45)
#else
    private static let offColor = Color.secondary
#endif
    
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            Rectangle()
                .foregroundColor(configuration.isOn ? .accent : Self.offColor)
                .frame(width: 51, height: 31, alignment: .center)
                .overlay(
                    Circle()
                        .foregroundColor(.white)
                        .padding(.all, 3)
                        .overlay(
                            Image(systemName: configuration.isOn ? "play.fill" : "play.slash.fill")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .font(Font.title.weight(.black))
                                .frame(width: 10, height: 10, alignment: .center)
                                .foregroundColor(configuration.isOn ? .accent  : .accent)
                        )
                        .offset(x: configuration.isOn ? 11 : -11, y: 0)
                        .animation(reduceMotion ? nil : .linear, value: configuration.isOn)
                    
                ).cornerRadius(20)
#if os(visionOS)
                .contentShape(.hoverEffect, .capsule)
                .hoverEffect()
#endif
                .onTapGesture { configuration.isOn.toggle() }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Play chapter")
                .accessibilityValue(configuration.isOn ? "On" : "Off")
                .accessibilityHint("Turn off to skip this chapter")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    configuration.isOn.toggle()
                }
        }
    }
    
}
