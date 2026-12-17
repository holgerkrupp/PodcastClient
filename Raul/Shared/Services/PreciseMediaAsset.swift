import AVFoundation

/// Assets for downloaded episode files.
///
/// Without `AVURLAssetPreferPreciseDurationAndTimingKey`, AVFoundation maps time to
/// bytes in an MP3 by assuming one constant bitrate. Episodes with stitched-in ads
/// often aren't, and a seek then lands a minute or more away from the reported
/// time, which breaks chapters, ad skipping and transcript highlighting. Every
/// consumer that seeks or cuts a local file by time has to share this clock.
enum PreciseMediaAsset {
    static func make(url: URL, options: [String: Any] = [:]) -> AVURLAsset {
        var options = options
        if url.isFileURL {
            options[AVURLAssetPreferPreciseDurationAndTimingKey] = true
        }
        return AVURLAsset(url: url, options: options)
    }

    static func playerItem(url: URL) -> AVPlayerItem {
        AVPlayerItem(asset: make(url: url))
    }
}
