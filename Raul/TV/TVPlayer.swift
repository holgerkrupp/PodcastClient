#if os(tvOS)
import AVKit
import MediaPlayer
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
    private static let transcriptKey = "tv.showsTranscript"
    private static let sleepRestartKey = "tv.sleepTimer.restartsAfterEnd"
    /// Minutes of the ended timer to start again, -1 for the end of the episode.
    private static let endedSleepTimerKey = "tv.sleepTimer.ended"

    let player = AVPlayer()
    private(set) var episode: TVEpisode?
    /// Cover art for audio episodes, which would otherwise play on a black screen.
    private(set) var artwork: UIImage?
    private(set) var backdrop: UIImage?
    private(set) var isVideo = false
    private(set) var isPlaying = false {
        didSet { if isPlaying != oldValue { updateSleepTimerForPlaybackChange() } }
    }
    private(set) var transcript: [TVTranscriptLine] = []
    /// Index of the transcript line being spoken.
    private(set) var currentLine: Int?
    private(set) var currentChapter: String?
    private(set) var sleepTimer: TVSleepTimer = .off
    var showsTranscript = UserDefaults.standard.object(forKey: transcriptKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsTranscript, forKey: Self.transcriptKey) }
    }
    /// An ended sleep timer starts again with the next playback.
    var restartsSleepTimer = UserDefaults.standard.bool(forKey: sleepRestartKey) {
        didSet {
            UserDefaults.standard.set(restartsSleepTimer, forKey: Self.sleepRestartKey)
            if restartsSleepTimer == false { UserDefaults.standard.removeObject(forKey: Self.endedSleepTimerKey) }
        }
    }
    /// The system controls cover the lower part of the screen.
    var showsControls = false
    var isPresented = false
    var errorMessage: String?

    let library: TVLibrary
    private var timeObserver: Any?
    private var endObserver: Task<Void, Never>?
    private var rateObserver: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    /// Set while the countdown runs; it waits while playback is paused.
    private var sleepEnd: Date?
    private var sleepTimeLeft: TimeInterval = 0
    private var lastSaved: TimeInterval = 0
    private var outroSkip: TimeInterval = 0
    /// Counts as played, which happens shortly before the end; nothing more to save.
    private var didFinish = false
    private var hasEnded = false
    private var remoteTargets: [(MPRemoteCommand, Any)] = []

    /// The loaded episode, playing or paused.
    var activeEpisode: TVEpisode? { hasEnded ? nil : episode }

    init(library: TVLibrary) {
        self.library = library
        player.allowsExternalPlayback = true
    }

    /// - Parameters:
    ///   - time: Where to start, for chapters and bookmarks. `nil` resumes.
    ///   - presenting: `false` keeps the current screen while the next episode starts.
    func play(_ episode: TVEpisode, at time: TimeInterval? = nil, presenting: Bool = true) {
        if self.episode?.id == episode.id, hasEnded == false {
            if let time { player.seek(to: CMTime(seconds: time, preferredTimescale: 600)) }
            if presenting { present() }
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
        hasEnded = false
        artwork = nil
        backdrop = nil
        isVideo = false
        transcript = []
        currentLine = nil
        currentChapter = nil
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
        isPlaying = true
        updatePosition(start)
        if presenting { present() } else { updateSystemPlayer() }

        Task { await loadArtwork(for: episode, into: item) }
        Task { await loadTranscript(for: episode, trackingProtection: preference.trackingProtection) }
    }

    /// The Play/Pause button outside the full-screen player.
    func togglePlayback() {
        if activeEpisode != nil {
            if player.rate == 0 { player.play() } else { player.pause() }
        } else if let episode = library.continueEpisode ?? library.upNext.first {
            play(episode, presenting: false)
        }
    }

    private func present() {
        isPresented = true
        // The full-screen player talks to the system itself.
        removeRemoteCommands()
    }

    /// Called when the full-screen player is dismissed. Audio goes on while
    /// people look around; nobody can watch a video that is not on screen.
    func dismissed() {
        showsControls = false
        guard activeEpisode != nil else { return }
        if isVideo {
            player.pause()
            setSleepTimer(.off)
        }
        save(isPlaying: player.rate != 0)
        addRemoteCommands()
        updateSystemPlayer()
    }

    // MARK: Control Center and remotes, without the full-screen player

    private func addRemoteCommands() {
        removeRemoteCommands()
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable (TVPlayer) -> Void) {
            // Called on a queue of the system's choice.
            let target = command.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in self.map(action) }
                return .success
            }
            remoteTargets.append((command, target))
        }
        add(center.playCommand) { $0.player.play() }
        add(center.pauseCommand) { $0.player.pause() }
    }

    private func removeRemoteCommands() {
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets = []
    }

    private func updateSystemPlayer() {
        guard isPresented == false else { return }
        guard let episode = activeEpisode else {
            removeRemoteCommands()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        if remoteTargets.isEmpty { addRemoteCommands() }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: episode.podcastTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate
        ]
        info[MPMediaItemPropertyPlaybackDuration] = duration
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { @Sendable _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: Position

    private func updatePosition(_ time: TimeInterval) {
        // Assigned only when they change, so the screen is not redrawn all the time.
        let line = transcript.lastIndex { $0.start <= time }
        if line != currentLine { currentLine = line }
        let chapter = episode?.chapters.last { $0.start <= time }?.title
        if chapter != currentChapter { currentChapter = chapter }
    }

    func setSleepTimer(_ timer: TVSleepTimer) {
        sleepTask?.cancel()
        sleepEnd = nil
        sleepTimer = timer
        UserDefaults.standard.removeObject(forKey: Self.endedSleepTimerKey)
        guard case .minutes(let minutes) = timer else { return }
        sleepTimeLeft = TimeInterval(minutes * 60)
        if isPlaying { runSleepTimer() }
    }

    private func runSleepTimer() {
        guard case .minutes = sleepTimer, sleepEnd == nil else { return }
        sleepEnd = Date(timeIntervalSinceNow: sleepTimeLeft)
        sleepTask = Task { [weak self, sleepTimeLeft] in
            do { try await Task.sleep(for: .seconds(sleepTimeLeft)) } catch { return }
            self?.endSleepTimer()
            self?.player.pause()
        }
    }

    /// The timer did its job, as opposed to being turned off.
    private func endSleepTimer() {
        let ended = sleepTimer
        setSleepTimer(.off)
        guard restartsSleepTimer else { return }
        switch ended {
        case .off: break
        case .minutes(let minutes): UserDefaults.standard.set(minutes, forKey: Self.endedSleepTimerKey)
        case .endOfEpisode: UserDefaults.standard.set(-1, forKey: Self.endedSleepTimerKey)
        }
    }

    private func updateSleepTimerForPlaybackChange() {
        if isPlaying == false {
            guard let sleepEnd else { return }
            sleepTask?.cancel()
            sleepTimeLeft = max(0, sleepEnd.timeIntervalSinceNow)
            self.sleepEnd = nil
        } else if sleepTimer != .off {
            runSleepTimer()
        } else if restartsSleepTimer {
            let ended = UserDefaults.standard.integer(forKey: Self.endedSleepTimerKey)
            if ended != 0 { setSleepTimer(ended < 0 ? .endOfEpisode : .minutes(ended)) }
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
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePosition(self.position)
                guard self.player.rate != 0 else { return }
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
                self.isPlaying = self.player.rate != 0
                self.updateSystemPlayer()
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
        hasEnded = true
        let stopHere = sleepTimer == .endOfEpisode
        let next = library.continuousPlay && stopHere == false ? library.nextEpisode(after: episode) : nil
        await library.record(
            episode,
            position: duration ?? position,
            duration: duration,
            isPlaying: false,
            finished: true
        )
        if let next {
            play(next, presenting: isPresented)
        } else {
            isPlaying = false
            endSleepTimer()
            isPresented = false
            updateSystemPlayer()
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
        // Video episodes keep the picture to themselves.
        let videoTracks = try? await item.asset.loadTracks(withMediaType: .video)
        guard self.episode?.id == episode.id else { return }
        isVideo = videoTracks?.isEmpty == false
        if isVideo, isPresented == false { player.pause() }
        guard let url = episode.artworkURL,
              let (data, _) = try? await URLSession.shared.data(from: url),
              self.episode?.id == episode.id else { return }
        item.externalMetadata = metadata(for: episode, artwork: data)
        guard isVideo == false else { return }
        artwork = await TVImageLoader.downsampled(data, to: 1400)
        updateSystemPlayer()
        let blurred = await TVCoverBackground.blurred(data)
        guard self.episode?.id == episode.id else { return }
        backdrop = blurred
    }

    private func loadTranscript(for episode: TVEpisode, trackingProtection: Bool?) async {
        guard let url = episode.transcriptURL else { return }
        let decision = PodcastNetworkPrivacyPolicy.prepare(
            url, purpose: .transcript, enabled: trackingProtection ?? PodcastNetworkPrivacyPolicy.isEnabled
        )
        guard decision.outcome != .blocked else { return }
        let lines = await TVEpisode.loadTranscript(from: decision.url)
        guard self.episode?.id == episode.id, lines.isEmpty == false else { return }
        transcript = lines
        updatePosition(position)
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
/// Now Playing. Transcript, bookmark and sleep timer join its transport bar.
struct TVPlayerScreen: UIViewControllerRepresentable {
    let player: TVPlayer

    @MainActor
    final class Coordinator: NSObject, @MainActor AVPlayerViewControllerDelegate {
        struct Menu: Equatable {
            var timer: TVSleepTimer
            var restartsTimer: Bool
            var hasTranscript: Bool
            var showsTranscript: Bool
        }

        let player: TVPlayer
        var shownMenu: Menu?

        init(player: TVPlayer) { self.player = player }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willTransitionToVisibilityOfTransportBar visible: Bool,
            with coordinator: any AVPlayerViewControllerAnimationCoordinator
        ) {
            player.showsControls = visible
        }
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player.player
        controller.delegate = context.coordinator
        if let overlay = controller.contentOverlayView {
            let host = UIHostingController(rootView: TVNowPlayingView(player: player))
            host.view.backgroundColor = .clear
            // An open transport bar menu makes most of the screen "unsafe" and would squeeze the content.
            host.safeAreaRegions = []
            host.view.translatesAutoresizingMaskIntoConstraints = false
            controller.addChild(host)
            overlay.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: overlay.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
            ])
            host.didMove(toParent: controller)
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        let menu = Coordinator.Menu(
            timer: player.sleepTimer,
            restartsTimer: player.restartsSleepTimer,
            hasTranscript: player.transcript.isEmpty == false,
            showsTranscript: player.showsTranscript
        )
        // Rebuilding an open menu would close it.
        guard context.coordinator.shownMenu != menu else { return }
        context.coordinator.shownMenu = menu
        controller.transportBarCustomMenuItems = menuItems()
    }

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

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
        let restart = UIAction(
            title: String(localized: "Restart After It Ends"),
            state: player.restartsSleepTimer ? .on : .off
        ) { [player] _ in player.restartsSleepTimer.toggle() }
        let timer = UIMenu(
            title: String(localized: "Sleep Timer"),
            image: UIImage(systemName: player.sleepTimer == .off ? "moon" : "moon.fill"),
            children: choices.map { choice, title in
                UIAction(title: title, state: choice == player.sleepTimer ? .on : .off) { [player] _ in
                    player.setSleepTimer(choice)
                }
            } + [UIMenu(options: .displayInline, children: [restart])]
        )
        guard player.transcript.isEmpty == false else { return [bookmark, timer] }
        let transcript = UIAction(
            title: player.showsTranscript ? String(localized: "Hide Transcript") : String(localized: "Show Transcript"),
            image: UIImage(systemName: player.showsTranscript ? "quote.bubble.fill" : "quote.bubble")
        ) { [player] _ in player.showsTranscript.toggle() }
        return [transcript, bookmark, timer]
    }
}
#endif
