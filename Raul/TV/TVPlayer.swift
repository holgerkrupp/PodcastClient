#if os(tvOS)
import AVKit
import SwiftUI

enum TVSleepTimer: Equatable {
    case off
    case minutes(Int)
    case endOfEpisode
}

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
    private(set) var backdrop: UIImage?
    private(set) var sleepTimer: TVSleepTimer = .off
    var isPresented = false
    var errorMessage: String?

    let library: TVLibrary
    private var timeObserver: Any?
    private var endObserver: Task<Void, Never>?
    private var rateObserver: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var lastSaved: TimeInterval = 0
    private var outroSkip: TimeInterval = 0
    private var didFinish = false

    init(library: TVLibrary) {
        self.library = library
        player.allowsExternalPlayback = true
    }

    /// - Parameter time: Where to start, for chapters and bookmarks. `nil` resumes.
    func play(_ episode: TVEpisode, at time: TimeInterval? = nil) {
        if self.episode?.id == episode.id, didFinish == false {
            if let time { player.seek(to: CMTime(seconds: time, preferredTimescale: 600)) }
            isPresented = true
            player.play()
            return
        }

        let preference = library.preference(for: episode.feedURL)
        let decision = PodcastNetworkPrivacyPolicy.prepare(
            episode.mediaURL,
            purpose: .audio,
            enabled: preference.trackingProtection ?? PodcastNetworkPrivacyPolicy.isEnabled
        )
        guard decision.outcome != .blocked else {
            errorMessage = String(localized: "This tracking link cannot be opened safely. Turn off tracking protection in Settings to play it.")
            return
        }

        save(isPlaying: false)
        stopObserving()

        self.episode = episode
        didFinish = false
        artwork = nil
        backdrop = nil
        outroSkip = preference.outroSkip
        let item = AVPlayerItem(url: decision.url)
        item.externalMetadata = metadata(for: episode, artwork: nil)
        item.navigationMarkerGroups = chapterGroups(for: episode)
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        player.defaultRate = Float(library.playbackSpeed(for: episode.feedURL))

        var start = time ?? library.resumePosition(for: episode)
        if time == nil { start = max(start, preference.introSkip) }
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
        setSleepTimer(.off)
        save(isPlaying: false)
    }

    func setSleepTimer(_ timer: TVSleepTimer) {
        sleepTask?.cancel()
        sleepTimer = timer
        guard case .minutes(let minutes) = timer else { return }
        sleepTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            self?.player.pause()
            self?.sleepTimer = .off
        }
    }

    func addBookmark() {
        guard let episode else { return }
        let time = position
        Task { await library.addBookmark(to: episode, at: time) }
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
                guard let self, self.player.rate != 0 else { return }
                if self.outroSkip > 0, self.didFinish == false, let duration = self.duration,
                   duration > self.outroSkip, duration - self.position <= self.outroSkip {
                    self.didFinish = true
                    self.player.pause()
                    Task { await self.finish() }
                } else if abs(self.position - self.lastSaved) >= Self.saveInterval {
                    self.save(isPlaying: true)
                }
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
        let stopHere = sleepTimer == .endOfEpisode
        let next = library.continuousPlay && stopHere == false ? library.nextEpisode(after: episode) : nil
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
            setSleepTimer(.off)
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
        let blurred = await TVCoverBackground.blurred(data)
        guard self.episode?.id == episode.id else { return }
        backdrop = blurred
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

/// The system player gives Siri Remote control, scrubbing, chapters, speed and
/// Now Playing. Bookmark and sleep timer join its transport bar.
struct TVPlayerScreen: UIViewControllerRepresentable {
    let player: TVPlayer

    @MainActor
    final class Coordinator {
        let artwork = UIImageView()
        let backdrop = UIImageView()
        var shownTimer: TVSleepTimer?
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player.player
        let imageView = context.coordinator.artwork
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        let backdrop = context.coordinator.backdrop
        backdrop.contentMode = .scaleAspectFill
        backdrop.clipsToBounds = true
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        if let overlay = controller.contentOverlayView {
            overlay.addSubview(backdrop)
            overlay.addSubview(imageView)
            NSLayoutConstraint.activate([
                backdrop.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                backdrop.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                backdrop.topAnchor.constraint(equalTo: overlay.topAnchor),
                backdrop.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
            ])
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
        context.coordinator.artwork.image = player.artwork
        context.coordinator.backdrop.image = player.backdrop
        // Rebuilding an open menu would close it.
        guard context.coordinator.shownTimer != player.sleepTimer else { return }
        context.coordinator.shownTimer = player.sleepTimer
        controller.transportBarCustomMenuItems = menuItems()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func menuItems() -> [UIMenuElement] {
        let bookmark = UIAction(
            title: String(localized: "Add Bookmark"),
            image: UIImage(systemName: "bookmark")
        ) { [player] _ in player.addBookmark() }

        let choices: [(TVSleepTimer, String)] = [
            (.off, String(localized: "Off")),
            (.minutes(15), String(localized: "\(15) Minutes")),
            (.minutes(30), String(localized: "\(30) Minutes")),
            (.minutes(45), String(localized: "\(45) Minutes")),
            (.minutes(60), String(localized: "\(60) Minutes")),
            (.endOfEpisode, String(localized: "End of Episode"))
        ]
        let timer = UIMenu(
            title: String(localized: "Sleep Timer"),
            image: UIImage(systemName: player.sleepTimer == .off ? "moon" : "moon.fill"),
            children: choices.map { choice, title in
                UIAction(title: title, state: choice == player.sleepTimer ? .on : .off) { [player] _ in
                    player.setSleepTimer(choice)
                }
            }
        )
        return [bookmark, timer]
    }
}
#endif
