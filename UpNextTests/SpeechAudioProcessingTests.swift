import XCTest
@testable import UpNext

final class SpeechAudioProcessingTests: XCTestCase {
    private let sampleRate = 48_000.0

    // MARK: Shorten pauses

    func testQuietlyRecordedSpeechIsNotShortened() {
        var detector = AudioSilenceGapDetector(level: .high)
        // Settle on a voice around −40 dB, close to the old fixed threshold.
        observe(-40, seconds: 10, in: &detector)

        XCTAssertNil(observe(-46, seconds: 0.5, in: &detector), "Soft syllables are still speech")
        XCTAssertEqual(observe(-75, seconds: 0.5, in: &detector), true)
        XCTAssertEqual(observe(-40, seconds: 0.01, in: &detector), false, "Speech ends the pause at once")
    }

    func testPauseIsFoundInAudibleRoomTone() {
        var detector = AudioSilenceGapDetector(level: .medium)
        observe(-14, seconds: 10, in: &detector)

        XCTAssertEqual(observe(-42, seconds: 1, in: &detector), true)
    }

    func testShortGapBetweenWordsIsKept() {
        var detector = AudioSilenceGapDetector(level: .low)
        observe(-20, seconds: 5, in: &detector)

        XCTAssertNil(observe(-80, seconds: 0.4, in: &detector))
        XCTAssertNil(observe(-20, seconds: 0.1, in: &detector))
    }

    // MARK: Enhance voices

    func testQuietAndLoudVoicesEndUpAtSimilarLevels() {
        let chain = makeChain(enhanced: true)
        let loud = process(tone(amplitude: 0.35, seconds: 4), with: chain)
        let quiet = process(tone(amplitude: 0.07, seconds: 4), with: chain)

        let difference = level(loud.suffix(48_000)) - level(quiet.suffix(48_000))
        XCTAssertLessThan(abs(difference), 4, "14 dB apart before processing")
    }

    func testRoomNoiseIsNotTurnedUpDuringPause() {
        var leveler = SpokenWordLeveler(blockDuration: 64 / sampleRate)
        let blocksPerSecond = Int(sampleRate / 64)
        for _ in 0..<(5 * blocksPerSecond) { _ = leveler.gainDecibels(forBlockPower: power(-18)) }
        let gainWhileSpeaking = leveler.levelGainDecibels
        for _ in 0..<(5 * blocksPerSecond) { _ = leveler.gainDecibels(forBlockPower: power(-44)) }

        XCTAssertEqual(leveler.levelGainDecibels, gainWhileSpeaking, accuracy: 2)
    }

    func testStereoBalanceIsPreserved() {
        let chain = makeChain(enhanced: true, channels: 2)
        var stereo: [Float] = []
        for sample in tone(amplitude: 0.5, seconds: 2) { stereo += [sample, sample * 0.5] }
        let output = process(stereo, with: chain, channels: 2)

        for index in stride(from: 0, to: output.count, by: 2) {
            XCTAssertEqual(output[index] * 0.5, output[index + 1], accuracy: 0.000_1)
        }
    }

    // MARK: Limiter and bypass

    func testSuddenPeakIsTurnedDownRatherThanClipped() {
        let chain = makeChain(preset: .warm)
        let input = tone(amplitude: 0.1, seconds: 0.5) + tone(amplitude: 1.4, seconds: 0.5)
        let output = process(input, with: chain)

        XCTAssertLessThanOrEqual(output.map(abs).max() ?? 0, SpeechAudioChain.ceiling)
        let samplesAtCeiling = output.count { abs($0) >= SpeechAudioChain.ceiling * 0.999_9 }
        XCTAssertLessThan(samplesAtCeiling, output.count / 100)
    }

    func testBypassLeavesAudioUntouched() {
        let input = tone(amplitude: 1.2, seconds: 0.2)
        XCTAssertEqual(process(input, with: makeChain()), input)
    }

    // MARK: Helpers

    private func makeChain(
        enhanced: Bool = false,
        preset: EqualizerPreset = .flat,
        channels: Int = 1
    ) -> SpeechAudioChain {
        SpeechAudioChain(
            settings: .init(voiceEnhancementEnabled: enhanced, equalizerPreset: preset),
            sampleRate: sampleRate,
            channelCount: channels
        )
    }

    /// Uses an uneven buffer size, as the system may.
    private func process(_ samples: [Float], with chain: SpeechAudioChain, channels: Int = 1) -> [Float] {
        var samples = samples
        samples.withUnsafeMutableBufferPointer { buffer in
            let frames = buffer.count / channels
            for start in stride(from: 0, to: frames, by: 1_000) {
                chain.process(buffer.baseAddress! + start * channels, frameCount: min(1_000, frames - start))
            }
        }
        return samples
    }

    private func tone(amplitude: Float, seconds: Double) -> [Float] {
        (0..<Int(seconds * sampleRate)).map { amplitude * Float(sin(2 * .pi * 440 * Double($0) / sampleRate)) }
    }

    @discardableResult
    private func observe(_ decibels: Float, seconds: Double, in detector: inout AudioSilenceGapDetector) -> Bool? {
        var change: Bool?
        for _ in 0..<Int((seconds / AudioSilenceGapDetector.windowDuration).rounded()) {
            change = detector.observe(decibels: decibels, duration: AudioSilenceGapDetector.windowDuration) ?? change
        }
        return change
    }

    private func power(_ decibels: Float) -> Float { pow(10, decibels / 10) }

    private func level(_ samples: ArraySlice<Float>) -> Float {
        10 * log10(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }
}
