#if os(tvOS)
import AVKit
import SwiftUI

/// Plays one episode after another and reports progress back to the library.
@MainActor
@Observable
final class TVPlayer {
    /// Matches the phone: an episode counts as played from here on.
    private static let playedThreshold = 0.99
    private static let saveInterval: TimeInterval = 15

    let player = AVPlayer()
    private(set) var episode: TVEpisode?
    /// Cover art for audio episodes, which would otherwise play on a black screen.
    private(set) var artwork: UIImage?
    var isPresented = false

    private let library: TVLibrary
    private var timeObserver: Any?
    private var endObserver: Task<Void, Never>?
    private var rateObserver: Task<Void, Never>?
    private var lastSaved: TimeInterval = 0
    private var didFinish = false

    init(library: TVLibrary) {
        self.library = library
        player.allowsExternalPlayback = true
    }

    func play(_ episode: TVEpisode) {
        if self.episode?.id == episode.id, didFinish == false {
            isPresented = true
            player.play()
            return
        }
        save(isPlaying: false)
        stopObserving()

        self.episode = episode
        didFinish = false
        artwork = nil
        let item = AVPlayerItem(url: episode.mediaURL)
        item.externalMetadata = metadata(for: episode, artwork: nil)
        item.navigationMarkerGroups = chapterGroups(for: episode)
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        player.defaultRate = Float(library.playbackSpeed)

        let start = library.resumePosition(for: episode)
        lastSaved = start
        if start > 1 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600))
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        observe(item)
        player.play()
        isPresented = true

        Task { await loadArtwork(for: episode, into: item) }
    }

    /// Called when the full-screen player is dismissed.
    func stop() {
        player.pause()
        save(isPlaying: false)
    }

    private var position: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var duration: TimeInterval? {
        let seconds = player.currentItem?.duration.seconds ?? .nan
        return seconds.isFinite && seconds > 0 ? seconds : episode?.duration
    }

    private func save(isPlaying: Bool) {
        guard let episode, didFinish == false else { return }
        let position = self.position
        // A player that has not loaded yet must not overwrite real progress.
        guard position > 1 else { return }
        lastSaved = position
        let duration = self.duration
        let finished = duration.map { position / $0 >= Self.playedThreshold } ?? false
        if finished { didFinish = true }
        Task {
            await library.record(
                episode,
                position: position,
                duration: duration,
                isPlaying: isPlaying,
                finished: finished
            )
        }
    }

    private func observe(_ item: AVPlayerItem) {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 1),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.rate != 0,
                      abs(self.position - self.lastSaved) >= Self.saveInterval else { return }
                self.save(isPlaying: true)
            }
        }
        rateObserver = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: AVPlayer.rateDidChangeNotification) {
                guard let self else { return }
                if self.player.rate == 0 { self.save(isPlaying: false) }
            }
        }
        endObserver = Task { [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVPlayerItem.didPlayToEndTimeNotification
            ) {
                guard let self, notification.object as? AVPlayerItem === item else { continue }
                await self.finish()
                return
            }
        }
    }

    private func finish() async {
        guard let episode else { return }
        didFinish = true
        let next = library.continuousPlay ? library.nextEpisode(after: episode) : nil
        await library.record(
            episode,
            position: duration ?? position,
            duration: duration,
            isPlaying: false,
            finished: true
        )
        if let next, isPresented {
            play(next)
        } else {
            isPresented = false
        }
    }

    private func stopObserving() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        endObserver?.cancel()
        rateObserver?.cancel()
    }

    private func metadata(for episode: TVEpisode, artwork: Data?) -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ value: any NSCopying & NSObjectProtocol) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            item.extendedLanguageTag = "und"
            return item
        }
        var result = [
            item(.commonIdentifierTitle, episode.title as NSString),
            item(.iTunesMetadataTrackSubTitle, episode.podcastTitle as NSString)
        ]
        if let summary = episode.summary {
            result.append(item(.commonIdentifierDescription, summary as NSString))
        }
        if let artwork {
            result.append(item(.commonIdentifierArtwork, artwork as NSData))
        }
        return result
    }

    private func loadArtwork(for episode: TVEpisode, into item: AVPlayerItem) async {
        guard let url = episode.artworkURL,
              let (data, _) = try? await URLSession.shared.data(from: url) else { return }
        item.externalMetadata = metadata(for: episode, artwork: data)
        // Video episodes keep the picture to themselves.
        let videoTracks = try? await item.asset.loadTracks(withMediaType: .video)
        guard videoTracks?.isEmpty != false, self.episode?.id == episode.id else { return }
        artwork = UIImage(data: data)
    }

    private func chapterGroups(for episode: TVEpisode) -> [AVNavigationMarkersGroup] {
        guard episode.chapters.count > 1 else { return [] }
        let groups = episode.chapters.enumerated().map { index, chapter in
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = chapter.title as NSString
            title.extendedLanguageTag = "und"
            let end = index + 1 < episode.chapters.count
                ? episode.chapters[index + 1].start
                : max(episode.duration ?? chapter.start + 1, chapter.start + 1)
            return AVTimedMetadataGroup(
                items: [title],
                timeRange: CMTimeRange(
                    start: CMTime(seconds: chapter.start, preferredTimescale: 600),
                    end: CMTime(seconds: end, preferredTimescale: 600)
                )
            )
        }
        return [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: groups)]
    }
}

/// The system player gives Siri Remote control, scrubbing, chapters and
/// Now Playing without any custom chrome.
struct TVPlayerScreen: UIViewControllerRepresentable {
    let player: AVPlayer
    let artwork: UIImage?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        let imageView = context.coordinator
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        if let overlay = controller.contentOverlayView {
            overlay.addSubview(imageView)
            // Upper part of the screen, clear of the transport controls.
            NSLayoutConstraint.activate([
                imageView.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                imageView.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 80),
                imageView.heightAnchor.constraint(equalTo: overlay.heightAnchor, multiplier: 0.5),
                imageView.widthAnchor.constraint(equalTo: imageView.heightAnchor)
            ])
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.image = artwork
    }

    func makeCoordinator() -> UIImageView { UIImageView() }
}
#endif
