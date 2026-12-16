//
//  SleepTimerView.swift
//  Raul
//
//  Created by Holger Krupp on 16.09.25.
//

import SwiftUI


/// Rows for a List section: no own scrolling, grids or button backgrounds.
struct SleepTimerView: View {
    private var player: Player { .shared }
    @State private var customMinutes = 30

    private let durationPresets = [15, 30, 45, 60, 90, 120]

    var body: some View {
        ForEach(durationPresets, id: \.self) { minutes in
            Button {
                player.setSleepTimer(minutes: minutes)
            } label: {
                Text(Duration.seconds(Double(minutes) * 60).formatted(.units(width: .wide)))
            }
            .accessibilityLabel("Set sleep timer for \(minutes) minutes")
        }

        HStack {
            Stepper(value: $customMinutes, in: 1...240) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Custom duration")
                    Text("\(customMinutes) minutes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Button("Start") {
                player.setSleepTimer(minutes: customMinutes)
            }
            .buttonStyle(.borderless)
        }

        Text("Up to four hours. Overnight mode is not available because background timers cannot guarantee an exact stop time.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .onAppear {
                if let remaining = player.remainingTime {
                    customMinutes = min(max(Int(ceil(remaining / 60)), 1), 240)
                }
            }
    }
}
