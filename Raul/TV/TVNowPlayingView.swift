#if os(tvOS)
import SwiftUI

/// What an audio episode shows behind the system controls: its cover, what is
/// playing and, if the publisher offers one, the transcript.
struct TVNowPlayingView: View {
    let player: TVPlayer

    private var showsTranscript: Bool { player.showsTranscript && player.transcript.isEmpty == false }

    var body: some View {
        ZStack(alignment: .top) {
            if let backdrop = player.backdrop {
                Color.clear
                    .overlay { Image(uiImage: backdrop).resizable().scaledToFill() }
                    .clipped()
            }
            if player.isVideo == false, let episode = player.episode {
                HStack(alignment: .top, spacing: 96) {
                    cover(episode)
                    if showsTranscript {
                        TVTranscriptView(lines: player.transcript, current: player.currentLine)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 100)
                .padding(.top, 80)
                // The system's title, buttons and timeline take the lower part.
                .padding(.bottom, player.showsControls ? 380 : 80)
            }
        }
        .ignoresSafeArea()
        .animation(.smooth, value: player.showsControls)
        .animation(.smooth, value: showsTranscript)
    }

    private func cover(_ episode: TVEpisode) -> some View {
        VStack(alignment: showsTranscript ? .leading : .center, spacing: 12) {
            if let artwork = player.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: 24))
                    .shadow(color: .black.opacity(0.35), radius: 30, y: 16)
                    .padding(.bottom, 28)
            }
            // The system shows the title together with its controls.
            if player.showsControls == false {
                if let chapter = player.currentChapter {
                    Text(chapter)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(episode.title)
                    .font(.title3)
                    .bold()
                    .lineLimit(3)
                Text(episode.podcastTitle)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .multilineTextAlignment(showsTranscript ? .leading : .center)
        .foregroundStyle(.white)
        .frame(maxWidth: showsTranscript ? 600 : 1000, maxHeight: .infinity, alignment: showsTranscript ? .leading : .center)
        .accessibilityElement(children: .combine)
    }
}

/// The spoken line stays near the top while the text moves up. Only the lines
/// around it exist, because a transcript can have thousands.
struct TVTranscriptView: View {
    let lines: [TVTranscriptLine]
    let current: Int?

    var body: some View {
        let index = current ?? 0
        let visible = max(0, index - 2)..<min(lines.count, index + 12)
        // Fills the space it is given; lines that do not fit are cut off.
        Color.clear
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(visible, id: \.self) { line in
                        row(lines[line], isCurrent: line == current)
                            .transition(.opacity)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.8),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .animation(.smooth(duration: 0.5), value: current)
    }

    private func row(_ line: TVTranscriptLine, isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let speaker = line.speaker {
                Text(speaker)
                    .font(.caption)
                    .bold()
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 8)
            }
            Text(line.text)
                .font(.headline)
                .foregroundStyle(.white.opacity(isCurrent ? 1 : 0.45))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
