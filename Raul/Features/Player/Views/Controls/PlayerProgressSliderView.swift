//
//  PlayerProgressSliderView.swift
//  PodcastClient
//
//  Created by Holger Krupp on 19.01.24.
//

import SwiftUI
import ESADesignKit
#if os(iOS)
import UIKit
#endif

struct PlayerProgressSliderView: View {
    @Environment(\.esaThemePalette) private var themePalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var value: Double
    @Binding var markers: [Marker]?
    @State var allowTouch: Bool = true
    var chapterTimelineDuration: Double?
    var chapterTimeline: [ChapterTimelineSegment] = []
    var adSegments: [AdSegment] = []
    var onEditingChanged: ((Bool, Double) -> Void)?
    
    @State var lastCoordinateValue: CGFloat = 0.0
    @State private var isEditing = false
    @State private var editingValue: Double?
    @State private var lastSnappedChapter: Double?
    @State private var snappedChaptersThisGesture = Set<Double>()
    var sliderRange: ClosedRange<Double> = 1...100
    var thumbColor: Color = .yellow
    var minTrackColor: Color = .blue
    var maxTrackColor: Color = .gray
    
    var body: some View {
        GeometryReader { gr in
         //   let thumbHeight = gr.size.height * 1.0
         //   let thumbWidth = gr.size.width * 0.03
            let radius = gr.size.height * 0.3
            let minValue = 0.0
            let maxValue = (gr.size.width)
            
            let scaleFactor = (maxValue - minValue) / (sliderRange.upperBound - sliderRange.lowerBound)
            let lower = sliderRange.lowerBound
            let sliderVal = abs((self.value - lower) * scaleFactor + minValue)
            
            let chapterMarkers = chapterMarkerDescriptors(width: gr.size.width)
            let adRangeRects = advertisementRangeRects(width: gr.size.width)
            let trackShape = RoundedRectangle(cornerRadius: radius)
            
            ZStack {
                trackShape
                
                               .fill(.ultraThinMaterial)
                    .frame(width: gr.size.width, height: gr.size.height)
                /*
                if player.currentEpisode.url == episode.url {
                    if maxProgress > self.value {
                        Rectangle()
                            .fill(Color.red.opacity(0.7))
                            .frame(width: 2, height: gr.size.height * 0.85)
                            .position(x: maxPlayProgressVal, y: gr.size.height / 2)
                    }
                }
                 */
            
                HStack {
                    Rectangle()
                     //   .fill(.thinMaterial)
                        .foregroundColor(.accent)
                       
                        .frame(width: sliderVal, height: gr.size.height)
                    Spacer()
                }
                .clipShape(trackShape)
                if markers != nil {
                    ZStack {
                        ForEach(Array(chapterMarkers.enumerated()), id: \.offset) { _, marker in
                            Rectangle()
                                .fill(marker.type == .bookmark
                                    ? Color.accentColor.opacity(0.85)
                                    : marker.shouldPlay
                                        ? themePalette.primaryForeground.opacity(0.25)
                                        : Color.orange.opacity(0.9))
                                .frame(width: 1.5, height: gr.size.height)
                                .position(x: marker.position, y: gr.size.height / 2)
                                .shadow(color: .black.opacity(0.25), radius: 0.5, x: 0, y: 0)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(width: gr.size.width, height: gr.size.height)
                    .clipShape(trackShape)
                }

                if adRangeRects.isEmpty == false {
                    ForEach(Array(adRangeRects.enumerated()), id: \.offset) { _, rect in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.orange.opacity(0.82))
                            .frame(width: max(rect.width, 3), height: gr.size.height * 0.55)
                            .position(x: rect.midX, y: gr.size.height / 2)
                            .accessibilityHidden(true)
                    }
                }

            }
            .contentShape(Rectangle())
            .gesture(

                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if allowTouch{
                            if isEditing == false {
                                isEditing = true
                                onEditingChanged?(true, value)
                            }
                            if (abs(v.translation.width) < 0.1) {
                                self.lastCoordinateValue = sliderVal
                            }
                            if v.translation.width > 0 {
                                let nextCoordinateValue = min(maxValue, self.lastCoordinateValue + v.translation.width)

                                let nextValue = snappedValue(((nextCoordinateValue - minValue) / scaleFactor) + lower)
                                editingValue = nextValue
                                self.value = nextValue
                            } else {
                                let nextCoordinateValue = max(minValue, self.lastCoordinateValue + v.translation.width)
                                let nextValue = snappedValue(((nextCoordinateValue - minValue) / scaleFactor) + lower)
                                editingValue = nextValue
                                self.value = nextValue
                            }
                        }else{
                            // print("not allowed")
                        }
                    }
                    .onEnded { _ in
                        guard allowTouch, isEditing else { return }
                        let finalValue = editingValue ?? value
                        isEditing = false
                        editingValue = nil
                        lastSnappedChapter = nil
                        snappedChaptersThisGesture.removeAll()
                        onEditingChanged?(false, finalValue)
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Playback position")
            .accessibilityValue(accessibilityProgressValue)
            .accessibilityHint(allowTouch ? "Adjusts the current playback position" : "Playback scrubbing is disabled")
            .accessibilityAdjustableAction { direction in
                guard allowTouch else { return }
                let step = max((sliderRange.upperBound - sliderRange.lowerBound) / 20, 0.01)
                let adjustedValue: Double
                switch direction {
                case .increment:
                    adjustedValue = min(sliderRange.upperBound, self.value + step)
                case .decrement:
                    adjustedValue = max(sliderRange.lowerBound, self.value - step)
                @unknown default:
                    return
                }
                onEditingChanged?(true, value)
                self.value = adjustedValue
                onEditingChanged?(false, adjustedValue)
            }
        }
    }

    private var accessibilityProgressValue: String {
        let progress = max(min((value - sliderRange.lowerBound) / max(sliderRange.upperBound - sliderRange.lowerBound, 0.0001), 1), 0)
        let timelineValue = (chapterTimelineDuration ?? 0) * value
        let time = Duration.seconds(max(timelineValue, 0)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
        if let chapter = chapterTimeline.last(where: { $0.start <= timelineValue }) {
            return "\(time), \(chapter.title), \(progress.formatted(.percent.precision(.fractionLength(0))))"
        }
        if let chapter = markers?.filter({ $0.type != .bookmark && $0.shouldPlay }).compactMap({ marker -> (Double, String)? in
            guard let start = marker.start, start <= timelineValue else { return nil }
            return (start, marker.title)
        }).max(by: { $0.0 < $1.0 }) {
            return "\(time), \(chapter.1), \(progress.formatted(.percent.precision(.fractionLength(0))))"
        }
        return "\(time), \(progress.formatted(.percent.precision(.fractionLength(0))))"
    }

    private func snappedValue(_ proposedValue: Double) -> Double {
        guard let duration = chapterTimelineDuration, duration > 0 else { return proposedValue }
        let timelineValue = proposedValue * duration
        let range = (sliderRange.lowerBound * duration)...(sliderRange.upperBound * duration)
        let nearest: Double?
        if chapterTimeline.isEmpty == false {
            nearest = Self.chapterSnapTarget(
                proposedValue: timelineValue,
                duration: duration,
                range: range,
                segments: chapterTimeline,
                tolerance: min(8, duration * 0.01)
            )
        } else if let chapters = markers {
            nearest = Self.chapterSnapTarget(
                proposedValue: timelineValue,
                duration: duration,
                range: range,
                markers: chapters,
                tolerance: min(8, duration * 0.01)
            )
        } else {
            nearest = nil
        }
        guard let nearest else {
            lastSnappedChapter = nil
            return proposedValue
        }
        if lastSnappedChapter != nearest, snappedChaptersThisGesture.insert(nearest).inserted {
            #if os(iOS)
            if !reduceMotion {
                UISelectionFeedbackGenerator().selectionChanged()
            }
            #endif
            lastSnappedChapter = nearest
        }
        return nearest / duration
    }

    static func chapterSnapTarget(
        proposedValue: Double,
        duration: Double,
        range: ClosedRange<Double>,
        markers: [Marker],
        tolerance: Double
    ) -> Double? {
        guard proposedValue.isFinite, duration.isFinite, duration > 0,
              tolerance.isFinite, tolerance >= 0 else { return nil }
        return markers
            .filter { $0.type != .bookmark && $0.shouldPlay }
            .compactMap(\.start)
            .filter { $0.isFinite && $0 >= range.lowerBound && $0 <= range.upperBound }
            .min { abs($0 - proposedValue) < abs($1 - proposedValue) }
            .flatMap { abs($0 - proposedValue) <= tolerance ? $0 : nil }
    }

    static func chapterSnapTarget(
        proposedValue: Double,
        duration: Double,
        range: ClosedRange<Double>,
        segments: [ChapterTimelineSegment],
        tolerance: Double
    ) -> Double? {
        guard proposedValue.isFinite, duration.isFinite, duration > 0,
              tolerance.isFinite, tolerance >= 0 else { return nil }
        return segments
            .filter { $0.shouldPlay }
            .map(\.start)
            .filter { $0.isFinite && $0 >= range.lowerBound && $0 <= range.upperBound }
            .min { abs($0 - proposedValue) < abs($1 - proposedValue) }
            .flatMap { abs($0 - proposedValue) <= tolerance ? $0 : nil }
    }

    private func chapterMarkerPositions(width: CGFloat) -> [CGFloat] {
        Self.chapterMarkerPositions(
            width: width,
            duration: chapterTimelineDuration,
            markers: markers
        )
    }

    private func chapterMarkerDescriptors(width: CGFloat) -> [(position: CGFloat, type: MarkerType, shouldPlay: Bool)] {
        guard width > 0, let duration = chapterTimelineDuration, duration > 0 else { return [] }
        if chapterTimeline.isEmpty == false {
            return chapterTimeline.compactMap { segment in
                guard segment.start > 0, segment.start < duration else { return nil }
                return (width * CGFloat(segment.start / duration), segment.sourceType, segment.shouldPlay)
            }
        }
        return (markers ?? []).compactMap { marker in
            guard let start = marker.start, start > 0, start < duration else { return nil }
            return (width * CGFloat(start / duration), marker.type, marker.shouldPlay)
        }
    }

    private func advertisementRangeRects(width: CGFloat) -> [CGRect] {
        guard width > 0,
              let duration = chapterTimelineDuration,
              duration > 0 else { return [] }
        let ranges = chapterTimeline.isEmpty
            ? adSegments.map { ($0.start, $0.end) }
            : chapterTimeline.filter(\.isAdvertisement).map { ($0.start, $0.end) }
        return ranges.compactMap { range in
            guard let end = range.1, end > range.0 else { return nil }
            let startX = width * CGFloat(min(max(range.0 / duration, 0), 1))
            let endX = width * CGFloat(min(max(end / duration, 0), 1))
            guard endX > startX else { return nil }
            return CGRect(x: startX, y: 0, width: endX - startX, height: 1)
        }
    }

    static func chapterMarkerPositions(
        width: CGFloat,
        duration: Double?,
        markers: [Marker]?
    ) -> [CGFloat] {
        guard width > 0,
              let duration,
              duration > 0,
              let chapters = markers else {
            return []
        }

        return chapters.compactMap { chapter in
            guard let start = chapter.start,
                  start > 0,
                  start < duration else {
                return nil
            }

            let progress = min(max(start / duration, 0), 1)
            return width * CGFloat(progress)
        }
    }
}


#Preview {
    @Previewable @State var progress = 0.5
    @Previewable @State var markers: [Marker]? = []
    PlayerProgressSliderView(value: $progress, markers: $markers, sliderRange: 0...1)
        .frame(height: 30)
}
