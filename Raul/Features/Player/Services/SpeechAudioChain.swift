import Foundation

/// Equalizer → voice clean-up → leveling → look-ahead limiter.
///
/// Samples are interleaved 32-bit floats. All storage is allocated up front:
/// `process` and `settings` are used on the audio thread, where allocating or
/// waiting would cause dropouts.
final class SpeechAudioChain {
    struct Settings: Equatable, Sendable {
        var voiceEnhancementEnabled = false
        var equalizerPreset: EqualizerPreset = .flat

        var isBypassed: Bool {
            voiceEnhancementEnabled == false && equalizerPreset == .flat
        }
    }

    var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            configureEqualizer()
            if settings.voiceEnhancementEnabled != oldValue.voiceEnhancementEnabled {
                leveler = SpokenWordLeveler(blockDuration: blockDuration)
            }
            if settings.isBypassed {
                resetSignalHistory()
                gain = 1
            }
        }
    }

    /// Gain changes happen in steps of one block, ramped across its frames.
    private static let blockFrames = 64
    /// The limiter knows this much audio before it is heard (2.7 ms at 48 kHz).
    static let latencyFrames = 2 * blockFrames
    static let ceiling: Float = 0.891_250_9 // −1 dBFS

    private struct ChannelState {
        var equalizerLow = AudioBiquadState()
        var equalizerHigh = AudioBiquadState()
        var rumble = AudioBiquadState()
        var mud = AudioBiquadState()
        var presence = AudioBiquadState()
    }

    private let sampleRate: Double
    private let channelCount: Int
    private let blockDuration: Double
    private let rumbleFilter: AudioBiquad
    private let mudFilter: AudioBiquad
    private let presenceFilter: AudioBiquad
    private var equalizerLow = AudioBiquad.identity
    private var equalizerHigh = AudioBiquad.identity
    private var leveler: SpokenWordLeveler

    private var channels: [ChannelState]
    private var delay: [Float]
    private var delayFrame = 0

    private var blockPower: Float = 0
    private var blockPeak: Float = 0
    private var gain: Float = 1
    private var gainStep: Float = 0
    private var limiterGain: Float = 1
    private var limiterStep: Float = 0
    private var nextBlockLimit: Float = 1

    init(settings: Settings, sampleRate: Double, channelCount: Int) {
        let sampleRate = max(sampleRate, 8_000)
        self.settings = settings
        self.sampleRate = sampleRate
        self.channelCount = max(channelCount, 1)
        blockDuration = Double(Self.blockFrames) / sampleRate
        rumbleFilter = .highPass(frequency: 80, sampleRate: sampleRate)
        mudFilter = .peak(frequency: 280, gainDecibels: -2, q: 0.9, sampleRate: sampleRate)
        presenceFilter = .peak(frequency: 3_200, gainDecibels: 2.5, q: 0.7, sampleRate: sampleRate)
        leveler = SpokenWordLeveler(blockDuration: blockDuration)
        channels = Array(repeating: ChannelState(), count: self.channelCount)
        delay = Array(repeating: 0, count: Self.latencyFrames * self.channelCount)
        configureEqualizer()
    }

    /// Forgets audio from before a seek but keeps the gain learned for the voice.
    func resetSignalHistory() {
        for index in channels.indices { channels[index] = ChannelState() }
        for index in delay.indices { delay[index] = 0 }
        delayFrame = 0
        blockPower = 0
        blockPeak = 0
        gainStep = 0
        limiterGain = 1
        limiterStep = 0
        nextBlockLimit = 1
    }

    func process(_ samples: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard settings.isBypassed == false else { return }
        var frame = 0
        while frame < frameCount {
            let blockFrame = delayFrame % Self.blockFrames
            let count = min(Self.blockFrames - blockFrame, frameCount - frame)
            processSegment(samples + frame * channelCount, frameCount: count, blockFrame: blockFrame)
            frame += count
            delayFrame += count
            if blockFrame + count == Self.blockFrames { finishBlock() }
            if delayFrame == Self.latencyFrames { delayFrame = 0 }
        }
    }

    private func processSegment(_ samples: UnsafeMutablePointer<Float>, frameCount: Int, blockFrame: Int) {
        let equalizes = settings.equalizerPreset != .flat
        let enhances = settings.voiceEnhancementEnabled
        var power: Float = 0
        var peak = blockPeak

        delay.withUnsafeMutableBufferPointer { delay in
            for channel in 0..<channelCount {
                var state = channels[channel]
                for frame in 0..<frameCount {
                    let index = frame * channelCount + channel
                    var value = Double(samples[index])
                    if equalizes {
                        value = state.equalizerLow.process(value, equalizerLow)
                        value = state.equalizerHigh.process(value, equalizerHigh)
                    }
                    if enhances {
                        value = state.rumble.process(value, rumbleFilter)
                        value = state.mud.process(value, mudFilter)
                        value = state.presence.process(value, presenceFilter)
                    }
                    var filtered = Float(value)
                    if filtered.isFinite == false {
                        // One corrupt sample must not silence the rest.
                        state = ChannelState()
                        filtered = 0
                    }
                    power += filtered * filtered

                    let position = Float(blockFrame + frame + 1)
                    let incoming = filtered * (gain + gainStep * position)
                    peak = max(peak, abs(incoming))

                    let slot = (delayFrame + frame) * channelCount + channel
                    let outgoing = delay[slot] * (limiterGain + limiterStep * position)
                    delay[slot] = incoming
                    samples[index] = min(Self.ceiling, max(-Self.ceiling, outgoing))
                }
                channels[channel] = state
            }
        }
        blockPower += power
        blockPeak = peak
    }

    private func finishBlock() {
        let blockLength = Float(Self.blockFrames)

        gain += gainStep * blockLength
        let targetGain = settings.voiceEnhancementEnabled
            ? pow(10, leveler.gainDecibels(forBlockPower: blockPower / (blockLength * Float(channelCount))) / 20)
            : 1
        gainStep = (targetGain - gain) / blockLength

        // The delay line now holds the block about to be heard and the one
        // just finished. Ramping to what both allow lets the gain arrive
        // before a peak does, so peaks are turned down rather than clipped.
        limiterGain += limiterStep * blockLength
        let finishedBlockLimit = blockPeak > Self.ceiling ? Self.ceiling / blockPeak : 1
        let released = limiterGain + Float(1 - exp(-blockDuration / 0.1)) * (1 - limiterGain)
        limiterStep = (min(released, nextBlockLimit, finishedBlockLimit) - limiterGain) / blockLength
        nextBlockLimit = finishedBlockLimit

        blockPower = 0
        blockPeak = 0
    }

    private func configureEqualizer() {
        let gains: (low: Double, high: Double) = switch settings.equalizerPreset {
        case .flat: (0, 0)
        case .speechClarity: (-2.5, 2.5)
        case .warm: (2, -1)
        case .bassCut: (-6, 0)
        }
        equalizerLow = .shelf(frequency: 140, gainDecibels: gains.low, sampleRate: sampleRate, high: false)
        equalizerHigh = .shelf(frequency: 3_000, gainDecibels: gains.high, sampleRate: sampleRate, high: true)
    }
}
