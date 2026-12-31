import Foundation

/// UTF-16 offsets refer to the exact stored cue text, not a normalized copy.
struct TranscriptTimedSpan: Codable, Hashable, Sendable {
    let location: Int
    let length: Int
    let startTime: TimeInterval
    let endTime: TimeInterval
    var cueLevel: Bool? = nil
}
