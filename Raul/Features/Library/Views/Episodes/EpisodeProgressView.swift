//
//  EpisodeProgressView.swift
//  UpNext
//
//  Created by Holger Krupp on 17.05.26.
//

import SwiftUI
import SwiftData

struct EpisodeProgressView: View {

    @Bindable var episode: Episode
    @Bindable private var player = Player.shared
    @Query(filter: PodcastSettingsView.defaultSettingsFilter) private var defaultSettings: [PodcastSettings]

    private var progress: Double {
        guard let episodeURL = episode.url,
              player.currentEpisodeURL == episodeURL else {
            return episode.displayProgress
        }
        return player.progress
    }

    private var timeSummary: String? {
        let projection = episode.playbackTimeProjection(settings: defaultSettings.first ?? PodcastSettings())
        if let remainingTime = projection?.remaining ?? episode.displayRemainingTime,
           remainingTime != (projection?.total ?? episode.duration),
           remainingTime > 0 {
            let time = Duration.seconds(remainingTime).formatted(.units(width: .narrow))
            return String(localized: "\(time) remaining")
        }

        guard let duration = projection?.total ?? episode.duration, duration > 0 else { return nil }
        return Duration.seconds(duration).formatted(.units(width: .narrow))
    }

    var body: some View {
        VStack(spacing: 8) {
            PlayerProgressSliderView(
                value: .constant(progress),
                markers: $episode.chapters,
                allowTouch: false,
                chapterTimelineDuration: episode.duration,
                sliderRange: 0...1
            )
                .frame(height: 30)
            HStack {
                if let timeSummary {
                    Text(timeSummary)
                        .font(.caption)
                        .monospacedDigit()
                        .esaForeground(.primary)
                }
                Spacer()
                if let publishDate = episode.publishDate {
                    Text(publishDate.formatted(date: .numeric, time: .shortened))
                        .font(.caption)
                        .monospacedDigit()
                        .esaForeground(.primary)
                }
            }
        }
    }
}
