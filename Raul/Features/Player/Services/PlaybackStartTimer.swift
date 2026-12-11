import Foundation

/// Times one press of play, stage by stage, until audio is actually advancing.
/// The summary contains durations only, never episode or feed identifiers.
struct PlaybackStartTimer {
    private let kind: String
    private let started = ContinuousClock.now
    private var lastMark = ContinuousClock.now
    private var stages: [String] = []

    init(kind: String) {
        self.kind = kind
    }

    mutating func mark(_ stage: String) {
        let now = ContinuousClock.now
        stages.append("\(stage)=\(Self.milliseconds(lastMark.duration(to: now)))ms")
        lastMark = now
    }

    /// Each stage is the time since the previous one.
    var summary: String {
        let total = Self.milliseconds(started.duration(to: .now))
        return "kind=\(kind) \(stages.joined(separator: " ")) total=\(total)ms"
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
    }
}
