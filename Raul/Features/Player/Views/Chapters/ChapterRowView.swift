//
//  ChapterRowView.swift
//  Raul
//
//  Created by Holger Krupp on 19.05.25.
//

import SwiftUI
import ESADesignKit

struct ChapterRowView: View {
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.esaThemePalette) private var themePalette
    @Environment(\.isReadingPane) private var isReadingPane
    let chapter: Marker?
    let timelineSegment: ChapterTimelineSegment?
    let episode: Episode?
    var isCurrentChapter: Bool? = nil
    var markerLabel: String = "chapter"
    var showsPlayToggle: Bool = true
    var isAutomaticallySkipped: Bool = false
    var player = Player.shared

    init(
        chapter: Marker,
        isCurrentChapter: Bool? = nil,
        markerLabel: String = "chapter",
        showsPlayToggle: Bool = true,
        isAutomaticallySkipped: Bool = false,
        player: Player = Player.shared
    ) {
        self.chapter = chapter
        self.timelineSegment = nil
        self.episode = chapter.episode
        self.isCurrentChapter = isCurrentChapter
        self.markerLabel = markerLabel
        self.showsPlayToggle = showsPlayToggle
        self.isAutomaticallySkipped = isAutomaticallySkipped
        self.player = player
    }

    init(
        segment: ChapterTimelineSegment,
        episode: Episode,
        isCurrentChapter: Bool = false,
        markerLabel: String = "chapter",
        showsPlayToggle: Bool = true,
        isAutomaticallySkipped: Bool = false,
        player: Player = Player.shared
    ) {
        self.chapter = segment.sourceMarker
        self.timelineSegment = segment
        self.episode = episode
        self.isCurrentChapter = isCurrentChapter
        self.markerLabel = markerLabel
        self.showsPlayToggle = showsPlayToggle
        self.isAutomaticallySkipped = isAutomaticallySkipped
        self.player = player
    }

    private var resolvedIsCurrentChapter: Bool {
        isCurrentChapter ?? (player.currentChapter == chapter)
    }

    private var title: String {
        timelineSegment?.title ?? chapter?.displayTitle ?? String(localized: "Chapter")
    }

    private var start: Double {
        timelineSegment?.start ?? chapter?.start ?? 0
    }

    private var end: Double? {
        timelineSegment?.end ?? chapter?.end
    }

    private var shouldPlay: Bool {
        chapter?.shouldPlay ?? true
    }

    var body: some View {
        if isReadingPane {
            lineRow
        } else {
            cardRow
        }
    }

    /// One line per chapter. On the Mac the checkbox works like the ones in a
    /// song list: unchecked chapters are skipped. iPad has the switch instead.
    private var lineRow: some View {
        HStack(spacing: 10) {
#if os(macOS)
            if showsPlayToggle {
                Toggle("Play chapter", isOn: playsChapter)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .help("Turn off to skip this chapter automatically")
            }
#endif

            Button(action: jump) {
                HStack(spacing: 10) {
                    Text(PlaybackTimeText.text(start))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 58, alignment: .trailing)

                    if let imagedata = chapter?.imageData {
                        ImageWithData(imagedata)
                            .frame(width: 28, height: 28)
                    }

                    Text(title)
                        .fontWeight(resolvedIsCurrentChapter ? .semibold : .regular)
                        .lineLimit(2)

                    if resolvedIsCurrentChapter {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption)
                            .accessibilityLabel("Current chapter")
                    }
                    if isAutomaticallySkipped {
                        Image(systemName: "forward.fill")
                            .font(.caption)
                            .help("Will be skipped automatically")
                            .accessibilityLabel("Will be skipped automatically")
                    }

                    Spacer(minLength: 12)

                    Text(PlaybackTimeText.text((end ?? start) - start))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
#if !os(macOS)
                .frame(minHeight: 48)
#endif
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Jumps playback to this chapter")

            if let url = chapter?.link {
                Link(destination: url) {
                    Image(systemName: "link")
                }
                .accessibilityLabel("Open chapter link")
#if !os(macOS)
                .frame(minWidth: 44, minHeight: 44)
#endif
            }

#if !os(macOS)
            if showsPlayToggle {
                Toggle("Play chapter", isOn: playsChapter)
                    .toggleStyle(SkipChapter())
                    .accessibilityLabel("Play chapter")
                    .accessibilityHint("Turn off to skip this chapter automatically")
                    .accessibilityInputLabels([Text("Play chapter"), Text("Skip chapter")])
            }
#endif
        }
        .foregroundStyle(
            shouldPlay == false || isAutomaticallySkipped
                ? AnyShapeStyle(.tertiary)
                : resolvedIsCurrentChapter ? Self.currentChapterStyle : AnyShapeStyle(.primary)
        )
    }

#if os(visionOS)
    /// The row's tint marks the current chapter; accent text on it is hard to
    /// read through glass.
    private static let currentChapterStyle = AnyShapeStyle(.primary)
#else
    private static let currentChapterStyle = AnyShapeStyle(Color.accent)
#endif

    private var playsChapter: Binding<Bool> {
        Binding(
            get: { shouldPlay },
            set: { newValue in
                if let chapter {
                    player.chapterPlaybackPreferenceChanged(chapter, shouldPlay: newValue)
                }
            }
        )
    }

    private func jump() {
        Task {
            if let timelineSegment, let episode {
                await player.skipTo(segment: timelineSegment, in: episode)
            } else if let chapter {
                await player.skipTo(chapter: chapter)
            }
        }
    }

    private var cardRow: some View {

            HStack {
               
                
                if let imagedata = chapter?.imageData {
                    ImageWithData(imagedata)
                    
                        .frame(width: 44, height: 44)
                }
                
                VStack(alignment: .leading) {
                    Text(title)
                        .font(.title3)

                    if isAutomaticallySkipped {
                        Label("Will be skipped automatically", systemImage: "forward.fill")
                            .font(.caption2.weight(.semibold))
                            .esaForeground(.secondary)
                    } else if differentiateWithoutColor {
                        if resolvedIsCurrentChapter {
                            Label("Current chapter", systemImage: "speaker.wave.2.fill")
                                .font(.caption2.weight(.semibold))
                                .esaForeground(.secondary)
                        } else if shouldPlay == false {
                            Label("Will be skipped", systemImage: "forward.fill")
                                .font(.caption2.weight(.semibold))
                                .esaForeground(.secondary)
                        }
                    }
                    HStack {
                        Text(Duration.seconds(max(0, (end ?? start) - start)).formatted(.units(width: .narrow)))
                            .font(.footnote)
                            .monospacedDigit()
                        
                        Spacer()
                        
                        if let url = chapter?.link {
                            Link(destination: url) {
                                Image(systemName: "link")
                                    .foregroundStyle(.accent)
                            }
                            .padding(.trailing, 8)
                            .accessibilityLabel("Open chapter link")
                            .accessibilityHint("Opens the chapter webpage in Safari")
                            .accessibilityInputLabels([Text("Open chapter link"), Text("Chapter link")])
                        }
                    }
                    HStack {
                        Text(Duration.seconds(start).formatted(.units(width: .narrow)))
                       
                        Text(verbatim: " - ")
                        Text(Duration.seconds(end ?? start).formatted(.units(width: .narrow)))
                            
                    }
                        .font(.footnote)
                        .monospacedDigit()
                   
                }
                if showsPlayToggle {
                    Toggle("Play chapter", isOn: Binding(
                        get: { shouldPlay },
                        set: { newValue in
                            if let chapter {
                                player.chapterPlaybackPreferenceChanged(chapter, shouldPlay: newValue)
                            }
                        }
                    ))
                    .toggleStyle(SkipChapter())
                    .accessibilityLabel("Play chapter")
                    .accessibilityHint("Turn off to skip this chapter automatically")
                    .accessibilityInputLabels([Text("Play chapter"), Text("Skip chapter")])
                }
                
            }
            .padding(.horizontal)
            .platformLookHighlight()
            .onTapGesture {
                Task{
                    if let timelineSegment, let episode {
                        await player.skipTo(segment: timelineSegment, in: episode)
                    } else if let chapter {
                        await player.skipTo(chapter: chapter)
                    }
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Double tap to jump playback to this \(markerLabel)")
            .accessibilityInputLabels([Text("Play \(markerLabel) \(title)"), Text("Jump to \(markerLabel) \(title)")])
            .accessibilityLabel(Text(verbatim: "\(markerLabel.capitalized) \(title)"))
            .accessibilityValue(isAutomaticallySkipped ? "Will be skipped automatically" : (showsPlayToggle ? (shouldPlay ? "Enabled" : "Skipped") : ""))
            .accessibilityAction {
                Task {
                    if let timelineSegment, let episode {
                        await player.skipTo(segment: timelineSegment, in: episode)
                    } else if let chapter {
                        await player.skipTo(chapter: chapter)
                    }
                }
            }
            .foregroundStyle(
                shouldPlay == false || isAutomaticallySkipped
                    ? themePalette.secondaryForeground
                    : resolvedIsCurrentChapter ? (themePalette.accent ?? Color.accentColor) : themePalette.primaryForeground
            )
        
    }
}
