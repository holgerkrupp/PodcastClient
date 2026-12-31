//
//  AirPlayButton.swift
//  Raul
//
//  Created by Holger Krupp on 08.08.25.
//

import SwiftUI
import AVKit

#if os(iOS)
struct AirPlayButtonView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let routePickerView = AVRoutePickerView()
        return routePickerView
    }
    
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        // No update needed
    }
}
#elseif os(macOS)
struct AirPlayButtonView: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        let routePickerView = AVRoutePickerView()
        routePickerView.isRoutePickerButtonBordered = false
        // On the Mac the picker routes one player, not the system output.
        routePickerView.player = Player.shared.videoPlayer
        return routePickerView
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}
#else
struct AirPlayButtonView: View {
    var body: some View {
        EmptyView()
    }
}
#endif
