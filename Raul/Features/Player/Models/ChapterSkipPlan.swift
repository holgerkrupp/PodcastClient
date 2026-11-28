import Foundation

/// Precomputed seek targets for chapter runs that the listener disabled.
///
/// Keeping this plan in memory lets the player's boundary callback seek immediately,
/// rather than fetching every chapter from SwiftData as playback crosses its start.
struct ChapterSkipPlan: Equatable {
    struct Entry {
        let id: UUID?
        let start: TimeInterval
        let shouldPlay: Bool
        let endTime: TimeInterval?
        var isTranscriptGap: Bool = false
        var isDerived: Bool = false

        init(
            id: UUID?,
            start: TimeInterval,
            shouldPlay: Bool,
            endTime: TimeInterval? = nil,
            isTranscriptGap: Bool = false,
            isDerived: Bool = false
        ) {
            self.id = id
            self.start = start
            self.shouldPlay = shouldPlay
            self.endTime = endTime
            self.isTranscriptGap = isTranscriptGap
            self.isDerived = isDerived || isTranscriptGap
        }
    }

    struct Segment: Equatable {
        let start: TimeInterval
        let resumeAt: TimeInterval?
        let chapterIDs: [UUID]
        let isExplicitlyBounded: Bool

        func contains(_ position: TimeInterval) -> Bool {
            position >= start && (resumeAt.map { position < $0 } ?? true)
        }
    }

    let segments: [Segment]

    init(entries: [Entry], automaticallySkipTranscriptGaps: Bool = false) {
        let chapters = entries
            .filter { $0.start.isFinite && $0.start >= 0 }
            .map { entry in
                let explicitEnd: TimeInterval?
                if entry.isDerived,
                   let endTime = entry.endTime,
                   endTime.isFinite,
                   endTime > entry.start {
                    explicitEnd = endTime
                } else {
                    explicitEnd = nil
                }

                // A derived marker without a verified end is deliberately
                // treated as playable. Its unknown end must never become an
                // inferred next-chapter seek or episode completion.
                let shouldPlay = entry.isDerived && explicitEnd == nil
                    ? true
                    : entry.shouldPlay
                        && (entry.isTranscriptGap == false || automaticallySkipTranscriptGaps == false)
                return Entry(
                    id: entry.id,
                    start: entry.start,
                    shouldPlay: shouldPlay,
                    endTime: explicitEnd,
                    isTranscriptGap: entry.isTranscriptGap,
                    isDerived: entry.isDerived
                )
            }
            .sorted { $0.start < $1.start }

        var result: [Segment] = []
        var index = 0
        while index < chapters.count {
            guard chapters[index].shouldPlay == false else {
                index += 1
                continue
            }

            let start = chapters[index].start
            var skippedIDs: [UUID] = []

            if chapters[index].isDerived, let explicitEnd = chapters[index].endTime {
                var resumeAt = explicitEnd
                if let nextPlayableStart = chapters[(index + 1)...]
                    .first(where: { $0.shouldPlay })?.start,
                   nextPlayableStart > start,
                   nextPlayableStart < resumeAt {
                    // An enabled editorial marker inside a derived range is a
                    // safety boundary. Stop before it rather than swallowing
                    // that editorial chapter.
                    resumeAt = nextPlayableStart
                }

                if let id = chapters[index].id {
                    skippedIDs.append(id)
                }
                index += 1

                // Coalesce only adjacent derived intervals. An enabled marker
                // naturally stops this loop, so editorial bridges are never
                // absorbed into one skip.
                while index < chapters.count,
                      chapters[index].shouldPlay == false,
                      chapters[index].isDerived,
                      let nextEnd = chapters[index].endTime,
                      chapters[index].start <= resumeAt {
                    if let id = chapters[index].id {
                        skippedIDs.append(id)
                    }
                    resumeAt = max(resumeAt, nextEnd)
                    index += 1
                }

                result.append(Segment(
                    start: start,
                    resumeAt: resumeAt > start ? resumeAt : nil,
                    chapterIDs: skippedIDs,
                    isExplicitlyBounded: true
                ))
                continue
            }

            while index < chapters.count, chapters[index].shouldPlay == false {
                if let id = chapters[index].id {
                    skippedIDs.append(id)
                }
                index += 1
            }

            result.append(Segment(
                start: start,
                resumeAt: index < chapters.count ? chapters[index].start : nil,
                chapterIDs: skippedIDs,
                isExplicitlyBounded: false
            ))
        }
        segments = result
    }

    var boundaryTimes: [TimeInterval] {
        segments.map(\.start)
    }

    func segment(at position: TimeInterval) -> Segment? {
        segments.last { $0.start <= position && $0.contains(position) }
    }
}
