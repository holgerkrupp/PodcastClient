import Foundation

/// Works out how much a voice should be turned up or down.
///
/// It sees one power value per block, averaged over all channels, and answers
/// with one gain for all of them, so the stereo image never moves.
struct SpokenWordLeveler {
    private(set) var levelGainDecibels: Float = 0

    private let blockDuration: Float
    private var gatePower: Float = 0
    private var speechPower = Self.power(Self.targetDecibels)
    private var referenceDecibels = Self.targetDecibels
    private var compressorPower: Float = 0

    private static let targetDecibels: Float = -18
    private static let gateRangeDecibels: Float = 20
    private static let absoluteGateDecibels: Float = -60
    private static let gainRangeDecibels: ClosedRange<Float> = -9...12
    private static let compressorThresholdDecibels: Float = -16
    private static let compressorKneeDecibels: Float = 8
    private static let compressorRatio: Float = 2.5
    /// Restores the average level the compressor takes away.
    private static let makeupDecibels: Float = 1.5

    init(blockDuration: Double) {
        self.blockDuration = Float(blockDuration)
    }

    mutating func gainDecibels(forBlockPower power: Float) -> Float {
        gatePower += smoothing(0.05) * (power - gatePower)

        let gate = max(Self.absoluteGateDecibels, referenceDecibels - Self.gateRangeDecibels)
        if Self.decibels(gatePower) > gate {
            speechPower += smoothing(power < speechPower ? 0.25 : 0.4) * (power - speechPower)
            let speech = Self.decibels(speechPower)
            referenceDecibels += smoothing(speech > referenceDecibels ? 0.5 : 3) * (speech - referenceDecibels)

            let desired = min(
                Self.gainRangeDecibels.upperBound,
                max(Self.gainRangeDecibels.lowerBound, Self.targetDecibels - speech)
            )
            // Follow a change of speaker quickly, but not the rhythm of a sentence.
            let error = desired - levelGainDecibels
            let timeConstant: Float = error < 0 ? 0.3 : (error > 5 ? 0.5 : 2)
            levelGainDecibels += smoothing(timeConstant) * error
        } else {
            // A pause: hold the gain instead of turning up the room noise, but
            // slowly become willing to follow a much quieter recording.
            referenceDecibels = max(Self.absoluteGateDecibels, referenceDecibels - blockDuration)
        }

        let leveledPower = power * Self.power(levelGainDecibels)
        compressorPower += smoothing(leveledPower > compressorPower ? 0.005 : 0.12)
            * (leveledPower - compressorPower)
        return levelGainDecibels + Self.makeupDecibels
            - Self.compression(forLevel: Self.decibels(compressorPower))
    }

    private static func compression(forLevel level: Float) -> Float {
        let over = level - compressorThresholdDecibels
        let slope = 1 - 1 / compressorRatio
        let halfKnee = compressorKneeDecibels / 2
        if over <= -halfKnee { return 0 }
        if over >= halfKnee { return slope * over }
        return slope * (over + halfKnee) * (over + halfKnee) / (2 * compressorKneeDecibels)
    }

    private func smoothing(_ timeConstant: Float) -> Float {
        1 - exp(-blockDuration / timeConstant)
    }

    private static func power(_ decibels: Float) -> Float {
        pow(10, decibels / 10)
    }

    private static func decibels(_ power: Float) -> Float {
        10 * log10(max(power, 1e-12))
    }
}
