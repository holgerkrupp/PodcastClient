import AppIntents
import SwiftUI
import WidgetKit

private struct StandalonePlaybackControlWidgetView<Intent: AudioPlaybackIntent>: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    let entry: NowPlayingEntry
    let intent: Intent
    let systemImage: String
    let label: String

    private var artwork: WidgetPlatformImage? {
        WidgetVisualDesign.artwork(named: entry.snapshot?.coverFileName)
    }

    var body: some View {
        Button(intent: intent) {
            if family == .systemSmall {
                VStack(spacing: 8) {
                    Image(systemName: systemImage)
                        .font(.system(size: 72, weight: .bold))
                        .symbolRenderingMode(.hierarchical)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text(label)
                        .font(.subheadline.bold())
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 26, weight: .bold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(renderingMode == .fullColor ? Color.primary : Color.white)
        .accessibilityLabel(label)
        .containerBackground(for: .widget) {
            if family == .systemSmall, entry.visualStyle == "artwork" {
                WidgetVisualDesignBackground(style: entry.visualStyle, artwork: artwork, isFrosted: true)
            } else {
                Color.clear
            }
        }
    }
}

struct UpNextSkipForwardWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UpNextSkipForwardWidget", provider: NowPlayingProvider()) { entry in
            StandalonePlaybackControlWidgetView(
                entry: entry,
                intent: WidgetSkipForwardIntent(),
                systemImage: entry.snapshot?.skipForwardSymbol ?? "30.arrow.trianglehead.clockwise",
                label: String(localized: "Skip forward \(entry.snapshot?.skipForwardSeconds ?? 30) seconds")
            )
        }
        .configurationDisplayName("Skip Forward")
        .description("Skip forward by your configured interval.")
#if os(visionOS)
        .supportedFamilies([.systemSmall])
#else
        .supportedFamilies([.accessoryCircular, .systemSmall])
#endif
        .contentMarginsDisabled()
    }
}

struct UpNextSkipBackWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UpNextSkipBackWidget", provider: NowPlayingProvider()) { entry in
            StandalonePlaybackControlWidgetView(
                entry: entry,
                intent: WidgetSkipBackIntent(),
                systemImage: entry.snapshot?.skipBackSymbol ?? "15.arrow.trianglehead.counterclockwise",
                label: String(localized: "Skip back \(entry.snapshot?.skipBackSeconds ?? 15) seconds")
            )
        }
        .configurationDisplayName("Skip Back")
        .description("Skip back by your configured interval.")
#if os(visionOS)
        .supportedFamilies([.systemSmall])
#else
        .supportedFamilies([.accessoryCircular, .systemSmall])
#endif
        .contentMarginsDisabled()
    }
}

struct UpNextPlayPauseWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UpNextPlayPauseWidget", provider: NowPlayingProvider()) { entry in
            StandalonePlaybackControlWidgetView(
                entry: entry,
                intent: WidgetPlayPauseIntent(),
                systemImage: entry.snapshot?.isPlaying == true ? "pause.fill" : "play.fill",
                label: entry.snapshot?.isPlaying == true ? String(localized: "Pause playback") : String(localized: "Play or resume playback")
            )
        }
        .configurationDisplayName("Play or Pause")
        .description("Control Up Next playback.")
#if os(visionOS)
        .supportedFamilies([.systemSmall])
#else
        .supportedFamilies([.accessoryCircular, .systemSmall])
#endif
        .contentMarginsDisabled()
    }
}
