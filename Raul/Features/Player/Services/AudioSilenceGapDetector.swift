import Foundation

/// Decides when a pause is long enough to be played faster.
///
/// "Quiet" is judged relative to how loud the show's speech is, so a softly
/// recorded voice is not mistaken for a pause and audible room tone does not
/// keep pauses from being found.
struct AudioSilenceGapDetector: Sendable {
    /// Levels are observed in short windows so speech onsets are found quickly.
    static let windowDuration: TimeInterval = 0.01

    var level: SilenceGapReductionLevel

    private(set) var isReducingSilence = false
    private(set) var speechLevelDecibels = Self.initialSpeechLevelDecibels
    private var accumulatedSilenceDuration: TimeInterval = 0

    private static let initialSpeechLevelDecibels: Float = -20
    private static let hysteresisDecibels: Float = 3

    init(level: SilenceGapReductionLevel = .low) {
        self.level = level
    }

    var silenceThresholdDecibels: Float {
        min(-34, max(-64, speechLevelDecibels - level.silenceOffsetDecibels))
    }

    /// Returns the new state when it changes, otherwise `nil`.
    mutating func observe(decibels: Float, duration: TimeInterval) -> Bool? {
        guard duration > 0 else { return nil }

        // Once a quiet stretch has begun, small level changes do not end it.
        let threshold = silenceThresholdDecibels
            + (accumulatedSilenceDuration > 0 ? Self.hysteresisDecibels : 0)

        if decibels <= threshold {
            accumulatedSilenceDuration += duration
            // Follow a passage that stays quieter for long, so it stops
            // counting as one endless pause.
            if accumulatedSilenceDuration > 2 {
                speechLevelDecibels = max(-60, speechLevelDecibels - 0.5 * Float(duration))
            }
            if isReducingSilence == false,
               accumulatedSilenceDuration >= level.minimumSilenceDuration {
                isReducingSilence = true
                return true
            }
        } else {
            accumulatedSilenceDuration = 0
            let timeConstant: Float = decibels > speechLevelDecibels ? 0.5 : 5
            speechLevelDecibels += min(1, Float(duration) / timeConstant)
                * (decibels - speechLevelDecibels)
            if isReducingSilence {
                isReducingSilence = false
                return false
            }
        }

        return nil
    }

    /// Ends the current pause. The learned speech level is kept.
    mutating func reset() -> Bool? {
        accumulatedSilenceDuration = 0
        guard isReducingSilence else { return nil }
        isReducingSilence = false
        return false
    }

    static func silenceReducedRate(
        for playbackRate: Float,
        level: SilenceGapReductionLevel = .low
    ) -> Float {
        min(3.0, max(playbackRate * level.rateMultiplier, playbackRate + level.minimumRateIncrease))
    }
}

private extension SilenceGapReductionLevel {
    /// How far below the speech level audio must drop to count as a pause.
    var silenceOffsetDecibels: Float {
        switch self {
        case .low: return 30
        case .medium: return 26
        case .high: return 22
        }
    }

    var minimumSilenceDuration: TimeInterval {
        switch self {
        case .low: return 0.45
        case .medium: return 0.25
        // Longer than the closure inside consonants such as "t" and "p".
        case .high: return 0.15
        }
    }

    var rateMultiplier: Float {
        switch self {
        case .low: return 1.5
        case .medium: return 2
        case .high: return 3
        }
    }

    var minimumRateIncrease: Float {
        switch self {
        case .low: return 0.35
        case .medium: return 0.75
        case .high: return 1.25
        }
    }
}
