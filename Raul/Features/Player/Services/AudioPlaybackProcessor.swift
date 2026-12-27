import AVFoundation
import AVFAudio
import CoreAudio
import Foundation
import MediaToolbox
import os

#if !os(watchOS)
/// Runs voice enhancement, the equalizer and pause detection on the audio of
/// one player item.
///
/// The tap's callbacks own all processing state: MediaToolbox never overlaps
/// prepare, process and unprepare. Settings are the only thing other threads
/// touch, behind a lock the audio thread tries but never waits for. That is
/// what makes `@unchecked Sendable` safe here.
final class AudioPlaybackProcessor: @unchecked Sendable {
    struct Settings: Equatable, Sendable {
        var reduceSilenceGapsEnabled: Bool
        var silenceGapReductionLevel: SilenceGapReductionLevel
        var voiceEnhancementEnabled: Bool
        var equalizerPreset: EqualizerPreset = .flat

        var requiresProcessing: Bool {
            reduceSilenceGapsEnabled || voiceEnhancementEnabled || equalizerPreset != .flat
        }

        fileprivate var chainSettings: SpeechAudioChain.Settings {
            .init(voiceEnhancementEnabled: voiceEnhancementEnabled, equalizerPreset: equalizerPreset)
        }
    }

#if DEBUG
    var streamAudioProbe: StreamAudioProbe?
#endif

    private let requestedSettings: OSAllocatedUnfairLock<Settings>
    private let onSilenceReductionChanged: (@MainActor @Sendable (Bool) -> Void)?

    // Owned by the tap callbacks.
    private var settings: Settings
    private var detector: AudioSilenceGapDetector
    private var levelMeter: SilenceLevelMeter?
    private var chain: SpeechAudioChain?
    private var processingFormat: AudioStreamBasicDescription?
    private var scratch: UnsafeMutableBufferPointer<Float>?
    private var channelCount = 1

    init(
        settings: Settings,
        onSilenceReductionChanged: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        requestedSettings = OSAllocatedUnfairLock(initialState: settings)
        self.settings = settings
        self.onSilenceReductionChanged = onSilenceReductionChanged
        detector = AudioSilenceGapDetector(level: settings.silenceGapReductionLevel)
    }

    deinit {
        scratch?.deallocate()
    }

    /// Takes effect with the next audio buffer, without interrupting playback.
    func update(settings: Settings) {
        requestedSettings.withLock { $0 = settings }
    }

    func makeTap(useMixedOutput: Bool = false) -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: audioPlaybackProcessorInit,
            finalize: audioPlaybackProcessorFinalize,
            prepare: audioPlaybackProcessorPrepare,
            unprepare: audioPlaybackProcessorUnprepare,
            process: audioPlaybackProcessorProcess
        )

        var newTap: MTAudioProcessingTap?
        let status: OSStatus
        if #available(iOS 27, macOS 27, tvOS 27, visionOS 27, *), useMixedOutput {
            status = MTAudioProcessingTapCreateWithPreferredFormat(
                kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, nil, &newTap
            )
        } else {
            status = MTAudioProcessingTapCreate(
                kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &newTap
            )
        }

        guard status == noErr else {
            if let clientInfo = callbacks.clientInfo {
                Unmanaged<AudioPlaybackProcessor>.fromOpaque(clientInfo).release()
            }
            return nil
        }

        return newTap
    }

    fileprivate func prepare(maxFrames: Int, processingFormat: AudioStreamBasicDescription) {
        adoptRequestedSettings()
        self.processingFormat = processingFormat
        channelCount = max(Int(processingFormat.mChannelsPerFrame), 1)
        chain = SpeechAudioChain(
            settings: settings.chainSettings,
            sampleRate: processingFormat.mSampleRate,
            channelCount: channelCount
        )
        levelMeter = SilenceLevelMeter(
            sampleRate: processingFormat.mSampleRate,
            channelCount: channelCount
        )
        scratch?.deallocate()
        scratch = .allocate(capacity: max(maxFrames, 1) * channelCount)
        scratch?.initialize(repeating: 0)
        endSilenceReduction()
    }

    fileprivate func unprepare() {
        endSilenceReduction()
        chain = nil
        levelMeter = nil
        scratch?.deallocate()
        scratch = nil
    }

    fileprivate func process(
        numberFrames: CMItemCount,
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        timeRange: CMTimeRange,
        isDiscontinuous: Bool
    ) {
        guard numberFrames > 0, let format = processingFormat else { return }
        adoptRequestedSettings()
        if isDiscontinuous { chain?.resetSignalHistory() }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        if format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 {
            process(
                buffers, frameCount: Int(numberFrames), sampleType: Float.self,
                load: { $0 }, store: { $0 }
            )
        } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 16 {
            process(
                buffers, frameCount: Int(numberFrames), sampleType: Int16.self,
                load: { Float($0) / 32_768 },
                store: { Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded()))) }
            )
        }

#if DEBUG
        streamAudioProbe?.capture(bufferList, frames: Int(numberFrames), format: format, timeRange: timeRange)
#endif
    }

    /// Gathers the tap's planar or interleaved samples into interleaved floats,
    /// because leveling needs all channels of a frame at once.
    @inline(__always)
    private func process<Sample>(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int,
        sampleType: Sample.Type,
        load: (Sample) -> Float,
        store: (Float) -> Sample
    ) {
        guard let scratch, let samples = scratch.baseAddress, let chain else { return }
        let capacity = scratch.count / channelCount
        let writesBack = settings.chainSettings.isBypassed == false
        let wasReducingSilence = detector.isReducingSilence

        var firstFrame = 0
        while firstFrame < frameCount {
            let count = min(capacity, frameCount - firstFrame)
            samples.update(repeating: 0, count: count * channelCount)
            forEachChannel(in: buffers, sampleType: sampleType, frameCount: frameCount) { source, stride, channel in
                for frame in 0..<count {
                    samples[frame * channelCount + channel] = load(source[(firstFrame + frame) * stride])
                }
            }

            if settings.reduceSilenceGapsEnabled {
                levelMeter?.measure(samples, frameCount: count) { decibels in
                    _ = detector.observe(decibels: decibels, duration: AudioSilenceGapDetector.windowDuration)
                }
            }

            if writesBack {
                chain.process(samples, frameCount: count)
                forEachChannel(in: buffers, sampleType: sampleType, frameCount: frameCount) { target, stride, channel in
                    for frame in 0..<count {
                        target[(firstFrame + frame) * stride] = store(samples[frame * channelCount + channel])
                    }
                }
            }
            firstFrame += count
        }

        if detector.isReducingSilence != wasReducingSilence {
            notifySilenceReductionChanged(detector.isReducingSilence)
        }
    }

    @inline(__always)
    private func forEachChannel<Sample>(
        in buffers: UnsafeMutableAudioBufferListPointer,
        sampleType: Sample.Type,
        frameCount: Int,
        _ body: (UnsafeMutablePointer<Sample>, _ stride: Int, _ channel: Int) -> Void
    ) {
        var channel = 0
        for buffer in buffers {
            let stride = max(Int(buffer.mNumberChannels), 1)
            defer { channel += stride }
            guard let data = buffer.mData,
                  Int(buffer.mDataByteSize) >= frameCount * stride * MemoryLayout<Sample>.stride else { continue }
            let samples = data.assumingMemoryBound(to: sampleType)
            for offset in 0..<stride where channel + offset < channelCount {
                body(samples + offset, stride, channel + offset)
            }
        }
    }

    private func adoptRequestedSettings() {
        guard let requested = requestedSettings.withLockIfAvailable({ $0 }), requested != settings else { return }
        settings = requested
        chain?.settings = requested.chainSettings
        detector.level = requested.silenceGapReductionLevel
        if requested.reduceSilenceGapsEnabled == false { endSilenceReduction() }
    }

    private func endSilenceReduction() {
        if let changed = detector.reset() { notifySilenceReductionChanged(changed) }
    }

    /// The main queue, unlike separate tasks, guarantees that the start and end
    /// of a pause arrive in order.
    private func notifySilenceReductionChanged(_ isReducing: Bool) {
        guard let onSilenceReductionChanged else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onSilenceReductionChanged(isReducing) }
        }
    }
}

/// Measures the level of short windows, ignoring low rumble that would hide pauses.
private struct SilenceLevelMeter {
    private let rumbleFilter: AudioBiquad
    private let windowFrames: Int
    private let channelCount: Int
    private var states: [AudioBiquadState]
    private var power: Float = 0
    private var frames = 0

    init(sampleRate: Double, channelCount: Int) {
        rumbleFilter = .highPass(frequency: 120, sampleRate: sampleRate)
        windowFrames = max(1, Int(sampleRate * AudioSilenceGapDetector.windowDuration))
        self.channelCount = channelCount
        states = Array(repeating: AudioBiquadState(), count: channelCount)
    }

    mutating func measure(
        _ samples: UnsafeMutablePointer<Float>,
        frameCount: Int,
        onWindow: (_ decibels: Float) -> Void
    ) {
        for frame in 0..<frameCount {
            for channel in 0..<channelCount {
                let sample = samples[frame * channelCount + channel]
                let filtered = Float(states[channel].process(Double(sample.isFinite ? sample : 0), rumbleFilter))
                power += filtered * filtered
            }
            frames += 1
            if frames == windowFrames {
                onWindow(10 * log10(max(power / Float(windowFrames * channelCount), 1e-12)))
                power = 0
                frames = 0
            }
        }
    }
}

private func processor(from tap: MTAudioProcessingTap) -> AudioPlaybackProcessor? {
    let storage = MTAudioProcessingTapGetStorage(tap)
    return Unmanaged<AudioPlaybackProcessor>.fromOpaque(storage).takeUnretainedValue()
}

private let audioPlaybackProcessorInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let audioPlaybackProcessorFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<AudioPlaybackProcessor>.fromOpaque(storage).release()
}

private let audioPlaybackProcessorPrepare: MTAudioProcessingTapPrepareCallback = { tap, maxFrames, processingFormat in
    processor(from: tap)?.prepare(maxFrames: maxFrames, processingFormat: processingFormat.pointee)
}

private let audioPlaybackProcessorUnprepare: MTAudioProcessingTapUnprepareCallback = { tap in
    processor(from: tap)?.unprepare()
}

private let audioPlaybackProcessorProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in
    var itemCount = numberFrames
    var timeRange = CMTimeRange.invalid
    let status = MTAudioProcessingTapGetSourceAudio(
        tap,
        numberFrames,
        bufferListInOut,
        flagsOut,
        &timeRange,
        &itemCount
    )

    guard status == noErr else {
        numberFramesOut.pointee = 0
        flagsOut.pointee = flags
        return
    }

    numberFramesOut.pointee = itemCount
    processor(from: tap)?.process(
        numberFrames: itemCount,
        bufferList: bufferListInOut,
        timeRange: timeRange,
        isDiscontinuous: flagsOut.pointee & MTAudioProcessingTapFlags(kMTAudioProcessingTapFlag_StartOfStream) != 0
    )
}
#endif
