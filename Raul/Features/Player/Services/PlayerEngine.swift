import Foundation
import AVFoundation

enum PlaybackInterruptionEvent: Sendable {
    case began
    case ended
    case finished
    case pause
    case resume
    case activationFailed(String)
    case mediaServicesReset
}

/// Milestones reported once after `observeNextAudioStart`.
enum PlaybackStartStage: Sendable {
    case sessionActive
    case audioStarted
}

enum AudioSessionActivationRetryPolicy {
    /// Audio-session ownership can lag slightly behind the app becoming active
    /// again. Keep the retry window short so a genuine higher-priority session
    /// still returns the player to its paused state promptly.
    private static let retryDelays: [TimeInterval] = [0.15, 0.35, 0.75]

    static func delay(afterFailedAttempt failedAttempt: Int) -> TimeInterval? {
        guard failedAttempt > 0, failedAttempt <= retryDelays.count else { return nil }
        return retryDelays[failedAttempt - 1]
    }
}

#if os(iOS) || os(visionOS)
/// Serializes `AVAudioSession` configuration off the main thread.
///
/// `setCategory` and `setActive` are synchronous IPC to the media server and
/// can block the caller for tens of milliseconds; AVFoundation warns about it
/// when they run on the main thread ("This method can lead to UI
/// unresponsiveness"). `AVAudioSession` is thread-safe, so the work just moves
/// to a dedicated queue.
///
/// The queue is serial on purpose so category configuration and activation
/// cannot land out of order. Playback only starts from the completion handler:
/// starting `AVPlayer` while activation is still queued can leave the player
/// advancing without an output route after an interruption.
enum AudioSessionConfigurator {
    private static let queue = DispatchQueue(
        label: "de.holgerkrupp.upnext.audio-session",
        qos: .userInitiated
    )

    static func activateForPlayback(
        completion: @escaping @Sendable (String?) -> Void
    ) {
        queue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                // Reapply the category because media-services resets and some
                // interruption paths can discard the previous configuration.
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                completion(nil)
            } catch {
                completion(String(describing: error))
            }
        }
    }

    static func activateForPlayback() async -> String? {
        await withCheckedContinuation { continuation in
            activateForPlayback { failureDescription in
                continuation.resume(returning: failureDescription)
            }
        }
    }
}
#endif

@MainActor
final class PlayerEngine {
    private(set) var avPlayer = AVPlayer()
    private var interruptionHandler: (@Sendable (PlaybackInterruptionEvent) -> Void)?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaServicesResetObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var endObserverGeneration: UInt64 = 0
    private var endHandler: (@MainActor @Sendable () -> Void)?
    private var boundaryTimeObserver: Any?
    private var outroBoundaryTimeObserver: Any?
    private var periodicTimeObserver: Any?
    private var activePlaybackStreamID: UInt64 = 0
    private var playbackRequestID: UInt64 = 0
    private var playerGeneration: UInt64 = 0
    private var activationRetryTask: Task<Void, Never>?
    private var startHandler: (@MainActor @Sendable (PlaybackStartStage) -> Void)?
    private var startObserver: Any?
    /// An explicit playback request is still acquiring audio-session ownership.
    /// A temporarily paused AVPlayer must not clear the UI's play intent yet.
    private(set) var isActivatingPlayback = false


     init() {
         avPlayer.automaticallyWaitsToMinimizeStalling = false

#if os(iOS) || os(visionOS)
         addInterruptionObserver()
         addRouteChangeObserver()
         addMediaServicesResetObserver()
#endif
        
      }
    func setInterruptionHandler(_ handler: @escaping @Sendable (PlaybackInterruptionEvent) -> Void) {
           interruptionHandler = handler
       }
    
    private  func addInterruptionObserver() {
#if os(iOS) || os(visionOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo,
                  let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

            switch type {
            case .began:
                Task{
                    await self?.sendInterrupt(type: .began)
                }
            case .ended:
                if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if options.contains(.shouldResume) {
                        Task{
                            await self?.sendInterrupt(type: .resume)
                        }
                    }else{
                        Task{
                            await self?.sendInterrupt(type: .ended)
                        }
                    }
                }else{
                    Task{
                        await self?.sendInterrupt(type: .ended)
                    }
                }

            @unknown default:
                // print("interrupted: unknown type: \(type)")
                break
            }
        }
#endif
    }
    private  func addRouteChangeObserver() {
#if os(iOS) || os(visionOS)
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let userInfo = notification.userInfo,
                  let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
            
            if reason == .oldDeviceUnavailable {
                // Headphones unplugged, pause playback
                Task { await self.sendInterrupt(type: .pause) }
            }
        }
#endif
    }

    private func addMediaServicesResetObserver() {
#if os(iOS) || os(visionOS)
        mediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.interruptionHandler?(.mediaServicesReset)
            }
        }
#endif
    }
    
    func sendInterrupt(type: PlaybackInterruptionEvent){
        // print("sendInterrupt type: \(type)")
        switch type {
        case .began:
            self.interruptionHandler?(.began)
        case .ended:
            self.interruptionHandler?(.ended)
        case .pause:
            self.interruptionHandler?(.pause)
        case .resume:
            self.interruptionHandler?(.resume)
        case .finished, .activationFailed, .mediaServicesReset:
            break
        }
    }
    
    


    func getRate() async -> Float {
        return avPlayer.rate
    }

    func replaceCurrentItem(with item: AVPlayerItem?) {
        guard  avPlayer.currentItem != item else {
            return
        }
        invalidatePendingPlaybackRequests()
        cancelAudioStartObservation()
        removeBoundaryTimeObserver()
        removeOutroBoundaryTimeObserver()
        removeEndObserver()
        avPlayer.replaceCurrentItem(with: item)
        installEndObserver(for: item)
    }

    /// Replaces the player with a newly constructed item. AVPlayerItems cannot
    /// be transferred from one AVPlayer to another.
    @discardableResult
    func rebuildPlayer(with item: AVPlayerItem?, at position: TimeInterval) async -> Bool {
        let previousPlayer = avPlayer
        playerGeneration &+= 1
        let generation = playerGeneration
        invalidatePendingPlaybackRequests()
        cancelAudioStartObservation()
        removeBoundaryTimeObserver()
        removeOutroBoundaryTimeObserver()
        removeEndObserver()
        removePeriodicTimeObserver()
        previousPlayer.pause()
        previousPlayer.replaceCurrentItem(with: nil)

        let replacement = AVPlayer()
        replacement.automaticallyWaitsToMinimizeStalling = false
        replacement.replaceCurrentItem(with: item)
        avPlayer = replacement
        installEndObserver(for: item)
        guard position.isFinite, position > 0, item != nil else { return true }
        await withCheckedContinuation { continuation in
            replacement.seek(
                to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { _ in continuation.resume() }
        }
        return generation == playerGeneration && avPlayer === replacement && replacement.currentItem === item
    }

    func setEndHandler(_ handler: (@MainActor @Sendable () -> Void)?) {
        endHandler = handler
    }

    /// End detection belongs to the current media item, not to the cancellable
    /// progress stream. A pause can stop progress updates without disarming the
    /// one event that commits completion.
    private func installEndObserver(for item: AVPlayerItem?) {
        guard let item else { return }
        endObserverGeneration &+= 1
        let generation = endObserverGeneration
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] notification in
            guard let item,
                  notification.object as? AVPlayerItem === item else { return }
            Task { @MainActor [weak self, weak item] in
                guard let self,
                      let item,
                      self.endObserverGeneration == generation,
                      self.avPlayer.currentItem === item else { return }
                self.endHandler?()
            }
        }
    }

    func setBoundaryTimeObserver(
        at times: [CMTime],
        handler: @escaping @Sendable () -> Void
    ) {
        removeBoundaryTimeObserver()
        guard times.isEmpty == false else { return }

        boundaryTimeObserver = avPlayer.addBoundaryTimeObserver(
            forTimes: times.map { NSValue(time: $0) },
            queue: .main
        ) {
            handler()
        }
    }

    func removeBoundaryTimeObserver() {
        if let boundaryTimeObserver {
            avPlayer.removeTimeObserver(boundaryTimeObserver)
            self.boundaryTimeObserver = nil
        }
    }

    func setOutroBoundaryTimeObserver(
        at time: CMTime?,
        handler: @escaping @Sendable () -> Void
    ) {
        removeOutroBoundaryTimeObserver()
        guard let time, time.isNumeric, time.seconds > 0 else { return }

        outroBoundaryTimeObserver = avPlayer.addBoundaryTimeObserver(
            forTimes: [NSValue(time: time)],
            queue: .main
        ) {
            handler()
        }
    }

    func removeOutroBoundaryTimeObserver() {
        if let outroBoundaryTimeObserver {
            avPlayer.removeTimeObserver(outroBoundaryTimeObserver)
            self.outroBoundaryTimeObserver = nil
        }
    }
    


    func play() {
        resume(atRate: 1)
    }

    /// Starts session activation immediately, then begins playback only after
    /// iOS confirms that the session owns an output route.
    func resume(atRate rate: Float) {
        guard rate > 0 else {
            pause()
            return
        }

#if os(iOS) || os(visionOS)
        invalidatePendingPlaybackRequests()
        isActivatingPlayback = true
        let requestID = playbackRequestID
        attemptPlaybackActivation(requestID: requestID, rate: rate, attempt: 1)
#else
        avPlayer.playImmediately(atRate: rate)
        armAudioStartObserver()
#endif
    }

    /// Reports when the next playback request owns the audio session and when
    /// the playhead first moves. `AVPlayer` reports `.playing` before any sound
    /// with `automaticallyWaitsToMinimizeStalling` off, so watch time instead.
    func observeNextAudioStart(
        _ handler: @escaping @MainActor @Sendable (PlaybackStartStage) -> Void
    ) {
        cancelAudioStartObservation()
        startHandler = handler
    }

    private func armAudioStartObserver() {
        removeAudioStartObserver()
        guard startHandler != nil else { return }
        let position = avPlayer.currentTime()
        let start = position.isNumeric ? position : .zero
        let threshold = CMTimeAdd(start, CMTime(seconds: 0.1, preferredTimescale: 600))
        startObserver = avPlayer.addBoundaryTimeObserver(
            forTimes: [NSValue(time: threshold)],
            queue: .main
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let handler = self.startHandler else { return }
                self.cancelAudioStartObservation()
                handler(.audioStarted)
            }
        }
    }

    private func removeAudioStartObserver() {
        if let startObserver {
            avPlayer.removeTimeObserver(startObserver)
            self.startObserver = nil
        }
    }

    private func cancelAudioStartObservation() {
        removeAudioStartObserver()
        startHandler = nil
    }

#if os(iOS) || os(visionOS)
    private func attemptPlaybackActivation(requestID: UInt64, rate: Float, attempt: Int) {
        AudioSessionConfigurator.activateForPlayback { [weak self] failureDescription in
            Task { @MainActor [weak self] in
                guard let self, self.playbackRequestID == requestID else { return }
                guard let failureDescription else {
                    self.activationRetryTask = nil
                    self.isActivatingPlayback = false
                    self.startHandler?(.sessionActive)
                    self.avPlayer.playImmediately(atRate: rate)
                    self.armAudioStartObserver()
                    return
                }

                guard let retryDelay = AudioSessionActivationRetryPolicy.delay(
                    afterFailedAttempt: attempt
                ) else {
                    self.activationRetryTask = nil
                    self.isActivatingPlayback = false
                    self.interruptionHandler?(.activationFailed(failureDescription))
                    return
                }

                self.activationRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(retryDelay))
                    guard let self,
                          Task.isCancelled == false,
                          self.playbackRequestID == requestID else {
                        return
                    }
                    self.attemptPlaybackActivation(
                        requestID: requestID,
                        rate: rate,
                        attempt: attempt + 1
                    )
                }
            }
        }
    }
#endif

    func setRate(_ newRate: Float) async {
        resume(atRate: newRate)
    }

    /// Changes the speed of audio that is already playing. Unlike `resume`, this
    /// neither re-activates the audio session nor starts paused playback, so a
    /// pause can be shortened and speech resumed at normal speed without delay.
    func adjustRateWhilePlaying(_ rate: Float) {
        guard rate > 0 else { return }
        if isActivatingPlayback {
            // Playback is about to start with an outdated rate.
            resume(atRate: rate)
        } else if avPlayer.rate != 0 {
            avPlayer.rate = rate
        }
    }

    func pause() {
        invalidatePendingPlaybackRequests()
        cancelAudioStartObservation()
        avPlayer.pause()
    }

    func seek(to time: CMTime) async {
        await withCheckedContinuation { continuation in
            avPlayer.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
    }


    func isPlaying() -> Bool {
         return avPlayer.rate != 0
     }
    
    private func invalidatePendingPlaybackRequests() {
        isActivatingPlayback = false
        activationRetryTask?.cancel()
        activationRetryTask = nil
        playbackRequestID &+= 1
    }

    func currentTime() -> Double {
        avPlayer.currentTime().seconds
    }

    func currentItemDuration() -> Double? {
        let duration = avPlayer.currentItem?.duration.seconds
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    private func removeEndObserver() {
        endObserverGeneration &+= 1
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func removeEndObserver(for streamID: UInt64) {
        guard streamID == activePlaybackStreamID else { return }
        removeEndObserver()
    }

    private func removePeriodicTimeObserver() {
        if let periodicTimeObserver {
            avPlayer.removeTimeObserver(periodicTimeObserver)
            self.periodicTimeObserver = nil
        }
    }

    private func removePlaybackStreamObservers(for streamID: UInt64) {
        guard streamID == activePlaybackStreamID else { return }
        removePeriodicTimeObserver()
    }
    
    func playbackStream(interval: TimeInterval = 1.0) -> AsyncStream<PlaybackEvent> {
        activePlaybackStreamID &+= 1
        let streamID = activePlaybackStreamID
        removePeriodicTimeObserver()
        let safeInterval = max(interval, 0.25)

        return AsyncStream<PlaybackEvent> { continuation in
            let observer = avPlayer.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: safeInterval, preferredTimescale: 600),
                queue: .main
            ) { time in
                continuation.yield(.position(time.seconds))
            }
            self.periodicTimeObserver = observer

            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removePlaybackStreamObservers(for: streamID)
                }
            }
        }
    }
    
}

enum PlaybackEvent {
    case position(Double)
    case ended
}
