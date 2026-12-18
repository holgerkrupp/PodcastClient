//
//  IPodAudioPreparer.swift
//
//  Classic iPods play MP3 and AAC-LC up to 48 kHz. Everything else is
//  converted to AAC before it is copied.
//

#if !os(tvOS)
import AVFoundation

enum IPodAudioPreparer {
    enum Failure: Error { case noAudio, cannotConvert }

    static func prepare(_ file: URL) async throws -> IPodPreparedAudio {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure.noAudio
        }
        let (descriptions, dataRate) = try await track.load(.formatDescriptions, .estimatedDataRate)
        guard let description = descriptions.first,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw Failure.noAudio
        }
        let durationMS = Int((try await asset.load(.duration).seconds * 1000).rounded())
        let hasVideo = try await asset.loadTracks(withMediaType: .video).contains { _ in true }
        let pathExtension = file.pathExtension.lowercased()
        let sampleRate = Int(format.mSampleRate)
        let isMP3 = format.mFormatID == kAudioFormatMPEGLayer3
        let isAAC = format.mFormatID == kAudioFormatMPEG4AAC

        // A cover picture inside the file counts as a video track for some
        // MP3s, so only containers that can hold real video are converted.
        let playable = (isMP3 && pathExtension != "mp4")
            || (isAAC && ["m4a", "m4b", "aac"].contains(pathExtension) && hasVideo == false)
        if playable, sampleRate <= 48_000, pathExtension != "aac" {
            return IPodPreparedAudio(
                file: file,
                isMP3: isMP3,
                durationMS: durationMS,
                bitrate: Int(dataRate / 1000),
                sampleRate: sampleRate
            )
        }

        let output = URL.temporaryDirectory.appending(path: "iPod-\(UUID().uuidString).m4a")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.cannotConvert
        }
        try await export.export(to: output, as: .m4a)
        return IPodPreparedAudio(
            file: output,
            isTemporary: true,
            isMP3: false,
            durationMS: durationMS,
            bitrate: 256,
            sampleRate: 44_100
        )
    }
}
#endif
