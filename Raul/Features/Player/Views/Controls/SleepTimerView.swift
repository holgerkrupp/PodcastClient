//
//  SleepTimerView.swift
//  Raul
//
//  Created by Holger Krupp on 16.09.25.
//

import SwiftUI


/// Rows for a List section: no own scrolling, native glass controls.
struct SleepTimerView: View {
    private var player: Player { .shared }
    @State private var customMinutes = 30

    private let durationPresets = [[15, 30, 45], [60, 90, 120]]

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(durationPresets, id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { minutes in
                            Button {
                                player.setSleepTimer(minutes: minutes)
                            } label: {
                                Text(Duration.seconds(Double(minutes) * 60).formatted(.units(width: .narrow)))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.large)
                            .accessibilityLabel("Set sleep timer for \(minutes) minutes")
                        }
                    }
                }
            }
        }
        .listRowSeparator(.hidden)

        VStack(alignment: .leading, spacing: 10) {
            Text("Custom Duration")

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        customMinutes = max(customMinutes - 1, 1)
                    } label: {
                        Label("Decrease duration", systemImage: "minus")
                            .frame(width: 20, height: 20)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonRepeatBehavior(.enabled)
                    .disabled(customMinutes <= 1)
                    .accessibilityValue(Duration.seconds(customMinutes * 60).formatted(.units(allowed: [.minutes], width: .wide)))

                    Text(Duration.seconds(Double(customMinutes) * 60).formatted(.units(width: .narrow)))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(minWidth: 64)

                    Button {
                        customMinutes = min(customMinutes + 1, 240)
                    } label: {
                        Label("Increase duration", systemImage: "plus")
                            .frame(width: 20, height: 20)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonRepeatBehavior(.enabled)
                    .disabled(customMinutes >= 240)
                    .accessibilityValue(Duration.seconds(customMinutes * 60).formatted(.units(allowed: [.minutes], width: .wide)))

                    Spacer(minLength: 8)

                    Button("Start") {
                        player.setSleepTimer(minutes: customMinutes)
                    }
                    .buttonStyle(.glassProminent)
                }
                .controlSize(.large)
            }
        }
        .listRowSeparator(.hidden)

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
