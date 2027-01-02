import Combine
import Foundation
import CryptoKit
import SwiftUI
import AVFoundation
import MediaPlayer
import SwiftData
import mp3ChapterReader
#if os(macOS)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

enum PlaybackMediaSelection: String, Codable, Sendable {
    case primary
    case alternateVideo
}

enum SkipProtectionBehavior: Sendable {
    case protect
    case ignore
}

struct SkipProtectionPolicy {
    static let significantSeekThreshold: TimeInterval = 90
    static let undoLifetime: TimeInterval = 60

    static func shouldOfferUndo(
        from originEpisodeURL: URL,
        position originPosition: TimeInterval,
        to destinationEpisodeURL: URL,
        position destinationPosition: TimeInterval
    ) -> Bool {
        if originEpisodeURL != destinationEpisodeURL {
            return true
        }

        return abs(destinationPosition - originPosition) >= significantSeekThreshold
    }
}

enum RemoteMP3PlaybackDurationReader {
    static func duration(fromID3 tags: [String: Any]) -> TimeInterval? {
        guard let milliseconds = tags["TLEN"] as? String,
              let value = Double(milliseconds.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite, value > 0 else {
            return nil
        }
        return value / 1_000
    }

    static func duration(from url: URL) async -> TimeInterval? {
        if let reader = await mp3ChapterReader.fromRemoteURL(url),
           let duration = duration(fromID3: reader.getID3Dict()) {
            return duration
        }

        // Some MP3s omit TLEN. The package can estimate their length from
        // the remote file size and first audio frame without downloading it.
        return try? await RemoteMP3DurationReader.duration(from: url)
    }
}

struct SkipProtectionUndo: Identifiable, Codable, Sendable {
    let id: UUID
    let episodeURL: URL
    let episodeTitle: String
    let position: TimeInterval
    let mediaSelection: PlaybackMediaSelection
    let wasPlaying: Bool
    let createdAt: Date
    let expiresAt: Date
}

private struct SkipProtectionOrigin {
    let episodeURL: URL
    let episodeTitle: String
    let position: TimeInterval
    let mediaSelection: PlaybackMediaSelection
    let wasPlaying: Bool
}

private struct CachedPlaybackProgress: Codable {
    var playPosition: Double
    var maxPlayPosition: Double
    var chapterProgresses: [String: Double]
    var updatedAt: Date
}

@MainActor
private enum PlaybackProgressDefaultsStore {
    private static let legacyDefaultsKey = "Player.cachedPlaybackProgress.v1"
    private static let indexKey = "Player.cachedPlaybackProgress.index.v2"
    private static let entryKeyPrefix = "Player.cachedPlaybackProgress.entry.v2."
    private static let pendingCompletionKey = "Player.pendingFinishedEpisodes.v2"
    private static let legacyPendingCompletionKey = "Player.pendingFinishedEpisode.v1"
    private static let defaults = UserDefaults.standard

    struct PendingCompletion: Codable {
        let episodeURL: URL
        let playlistID: UUID?
        let finalPlaybackPosition: Double
    }

    static func cachedProgress(for episodeURL: URL) -> CachedPlaybackProgress? {
        migrateLegacyIfNeeded()
        guard let data = defaults.data(forKey: entryKey(for: episodeURL)) else { return nil }
        return try? JSONDecoder().decode(CachedPlaybackProgress.self, from: data)
    }

    static func allCachedProgress() -> [String: CachedPlaybackProgress] {
        migrateLegacyIfNeeded()
        let keys = defaults.stringArray(forKey: indexKey) ?? []
        return keys.reduce(into: [:]) { result, episodeURLString in
            guard let url = URL(string: episodeURLString),
                  let cached = cachedProgress(for: url) else { return }
            result[episodeURLString] = cached
        }
    }

    /// Most recently updated cached entry, if any.
    ///
    /// An entry only survives here when its write to the store did not land, so
    /// after a crash this is the episode that was actually playing even though
    /// nothing in the store records it yet.
    static func newestCachedProgress() -> (episodeURL: URL, updatedAt: Date)? {
        allCachedProgress()
            .lazy
            .compactMap { key, cached -> (episodeURL: URL, updatedAt: Date)? in
                guard let url = URL(string: key) else { return nil }
                return (url, cached.updatedAt)
            }
            .max { $0.updatedAt < $1.updatedAt }
    }

    static func update(
        episodeURL: URL,
        playPosition: Double,
        maxPlayPosition: Double,
        chapterID: UUID?,
        chapterProgress: Double?
    ) {
        let key = episodeURL.absoluteString
        var cached = cachedProgress(for: episodeURL) ?? CachedPlaybackProgress(
            playPosition: 0,
            maxPlayPosition: 0,
            chapterProgresses: [:],
            updatedAt: Date()
        )

        cached.playPosition = playPosition
        cached.maxPlayPosition = max(cached.maxPlayPosition, maxPlayPosition, playPosition)
        if let chapterID, let chapterProgress {
            cached.chapterProgresses[chapterID.uuidString] = chapterProgress
        }
        cached.updatedAt = Date()
        guard let data = try? JSONEncoder().encode(cached) else { return }
        defaults.set(data, forKey: entryKey(for: episodeURL))
        var index = defaults.stringArray(forKey: indexKey) ?? []
        if index.contains(key) == false {
            index.append(key)
            defaults.set(index, forKey: indexKey)
        }
    }

    static func removeProgress(for episodeURL: URL) {
        migrateLegacyIfNeeded()
        defaults.removeObject(forKey: entryKey(for: episodeURL))
        var index = defaults.stringArray(forKey: indexKey) ?? []
        index.removeAll { $0 == episodeURL.absoluteString }
        if index.isEmpty {
            defaults.removeObject(forKey: indexKey)
        } else {
            defaults.set(index, forKey: indexKey)
        }
    }

    static func savePendingCompletion(
        episodeURL: URL,
        playlistID: UUID?,
        finalPlaybackPosition: Double
    ) {
        let pending = PendingCompletion(
            episodeURL: episodeURL,
            playlistID: playlistID,
            finalPlaybackPosition: finalPlaybackPosition
        )
        var pendingCompletions = allPendingCompletions()
        pendingCompletions.removeAll { $0.episodeURL == episodeURL }
        pendingCompletions.append(pending)
        guard let data = try? JSONEncoder().encode(pendingCompletions) else { return }
        defaults.set(data, forKey: pendingCompletionKey)
    }

    static func pendingCompletion() -> PendingCompletion? {
        allPendingCompletions().first
    }

    static func allPendingCompletions() -> [PendingCompletion] {
        if let data = defaults.data(forKey: pendingCompletionKey),
           let pending = try? JSONDecoder().decode([PendingCompletion].self, from: data) {
            return pending
        }
        guard let legacyData = defaults.data(forKey: legacyPendingCompletionKey),
              let legacy = try? JSONDecoder().decode(PendingCompletion.self, from: legacyData) else {
            return []
        }
        return [legacy]
    }

    static func removePendingCompletion(for episodeURL: URL) {
        var pending = allPendingCompletions()
        pending.removeAll { $0.episodeURL == episodeURL }
        defaults.removeObject(forKey: legacyPendingCompletionKey)
        guard pending.isEmpty == false,
              let data = try? JSONEncoder().encode(pending) else {
            defaults.removeObject(forKey: pendingCompletionKey)
            return
        }
        defaults.set(data, forKey: pendingCompletionKey)
    }

    private static func entryKey(for episodeURL: URL) -> String {
        entryKeyPrefix + episodeURL.absoluteString
    }

    private static func migrateLegacyIfNeeded() {
        guard let data = defaults.data(forKey: legacyDefaultsKey),
              let legacy = try? JSONDecoder().decode(
                  [String: CachedPlaybackProgress].self,
                  from: data
              ) else { return }

        var index = defaults.stringArray(forKey: indexKey) ?? []
        for (episodeURLString, cached) in legacy {
            guard let url = URL(string: episodeURLString),
                  let encoded = try? JSONEncoder().encode(cached) else { continue }
            defaults.set(encoded, forKey: entryKey(for: url))
            if index.contains(episodeURLString) == false {
                index.append(episodeURLString)
            }
        }
        defaults.set(index, forKey: indexKey)
        defaults.removeObject(forKey: legacyDefaultsKey)
    }
}

/// Captures the context of a pending asynchronous playback-speed preference read.
struct PlaybackSpeedLoadToken: Equatable {
    let feedURL: URL?
    let requestID: UInt64
    let selectionRevision: UInt64

    func isCurrent(feedURL: URL?, requestID: UInt64, selectionRevision: UInt64) -> Bool {
        self.feedURL == feedURL
            && self.requestID == requestID
            && self.selectionRevision == selectionRevision
    }
}

/// Recognize a *confirmed* system-driven pause, not a zero rate during
/// buffering, a missing item, or a pending session-activation request.
enum PlaybackStateReconciliationPolicy {
    static func shouldMarkPaused(
        status: AVPlayer.TimeControlStatus,
        rate: Float,
        isPlaying: Bool,
        hasCurrentItem: Bool,
        isActivatingPlayback: Bool,
        isForeground: Bool
    ) -> Bool {
        isPlaying
            && isForeground
            && hasCurrentItem
            && !isActivatingPlayback
            && status == .paused
            && rate == 0
    }
}

struct PlaybackRecoveryIdentity: Equatable {
    let generation: UInt64
    let episodeURL: URL
    let itemID: ObjectIdentifier
    let playerID: ObjectIdentifier

    func matches(
        generation: UInt64,
        episodeURL: URL?,
        item: AVPlayerItem?,
        player: AVPlayer
    ) -> Bool {
        self.generation == generation
            && self.episodeURL == episodeURL
            && item.map(ObjectIdentifier.init) == itemID
            && ObjectIdentifier(player) == playerID
    }
}

struct PlaybackRecoveryCoordinator {
    private(set) var isRecovering = false
    private(set) var attemptNumber = 0

    mutating func begin() -> Int? {
        guard isRecovering == false else { return nil }
        isRecovering = true
        attemptNumber += 1
        return attemptNumber
    }

    mutating func finish() {
        isRecovering = false
    }
}

enum PlaybackRecoveryPositionPolicy {
    static func preservedPosition(enginePosition: TimeInterval, savedPosition: TimeInterval) -> TimeInterval {
        guard enginePosition.isFinite, enginePosition > 0 else {
            return savedPosition.isFinite ? max(0, savedPosition) : 0
        }
        return enginePosition
    }
}

enum ChapterSleepTimerPolicy {
    static func effectiveEnd(
        chapterEnd: Double?,
        nextChapterStart: Double?,
        episodeDuration: Double?,
        chapterStart: Double
    ) -> Double? {
        guard chapterStart.isFinite else { return nil }
        let durationLimit = episodeDuration.flatMap { duration in
            duration.isFinite ? duration : nil
        }
        return [chapterEnd, nextChapterStart, episodeDuration]
            .compactMap { $0 }
            .first { candidate in
                candidate.isFinite
                    && candidate > chapterStart + 0.25
                    && (durationLimit.map { candidate <= $0 } ?? true)
            }
    }

    static func boundary(
        chapterEnd: Double?,
        nextChapterStart: Double?,
        episodeDuration: Double?,
        position: Double,
        hasChapter: Bool
    ) -> Double? {
        guard hasChapter, position.isFinite else { return nil }
        return [chapterEnd, nextChapterStart, episodeDuration]
            .compactMap { $0 }
            .first { $0.isFinite && $0 > position + 0.25 }
    }

    static func remaining(target: Double, position: Double) -> Double {
        guard target.isFinite, position.isFinite else { return 0 }
        return max(target - position, 0)
    }
}

enum SleepTimerPolicy {
    static let chapterBoundaryTolerance: TimeInterval = 0.25

    static func validDuration(_ duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    static func remaining(until endDate: Date, now: Date) -> TimeInterval? {
        let remaining = endDate.timeIntervalSince(now)
        return remaining > 0 ? remaining : nil
    }

    static func chapterTimerInterval(
        target: Double,
        position: Double,
        playbackRate: Double
    ) -> TimeInterval {
        guard target.isFinite, position.isFinite else { return 1 }
        let rate = playbackRate.isFinite ? max(playbackRate, 0.25) : 0.25
        return max((target - position) / rate, 1)
    }
}

/// A timed sleep countdown. It only runs while something plays: pausing holds
/// the time that is left, and playing on continues from there.
struct SleepTimerCountdown: Equatable {
    private(set) var endDate: Date?
    private(set) var heldTime: TimeInterval?

    init() {}

    init(duration: TimeInterval, isPlaying: Bool, now: Date) {
        if isPlaying {
            endDate = now.addingTimeInterval(duration)
        } else {
            heldTime = duration
        }
    }

    var isActive: Bool { endDate != nil || heldTime != nil }

    /// Nil once the time is up, or when no countdown was started.
    func remaining(now: Date) -> TimeInterval? {
        heldTime ?? endDate.flatMap { SleepTimerPolicy.remaining(until: $0, now: now) }
    }

    mutating func hold(now: Date) {
        // A countdown that is already over must still end, so it isn't held.
        guard endDate != nil, let remaining = remaining(now: now) else { return }
        heldTime = remaining
        endDate = nil
    }

    mutating func resume(now: Date) {
        guard let heldTime else { return }
        endDate = now.addingTimeInterval(heldTime)
        self.heldTime = nil
    }
}

/// An ended timer that starts again with the next playback. Saved, because the
/// app rarely survives a night in the background.
enum SleepTimerPendingRestart: Codable, Equatable {
    case duration(TimeInterval)
    case episode
    case chapter

    init(_ mode: SleepTimerRestartMode) {
        switch mode {
        case .duration(let duration): self = .duration(duration)
        case .episode: self = .episode
        case .chapter: self = .chapter
        }
    }

    private static let defaultsKey = "player.sleepTimer.pendingRestart"

    static func load(from defaults: UserDefaults = .standard) -> Self? {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    static func save(_ restart: Self?, to defaults: UserDefaults = .standard) {
        if let restart, let data = try? JSONEncoder().encode(restart) {
            defaults.set(data, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
    }
}

struct ChapterSleepTimerOption: Identifiable, Equatable {
    let id: String
    let chapterID: UUID?
    let episodeURL: URL
    let title: String
    let start: Double
    let stopBoundary: Double
    let isCurrent: Bool
}

struct SleepTimerChapterReference: Equatable {
    let episodeURL: URL
    let chapterID: UUID?
    let title: String
    let start: Double
}

enum SleepTimerRestartMode: Equatable {
    case duration(TimeInterval)
    case episode
    case chapter(SleepTimerChapterReference)
}

extension SleepTimerPolicy {
    static func matches(
        _ reference: SleepTimerChapterReference,
        option: ChapterSleepTimerOption
    ) -> Bool {
        guard reference.episodeURL == option.episodeURL else { return false }
        if let referenceID = reference.chapterID,
           let optionID = option.chapterID,
           referenceID == optionID {
            return true
        }
        return abs(reference.start - option.start) <= chapterBoundaryTolerance
            && reference.title == option.title
    }
}

@Observable
@MainActor
class Player {
    private struct ResolvedArtwork {
        let image: UIImage
        let identity: PlayerArtworkIdentity
    }

    private enum PlaybackSource {
        case local
        case remote
        case liveRemote
    }

    private enum PlaybackPowerMode {
        case foreground
        case background

        var progressUpdateInterval: TimeInterval {
            switch self {
            case .foreground: return 1
            case .background: return 8
            }
        }

        var progressSaveInterval: TimeInterval {
            switch self {
            case .foreground: return 20
            case .background: return 45
            }
        }

        var keepsContinuousUIProgress: Bool {
            self == .foreground
        }
    }

    private struct EpisodeUnloadSnapshot {
        let episodeURL: URL
        let playPosition: Double
        let maxPlayPosition: Double
        let chapterID: UUID?
        let chapterProgress: Double?
        let playProgress: Double
        let isArchived: Bool
        let isHistory: Bool
        let isCompleted: Bool
        let savedAt: Date
    }

    private struct PlaybackAudioProcessingSettings {
        let reduceSilenceGapsEnabled: Bool
        let silenceGapReductionLevel: SilenceGapReductionLevel
        let voiceEnhancementEnabled: Bool
        let equalizerPreset: EqualizerPreset
    }

    enum LivePlaybackState: Equatable, Sendable {
        case connecting
        case live
        case buffering
        case paused
        case ended
        case failed(String)
        case unsupported

        var label: String {
            switch self {
            case .connecting: String(localized: "Connecting")
            case .live: String(localized: "Live")
            case .buffering: String(localized: "Buffering")
            case .paused: String(localized: "Paused")
            case .ended: String(localized: "Ended")
            case .failed: String(localized: "Playback failed")
            case .unsupported: String(localized: "Unsupported stream")
            }
        }
    }

    private struct SuspendedPlaybackContext {
        let episodeURL: URL
        let wasPlaying: Bool
        let position: Double
        let mediaSelection: PlaybackMediaSelection
    }

    private struct PlayerModelActorSet: Sendable {
        let episode: EpisodeActor
        let chapter: ChapterModelActor
        let playlist: PlaylistModelActor?
        let settings: PodcastSettingsModelActor
        let playSessionTracker: PlaySessionTrackerActor
    }

    private static let playSessionRecoveryLastRunKey = "PlaySessionRecoveryLastRun"
    private static let playSessionRecoveryMinimumInterval: TimeInterval = 60 * 60 * 12
    private static let playSessionRecoveryStartupDelayNanoseconds: UInt64 = 15_000_000_000
    private static let skipProtectionUndoDefaultsKey = "Player.skipProtectionUndo.v1"
    
    let progressThreshold: Double = 0.99 // how much of an episode must be played before it is considered "played"
    
    static let shared = Player()
    /// A headless BGTask can check playback without constructing `shared` and
    /// starting its episode recovery. A new process has no active AVPlayer, so
    /// the default is the correct state until this player starts playback.
    private(set) static var hasActivePlaybackInProcess = false

    // These actors must not be created from stored-property initializers. App
    // Intents, notification actions, and background entry points can construct
    // Player before SwiftData has finished opening the runtime container.
    // Resolve them lazily once the manager publishes a prepared container.
    private var modelActors: PlayerModelActorSet?
    private var modelActorPreparationTask: Task<PlayerModelActorSet, Never>?
    private var modelActorContainerID: ObjectIdentifier?

    var episodeActor: EpisodeActor? {
        get async { await preparedModelActors()?.episode }
    }

    var chapterActor: ChapterModelActor? {
        get async { await preparedModelActors()?.chapter }
    }

    var playlistActor: PlaylistModelActor? {
        get async { await preparedModelActors()?.playlist }
    }

    var settingsActor: PodcastSettingsModelActor? {
        get async { await preparedModelActors()?.settings }
    }

    // Added PlaySessionTrackerActor for session tracking integration.
    var playSessionTracker: PlaySessionTrackerActor? {
        get async { await preparedModelActors()?.playSessionTracker }
    }
    

    
    private let nowPlayingInfoActor = NowPlayingInfoActor()
    private let engine = PlayerEngine()
    private var playbackTask: Task<Void, Never>?
    private var playbackStatusObservation: NSKeyValueObservation?
    private var playbackRateObservation: NSKeyValueObservation?
    private var unexpectedPauseReconciliationTask: Task<Void, Never>?
    private var settingsChangeObserver: NSObjectProtocol?
    private var downloadCompletionObserver: NSObjectProtocol?
    private var currentPlaybackSource: PlaybackSource?
    private var liveStreamStatusObservation: NSKeyValueObservation?
    private var liveStreamSources: [PodcastLiveItem.StreamSource] = []
    private var liveStreamSourceIndex = 0
    private var suspendedPlaybackContext: SuspendedPlaybackContext?
    private var currentPlaybackUsesAlternateMedia = false
    private var playbackLoadGeneration: UInt64 = 0
    private var playEpisodeRequestGeneration: UInt64 = 0
    private var ordinaryEpisodeLoadRequest: UInt64?
    private var localPlaybackActionGeneration: UInt64 = 0
    private(set) var playbackHandoffRevision: UInt64 = 0
    private var playbackStartTimer: PlaybackStartTimer?
    private var siriMediaInteractionGeneration: UInt64 = 0
    private var pendingSiriMediaPlaybackSnapshot: SiriMediaPlaybackSnapshot?
    private let siriMediaInteractionDonationCoordinator = SiriMediaInteractionDonationCoordinator(
        donator: SiriMediaInteractionDonationService.shared
    )
    /// Identity of the episode whose item is actually installed in AVPlayer.
    /// `currentEpisodeURL` can move ahead while an async load is being prepared.
    private var activePlaybackEpisodeURL: URL?
    private var playbackRecoveryCoordinator = PlaybackRecoveryCoordinator()
    private var hasStartedRecovery = false
    private var wasPlayingBeforeInterruption = false
    /// Saved preferences are only read on context/settings changes, never on resume.
    private var playbackSpeedLoadRequestID: UInt64 = 0
    private var playbackSpeedSelectionRevision: UInt64 = 0
    private var applyingSavedPlaybackSpeed = false
    private var finishingEpisodeURL: URL?
    /// The manual playlist that supplied the current episode. This is captured
    /// when the episode is loaded so a later playlist selection change cannot
    /// redirect successor/dequeue logic at completion time.
    private var currentPlaybackPlaylistID: UUID?

    private var isSkippingChapters = false
    private var chapterSkipPlan = ChapterSkipPlan(entries: [])
    private var adDetectionTask: Task<Void, Never>?
    private var adDetectionPlaybackGeneration: UInt64?
    private var ruleDerivedAdvertisementChapterIDs = Set<UUID>()
    private var adDetectionLifecycleObservers: [NSObjectProtocol] = []
    private let chapterBoundaryTolerance: TimeInterval = 0.35
    private var playbackPowerMode: PlaybackPowerMode = .foreground
#if canImport(UIKit)
    // When an AVPlayer item ends, the audio background assertion can disappear
    // before the async queue lookup and replacement item have started. Keep a
    // very short execution lease over that handoff; the new item takes over as
    // soon as AVPlayer reports that it is playing.
    private var episodeTransitionBackgroundTaskID = UIBackgroundTaskIdentifier.invalid
    private var episodeTransitionBackgroundTaskTimeout: Task<Void, Never>?
#endif
    private var reduceSilenceGapsEnabled = false
    private var silenceGapReductionLevel: SilenceGapReductionLevel = .low
    private var voiceEnhancementEnabled = false
    private var equalizerPreset: EqualizerPreset = .flat
    private var introSkipSeconds: TimeInterval = 0
    private var outroSkipSeconds: TimeInterval = 0
    private var silenceGapReductionActive = false
    private var silenceGapReductionStartedAt: Date?
    private var pendingSilenceGapTimeSavedSeconds: TimeInterval = 0
    private var pendingSkipProtectionOrigin: SkipProtectionOrigin?
    private var skipProtectionExpirationTask: Task<Void, Never>?
    private var artworkLoadTask: Task<Void, Never>?
    private var artworkLoadGeneration: UInt64 = 0
    private var currentArtworkIdentity: PlayerArtworkIdentity?
    private var currentArtworkEpisodeURL: URL?
    private var artworkConnectivityObserver: NSObjectProtocol?
    private var artworkSettingsObserver: NSObjectProtocol?
    private var artworkActivationObserver: NSObjectProtocol?
    private var lastTranscriptSynchronizationEpisodeURL: URL?
    private var lastTranscriptSynchronizationPosition: TimeInterval?
    private var transcriptSynchronizationTask: Task<Void, Never>?
    private var transcriptSynchronizationGeneration: UInt64 = 0
    private var transcriptSynchronizationContainerID: ObjectIdentifier?
    /// Resolved when the playback item is installed. The request gate uses
    /// these value properties instead of faulting episode relationships on
    /// every playback tick.
    private var transcriptPlaybackMediaURL: URL?
    private var transcriptPlaybackEligible = false
#if !os(watchOS)
    private var currentAudioPlaybackProcessor: AudioPlaybackProcessor?
    /// The item whose audio mix runs `currentAudioPlaybackProcessor`.
    private weak var audioProcessedItem: AVPlayerItem?
#endif

    var playbackRate: Float = 1.0 {
        didSet {
            guard playbackRate != oldValue else { return }
            accumulateSilenceGapTimeSaved(normalRate: oldValue)
            let persist = !applyingSavedPlaybackSpeed
            if persist {
                playbackSpeedSelectionRevision &+= 1
            }
            let revision = playbackSpeedSelectionRevision
            let rate = playbackRate
            let podcastFeed = currentEpisode?.podcast?.feed
            Task { [weak self] in
                guard let self,
                      self.playbackRate == rate,
                      self.playbackSpeedSelectionRevision == revision else { return }
                await self.applyPlaybackRate(rate, for: podcastFeed, persist: persist)
            }
            if stopAfterChapterTarget != nil {
                startSleepTimer()
            }
        }
    }
    ///MARK: Sleep timer
    // Overnight mode is intentionally not modeled: iOS may suspend wall-clock
    // timers while backgrounded, so a long-running mode could stop at an
    // unexpected time. Duration timers remain bounded in the presentation.
    private var timer: Timer?
    private var sleepCountdown = SleepTimerCountdown()
    private(set) var remainingTime: TimeInterval?
    /// Changes only when a timer starts or ends, unlike `remainingTime`.
    var isSleepTimerActive: Bool {
        sleepCountdown.isActive || stopAfterEpisode || isStopAfterChapterEnabled
    }
    /// Local preference: an ended timer starts again with the next playback.
    var restartsSleepTimerAfterEnd: Bool {
        get { LocalSettingFlags.shared["player.sleepTimer.restartsAfterEnd"] }
        set {
            LocalSettingFlags.shared["player.sleepTimer.restartsAfterEnd"] = newValue
            if newValue == false { SleepTimerPendingRestart.save(nil) }
        }
    }
    private(set) var lastSleepTimerMode: SleepTimerRestartMode?
    private(set) var stopAfterChapterTarget: Double?
    private(set) var stopAfterChapterTitle: String?
    private var stopAfterChapterID: UUID?
    private var stopAfterChapterStart: Double?
    private var stopAfterChapterEpisodeURL: URL?
    var isStopAfterChapterEnabled: Bool { stopAfterChapterTarget != nil }
    var canRestartLastSleepTimer: Bool {
        guard let lastSleepTimerMode else { return false }
        switch lastSleepTimerMode {
        case .duration, .episode:
            return true
        case .chapter(let reference):
            return currentEpisodeURL == reference.episodeURL
                && chapterSleepTimerOptions.contains {
                    SleepTimerPolicy.matches(reference, option: $0)
                }
        }
    }

    var lastSleepTimerSummary: String? {
        switch lastSleepTimerMode {
        case .duration(let duration):
            return Duration.seconds(duration).formatted(.units(width: .wide))
        case .episode:
            return String(localized: "End of episode")
        case .chapter(let reference):
            return String(localized: "End of \(reference.title)")
        case nil:
            return nil
        }
    }
    var upcomingChapterSleepBoundary: Double? {
        ChapterSleepTimerPolicy.boundary(
            chapterEnd: currentChapterSegment?.end,
            nextChapterStart: nextChapterSegment?.start,
            episodeDuration: currentEpisode?.duration,
            position: engine.currentTime(),
            hasChapter: currentChapterSegment != nil || nextChapterSegment != nil
        )
    }
    var stopAfterEpisode: Bool = false {
        didSet {
            guard stopAfterEpisode else { return }
            lastSleepTimerMode = .episode
            SleepTimerPendingRestart.save(nil)
            timer?.invalidate()
            timer = nil
            sleepCountdown = SleepTimerCountdown()
            clearChapterSleepTarget()
            remainingTime = nil
        }
    }

    var chapterSleepTimerOptions: [ChapterSleepTimerOption] {
        guard let episodeURL = currentEpisodeURL else { return [] }
        let rawPosition = engine.currentTime()
        let position = rawPosition.isFinite ? max(rawPosition, 0) : max(playPosition, 0)
        let sortedChapters = chapterTimeline.filter { $0.start.isFinite }
        guard sortedChapters.isEmpty == false else { return [] }

        let currentIndex = sortedChapters.lastIndex { $0.start <= position }
        let firstEligibleIndex = currentIndex ?? sortedChapters.startIndex
        return sortedChapters.indices.compactMap { index -> ChapterSleepTimerOption? in
            guard index >= firstEligibleIndex else { return nil }
            let entry = sortedChapters[index]
            let nextStart = sortedChapters.indices.contains(index + 1)
                ? sortedChapters[index + 1].start
                : nil
            guard let boundary = ChapterSleepTimerPolicy.effectiveEnd(
                chapterEnd: entry.end,
                nextChapterStart: nextStart,
                episodeDuration: currentEpisode?.duration,
                chapterStart: entry.start
            ), boundary > position + 0.25 else {
                return nil
            }

            let title = entry.title
            let id = entry.sourceMarkerID
                .map { "\($0.uuidString):\(entry.id)" }
                ?? "\(entry.start)|\(title)|\(index)"
            return ChapterSleepTimerOption(
                id: id,
                chapterID: entry.sourceMarkerID,
                episodeURL: episodeURL,
                title: title,
                start: entry.start,
                stopBoundary: boundary,
                isCurrent: currentIndex == index
            )
        }
    }

    func isSelectedChapter(_ option: ChapterSleepTimerOption) -> Bool {
        guard isStopAfterChapterEnabled,
              stopAfterChapterEpisodeURL == option.episodeURL else {
            return false
        }
        guard let stopAfterChapterStart,
              let stopAfterChapterTitle else { return false }
        return SleepTimerPolicy.matches(
            SleepTimerChapterReference(
                episodeURL: option.episodeURL,
                chapterID: stopAfterChapterID,
                title: stopAfterChapterTitle,
                start: stopAfterChapterStart
            ),
            option: option
        )
    }

    @discardableResult
    func stopAfterChapter(_ option: ChapterSleepTimerOption) -> Bool {
        let rawPosition = engine.currentTime()
        let currentPosition = rawPosition.isFinite ? max(playPosition, rawPosition) : playPosition
        guard currentEpisodeURL == option.episodeURL,
              option.stopBoundary > currentPosition + 0.25 else {
            return false
        }
        timer?.invalidate()
        timer = nil
        sleepCountdown = SleepTimerCountdown()
        SleepTimerPendingRestart.save(nil)
        stopAfterEpisode = false
        stopAfterChapterEpisodeURL = option.episodeURL
        stopAfterChapterID = option.chapterID
        stopAfterChapterStart = option.start
        stopAfterChapterTarget = option.stopBoundary
        stopAfterChapterTitle = option.title
        lastSleepTimerMode = .chapter(
            SleepTimerChapterReference(
                episodeURL: option.episodeURL,
                chapterID: option.chapterID,
                title: option.title,
                start: option.start
            )
        )
        updateRemainingTime()
        startSleepTimer()
        return true
    }

    private func clearChapterSleepTarget() {
        stopAfterChapterTarget = nil
        stopAfterChapterTitle = nil
        stopAfterChapterID = nil
        stopAfterChapterStart = nil
        stopAfterChapterEpisodeURL = nil
    }

    private func reconcileChapterSleepTarget() {
        guard let target = stopAfterChapterTarget else { return }
        guard stopAfterChapterEpisodeURL == currentEpisodeURL else {
            cancelSleepTimer()
            return
        }
        guard let stopAfterChapterStart,
              let stopAfterChapterTitle,
              let option = chapterSleepTimerOptions.first(where: { option in
                  SleepTimerPolicy.matches(
                      SleepTimerChapterReference(
                          episodeURL: stopAfterChapterEpisodeURL ?? option.episodeURL,
                          chapterID: stopAfterChapterID,
                          title: stopAfterChapterTitle,
                          start: stopAfterChapterStart
                      ),
                      option: option
                  )
              }) else {
            cancelSleepTimer()
            return
        }

        self.stopAfterChapterStart = option.start
        self.stopAfterChapterTitle = option.title
        if abs(option.stopBoundary - target) > 0.25 {
            stopAfterChapterTarget = option.stopBoundary
        }
        updateRemainingTime()
        startSleepTimer()
    }

    private func finishChapterSleepTimer(at target: Double) {
        guard stopAfterChapterTarget != nil else { return }
        endSleepTimer()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.engine.seek(to: CMTime(seconds: target, preferredTimescale: 600))
            self.pause()
        }
    }

    private func cancelChapterSleepTimerForManualSeekIfNeeded(to time: Double) {
        guard let target = stopAfterChapterTarget,
              stopAfterChapterEpisodeURL == currentEpisodeURL,
              time > target + 0.2 else { return }
        timer?.invalidate()
        timer = nil
        clearChapterSleepTarget()
        remainingTime = nil
    }

    /// The old action remains the first eligible chapter, preserving the
    /// App Intent and existing player behavior while using the generalized target state.
    @discardableResult
    func stopAfterCurrentChapter() -> Bool {
        guard let option = chapterSleepTimerOptions.first(where: \.isCurrent)
            ?? chapterSleepTimerOptions.first else {
            return false
        }
        return stopAfterChapter(option)
    }

    @discardableResult
    func restartLastSleepTimer() -> Bool {
        guard let lastSleepTimerMode else { return false }

        switch lastSleepTimerMode {
        case .duration(let duration):
            setSleepTimer(duration: duration)
            return sleepCountdown.isActive
        case .episode:
            stopAfterEpisode = true
            return stopAfterEpisode
        case .chapter(let reference):
            guard currentEpisodeURL == reference.episodeURL,
                  let option = chapterSleepTimerOptions.first(where: {
                      SleepTimerPolicy.matches(reference, option: $0)
                  }) else {
                return false
            }
            return stopAfterChapter(option)
        }
    }

    /// While listening together over SharePlay, features that seek, change
    /// the rate or switch episodes on their own are off: the playback
    /// coordinator would apply them to everyone in the session.
    var isInSharedListeningSession = false {
        didSet {
            guard isInSharedListeningSession, oldValue == false else { return }
            setSilenceGapReductionActive(false)
        }
    }
    
    
    
    
    var playPosition: Double = 0.0
    var skipForwardStep: SkipSteps = .thirty
    var skipBackStep: SkipSteps = .fifteen
    var skipForwardBehavior: SkipButtonBehavior = .seconds
    var skipBackBehavior: SkipButtonBehavior = .seconds
    
    
    var currentEpisode: Episode? {
        didSet {
            scheduleCurrentArtworkUpdate()
            NotificationCenter.default.post(name: .playerChapterDataDidChange, object: nil)
            if let stopAfterChapterEpisodeURL,
               currentEpisode?.url != stopAfterChapterEpisodeURL {
                cancelSleepTimer()
            }
            if oldValue?.url != currentEpisode?.url {
                Task { @MainActor in
                    await Task.yield()
                    await PlayNextWidgetSync.publishPlaybackState()
                }
            }
            if oldValue?.url != currentEpisode?.url {
                lastTranscriptSynchronizationEpisodeURL = nil
                lastTranscriptSynchronizationPosition = nil
                cancelTranscriptSynchronizationPreparation(reason: "episode_changed")
                if let oldURL = oldValue?.url {
                    Task { await TranscriptSynchronizationService.shared.invalidateInputCache(for: oldURL) }
                }
                transcriptPlaybackMediaURL = nil
                transcriptPlaybackEligible = false
            }
            updateRemoteCommandAvailabilityIfInitialized()
        }
    }
    var currentEpisodeURL: URL?
    var mediaSelection: PlaybackMediaSelection = .primary

    var videoPlayer: AVPlayer {
        engine.avPlayer
    }

    var currentPlaybackIsVideo: Bool {
        guard let currentEpisode else { return false }
        if mediaSelection == .alternateVideo, currentEpisode.alternateVideo != nil {
            return true
        }
        return currentEpisode.isVideo
    }

    var currentPlaybackURL: URL? {
        guard let currentEpisode else { return nil }
        if mediaSelection == .alternateVideo, let alternateVideo = currentEpisode.alternateVideo {
            return alternateVideo.url
        }
        return currentEpisode.localFile ?? currentEpisode.url
    }

    private var currentPlaybackVariantID: String? {
        guard let episodeURL = currentEpisodeURL,
              let mediaURL = currentPlaybackURL else { return nil }
        return AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: mediaURL)
    }

    /// A model-shaped snapshot for the compact player settings surface. The
    /// view can reuse the same controls as podcast settings without moving a
    /// SwiftData object across actors.
    func audioSpeedSettingsModel() -> PodcastSettings {
        let settings = PodcastSettings()
        settings.playbackSpeed = playbackRate
        settings.reduceSilenceGapsEnabled = reduceSilenceGapsEnabled
        settings.silenceGapReductionLevel = silenceGapReductionLevel
        settings.voiceEnhancementEnabled = voiceEnhancementEnabled
        settings.equalizerPreset = equalizerPreset
        return settings
    }

    /// Applies only to the installed playback item. Saved podcast/app
    /// preferences remain the source of truth for future episodes.
    func applyAudioSpeedSettings(_ settings: PodcastSettings) {
        applyingSavedPlaybackSpeed = true
        playbackRate = settings.playbackSpeed ?? playbackRate
        applyingSavedPlaybackSpeed = false
        applyPlaybackAudioProcessingSettings(
            PlaybackAudioProcessingSettings(
                reduceSilenceGapsEnabled: settings.reduceSilenceGapsEnabled,
                silenceGapReductionLevel: settings.silenceGapReductionLevel,
                voiceEnhancementEnabled: settings.voiceEnhancementEnabled,
                equalizerPreset: settings.equalizerPreset
            )
        )
        guard let item = engine.avPlayer.currentItem else { return }
        Task { [weak self] in
            await self?.configurePlaybackAudioProcessing(for: item)
        }
    }

    func isPlayingTranscriptMedia(episodeURL: URL, localMediaURL: URL) -> Bool {
        isPlayingLocalTranscriptMedia(episodeURL: episodeURL, localMediaURL: localMediaURL)
    }

    func isPlayingLocalTranscriptMedia(episodeURL: URL, localMediaURL: URL) -> Bool {
        currentEpisodeURL == episodeURL && currentPlaybackSource == .local
            && transcriptPlaybackEligible
            && transcriptPlaybackMediaURL?.standardizedFileURL == localMediaURL.standardizedFileURL
    }

    private func updateTranscriptPlaybackMetadata(for episode: Episode, playback: (item: AVPlayerItem, source: PlaybackSource, usesAlternateMedia: Bool)) {
        guard playback.source == .local,
              playback.usesAlternateMedia == false,
              episode.isVideo == false,
              let localMediaURL = episode.localFile else {
            transcriptPlaybackMediaURL = nil
            transcriptPlaybackEligible = false
            return
        }
        transcriptPlaybackMediaURL = localMediaURL
        transcriptPlaybackEligible = true
    }

    private var hasCurrentEpisodeChapters: Bool {
        currentEpisode?.preferredChapters.isEmpty == false
    }

    var remoteSkipForwardUsesChapter: Bool {
        skipForwardBehavior == .chapter && hasCurrentEpisodeChapters
    }

    var remoteSkipBackUsesChapter: Bool {
        skipBackBehavior == .chapter && hasCurrentEpisodeChapters
    }

    var canSwitchCurrentEpisodeMedia: Bool {
        currentEpisode?.hasAlternateVideo == true
    }
    
    var isCurrentEpisodeDownloaded: Bool {
        return currentEpisode?.metaData?.calculatedIsAvailableLocally ?? false
    }
    
    
    var isPlaying: Bool = false {
        didSet {
            guard isPlaying != oldValue else { return }
            updateSleepTimerForPlaybackChange()
            let playbackStarted = isPlaying
            Self.hasActivePlaybackInProcess = playbackStarted
            if playbackStarted { StoreLaunchTimer.recordMilestone("playback_started") }
            CarPlayDiagnostics.notePlaybackStateChange(isPlaying: playbackStarted)
            StoreSplitPlaybackGate.shared.setActive(playbackStarted)
            // Detached local-cache workers check this between episodes and
            // before saving, so playback preempts long charging backfills.
            StoreSplitCachePlaybackGate.shared.setPlaybackActive(playbackStarted)
            Task {
                await StoreSplitWorkCoordinator.shared.notePlaybackActivityChanged(
                    isPlaying: playbackStarted
                )
                if playbackStarted {
                    await TranscriptionManager.shared.cancelAutomaticTranscriptionsForPlayback()
                } else {
                    await ModelContainerManager.shared.playbackDidStop()
                }
            }
            updateRemoteCommandAvailabilityIfInitialized()
        }
    }
    var isPlayerSheetPresented: Bool = false
    private var lastPublishedPlaybackSession: (url: URL, position: Double, isPlaying: Bool)?
    private var isFollowingRemoteSession = false
    private var remotePlaybackFollowRequested = false
    private var lastFollowedRemotePlaybackAt: Date?
    /// Until then, playback that just started may still move to a position from
    /// another device. Nil once the listener chose a position.
    private var remoteCatchUpDeadline: Date?
    private var playbackStartsAtChosenPosition = false
    private var remoteSessionObserver: NSObjectProtocol?
    private var pendingPlaybackHandoffID: UUID?
    private var acceptedPlaybackHandoffIDs: [UUID] = []
    private var playbackContinuationPreparationGeneration: UInt64 = 0
    private var isPreviewingPlaybackContinuation = false

    struct PlaybackContinuationRequest: Sendable {
        fileprivate let episodeRequest: UInt64
        fileprivate let localAction: UInt64
        fileprivate let container: ObjectIdentifier?
        fileprivate let handoffID: UUID?
        fileprivate let resetGeneration: Int64
    }
    /// A seek made while loading an episode isn't the listener moving it.
    private var isLoadingEpisodePosition = false
    private(set) var livePlaybackState: LivePlaybackState = .ended
    private(set) var currentLiveItem: PodcastLiveItem?

    var isLivePlayback: Bool {
        currentPlaybackSource == .liveRemote
    }
    
    var chapterProgress: Double?
    /// The immutable, projected timeline used by chapter UI and navigation.
    /// `chapters` remains the source-marker compatibility view for skip rules
    /// and persisted preferences; projected rows never become SwiftData data.
    var chapterTimeline: [ChapterTimelineSegment] = [] {
        didSet {
            reconcileChapterSleepTarget()
        }
    }
    var currentChapterSegment: ChapterTimelineSegment?
    var nextChapterSegment: ChapterTimelineSegment?
    var currentChapter: Marker? {
        didSet {
            scheduleCurrentArtworkUpdate()
        }
    }
    var nextChapter: Marker?
    var chapters: [Marker]? {
        didSet {
            reconcileChapterSleepTarget()
        }
    }
    /// Detected ranges are transient playback evidence, never SwiftData
    /// chapters. They are published for the timeline and explicit skip action.
    var adDetectionEnabled = false
    private(set) var automaticallySkipTranscriptGapChaptersEnabled = false
    private(set) var currentArtworkImage: UIImage?
    
    var allowScrubbing:Bool?
    private(set) var skipProtectionEnabled = false
    private(set) var skipProtectionNotificationsEnabled = false
    private(set) var skipProtectionUndo: SkipProtectionUndo?

    
     init()  {
        restorePersistedSkipProtectionUndo()
        Task {
            // Views, app delegate callbacks and system events can create the
            // player while the library is still opening. Everything below reads
            // it and runs once per process, so it must not start before then.
            await waitForLibrary()
            await retryPendingFinishedEpisode()

            if PlaybackProgressDefaultsStore.pendingCompletion() != nil {
                AppDiagnostics.log("Playback restoration continuing while completion recovery remains pending")
            }

            // Restoring the episode is what makes the player usable, so nothing
            // else may sit in front of it. The cache reconciliation below used
            // to run first and walked every leftover entry with a store write
            // each; `restoreLastPlayedFromPlaylist` reads the same cache
            // directly, so it no longer needs that pass to have finished.
            await restoreLastPlayedFromPlaylist()
            StoreLaunchTimer.recordMilestone("player_restored")

            // Remove legacy UUID-based last-played storage from older builds.
            await migrateLastPlayedFromUserDefaultsIfNeeded()
            await reconcileCachedPlaybackProgress()
        }
        listenToEvent()
        engine.setEndHandler { [weak self] in
            guard let self,
                  let activePlaybackEpisodeURL = self.activePlaybackEpisodeURL,
                  activePlaybackEpisodeURL == self.currentEpisodeURL,
                  activePlaybackEpisodeURL == self.currentEpisode?.url else { return }
            self.handlePlaybackEndedEvent(
                source: "item_end_notification",
                observedPosition: self.engine.currentTime(),
                observedDuration: self.engine.currentItemDuration(),
                trustedEndEvent: true
            )
        }
        observeEnginePlaybackState()
        pause()
        addChangeSettingsObserver()
        addDownloadObserver()
        addArtworkConnectivityObserver()
        observeRemotePlaybackSessions()
        installAdvertisementDetectionLifecycleObservers()
        Task{
            await waitForLibrary()
            loadPlayBackSpeed()
            allowScrubbing = await settingsActor?.getAppSliderEnable()
            await loadSkipProtectionSettings()
            automaticallySkipTranscriptGapChaptersEnabled = await settingsActor?
                .getAutomaticallySkipTranscriptGapChaptersEnabled() ?? false
            rebuildChapterSkipPlan()
            TranscriptSynchronizationStore.shared.setEnabled(
                await settingsActor?.getPublisherTranscriptSynchronizationEnabled() ?? false
            )
            await TranscriptSynchronizationService.shared.setEnabled(
                await settingsActor?.getPublisherTranscriptSynchronizationEnabled() ?? false
            )
        }
        
    }

    private func waitForLibrary() async {
        for await container in ModelContainerManager.shared.$preparedContainer.values
        where container != nil {
            return
        }
    }

    private func installAdvertisementDetectionLifecycleObservers() {
#if canImport(UIKit)
        let center = NotificationCenter.default
        adDetectionLifecycleObservers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.hasActiveForegroundScene == false else { return }
                self.cancelTranscriptSynchronizationPreparation(reason: "inactive")
            }
        })
        adDetectionLifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.cancelTranscriptSynchronizationPreparation(reason: "background")
                self.adDetectionTask?.cancel()
                self.adDetectionTask = nil
                CrashBreadcrumbs.shared.record("ad_detection_paused", details: "reason=background")
            }
        })
        adDetectionLifecycleObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let episode = self.currentEpisode, let url = self.currentEpisodeURL else { return }
                await self.configureAdvertisementDetection(for: episode, episodeURL: url)
            }
        })
        adDetectionLifecycleObservers.append(center.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let episode = self.currentEpisode, let url = self.currentEpisodeURL else { return }
                await self.configureAdvertisementDetection(for: episode, episodeURL: url)
            }
        })
        adDetectionLifecycleObservers.append(center.addObserver(
            forName: .publisherTranscriptTimingDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let episodeURL = note.userInfo?[PublisherTimingEvidenceLoader.episodeURLKey] as? URL else {
                return
            }
            Task { @MainActor in
                guard let self,
                      episodeURL == self.currentEpisodeURL,
                      let episode = self.currentEpisode else { return }
                await TranscriptSynchronizationService.shared.invalidateInputCache(
                    for: episodeURL,
                    reason: "timing_changed"
                )
                await self.configureAdvertisementDetection(for: episode, episodeURL: episodeURL)
            }
        })
        adDetectionLifecycleObservers.append(center.addObserver(
            forName: .transcriptContentDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let changedURL = notification.userInfo?[PublisherTimingEvidenceLoader.episodeURLKey] as? URL
            Task { @MainActor in
                guard let self else { return }
                // Any episode's cached input or known absence is stale; only
                // the current episode's running preparation is cancelled.
                if changedURL == nil || changedURL == self.currentEpisodeURL {
                    self.cancelTranscriptSynchronizationPreparation(reason: "transcript_changed")
                }
                await TranscriptSynchronizationService.shared.invalidateInputCache(
                    for: changedURL,
                    reason: "transcript_changed"
                )
            }
        })
#endif
        adDetectionLifecycleObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.NSPersistentStoreRemoteChange,
            object: nil,
            queue: .main
        ) { notification in
            // CloudKit imports into UserState.sqlite post this constantly but
            // can never change a transcript input (#547). A possible library
            // change only drops cached inputs so the next tick re-validates
            // the revision once (bursts coalesce: later clears are no-ops);
            // it does not cancel running preparation, whose single-flight
            // gate already compares transcript revisions. Actual library
            // container replacement is handled where preparation is scheduled.
            let change = TranscriptSynchronizationRemoteChange.classify(userInfo: notification.userInfo)
            Task {
                guard change == .possibleLibraryChange else {
                    await TranscriptSynchronizationService.shared.recordIgnoredRemoteChange()
                    return
                }
                await TranscriptSynchronizationService.shared.invalidateInputCache(reason: "library_remote_change")
            }
        })
    }

#if canImport(UIKit)
    /// UIApplication state is process-wide, while scene activation is the
    /// authoritative aggregate for multi-window iPad/iPhone sessions. A
    /// single inactive scene must not cancel optional preparation while another
    /// scene remains visibly active.
    private var hasActiveForegroundScene: Bool {
        let scenes = UIApplication.shared.connectedScenes
        if scenes.isEmpty {
            return UIApplication.shared.applicationState == .active
        }
        return scenes.contains { $0.activationState == .foregroundActive }
    }
#else
    private var hasActiveForegroundScene: Bool { true }
#endif

    /// Creates the SwiftData-backed actors only after the runtime container is
    /// available, and never on the main thread: a model context created there
    /// runs all of its actor's database work on the main queue. Returns nil
    /// until the container exists, so callers that need data still await the
    /// container preparation barrier first.
    private func preparedModelActors() async -> PlayerModelActorSet? {
        guard let container = ModelContainerManager.shared.preparedContainer else {
            return nil
        }
        let containerID = ObjectIdentifier(container)
        if modelActorContainerID == containerID {
            if let modelActors { return modelActors }
            if let modelActorPreparationTask {
                return await modelActorPreparationTask.value
            }
        }

        let task = Task { @MainActor in
            await ModelActorBootstrap.makeOffMain(label: "PlayerModelActors", priority: .userInitiated) {
                PlayerModelActorSet(
                    episode: EpisodeActor(modelContainer: container),
                    chapter: ChapterModelActor(modelContainer: container),
                    playlist: try? PlaylistModelActor(modelContainer: container),
                    settings: PodcastSettingsModelActor(modelContainer: container),
                    playSessionTracker: PlaySessionTrackerActor(modelContainer: container)
                )
            }
        }
        modelActorContainerID = containerID
        modelActors = nil
        modelActorPreparationTask = task
        let actors = await task.value
        if modelActorContainerID == containerID {
            modelActors = actors
        }
        return actors
    }

    func startRecoveryIfNeeded() {
        guard !hasStartedRecovery else { return }
        guard StoreDevelopmentConfiguration.newStoreReadsEnabled == false else { return }
        guard shouldRunPlaySessionRecoveryNow() else { return }
        guard ModelContainerManager.shared.preparedContainer != nil else { return }
        hasStartedRecovery = true

        Task(priority: .background) { [weak self] in
            try? await Task.sleep(for: .nanoseconds(Self.playSessionRecoveryStartupDelayNanoseconds))
            guard let playSessionTracker = await self?.playSessionTracker else { return }
            await playSessionTracker.startRecovery()
            UserDefaults.standard.setValue(Date().timeIntervalSince1970, forKey: Self.playSessionRecoveryLastRunKey)
        }
    }

    private func shouldRunPlaySessionRecoveryNow() -> Bool {
        let lastRunTimestamp = UserDefaults.standard.double(forKey: Self.playSessionRecoveryLastRunKey)
        guard lastRunTimestamp > 0 else { return true }
        let elapsed = Date().timeIntervalSince(Date(timeIntervalSince1970: lastRunTimestamp))
        return elapsed >= Self.playSessionRecoveryMinimumInterval
    }
    
    /// Clears the legacy UUID-based last-played key from older builds.
    private func migrateLastPlayedFromUserDefaultsIfNeeded() async {
        let key = "lastPlayedEpisodeID"
        if UserDefaults.standard.object(forKey: key) != nil {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func loadSkipProtectionSettings() async {
        let isEnabled = await settingsActor?.getSkipProtectionEnabled() ?? false
        let notificationsEnabled = await settingsActor?.getSkipProtectionNotificationsEnabled() ?? false
        skipProtectionEnabled = isEnabled
        skipProtectionNotificationsEnabled = isEnabled && notificationsEnabled

        if isEnabled == false {
            clearSkipProtectionUndo()
        } else if notificationsEnabled == false {
            Task {
                await NotificationManager.shared.removeSkipProtectionUndoNotification()
            }
        }
    }

    private func restorePersistedSkipProtectionUndo() {
        guard let data = UserDefaults.standard.data(forKey: Self.skipProtectionUndoDefaultsKey),
              let undo = try? JSONDecoder().decode(SkipProtectionUndo.self, from: data),
              undo.expiresAt > Date() else {
            UserDefaults.standard.removeObject(forKey: Self.skipProtectionUndoDefaultsKey)
            return
        }

        skipProtectionUndo = undo
        scheduleSkipProtectionExpiration(for: undo)
    }

    private func persistSkipProtectionUndo(_ undo: SkipProtectionUndo?) {
        guard let undo,
              let data = try? JSONEncoder().encode(undo) else {
            UserDefaults.standard.removeObject(forKey: Self.skipProtectionUndoDefaultsKey)
            return
        }
        UserDefaults.standard.set(data, forKey: Self.skipProtectionUndoDefaultsKey)
    }

    private func scheduleSkipProtectionExpiration(for undo: SkipProtectionUndo) {
        skipProtectionExpirationTask?.cancel()
        let delay = max(0, undo.expiresAt.timeIntervalSinceNow)
        skipProtectionExpirationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard Task.isCancelled == false,
                  self?.skipProtectionUndo?.id == undo.id else {
                return
            }
            self?.clearSkipProtectionUndo()
        }
    }

    private func currentSkipProtectionOrigin(position: TimeInterval? = nil) -> SkipProtectionOrigin? {
        guard currentPlaybackSource != .liveRemote,
              let episodeURL = currentEpisodeURL else {
            return nil
        }

        return SkipProtectionOrigin(
            episodeURL: episodeURL,
            episodeTitle: currentEpisode?.title ?? String(localized: "Previous episode"),
            position: sanitizedPosition(position ?? playPosition),
            mediaSelection: mediaSelection,
            wasPlaying: isPlaying
        )
    }

    private func offerSkipProtectionUndo(from origin: SkipProtectionOrigin, force: Bool = false) {
        guard skipProtectionEnabled || force else { return }

        if let existingUndo = skipProtectionUndo {
            if existingUndo.expiresAt > Date() {
                pendingSkipProtectionOrigin = nil
                return
            }
            clearSkipProtectionUndo()
        }

        let createdAt = Date()
        let undo = SkipProtectionUndo(
            id: UUID(),
            episodeURL: origin.episodeURL,
            episodeTitle: origin.episodeTitle,
            position: origin.position,
            mediaSelection: origin.mediaSelection,
            wasPlaying: origin.wasPlaying,
            createdAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(SkipProtectionPolicy.undoLifetime)
        )
        skipProtectionUndo = undo
        pendingSkipProtectionOrigin = nil
        persistSkipProtectionUndo(undo)
        scheduleSkipProtectionExpiration(for: undo)

        guard skipProtectionNotificationsEnabled else { return }
        Task { [weak self] in
            guard self?.skipProtectionUndo?.id == undo.id,
                  self?.skipProtectionNotificationsEnabled == true else {
                return
            }
            await NotificationManager.shared.sendSkipProtectionUndoNotification(
                undoID: undo.id,
                episodeTitle: undo.episodeTitle,
                positionDescription: Self.positionDescription(undo.position),
                expiresAt: undo.expiresAt
            )
        }
    }

    func beginSkipProtectionSeek() {
        guard skipProtectionEnabled,
              skipProtectionUndo == nil,
              pendingSkipProtectionOrigin == nil else {
            return
        }
        pendingSkipProtectionOrigin = currentSkipProtectionOrigin()
    }

    func endSkipProtectionSeek(at progress: Double) {
        guard let origin = pendingSkipProtectionOrigin else { return }
        pendingSkipProtectionOrigin = nil
        guard let duration = currentEpisode?.duration,
              duration.isFinite,
              duration > 0 else {
            return
        }

        let destinationPosition = min(max(progress, 0), 1) * duration
        guard let destinationURL = currentEpisodeURL,
              SkipProtectionPolicy.shouldOfferUndo(
                from: origin.episodeURL,
                position: origin.position,
                to: destinationURL,
                position: destinationPosition
              ) else {
            return
        }
        offerSkipProtectionUndo(from: origin)
    }

    func dismissSkipProtectionUndo() {
        clearSkipProtectionUndo()
    }

    func undoSkipProtection(undoID: UUID? = nil) async {
        guard let undo = skipProtectionUndo,
              undoID == nil || undo.id == undoID,
              undo.expiresAt > Date() else {
            clearSkipProtectionUndo()
            return
        }

        if currentEpisodeURL == undo.episodeURL,
           mediaSelection == undo.mediaSelection {
            await jumpTo(time: undo.position, protectLargeSeek: false)
            if undo.wasPlaying {
                play()
            } else {
                pause()
            }
        } else {
            await playEpisode(
                undo.episodeURL,
                playDirectly: undo.wasPlaying,
                startingAt: undo.position,
                mediaSelection: undo.mediaSelection,
                skipProtectionBehavior: .ignore
            )
        }

        clearSkipProtectionUndo()
    }

    private func clearSkipProtectionUndo() {
        skipProtectionExpirationTask?.cancel()
        skipProtectionExpirationTask = nil
        pendingSkipProtectionOrigin = nil
        skipProtectionUndo = nil
        persistSkipProtectionUndo(nil)
        Task {
            await NotificationManager.shared.removeSkipProtectionUndoNotification()
        }
    }

    private static func positionDescription(_ position: TimeInterval) -> String {
        Duration.seconds(max(0, position)).formatted(
            .time(pattern: .minuteSecond(padMinuteToLength: 1))
        )
    }

    private func activePlaybackPlaylistActor() async -> PlaylistModelActor? {
        guard let container = ModelContainerManager.shared.preparedContainer else {
            return nil
        }
        return await ModelActorBootstrap.makeOffMain(label: "PlayerPlaylistActor") {
            try? PlaylistModelActor(activePlaybackPlaylistIn: container)
        }
    }

    /// Captures the selected playlist only when it actually supplied the
    /// episode. A nil result explicitly represents playback started outside a
    /// playlist; it is not permission to re-resolve the selection at finish.
    private func capturePlaybackPlaylistID(for episodeURL: URL) async -> UUID? {
        do {
            guard let container = ModelContainerManager.shared.preparedContainer else {
                return nil
            }
            let actor: PlaylistModelActor? = await ModelActorBootstrap.makeOffMain(label: "PlayerPlaylistActor") {
                try? PlaylistModelActor(activePlaybackPlaylistIn: container)
            }
            guard let actor else {
                return nil
            }
            guard try await actor.containsEpisodeURL(episodeURL) else {
                AppDiagnostics.log(
                    "Playback episode is outside the selected playlist: \(episodeURL.redactedPodcastURLString)"
                )
                return nil
            }
            return actor.playlistID
        } catch {
            AppDiagnostics.log(
                "Could not capture playback playlist for \(episodeURL.redactedPodcastURLString): \(error.localizedDescription)"
            )
            return nil
        }
    }

    private func moveEpisodeToFrontOfActivePlaybackPlaylist(_ episodeURL: URL) async {
        // `playEpisode` defers this to a background task, so playback may already
        // have moved on — or finished, and dequeued this episode — by the time it
        // runs. Re-adding then would put a played episode back at the top of the
        // queue, which is exactly the state the finish handler just cleared.
        guard currentEpisodeURL == episodeURL else { return }
        guard let activePlaylistActor = await activePlaybackPlaylistActor() else { return }
        try? await activePlaylistActor.add(
            episodeURL: episodeURL,
            to: .front,
            startDownload: false,
            origin: .automatic
        )
    }
    
    func restoreLastPlayedFromPlaylist() async {
        guard pendingPlaybackHandoffID == nil,
              let activePlaylistActor = await activePlaybackPlaylistActor() else { return }
        let candidateURL = await launchResumeCandidateURL()
        guard let resumeURL = try? await activePlaylistActor.launchEpisodeURL(
            preferring: candidateURL
        ), pendingPlaybackHandoffID == nil,
           // Something was started while the library was opening; that wins.
           currentEpisodeURL == nil, ordinaryEpisodeLoadRequest == nil else { return }

        await playEpisode(
            resumeURL,
            playDirectly: false,
            playbackOrigin: .restoration,
            skipProtectionBehavior: .ignore
        )
    }

    /// The episode this device was last playing, according to whichever record
    /// is newer: the persisted `lastPlayed` stamp or an unreconciled progress
    /// entry left in the defaults cache by a session that ended before its
    /// write landed.
    private func launchResumeCandidateURL() async -> URL? {
        let persisted = await episodeActor?.lastPlayedEpisodeReference()
        guard let newestCached = PlaybackProgressDefaultsStore.newestCachedProgress() else {
            return persisted?.url
        }
        guard let persisted else { return newestCached.episodeURL }
        return newestCached.updatedAt > persisted.lastPlayed
            ? newestCached.episodeURL
            : persisted.url
    }
    
    func setSleepTimer(minutes: Int) {
        setSleepTimer(duration: Double(minutes) * 60)
    }

    func setSleepTimer(duration: TimeInterval) {
        guard let duration = SleepTimerPolicy.validDuration(duration) else {
            cancelSleepTimer()
            return
        }

        stopAfterEpisode = false
        clearChapterSleepTarget()
        lastSleepTimerMode = .duration(duration)
        SleepTimerPendingRestart.save(nil)
        sleepCountdown = SleepTimerCountdown(duration: duration, isPlaying: isPlaying, now: Date())
        startSleepTimer()
    }

    private func startSleepTimer() {
        timer?.invalidate()
        timer = nil
        updateRemainingTime()

        guard sleepCountdown.endDate != nil || stopAfterChapterTarget != nil else { return }

        let interval: TimeInterval
        let repeats: Bool
        if playbackPowerMode.keepsContinuousUIProgress {
            interval = 1
            repeats = true
        } else if let target = stopAfterChapterTarget {
            interval = SleepTimerPolicy.chapterTimerInterval(
                target: target,
                position: engine.currentTime(),
                playbackRate: Double(playbackRate)
            )
            repeats = false
        } else {
            interval = max(sleepCountdown.endDate?.timeIntervalSinceNow ?? 1, 1)
            repeats = false
        }

        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: repeats) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateRemainingTime()
                if self.playbackPowerMode == .background,
                   self.stopAfterChapterTarget != nil {
                    self.startSleepTimer()
                }
            }
        }
    }

    private func updateRemainingTime() {
        if let target = stopAfterChapterTarget {
            guard stopAfterChapterEpisodeURL == currentEpisodeURL else {
                cancelSleepTimer()
                return
            }
            let remaining = ChapterSleepTimerPolicy.remaining(
                target: target,
                position: engine.currentTime()
            )
            remainingTime = max(remaining, 0)
            guard remaining <= 0.25 else { return }
            finishChapterSleepTimer(at: target)
            return
        }
        remainingTime = sleepCountdown.remaining(now: Date())
        if sleepCountdown.isActive, remainingTime == nil {
            endSleepTimer()
            pause()
        }
    }

    /// The timer did its job, as opposed to being turned off by the listener.
    private func endSleepTimer() {
        cancelSleepTimer()
        if restartsSleepTimerAfterEnd, let lastSleepTimerMode {
            SleepTimerPendingRestart.save(SleepTimerPendingRestart(lastSleepTimerMode))
        }
    }

    private func updateSleepTimerForPlaybackChange() {
        if isPlaying == false {
            guard sleepCountdown.endDate != nil else { return }
            sleepCountdown.hold(now: Date())
            startSleepTimer()
        } else if sleepCountdown.heldTime != nil {
            sleepCountdown.resume(now: Date())
            startSleepTimer()
        } else if restartsSleepTimerAfterEnd, isSleepTimerActive == false,
                  let restart = SleepTimerPendingRestart.load() {
            switch restart {
            case .duration(let duration): setSleepTimer(duration: duration)
            case .episode: stopAfterEpisode = true
            // Stays pending when the chapters aren't loaded yet.
            case .chapter: stopAfterCurrentChapter()
            }
        }
    }

    func cancelSleepTimer() {
        timer?.invalidate()
        timer = nil
        sleepCountdown = SleepTimerCountdown()
        SleepTimerPendingRestart.save(nil)
        remainingTime = nil
        clearChapterSleepTarget()
        stopAfterEpisode = false
        // Keep the last explicit user choice available for a deliberate restart.
    }
    
    private  func addChangeSettingsObserver() {
        settingsChangeObserver = NotificationCenter.default.addObserver(forName: .podcastSettingsDidChange, object: nil, queue: nil, using: { [weak self] notification in
            // print("received podcast settings change notification")
            Task { @MainActor in
                self?.loadPlayBackSpeed()
                self?.loadSkipDurations()
                self?.allowScrubbing = await self?.settingsActor?.getAppSliderEnable()
                await self?.loadSkipProtectionSettings()
                await self?.loadPlaybackAudioProcessingSettings()
                await self?.loadPlaybackTrimSettings(applyToCurrentPlayback: true)
                await self?.reloadAdvertisementDetection()
                await self?.reapplyAdvertisementChapterSkipRules()
                self?.automaticallySkipTranscriptGapChaptersEnabled = await self?.settingsActor?
                    .getAutomaticallySkipTranscriptGapChaptersEnabled() ?? false
                self?.rebuildChapterSkipPlan()
                self?.configureChapterBoundaryObserver()
                if self?.automaticallySkipTranscriptGapChaptersEnabled == true,
                   self?.isPlaying == true {
                    Task { await self?.skipOverChapters() }
                }
                TranscriptSynchronizationStore.shared.setEnabled(
                    await self?.settingsActor?.getPublisherTranscriptSynchronizationEnabled() ?? false
                )
                let synchronizationEnabled = await self?.settingsActor?
                    .getPublisherTranscriptSynchronizationEnabled() ?? false
                await TranscriptSynchronizationService.shared.setEnabled(synchronizationEnabled)
                if synchronizationEnabled {
                    self?.lastTranscriptSynchronizationPosition = nil
                    self?.requestTranscriptSynchronizationIfNeeded(at: self?.playPosition ?? 0)
                } else if TranscriptSynchronizationStore.shared.hasTimingDemand(for: self?.currentEpisodeURL) == false {
                    self?.cancelTranscriptSynchronizationPreparation(reason: "disabled")
                }
                if let currentItem = self?.videoPlayer.currentItem {
                    await self?.configurePlaybackAudioProcessing(for: currentItem)
                }
                if let lockscreenEnable = await self?.settingsActor?.getLockScreenSliderEnable() {
                    RemoteCommandCenter.shared.updateLockScreenScrubbableState(lockscreenEnable)
                }
                RemoteCommandCenter.shared.updateSkipIntervals()
                
            }
        })
    }

    private func addDownloadObserver() {
        downloadCompletionObserver = NotificationCenter.default.addObserver(
            forName: .episodeDownloadFinished,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let episodeURL = notification.userInfo?[EpisodeDownloadNotificationKey.episodeURL] as? URL
            Task { @MainActor [weak self] in
                guard let self,
                      let episodeURL else {
                    return
                }
                await self.handleDownloadFinished(for: episodeURL)
            }
        }
    }

    private func addArtworkConnectivityObserver() {
        artworkConnectivityObserver = NotificationCenter.default.addObserver(
            forName: .artworkConnectivityRecovered,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, currentEpisode != nil else { return }
                scheduleCurrentArtworkUpdate()
            }
        }
        artworkSettingsObserver = NotificationCenter.default.addObserver(
            forName: .podcastSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let episode = currentEpisode else { return }
                await ArtworkRecoveryCoordinator.shared.resetAuthenticationFailures(
                    profileID: SharedImageRepository.artworkProfile(accessProfile(for: episode))?.id
                )
                scheduleCurrentArtworkUpdate()
            }
        }
#if canImport(UIKit)
        artworkActivationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, currentEpisode != nil else { return }
                scheduleCurrentArtworkUpdate()
            }
        }
#elseif canImport(AppKit)
        artworkActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, currentEpisode != nil else { return }
                scheduleCurrentArtworkUpdate()
            }
        }
#endif
    }
    
    private func applyPlaybackRate(_ playbackRate: Float, for podcastFeed: URL?, persist: Bool) async {
        if isPlaying {
            let effectiveRate = silenceGapReductionActive
                ? AudioSilenceGapDetector.silenceReducedRate(for: playbackRate, level: silenceGapReductionLevel)
                : playbackRate
            await engine.setRate(effectiveRate)
        }

        // A user's chosen rate is a preference even when audio is paused by
        // another app. Capture the feed at selection time, not after an await.
        if persist {
            await settingsActor?.setPlaybackSpeed(for: podcastFeed, to: playbackRate)
        }

        if currentEpisode != nil {
            updateNowPlayingInfo()
        } else {
            nowPlayingInfoActor.updateField(key: MPNowPlayingInfoPropertyPlaybackRate, value: playbackRate)
            nowPlayingInfoActor.updateField(key: MPNowPlayingInfoPropertyDefaultPlaybackRate, value: 1.0)
        }
        
        if currentEpisode != nil, currentPlaybackSource != .liveRemote, isPreviewingPlaybackContinuation == false {
            await playSessionTracker?.handlePlaybackRateChange(
                to: playbackRate,
                at: playPosition
            )
        }
    }
    
    
    func switchPlayBackSpeed() {
        let playbackSpeeds: [Float] = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0]
        var currentSpeedIndex: Int = 0
        if let closestIndex = playbackSpeeds.enumerated().min(by: { abs($0.element - playbackRate) < abs($1.element - playbackRate) })?.offset {
            currentSpeedIndex = closestIndex
        }
        
            currentSpeedIndex = (currentSpeedIndex + 1) % playbackSpeeds.count
            let newRate = playbackSpeeds[currentSpeedIndex]
            playbackRate = newRate
            
    }
    
    private func beginPlaybackSpeedLoad() -> PlaybackSpeedLoadToken {
        playbackSpeedLoadRequestID &+= 1
        return PlaybackSpeedLoadToken(
            feedURL: currentEpisode?.podcast?.feed,
            requestID: playbackSpeedLoadRequestID,
            selectionRevision: playbackSpeedSelectionRevision
        )
    }

    private func loadPlayBackSpeed() {
        let token = beginPlaybackSpeedLoad()
        Task { [weak self] in
            await self?.loadPlaybackSpeed(using: token)
        }
    }

    private func loadPlaybackSpeed(using token: PlaybackSpeedLoadToken) async {
        // A missing settings actor is not evidence that the user prefers 1.0×.
        guard let settingsActor = await settingsActor else { return }
        applySavedPlaybackSpeed(await settingsActor.getPlaybackSpeed(for: token.feedURL), using: token)
    }

    private func applySavedPlaybackSpeed(_ savedRate: Float, using token: PlaybackSpeedLoadToken) {
        guard savedRate.isFinite, savedRate > 0,
              token.isCurrent(
                feedURL: currentEpisode?.podcast?.feed,
                requestID: playbackSpeedLoadRequestID,
                selectionRevision: playbackSpeedSelectionRevision
              ), savedRate != playbackRate else { return }

        // Reading a stored preference must not write it back, and a delayed read
        // must not undo a new selection made while the fetch was in flight.
        applyingSavedPlaybackSpeed = true
        playbackRate = savedRate
        applyingSavedPlaybackSpeed = false
    }

    func loadSkipDurations() {
        Task {
            let podcastFeed = currentEpisode?.podcast?.feed
            applySkipSettings(await settingsActor?.effectiveSettings(for: podcastFeed))
        }
    }

    private func applySkipSettings(_ settings: EffectivePodcastSettings?) {
        skipForwardStep = settings.flatMap { SkipSteps(rawValue: $0.skipForward) } ?? .thirty
        skipBackStep = settings.flatMap { SkipSteps(rawValue: $0.skipBack) } ?? .fifteen
        skipForwardBehavior = settings?.skipForwardBehavior ?? .seconds
        skipBackBehavior = settings?.skipBackBehavior ?? .seconds
        RemoteCommandCenter.shared.updateSkipIntervals()
    }

    private func loadPlaybackAudioProcessingSettings() async {
        let settings = await playbackAudioProcessingSettings(for: currentEpisode?.podcast?.feed)
        applyPlaybackAudioProcessingSettings(settings)
    }

    private func playbackAudioProcessingSettings(for podcastFeed: URL?) async -> PlaybackAudioProcessingSettings {
        playbackAudioProcessingSettings(from: await settingsActor?.effectiveSettings(for: podcastFeed))
    }

    private func playbackAudioProcessingSettings(from settings: EffectivePodcastSettings?) -> PlaybackAudioProcessingSettings {
        PlaybackAudioProcessingSettings(
            reduceSilenceGapsEnabled: settings?.reduceSilenceGapsEnabled ?? false,
            silenceGapReductionLevel: settings.flatMap {
                SilenceGapReductionLevel(rawValue: $0.silenceGapReductionLevelRawValue)
            } ?? .low,
            voiceEnhancementEnabled: settings?.voiceEnhancementEnabled ?? false,
            equalizerPreset: settings.flatMap {
                EqualizerPreset(rawValue: $0.equalizerPresetRawValue)
            } ?? .flat
        )
    }

    private func applyPlaybackAudioProcessingSettings(_ settings: PlaybackAudioProcessingSettings) {
        reduceSilenceGapsEnabled = settings.reduceSilenceGapsEnabled
        silenceGapReductionLevel = settings.silenceGapReductionLevel
        voiceEnhancementEnabled = settings.voiceEnhancementEnabled
        equalizerPreset = settings.equalizerPreset
    }

    @discardableResult
    private func loadPlaybackTrimSettings(
        for podcastFeed: URL? = nil,
        applyToCurrentPlayback: Bool,
        preloaded: EffectivePodcastSettings? = nil
    ) async -> PodcastPlaybackTrim {
        let resolvedFeed = podcastFeed ?? currentEpisode?.podcast?.feed
        var settings = preloaded
        if settings == nil {
            settings = await settingsActor?.effectiveSettings(for: resolvedFeed)
        }
        let trim = settings.map {
            PodcastPlaybackTrim(introSkipSeconds: Double($0.cutFront), outroSkipSeconds: Double($0.cutEnd))
        } ?? PodcastPlaybackTrim()
        introSkipSeconds = trim.introSkipSeconds
        outroSkipSeconds = trim.outroSkipSeconds
        configureOutroBoundaryObserver()

        guard applyToCurrentPlayback,
              isInSharedListeningSession == false,
              currentPlaybackSource != .liveRemote,
              currentEpisode != nil else {
            return trim
        }

        if playPosition < trim.introSkipSeconds {
            await jumpTo(time: trim.introSkipSeconds, protectLargeSeek: false)
        }
        _ = finishAtOutroIfNeeded(position: playPosition, source: "settings_change")
        return trim
    }

    private func currentPlaybackDuration() -> TimeInterval? {
        PlaybackTrimPolicy.validatedDuration(
            itemDuration: engine.currentItemDuration(),
            expectedDuration: currentEpisode?.duration
        )
    }

    private func configureOutroBoundaryObserver() {
        let boundary = PlaybackTrimPolicy.outroBoundary(
            duration: currentPlaybackDuration(),
            outroSkipSeconds: outroSkipSeconds
        )
        let boundaryTime = boundary.map {
            CMTime(seconds: $0, preferredTimescale: 600)
        }

        engine.setOutroBoundaryTimeObserver(at: boundaryTime) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let position = self.sanitizedPosition(self.engine.currentTime())
                _ = self.finishAtOutroIfNeeded(position: position, source: "outro_boundary")
            }
        }
    }

    @discardableResult
    private func finishAtOutroIfNeeded(position: TimeInterval, source: String) -> Bool {
        guard isInSharedListeningSession == false,
              currentPlaybackSource != .liveRemote,
              isPlaying,
              let duration = currentPlaybackDuration(),
              PlaybackTrimPolicy.hasReachedOutro(
                position: position,
                duration: duration,
                outroSkipSeconds: outroSkipSeconds
              ) else {
            return false
        }

        engine.pause()
        playPosition = duration
        updateEpisodeProgress(to: duration)
        updateNowPlayingInfo()
        AppDiagnostics.log("Skipping podcast outro (\(source)): \(outroSkipSeconds) seconds")
        handlePlaybackFinished()
        return true
    }

    private func accumulateSilenceGapTimeSaved(upTo date: Date = Date(), normalRate: Float? = nil) {
        guard let startedAt = silenceGapReductionStartedAt else { return }
        let elapsed = date.timeIntervalSince(startedAt)
        let baseRate = max(Double(normalRate ?? playbackRate), 0)
        let reducedRate = Double(
            AudioSilenceGapDetector.silenceReducedRate(
                for: Float(baseRate),
                level: silenceGapReductionLevel
            )
        )

        if elapsed.isFinite, elapsed > 0, baseRate > 0, reducedRate > baseRate {
            pendingSilenceGapTimeSavedSeconds += elapsed * ((reducedRate / baseRate) - 1)
        }
        silenceGapReductionStartedAt = date
    }

    private func startSilenceGapTimeSavedMeasurement() {
        guard silenceGapReductionStartedAt == nil else { return }
        silenceGapReductionStartedAt = Date()
    }

    private func stopSilenceGapTimeSavedMeasurement() {
        accumulateSilenceGapTimeSaved()
        silenceGapReductionStartedAt = nil
    }

    @discardableResult
    private func advancePlaybackLoadGeneration() -> UInt64 {
        playbackLoadGeneration &+= 1
        return playbackLoadGeneration
    }

    private func isCurrentPlaybackLoad(
        _ generation: UInt64,
        episodeURL: URL,
        item: AVPlayerItem
    ) -> Bool {
        playbackLoadGeneration == generation &&
        currentEpisodeURL == episodeURL &&
        videoPlayer.currentItem === item
    }

    private func resetPlaybackAudioProcessing(for item: AVPlayerItem? = nil) async {
        resetSilenceGapReduction(updateEngine: false)
        await flushSilenceGapTimeSaved()
#if !os(watchOS)
        currentAudioPlaybackProcessor = nil
        audioProcessedItem = nil
        item?.audioMix = nil
#endif
    }

    private func flushSilenceGapTimeSaved() async {
        if silenceGapReductionActive {
            accumulateSilenceGapTimeSaved()
        }

        let savedSeconds = pendingSilenceGapTimeSavedSeconds
        pendingSilenceGapTimeSavedSeconds = 0

        guard savedSeconds.isFinite, savedSeconds > 0 else { return }
        await playSessionTracker?.recordSilenceGapTimeSaved(savedSeconds)
    }

    private func resetSilenceGapReduction(updateEngine: Bool = true) {
        guard silenceGapReductionActive else { return }
        stopSilenceGapTimeSavedMeasurement()
        silenceGapReductionActive = false
        guard updateEngine, isPlaying else { return }
        engine.adjustRateWhilePlaying(playbackRate)
        Task { [weak self] in
            await self?.flushSilenceGapTimeSaved()
        }
    }

    private func setSilenceGapReductionActive(_ isActive: Bool) {
        guard reduceSilenceGapsEnabled,
              isInSharedListeningSession == false,
              currentEpisode != nil,
              currentPlaybackSource != .liveRemote,
              currentPlaybackUsesAlternateMedia == false,
              currentPlaybackIsVideo == false else {
            resetSilenceGapReduction()
            return
        }

        guard silenceGapReductionActive != isActive else { return }
        if isActive {
            startSilenceGapTimeSavedMeasurement()
        } else {
            stopSilenceGapTimeSavedMeasurement()
        }
        silenceGapReductionActive = isActive
        guard isPlaying else { return }

        // Speech follows the end of a pause, so nothing may delay this.
        engine.adjustRateWhilePlaying(
            isActive
                ? AudioSilenceGapDetector.silenceReducedRate(for: playbackRate, level: silenceGapReductionLevel)
                : playbackRate
        )

        // Pausing, stopping and changing episodes save the rest. Saving after
        // every shortened pause would write to the library every few seconds.
        if isActive == false, pendingSilenceGapTimeSavedSeconds >= 15 {
            Task { [weak self] in
                await self?.flushSilenceGapTimeSaved()
            }
        }
    }

    private func configurePlaybackAudioProcessing(
        for item: AVPlayerItem,
        shouldApply: () -> Bool = { true }
    ) async {
        guard shouldApply() else { return }
#if !os(watchOS)
        let settings = AudioPlaybackProcessor.Settings(
            reduceSilenceGapsEnabled: reduceSilenceGapsEnabled,
            silenceGapReductionLevel: silenceGapReductionLevel,
            voiceEnhancementEnabled: voiceEnhancementEnabled,
            equalizerPreset: equalizerPreset
        )
        let shouldProcess = currentPlaybackSource != .liveRemote
            && currentPlaybackUsesAlternateMedia == false
            && currentPlaybackIsVideo == false
            && settings.requiresProcessing

        // Replacing the audio mix is audible, so adjust the installed one.
        if shouldProcess, let currentAudioPlaybackProcessor, audioProcessedItem === item {
            if reduceSilenceGapsEnabled == false { resetSilenceGapReduction() }
            currentAudioPlaybackProcessor.update(settings: settings)
            return
        }
#endif
        // Return to normal speed first if this happens during a shortened pause.
        resetSilenceGapReduction()
        await resetPlaybackAudioProcessing(for: item)
#if !os(watchOS)
        guard shouldApply(), shouldProcess else { return }

        guard let audioTrack = try? await item.asset.loadTracks(withMediaType: .audio).first else {
            return
        }
        guard shouldApply() else { return }

        let processor = AudioPlaybackProcessor(settings: settings) { [weak self, weak item] isReducing in
            // Ignore a late report from an episode that is no longer playing.
            guard let self, let item, audioProcessedItem === item else { return }
            setSilenceGapReductionActive(isReducing)
        }

        guard let tap = processor.makeTap() else { return }

        let parameters = AVMutableAudioMixInputParameters(track: audioTrack)
        parameters.audioTapProcessor = tap

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = [parameters]
        audioProcessedItem = item
        currentAudioPlaybackProcessor = processor
        item.audioMix = audioMix
#endif
    }

    private func schedulePlaybackAudioProcessing(
        for item: AVPlayerItem,
        episodeURL: URL,
        generation: UInt64,
        preloaded: EffectivePodcastSettings? = nil
    ) {
        let podcastFeed = currentEpisode?.podcast?.feed
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            guard isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item) else {
                return
            }
            let settings = if let preloaded {
                playbackAudioProcessingSettings(from: preloaded)
            } else {
                await playbackAudioProcessingSettings(for: podcastFeed)
            }
            guard isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item) else {
                return
            }
            applyPlaybackAudioProcessingSettings(settings)
            await configurePlaybackAudioProcessing(for: item) { [weak self] in
                guard let self else { return false }
                return isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item)
            }
        }
    }
    
    func fetchEpisode(with url: URL?) async -> Episode? {
        do {
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.url == url })
            return try  ModelContainerManager.shared.preparedContainer?.mainContext.fetch(descriptor).first
        } catch {
            return nil
        }
    }

    private func updateChapters() {
        guard let currentEpisode else {
            chapters = []
            chapterTimeline = []
            chapterSkipPlan = ChapterSkipPlan(entries: [])
            currentChapter = nil
            currentChapterSegment = nil
            nextChapter = nil
            nextChapterSegment = nil
            configureChapterBoundaryObserver()
            return
        }

        chapterTimeline = currentEpisode.chapterTimelineForPlayback(
            mediaVariantID: currentPlaybackVariantID,
            includeDetectedAdvertisements: adDetectionEnabled
        )
        chapters = currentEpisode.chaptersForPlayback(
            mediaVariantID: currentPlaybackVariantID,
            includeDetectedAdvertisements: adDetectionEnabled
        )
        NotificationCenter.default.post(name: .playerChapterDataDidChange, object: nil)
        rebuildChapterSkipPlan()
        configureChapterBoundaryObserver()
        RemoteCommandCenter.shared.updateSkipIntervals()
    }

    func refreshChaptersAfterTranscriptGapUpdate(for episodeURL: URL) {
        guard currentEpisodeURL == episodeURL else { return }
        updateChapters()
        if automaticallySkipTranscriptGapChaptersEnabled, isPlaying {
            Task { await skipOverChapters() }
        }
    }

    private func configureChapterBoundaryObserver() {
        let playbackGeneration = self.playbackLoadGeneration
        let chapterStartTimes = chapterSkipPlan.boundaryTimes
            .sorted()
            .reduce(into: [TimeInterval]()) { result, time in
                guard result.last.map({ abs($0 - time) > 0.1 }) ?? true else { return }
                result.append(time)
            }
            .filter { $0 > 0 }
            .map { CMTime(seconds: $0, preferredTimescale: 600) }

        Task { [weak self] in
            guard let self else { return }
            self.engine.setBoundaryTimeObserver(at: chapterStartTimes) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackLoadGeneration == playbackGeneration else { return }
                    await self.handleChapterBoundary()
                }
            }
        }
    }

    private func rebuildChapterSkipPlan() {
        let playableDuration = currentPlaybackDuration()
        chapterSkipPlan = ChapterSkipPlan(entries: chapterTimeline.compactMap { segment in
            guard segment.start.isFinite, segment.start >= 0 else { return nil }
            let boundedEnd = segment.end.flatMap { end in
                guard let playableDuration,
                      playableDuration.isFinite,
                      playableDuration > 0 else {
                    return end
                }
                return min(max(end, segment.start), playableDuration)
            }
            return ChapterSkipPlan.Entry(
                id: segment.sourceMarkerID,
                start: segment.start,
                shouldPlay: segment.shouldPlay,
                endTime: boundedEnd,
                isTranscriptGap: segment.isTranscriptGap
                    && segment.sourceMarker?.allowsAutomaticTranscriptGapSkip == true,
                isDerived: segment.isAdvertisement || segment.isTranscriptGap
            )
        }, automaticallySkipTranscriptGaps: automaticallySkipTranscriptGapChaptersEnabled)
    }

    /// Makes sure the current episode's advertisement chapters exist for the file
    /// being played. The analysis itself happens once per file in `EpisodeAdDetection`.
    private func configureAdvertisementDetection(
        for episode: Episode,
        episodeURL: URL
    ) async {
        let playbackGeneration = playbackLoadGeneration
        let enabled = await settingsActor?.getAdvertisementDetectionEnabled(
            for: episode.podcast?.feed
        ) ?? false
        guard playbackGeneration == playbackLoadGeneration, currentEpisodeURL == episodeURL else { return }
        if adDetectionEnabled != enabled {
            adDetectionEnabled = enabled
            updateChapters()
        }

        guard let container = ModelContainerManager.shared.preparedContainer else { return }
        guard enabled else {
            adDetectionTask?.cancel()
            adDetectionTask = nil
            if await EpisodeActor(modelContainer: container)
                .removeDetectedAdvertisementChapters(for: episodeURL),
               currentEpisodeURL == episodeURL {
                updateChapters()
            }
            return
        }

        guard currentPlaybackSource == .local,
              currentPlaybackUsesAlternateMedia == false,
              currentPlaybackIsVideo == false else { return }
        if adDetectionTask != nil, adDetectionPlaybackGeneration == playbackGeneration { return }

        adDetectionTask?.cancel()
        adDetectionPlaybackGeneration = playbackGeneration
        adDetectionTask = Task(priority: .utility) { [weak self] in
            let didChange = await EpisodeAdDetection.shared.run(
                episodeURL: episodeURL,
                modelContainer: container
            )
            guard let self, Task.isCancelled == false else { return }
            if self.adDetectionPlaybackGeneration == playbackGeneration {
                self.adDetectionTask = nil
            }
            guard didChange, self.currentEpisodeURL == episodeURL else { return }
            self.updateChapters()
            await self.reapplyAdvertisementChapterSkipRules()
            self.updateChapters()
        }
    }

    private func reloadAdvertisementDetection() async {
        guard let episode = currentEpisode, let episodeURL = currentEpisodeURL else {
            withdrawAdvertisementEvidence()
            return
        }
        await configureAdvertisementDetection(for: episode, episodeURL: episodeURL)
    }

    /// Chapter lists can be opened for an episode that is not currently
    /// playing. Resolve its effective podcast setting without coupling the
    /// list to the player's active episode or automatic-skip state.
    func detectedAdvertisementsEnabled(for episode: Episode) async -> Bool {
        await settingsActor?.getAdvertisementDetectionEnabled(
            for: episode.podcast?.feed
        ) ?? false
    }

    /// Stops analysis for the item that is going away. Its chapters are bound to
    /// their media file and need no withdrawal.
    private func withdrawAdvertisementEvidence() {
        adDetectionTask?.cancel()
        adDetectionTask = nil
        adDetectionPlaybackGeneration = nil
    }

    /// Reapply the existing effective keyword policy to derived ad markers.
    /// IDs changed by the policy are tracked only for this loaded variant so a
    /// later rule removal can restore the marker without overwriting an
    /// explicit manual choice made in the current session.
    private func reapplyAdvertisementChapterSkipRules() async {
        guard let episode = currentEpisode else { return }
        let derivedAds = (episode.chapters ?? []).filter(\.isAdvertisementMarker)
        guard derivedAds.isEmpty == false else { return }

        let trackedIDs = ruleDerivedAdvertisementChapterIDs
        var didChange = false
        for marker in derivedAds {
            guard let id = marker.uuid, trackedIDs.contains(id), marker.shouldPlay == false else {
                continue
            }
            marker.shouldPlay = true
            didChange = true
        }

        let rules = await settingsActor?.getChapterSkipKeywords(for: episode.podcast?.feed) ?? []
        let wasPlayable = Dictionary(uniqueKeysWithValues: derivedAds.compactMap { marker in
            marker.uuid.map { ($0, marker.shouldPlay) }
        })
        _ = ChapterSkipKeywordPolicy.apply(rules, to: episode.chapters ?? [])
        for marker in derivedAds {
            guard let id = marker.uuid else { continue }
            if wasPlayable[id] == true, marker.shouldPlay == false {
                ruleDerivedAdvertisementChapterIDs.insert(id)
            } else if marker.shouldPlay {
                ruleDerivedAdvertisementChapterIDs.remove(id)
            }
        }

        if didChange || derivedAds.contains(where: { marker in
            guard let id = marker.uuid else { return false }
            return wasPlayable[id] == true && marker.shouldPlay == false
        }) {
            episode.refresh.toggle()
            ModelContainerManager.shared.preparedContainer?.mainContext.saveIfNeeded()
        }
    }

    var currentAdvertisement: ChapterTimelineSegment? {
        guard adDetectionEnabled else { return nil }
        let position = playPosition
        return chapterTimeline.first { segment in
            guard segment.isAdvertisement, let end = segment.end else { return false }
            return position >= segment.start && position < end
        }
    }

    var canSkipCurrentAdvertisement: Bool {
        currentAdvertisement != nil
    }

    func skipCurrentAdvertisement() async {
        guard let end = currentAdvertisement?.end, end > playPosition else { return }
        AppDiagnostics.log("manual ad skip from=\(playPosition) to=\(end)")
        if let target = stopAfterChapterTarget,
           stopAfterChapterEpisodeURL == currentEpisodeURL,
           end >= target - 0.2 {
            finishChapterSleepTimer(at: target)
            return
        }
        await jumpTo(time: end, protectLargeSeek: false)
    }

    private func handleChapterBoundary() async {
        guard currentPlaybackSource != .liveRemote else { return }

        let currentTime = sanitizedPosition(engine.currentTime())
        playPosition = chapterEvaluationPosition(for: currentTime, snappingToUpcomingBoundary: true)

        if chapters?.isEmpty == false {
            _ = updateCurrentChapter()
            updateChapterProgress()
        }
        await skipOverChapters()
    }
    
    private func updateCurrentChapter() -> Bool {
        guard chapterTimeline.isEmpty == false else {
            currentChapter = nil
            currentChapterSegment = nil
            nextChapter = nil
            nextChapterSegment = nil
            chapterProgress = nil
            return false
        }

        let playingSegment = chapterTimeline.last(where: { $0.start <= playPosition })
        let upcomingSegment = chapterTimeline.first(where: { $0.start > playPosition })
        let playingChapter = playingSegment?.sourceMarker

        guard currentChapterSegment?.id != playingSegment?.id else {
            nextChapterSegment = upcomingSegment
            nextChapter = upcomingSegment?.sourceMarker
            updateChapterProgress()
            return false
        }

        if let currentChapter, let currentChapterSegment {
            let progressAtBoundary = chapterProgress(for: currentChapterSegment, at: playPosition)
            let progressToSave = max(chapterProgress ?? 0.0, progressAtBoundary)
            saveChapterProgress(chapter: currentChapter, progress: progressToSave)
        }

        currentChapterSegment = playingSegment
        currentChapter = playingChapter
        nextChapterSegment = upcomingSegment
        nextChapter = upcomingSegment?.sourceMarker
        chapterProgress = 0.0
        updateChapterProgress()
        return true
    }

    private func chapterEvaluationPosition(
        for position: Double,
        snappingToUpcomingBoundary: Bool
    ) -> Double {
        guard snappingToUpcomingBoundary,
              chapterTimeline.isEmpty == false,
              let upcomingStart = chapterTimeline
                .map(\.start)
                .filter({ $0 > position && $0 - position <= chapterBoundaryTolerance })
                .min() else {
            return position
        }

        return upcomingStart
    }
    
    private func updateChapterProgress(){
        guard let currentChapterSegment else { return }
        chapterProgress = chapterProgress(for: currentChapterSegment, at: playPosition)
    }
    
    private func saveChapterProgress(chapter: Marker, progress: Double){
        let clampedProgress = clampedProgress(progress)
        chapter.progress = clampedProgress
        cacheCurrentPlaybackState(chapterID: chapter.uuid, chapterProgress: clampedProgress)

        guard let chapterID = chapter.uuid else { return }
        Task {
            await chapterActor?.setChapterProgress(clampedProgress, for: chapterID)
        }
    }

    private func sanitizedPosition(_ value: Double?) -> Double {
        guard let value,
              value.isFinite else {
            return 0
        }

        return max(0, value)
    }

    private func clampedProgress(_ value: Double?) -> Double {
        guard let value,
              value.isFinite else {
            return 0
        }

        return min(max(value, 0), 1)
    }

    private func chapterProgress(for segment: ChapterTimelineSegment, at position: Double) -> Double {
        let chapterStart = segment.start
        let chapterEnd = segment.end
            ?? chapterTimeline
                .map(\.start)
                .filter { $0 > chapterStart }
                .min()
            ?? currentEpisode?.duration
            ?? chapterStart
        guard chapterEnd > chapterStart else { return 0 }

        let clampedPosition = min(max(position, chapterStart), chapterEnd)
        return clampedProgress((clampedPosition - chapterStart) / (chapterEnd - chapterStart))
    }

    private func resolvedResumePosition(
        explicitTime: Double?,
        episodeDuration: Double?,
        persistedPosition: Double?,
        persistedMaxPosition: Double?,
        metadataPosition: Double?,
        metadataMaxPosition: Double?,
        inMemoryPosition: Double?,
        completionDate: Date? = nil,
        explicitlyReplayed: Bool = false
    ) -> Double {
        if let explicitTime {
            AppDiagnostics.log("Time provided when calling the playEpisode function: \(explicitTime)")
            return sanitizedPosition(explicitTime)
        }

        let persistedCandidate = sanitizedPosition(persistedPosition)
        let metadataCandidate = sanitizedPosition(metadataPosition)
        let inMemoryCandidate = sanitizedPosition(inMemoryPosition)
        var candidate = max(persistedCandidate, metadataCandidate, inMemoryCandidate)

        if candidate <= 0 {
            let maxFallback = max(
                sanitizedPosition(persistedMaxPosition),
                sanitizedPosition(metadataMaxPosition)
            )

            if maxFallback > 0 {
                AppDiagnostics.log("using max position as resume fallback: \(maxFallback)")
                candidate = maxFallback
            }
        }

        if candidate > 0 {
            AppDiagnostics.log("jump to last position: \(candidate)")
        } else {
            AppDiagnostics.log("no persisted position - jump to beginning")
        }
        let resolved = PlaybackTrimPolicy.resolvedResumePosition(
            candidate: candidate,
            duration: episodeDuration,
            completionDate: completionDate,
            explicitlyReplayed: explicitlyReplayed
        )
        AppDiagnostics.log(
            "resume position selected: \(resolved), completed=\(completionDate != nil), explicitReplay=\(explicitlyReplayed)"
        )
        return resolved
    }

    private func cachedPlaybackProgress(for episodeURL: URL) -> CachedPlaybackProgress? {
        PlaybackProgressDefaultsStore.cachedProgress(for: episodeURL)
    }

    private func cacheCurrentPlaybackState(
        chapterID: UUID? = nil,
        chapterProgress explicitChapterProgress: Double? = nil
    ) {
        guard isPreviewingPlaybackContinuation == false, let currentEpisodeURL else { return }
        guard currentPlaybackSource != .liveRemote else { return }

        let currentPlayPosition = sanitizedPosition(playPosition)
        let currentMaxPosition = max(
            sanitizedPosition(currentEpisode?.metaData?.maxPlayposition),
            currentPlayPosition
        )
        let resolvedChapterID = chapterID ?? currentChapter?.uuid
        let resolvedChapterProgress = (explicitChapterProgress ?? chapterProgress).map(clampedProgress)

        PlaybackProgressDefaultsStore.update(
            episodeURL: currentEpisodeURL,
            playPosition: currentPlayPosition,
            maxPlayPosition: currentMaxPosition,
            chapterID: resolvedChapterID,
            chapterProgress: resolvedChapterProgress
        )
    }

    private func reconcileCachedPlaybackProgress() async {
        let cachedProgress = PlaybackProgressDefaultsStore.allCachedProgress()
        guard cachedProgress.isEmpty == false else { return }

        for (episodeURLString, cached) in cachedProgress {
            guard let episodeURL = URL(string: episodeURLString) else { continue }
            // The loaded episode's state belongs to the live player now; its
            // entry is persisted and cleared by the normal save path instead.
            guard episodeURL != currentEpisodeURL else { continue }
            let didPersist = await episodeActor?.applyCachedPlaybackProgress(
                episodeURL: episodeURL,
                playPosition: sanitizedPosition(cached.playPosition),
                maxPlayPosition: sanitizedPosition(cached.maxPlayPosition),
                chapterProgresses: cached.chapterProgresses.mapValues(clampedProgress)
            ) ?? false
            if didPersist {
                PlaybackProgressDefaultsStore.removeProgress(for: episodeURL)
            }
        }
    }

    func saveCurrentPlaybackState(force: Bool = false) async {
        guard isPreviewingPlaybackContinuation == false, let currentEpisodeURL else { return }
        guard currentPlaybackSource != .liveRemote else { return }

        cacheCurrentPlaybackState()
        guard ModelContainerManager.shared.mayStartCloudKitBackedStoreWrite else {
            CrashBreadcrumbs.shared.record(
                "player_playback_state_store_write_skipped",
                details: "reason=store_write_gate"
            )
            // Pausing from the lock screen lands here. The outbox write touches
            // no SQLite, and it keeps other devices from waiting until the next
            // pause on this one.
            await enqueueCurrentEpisodeStateForLaterPublish()
            await publishPlaybackSessionIfChanged()
            return
        }
        let currentPlayPosition = sanitizedPosition(playPosition)
        let currentChapterProgress = chapterProgress
        let currentChapterID = currentChapter?.uuid
        let currentMaxPosition = max(
            sanitizedPosition(currentEpisode?.metaData?.maxPlayposition),
            currentPlayPosition
        )
        var chapterProgresses = cachedPlaybackProgress(for: currentEpisodeURL)?.chapterProgresses ?? [:]
        if let currentChapterID, let currentChapterProgress {
            chapterProgresses[currentChapterID.uuidString] = clampedProgress(currentChapterProgress)
        }

        let didPersist = await episodeActor?.applyCachedPlaybackProgress(
            episodeURL: currentEpisodeURL,
            playPosition: currentPlayPosition,
            maxPlayPosition: currentMaxPosition,
            chapterProgresses: chapterProgresses,
            lastPlayed: Date()
        ) ?? false

        if didPersist {
            PlaybackProgressDefaultsStore.removeProgress(for: currentEpisodeURL)
        }
        await publishPlaybackSessionIfChanged()
    }

    private func enqueueCurrentEpisodeStateForLaterPublish() async {
        guard StoreDevelopmentConfiguration.splitStoresEnabled,
              let episode = currentEpisode,
              let metadata = episode.metaData else { return }
        let position = sanitizedPosition(playPosition)
        let now = Date()
        let snapshot = StoreSplitEpisodeStateSnapshot(
            identity: episode.stableEpisodeIdentity,
            playPosition: position,
            maxPlayPosition: max(position, sanitizedPosition(metadata.maxPlayposition)),
            duration: episode.duration,
            isPlayed: metadata.completionDate != nil || metadata.isHistory == true,
            isArchived: metadata.isArchived == true || metadata.status == .archived,
            wasSkipped: metadata.wasSkipped,
            isSavedForLater: metadata.isSavedForLater,
            isFavorite: metadata.isFavorite,
            completedAt: metadata.completionDate,
            archivedAt: metadata.archivedAt,
            firstPlayedAt: metadata.firstListenDate,
            lastPlayedAt: now
        )
        let operation = StoreSplitPortableWriteOutbox.Operation.episodeState(snapshot, now)
        do {
            try await StoreSplitPortableWriteOutbox.shared.enqueue(operation)
        } catch {
            CrashBreadcrumbs.shared.record("store_split_portable_write_retry_enqueue_failed")
            _ = PortableWriteFailureMonitor.shared.reportFailure(operation: operation, error: error)
        }
    }

    /// Publishes only real changes. Saves also run on idle lifecycle events, and
    /// stamping those as new would pull other devices back to a stale session.
    private func publishPlaybackSessionIfChanged() async {
        guard StoreDevelopmentConfiguration.splitStoresEnabled,
              isPreviewingPlaybackContinuation == false,
              currentPlaybackSource != .liveRemote,
              currentPlaybackUsesAlternateMedia == false,
              let episode = currentEpisode,
              let episodeURL = currentEpisodeURL else { return }
        let position = sanitizedPosition(playPosition)
        if let lastPublishedPlaybackSession,
           lastPublishedPlaybackSession.url == episodeURL,
           lastPublishedPlaybackSession.isPlaying == isPlaying,
           abs(lastPublishedPlaybackSession.position - position) < 2 {
            PortableWriteCounters.record(.playbackSessionPublishSkipped, outcome: .noOp)
            return
        }
        lastPublishedPlaybackSession = (episodeURL, position, isPlaying)
        publishPlaybackBeacon(at: position)
        let now = Date()
        let previousHandledThrough = PlaybackSessionSyncPolicy.handledThrough
        PlaybackSessionSyncPolicy.handledThrough = now
        let snapshot = PlaybackSessionSnapshot(
            identity: episode.stableEpisodeIdentity,
            episodeURL: episodeURL.absoluteString,
            position: position,
            isPlaying: isPlaying
        )
        if ModelContainerManager.shared.mayStartCloudKitBackedStoreWrite,
           let container = ModelContainerManager.shared.preparedUserStateContainer {
            do {
                let outcome = try await PlaybackSessionSyncWriter(modelContainer: container).upsert(snapshot, at: now)
                // An equivalent republish (e.g. the first save after relaunch)
                // published nothing, so it must not hide a newer remote session.
                if outcome == .unchanged || outcome == .stale,
                   PlaybackSessionSyncPolicy.handledThrough == now {
                    PlaybackSessionSyncPolicy.handledThrough = previousHandledThrough
                }
                return
            } catch {
                CrashBreadcrumbs.shared.record("playback_session_write_failed")
            }
        }
        // A lost session is replaced by the next one, so no fallback is needed.
        try? await StoreSplitPortableWriteOutbox.shared.enqueue(.playbackSession(snapshot, now))
    }

    /// Hands the current position to iCloud without touching a database, so it
    /// also works right before iOS suspends a paused player.
    private func publishPlaybackBeacon(at position: Double) {
        guard StoreDevelopmentConfiguration.splitStoresEnabled,
              isPreviewingPlaybackContinuation == false,
              currentPlaybackSource != .liveRemote,
              currentPlaybackUsesAlternateMedia == false,
              DeleteAllDataService.hasPendingLocalReset == false,
              let episode = currentEpisode,
              let episodeURL = currentEpisodeURL else { return }
        let identity = episode.stableEpisodeIdentity
        // An idle save repeats the session. A new date would make it look newer
        // than what another device did in the meantime.
        if let own = PlaybackSessionBeaconStore.own,
           own.episodeKey == identity.key,
           own.isPlaying == isPlaying,
           abs(own.position - position) < 1 { return }
        let seenThrough = [PlaybackSessionSyncPolicy.seenThrough, lastFollowedRemotePlaybackAt].compactMap { $0 }.max()
        PlaybackSessionSyncPolicy.seenThrough = seenThrough
        let accessKind = episode.podcast?.metaData?.accessKindRawValue
        PlaybackSessionBeaconStore.publish(
            PlaybackSessionBeacon(
                resetGeneration: DeleteAllDataService.appliedGeneration,
                feedURL: identity.feedURL,
                episodeID: identity.episodeID,
                episodeURL: episodeURL.absoluteString,
                position: position,
                isPlaying: isPlaying,
                updatedAt: Date(),
                knownThrough: seenThrough
            ),
            isPrivate: episodeURL.isLikelyPrivatePodcastURL
                || episode.podcast?.feed?.isLikelyPrivatePodcastURL == true
                || (accessKind != nil && accessKind != PodcastAccessKind.publicFeed.rawValue)
        )
    }

    /// Every other device's last session, newest first.
    private func remotePlaybackSessions() async -> [RemotePlaybackSession] {
        let beacons = PlaybackSessionBeaconStore.others()
        let deviceID = ListeningDeviceIdentity.current().id
        guard let userState = ModelContainerManager.shared.preparedUserStateContainer else {
            return PlaybackPositionPolicy.merged(rows: [:], beacons: beacons)
        }
        return await Task.detached(priority: .userInitiated) {
            PlaybackPositionPolicy.merged(
                rows: PlaybackSessionSyncPolicy.remoteSessions(in: userState, excludingDeviceID: deviceID),
                beacons: beacons
            )
        }.value
    }

    /// The session of another device that `episode` should continue from.
    /// Nil keeps `position`.
    private func remoteContinuation(
        for episode: Episode,
        at position: Double,
        in sessions: [RemotePlaybackSession]
    ) -> RemotePlaybackSession? {
        guard episode.metaData?.completionDate == nil else { return nil }
        let key = episode.stableEpisodeIdentityKey
        let own = PlaybackSessionBeaconStore.own.flatMap { $0.episodeKey == key ? $0.updatedAt : nil }
        return PlaybackPositionPolicy.continuation(
            from: sessions.filter {
                $0.episodeKey == key
                    && PlaybackSessionSyncPolicy.continuationPosition($0.position, duration: episode.duration) != nil
            },
            local: .init(
                position: position,
                updatedAt: own ?? episode.metaData?.lastPlayed ?? .distantPast,
                knownThrough: [PlaybackSessionSyncPolicy.seenThrough, lastFollowedRemotePlaybackAt]
                    .compactMap { $0 }.max()
            )
        )
    }

    private func noteRemoteSessionsConsidered(_ sessions: [RemotePlaybackSession], for episode: Episode) {
        let key = episode.stableEpisodeIdentityKey
        lastFollowedRemotePlaybackAt = (sessions.filter { $0.episodeKey == key }.map(\.updatedAt)
            + [lastFollowedRemotePlaybackAt].compactMap { $0 }).max()
    }

    /// Playback can start before iCloud delivers what another device did last.
    /// Moves on to that position shortly after the start, with the usual undo.
    private func catchUpWithRemotePlaybackIfNeeded() async {
        func isEligible() -> Bool {
            isPlaying
                && remoteCatchUpDeadline.map { $0 > .now } == true
                && ordinaryEpisodeLoadRequest == nil
                && isInSharedListeningSession == false
                && currentPlaybackSource != .liveRemote
                && currentPlaybackUsesAlternateMedia == false
        }
        guard isEligible(), let episode = currentEpisode else { return }
        let action = localPlaybackActionGeneration
        let sessions = await remotePlaybackSessions()
        guard isEligible(),
              action == localPlaybackActionGeneration,
              currentEpisode === episode,
              let session = remoteContinuation(for: episode, at: playPosition, in: sessions) else { return }
        noteRemoteSessionsConsidered(sessions, for: episode)
        await jumpTo(time: session.position)
        await publishPlaybackSessionIfChanged()
    }

    private func observeRemotePlaybackSessions() {
        remoteSessionObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.followRemotePlaybackSessionIfNeeded() }
        }
    }

#if os(iOS) || os(macOS) || os(visionOS)
    func hasAcceptedPlaybackHandoff(id: UUID) -> Bool {
        acceptedPlaybackHandoffIDs.contains(id)
    }

    func beginPlaybackHandoff(id: UUID) -> PlaybackContinuationRequest? {
        guard !hasAcceptedPlaybackHandoff(id: id),
              isPlaying == false, engine.isPlaying() == false, engine.isActivatingPlayback == false,
              isInSharedListeningSession == false, currentPlaybackSource != .liveRemote else { return nil }
        acceptedPlaybackHandoffIDs.append(id)
        if acceptedPlaybackHandoffIDs.count > 16 { acceptedPlaybackHandoffIDs.removeFirst() }
        pendingPlaybackHandoffID = id
        // An explicit continuation takes precedence over a remote session
        // that is still resolving asynchronously.
        localPlaybackActionGeneration &+= 1
        playbackHandoffRevision &+= 1
        return PlaybackContinuationRequest(
            episodeRequest: playEpisodeRequestGeneration,
            localAction: localPlaybackActionGeneration,
            container: ModelContainerManager.shared.preparedContainer.map(ObjectIdentifier.init),
            handoffID: id,
            resetGeneration: DeleteAllDataService.appliedGeneration
        )
    }

    func endPlaybackHandoff(id: UUID, prepared: Bool) {
        guard pendingPlaybackHandoffID == id else { return }
        pendingPlaybackHandoffID = nil
        if prepared { lastFollowedRemotePlaybackAt = .now }
        playbackHandoffRevision &+= 1
    }

    func makePlaybackHandoff() -> PlaybackHandoff? {
        guard currentPlaybackSource != .liveRemote,
              mediaSelection == .primary,
              pendingPlaybackHandoffID == nil,
              isInSharedListeningSession == false,
              isPreviewingPlaybackContinuation == false,
              ordinaryEpisodeLoadRequest == nil,
              isLoadingEpisodePosition == false,
              finishingEpisodeURL == nil,
              PlaybackProgressDefaultsStore.pendingCompletion() == nil,
              DeleteAllDataService.hasPendingLocalReset == false,
              DeleteAllDataService.hasPendingCloudReset == false,
              let episode = currentEpisode,
              episode.source == .feedDownload,
              episode.metaData?.completionDate == nil,
              let podcast = episode.podcast,
              let feed = podcast.feed,
              feed.isLikelyPrivatePodcastURL == false,
              let enclosure = episode.url,
              enclosure == activePlaybackEpisodeURL else { return nil }
        if let kind = podcast.metaData?.accessKindRawValue, kind != PodcastAccessKind.publicFeed.rawValue {
            return nil
        }
        let currentTime = engine.currentTime()
        guard let position = PlaybackSessionSyncPolicy.continuationPosition(
            currentTime, duration: currentPlaybackDuration()
        ), isPlaying || position > 0 || episode.metaData?.lastPlayed != nil else { return nil }
        return PlaybackHandoff(
            feedURL: feed, episodeID: episode.stableEpisodeIdentity.episodeID, mediaURL: enclosure, position: position
        )
    }
#endif

    /// Valid before the library opens. Accepting a Handoff already owns a
    /// process-wide request, and the next local playback action cancels it.
    func isPlaybackHandoffCurrent(_ request: PlaybackContinuationRequest) -> Bool {
        guard let handoffID = request.handoffID, pendingPlaybackHandoffID == handoffID else { return false }
        return request.localAction == localPlaybackActionGeneration
            && request.resetGeneration == DeleteAllDataService.appliedGeneration
    }

    /// Moves a paused player to what another device did more recently. Never
    /// starts audio, and leaves a playing device or a SharePlay session alone.
    func followRemotePlaybackSessionIfNeeded() async {
        guard pendingPlaybackHandoffID == nil else { return }
        if isFollowingRemoteSession {
            remotePlaybackFollowRequested = true
            return
        }
        guard StoreDevelopmentConfiguration.splitStoresEnabled else { return }
        if isPlaying {
            await catchUpWithRemotePlaybackIfNeeded()
            return
        }
        guard let request = playbackContinuationRequest(),
              let library = ModelContainerManager.shared.preparedContainer else { return }
        isFollowingRemoteSession = true
        defer {
            isFollowingRemoteSession = false
            if remotePlaybackFollowRequested {
                remotePlaybackFollowRequested = false
                Task { await followRemotePlaybackSessionIfNeeded() }
            }
        }

        let sessions = await remotePlaybackSessions()
        guard let newest = sessions.first,
              remotePlaybackFollowRequested == false,
              isPlaybackContinuationRequestCurrent(request) else { return }

        // The same episode is a question of position, not of which device was
        // used last: pressing play here at an outdated position is newer, too.
        if let episode = currentEpisode, episode.stableEpisodeIdentityKey == newest.episodeKey {
            guard let session = remoteContinuation(for: episode, at: playPosition, in: sessions) else {
                noteRemoteSessionsConsidered(sessions, for: episode)
                return
            }
            if await preparePlaybackContinuation(
                episodeID: episode.persistentModelID, position: session.position, request: request
            ) {
                noteRemoteSessionsConsidered(sessions, for: episode)
            }
            return
        }

        let session = newest
        guard PlaybackSessionSyncPolicy.shouldFollow(session, handledThrough: max(
            PlaybackSessionSyncPolicy.handledThrough ?? .distantPast,
            lastFollowedRemotePlaybackAt ?? .distantPast
        )) else { return }
        let resolvedEpisodeID = await Task.detached(priority: .userInitiated) {
            Result { try PlaybackSessionSyncPolicy.localEpisodeID(for: session, in: library) }
        }.value
        guard case .success(let episodeID) = resolvedEpisodeID,
              remotePlaybackFollowRequested == false,
              isPlaybackContinuationRequestCurrent(request),
              PlaybackSessionSyncPolicy.shouldFollow(session, handledThrough: PlaybackSessionSyncPolicy.handledThrough) else {
            return
        }
        guard let episodeID else {
            // The session stays eligible for the next library commit. During
            // first restore, request its feed while the rest of the library fills.
            if LibraryBootstrapMonitor.shared.phase.isRestoring,
               let feed = URL(string: session.feedURL), feed.host() != nil {
                Task {
                    await ModelContainerManager.shared.hydratePendingSubscriptions(
                        requestedFeeds: [feed],
                        requestedPriority: .currentEpisode,
                        reason: "current_playback"
                    )
                }
            }
            return
        }
        // The episode may have been played further here than on that device.
        var position = session.position
        if let episode: Episode = library.mainContext.existingModel(for: episodeID),
           let localPosition = episode.metaData?.playPosition, localPosition > 0 {
            position = remoteContinuation(for: episode, at: localPosition, in: sessions)?.position ?? localPosition
        }
        if await preparePlaybackContinuation(episodeID: episodeID, position: position, request: request) {
            lastFollowedRemotePlaybackAt = session.updatedAt
        }
    }

    /// Captures the local intent before a continuation resolves its episode.
    func playbackContinuationRequest() -> PlaybackContinuationRequest? {
        guard let library = ModelContainerManager.shared.preparedContainer else { return nil }
        let request = PlaybackContinuationRequest(
            episodeRequest: playEpisodeRequestGeneration,
            localAction: localPlaybackActionGeneration,
            container: ObjectIdentifier(library),
            handoffID: nil,
            resetGeneration: DeleteAllDataService.appliedGeneration
        )
        return isPlaybackContinuationRequestCurrent(request) ? request : nil
    }

    private func isPlaybackContinuationRequestCurrent(_ request: PlaybackContinuationRequest) -> Bool {
        guard Task.isCancelled == false,
              ordinaryEpisodeLoadRequest == nil,
              isLoadingEpisodePosition == false,
              isPlaying == false,
              engine.isPlaying() == false,
              engine.isActivatingPlayback == false,
              isInSharedListeningSession == false,
              currentPlaybackSource != .liveRemote,
              PlaybackProgressDefaultsStore.pendingCompletion() == nil,
              DeleteAllDataService.hasPendingLocalReset == false,
              DeleteAllDataService.hasPendingCloudReset == false,
              request.resetGeneration == DeleteAllDataService.appliedGeneration,
              ModelContainerManager.shared.heavyStoreWorkMayRunInCurrentAppState,
              let library = ModelContainerManager.shared.preparedContainer else { return false }
        if let container = request.container, container != ObjectIdentifier(library) { return false }
        if request.handoffID != nil { return isPlaybackHandoffCurrent(request) }
        return pendingPlaybackHandoffID == nil && !remotePlaybackFollowRequested
            && request.episodeRequest == playEpisodeRequestGeneration
            && request.localAction == localPlaybackActionGeneration
    }

    /// Prepares a primary media item at the accepted position while remaining
    /// paused. It never uses the ordinary play path, which finalizes the prior
    /// episode and moves the new one within the active playlist.
    @discardableResult
    func preparePlaybackContinuation(
        episodeID: PersistentIdentifier,
        position: TimeInterval,
        request: PlaybackContinuationRequest
    ) async -> Bool {
        guard isPlaybackContinuationRequestCurrent(request),
              let library = ModelContainerManager.shared.preparedContainer,
              let episode: Episode = library.mainContext.existingModel(for: episodeID),
              episode.metaData?.completionDate == nil,
              let episodeURL = episode.url else { return false }
        playbackContinuationPreparationGeneration &+= 1
        let preparation = playbackContinuationPreparationGeneration
        let speedRevision = playbackSpeedSelectionRevision

        let episodeAlreadyLoaded = currentEpisode?.persistentModelID == episodeID
            && activePlaybackEpisodeURL == episodeURL && engine.avPlayer.currentItem != nil
        guard let position = PlaybackSessionSyncPolicy.continuationPosition(
            position, duration: episodeAlreadyLoaded ? currentPlaybackDuration() : episode.duration
        ) else { return false }
        if episodeAlreadyLoaded {
            guard currentPlaybackUsesAlternateMedia == false else { return false }
            if abs(position - engine.currentTime()) < 0.1 {
                playEpisodeRequestGeneration &+= 1
                return true
            }
        }

        let time = CMTime(seconds: position, preferredTimescale: 600)
        let feed = episode.podcast?.feed
        let localFile = episode.localFile
        guard time.isNumeric,
              let playback = playbackItem(for: episode, mediaSelection: .primary),
              playback.source != .remote || (episode.podcast?.metaData?.credentialState ?? .available) == .available else {
            return false
        }
        async let playlistID = Task.detached(priority: .userInitiated) {
            Self.continuationPlaylistID(for: episodeID, in: library)
        }.value
        let settings = await settingsActor?.effectiveSettings(for: feed)
        guard isPlaybackContinuationRequestCurrent(request),
              playbackContinuationPreparationGeneration == preparation else { return false }

        // The installed item belongs to the listener until a replacement is
        // ready. Even a same-episode rewind is performed on a separate item.
        let item = playback.item
        let completed = await Self.prepareContinuationItem(item, at: time)
        let playbackPlaylistID = await playlistID
        guard completed,
              isPlaybackContinuationRequestCurrent(request),
              playbackContinuationPreparationGeneration == preparation,
              ModelContainerManager.shared.preparedContainer === library else { return false }

        // A refresh or deletion in a different context can commit while media
        // opens. Recheck the stored enclosure before installing its timeline.
        let verificationContext = ModelContext(library)
        guard let storedEpisode: Episode = verificationContext.existingModel(for: episodeID),
              storedEpisode.url == episodeURL,
              storedEpisode.podcast?.feed == feed,
              storedEpisode.metaData?.completionDate == nil,
              PlaybackSessionSyncPolicy.continuationPosition(position, duration: storedEpisode.duration) != nil,
              playback.source != .local || storedEpisode.localFile == localFile,
              playback.source != .remote || (storedEpisode.podcast?.metaData?.credentialState ?? .available) == .available,
              let episode: Episode = library.mainContext.existingModel(for: episodeID),
              episode.url == episodeURL else { return false }

        isPreviewingPlaybackContinuation = true
        pendingSkipProtectionOrigin = nil
        currentEpisode = episode
        currentEpisodeURL = episodeURL
        currentLiveItem = nil
        finishingEpisodeURL = nil
        currentPlaybackPlaylistID = playbackPlaylistID
        mediaSelection = .primary
        currentPlaybackSource = playback.source
        currentPlaybackUsesAlternateMedia = false
        updateTranscriptPlaybackMetadata(for: episode, playback: playback)
        TranscriptSynchronizationStore.shared.removeTimeline(for: episodeURL)
        let generation = advancePlaybackLoadGeneration()
        resetSilenceGapReduction(updateEngine: false)
#if !os(watchOS)
        currentAudioPlaybackProcessor = nil
        audioProcessedItem = nil
#endif
        withdrawAdvertisementEvidence()
        ruleDerivedAdvertisementChapterIDs.removeAll()
        engine.replaceCurrentItem(with: item)
        activePlaybackEpisodeURL = episodeURL
        playEpisodeRequestGeneration &+= 1
        playPosition = position
        applySkipSettings(settings)
        introSkipSeconds = Double(settings?.cutFront ?? 0)
        outroSkipSeconds = Double(settings?.cutEnd ?? 0)
        if let settings, playbackSpeedSelectionRevision == speedRevision {
            applySavedPlaybackSpeed(settings.playbackSpeed, using: beginPlaybackSpeedLoad())
        }
        updateChapters()
        configureOutroBoundaryObserver()
        schedulePlaybackAudioProcessing(
            for: item, episodeURL: episodeURL, generation: generation, preloaded: settings
        )
        _ = updateCurrentChapter()
        updateChapterProgress()
        lastPublishedPlaybackSession = (episodeURL, position, false)
        setupStaticNowPlayingInfo()
        return true
    }

    static func prepareContinuationItem(_ item: AVPlayerItem, at time: CMTime) async -> Bool {
        guard time.isNumeric else { return false }
        let timeout = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            item.cancelPendingSeeks()
        }
        defer { timeout.cancel() }
        let completed = await item.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        return completed && item.status != .failed && abs(item.currentTime().seconds - time.seconds) < 0.5
    }

    /// Preserves the normal completion target without repairing preferences
    /// or creating a queue just because a paused continuation is prepared.
    nonisolated private static func continuationPlaylistID(
        for episodeID: PersistentIdentifier, in container: ModelContainer
    ) -> UUID? {
        let context = ModelContext(container)
        guard let playlists = try? context.fetch(FetchDescriptor<Playlist>()) else { return nil }
        let manual = Playlist.manualVisibleSorted(playlists)
        let selected = Playlist.resolvePlaylistID(from: UserDefaults.standard.string(forKey: PlaylistPreferenceKeys.selectedPlaylistID))
        let defaultID = Playlist.existingDefaultQueue(in: context)?.id
        guard let id = (manual.first { $0.id == selected }
            ?? manual.first { $0.id == defaultID }
            ?? manual.first)?.id else { return nil }
        var descriptor = FetchDescriptor<PlaylistEntry>(predicate: #Predicate { entry in
            entry.playlist?.id == id && entry.episode?.persistentModelID == episodeID
        })
        descriptor.fetchLimit = 1
        return (try? context.fetchCount(descriptor)) == 1 ? id : nil
    }

    func cachePlaybackStateForRecovery() {
        cacheCurrentPlaybackState()
    }

    func captureCurrentPlaybackStateFromEngine(
        force: Bool = true,
        persistToStore: Bool = true
    ) async {
        guard currentEpisodeURL != nil else { return }
        guard currentPlaybackSource != .liveRemote else { return }

        playPosition = sanitizedPosition(engine.currentTime())
        if currentEpisode?.chapters?.isEmpty == false {
            _ = updateCurrentChapter()
            updateChapterProgress()
        }
        updateNowPlayingInfo()
        if persistToStore {
            await saveCurrentPlaybackState(force: force)
        } else {
            // Suspension can follow immediately. Keep the exact position in
            // the recovery snapshot without creating CloudKit history that
            // Core Data might still be exporting when iOS takes the SQLite lock.
            cacheCurrentPlaybackState()
        }
    }

    func reloadPlaybackStateFromPersistenceIfNeeded() async {
        guard !isPlaying,
              isPreviewingPlaybackContinuation == false,
              let currentEpisodeURL,
              currentEpisode != nil else { return }
        let action = localPlaybackActionGeneration
        let request = playEpisodeRequestGeneration
        guard let snapshot = await episodeActor?.playbackStateSnapshot(for: currentEpisodeURL),
              self.currentEpisodeURL == currentEpisodeURL,
              localPlaybackActionGeneration == action,
              playEpisodeRequestGeneration == request,
              isPreviewingPlaybackContinuation == false,
              isPlaying == false else {
            return
        }

        let persistedMaxPlayPosition = sanitizedPosition(snapshot.maxPlayPosition)
        if persistedMaxPlayPosition > (currentEpisode?.metaData?.maxPlayposition ?? 0) {
            currentEpisode?.metaData?.maxPlayposition = persistedMaxPlayPosition
        }

        let restoredPosition = resolvedResumePosition(
            explicitTime: nil,
            episodeDuration: currentEpisode?.duration,
            persistedPosition: snapshot.playPosition,
            persistedMaxPosition: snapshot.maxPlayPosition,
            metadataPosition: currentEpisode?.metaData?.playPosition,
            metadataMaxPosition: currentEpisode?.metaData?.maxPlayposition,
            inMemoryPosition: self.playPosition
        )
        if restoredPosition > 0 || self.playPosition <= 0 {
            self.playPosition = restoredPosition
            currentEpisode?.metaData?.playPosition = restoredPosition
        }
        commitEpisodeChanges()

        if currentEpisode?.chapters?.isEmpty == false {
            updateChapters()
            _ = updateCurrentChapter()
            updateChapterProgress()
        }

        updateNowPlayingInfo()
    }

    private func normalizedMediaSelection(_ selection: PlaybackMediaSelection, for episode: Episode) -> PlaybackMediaSelection {
        if selection == .alternateVideo, episode.alternateVideo != nil {
            return .alternateVideo
        }
        return .primary
    }

    private func accessProfile(for episode: Episode) -> PodcastAccessProfile? {
        guard let metadata = episode.podcast?.metaData,
              let id = metadata.accessProfileID,
              let rawKind = metadata.accessKindRawValue,
              let kind = PodcastAccessKind(rawValue: rawKind),
              let feedURL = episode.podcast?.feed else {
            return nil
        }
        return PodcastAccessProfile(
            id: id,
            kind: kind,
            resourceURL: feedURL,
            providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        )
    }

    private func authorizedPlayerItem(for url: URL, profile: PodcastAccessProfile?) -> AVPlayerItem {
        var options: [String: Any] = [:]
        var requestURL = url
        if let profile,
           let request = try? PodcastAccessResolver().request(for: url, profile: profile),
           let authorizedURL = request.url {
            requestURL = authorizedURL
            if let authorization = request.value(forHTTPHeaderField: "Authorization") {
                options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": authorization]
            }
        }
        guard let protectedURL = try? PodcastNetworkPrivacyPolicy.wireURL(for: requestURL, purpose: .audio) else {
            return AVPlayerItem(asset: AVURLAsset(url: URL(fileURLWithPath: "/dev/null")))
        }
        requestURL = protectedURL
        options["AVURLAssetHTTPUserAgentKey"] = "UpNext/1.0"
        let asset = AVURLAsset(url: requestURL, options: options)
        return AVPlayerItem(asset: asset)
    }

    private func playbackItem(
        for episode: Episode,
        mediaSelection selection: PlaybackMediaSelection
    ) -> (item: AVPlayerItem, source: PlaybackSource, usesAlternateMedia: Bool)? {
        if selection == .alternateVideo, let alternateVideo = episode.alternateVideo {
            return (authorizedPlayerItem(for: alternateVideo.url, profile: accessProfile(for: episode)), .remote, true)
        }

        if episode.source == .sideLoaded {
            guard let localFile = episode.localFile,
                  FileManager.default.fileExists(atPath: localFile.path) else {
                return nil
            }
            return (PreciseMediaAsset.playerItem(url: localFile), .local, false)
        }

        if episode.metaData?.calculatedIsAvailableLocally == true,
           let localFile = episode.localFile,
           FileManager.default.fileExists(atPath: localFile.path) {
            return (PreciseMediaAsset.playerItem(url: localFile), .local, false)
        }

        guard let remoteURL = episode.url else { return nil }
        let item = authorizedPlayerItem(for: remoteURL, profile: accessProfile(for: episode))
        item.preferredForwardBufferDuration = 0
        return (item, .remote, false)
    }

    private func shouldRequeueEpisodeOnUnload(_ episode: Episode, episodeURL: URL) async -> Bool {
        if episode.metaData?.isArchived == true || episode.metaData?.status == .archived {
            AppDiagnostics.log("skip requeue on unload: archived episode \(episodeURL.redactedPodcastURLString)")
            return false
        }

        if episode.metaData?.isHistory == true || episode.metaData?.status == .history {
            AppDiagnostics.log("skip requeue on unload: history episode \(episodeURL.redactedPodcastURLString)")
            return false
        }

        if episode.metaData?.completionDate != nil {
            AppDiagnostics.log("skip requeue on unload: completed episode \(episodeURL.redactedPodcastURLString)")
            return false
        }

        let activePlaylistActor = await activePlaybackPlaylistActor()
        let isCurrentlyQueued = (try? await activePlaylistActor?.containsEpisodeURL(episodeURL)) ?? false
        if isCurrentlyQueued == false {
            AppDiagnostics.log("skip requeue on unload: episode no longer queued \(episodeURL.redactedPodcastURLString)")
        }
        return isCurrentlyQueued
    }

    /// Saves the player's own edits at once. Left to autosave, they would be
    /// written seconds later, over what an actor saved in between.
    private func commitEpisodeChanges() {
        if let metadata = currentEpisode?.metaData, metadata.hasChanges {
            metadata.adoptStoredState()
        }
        ModelContainerManager.shared.preparedContainer?.mainContext.saveIfNeeded()
    }

    private func snapshotCurrentEpisodeForFastSwitch(episodeURL: URL) async -> EpisodeUnloadSnapshot? {
        guard isPreviewingPlaybackContinuation == false,
              currentEpisodeURL == episodeURL,
              activePlaybackEpisodeURL == episodeURL,
              currentEpisode?.url == episodeURL,
              currentPlaybackSource != .liveRemote else {
            return nil
        }

        playPosition = sanitizedPosition(engine.currentTime())
        if currentEpisode?.chapters?.isEmpty == false {
            _ = updateCurrentChapter()
            updateChapterProgress()
        }

        let currentPlayPosition = sanitizedPosition(playPosition)
        let currentMaxPosition = max(
            sanitizedPosition(currentEpisode?.metaData?.maxPlayposition),
            currentPlayPosition
        )

        currentEpisode?.metaData?.playPosition = currentPlayPosition
        currentEpisode?.metaData?.maxPlayposition = currentMaxPosition
        commitEpisodeChanges()

        PlaybackProgressDefaultsStore.update(
            episodeURL: episodeURL,
            playPosition: currentPlayPosition,
            maxPlayPosition: currentMaxPosition,
            chapterID: currentChapter?.uuid,
            chapterProgress: chapterProgress
        )

        let snapshot = EpisodeUnloadSnapshot(
            episodeURL: episodeURL,
            playPosition: currentPlayPosition,
            maxPlayPosition: currentMaxPosition,
            chapterID: currentChapter?.uuid,
            chapterProgress: chapterProgress,
            playProgress: currentEpisode?.playProgress ?? 0,
            isArchived: currentEpisode?.metaData?.isArchived == true || currentEpisode?.metaData?.status == .archived,
            isHistory: currentEpisode?.metaData?.isHistory == true || currentEpisode?.metaData?.status == .history,
            isCompleted: currentEpisode?.metaData?.completionDate != nil,
            savedAt: Date()
        )

        stopPlaybackUpdates()
        return snapshot
    }

    private func finishFastSwitchUnload(_ snapshot: EpisodeUnloadSnapshot) async {
        await episodeActor?.setLastPlayed(episodeURL: snapshot.episodeURL, to: snapshot.savedAt)
        await episodeActor?.setPlayPosition(
            episodeURL: snapshot.episodeURL,
            position: snapshot.playPosition,
            force: true
        )

        var chapterProgresses = PlaybackProgressDefaultsStore
            .cachedProgress(for: snapshot.episodeURL)?
            .chapterProgresses ?? [:]
        if let chapterID = snapshot.chapterID,
           let chapterProgress = snapshot.chapterProgress {
            chapterProgresses[chapterID.uuidString] = clampedProgress(chapterProgress)
        }
        for (chapterIDString, chapterProgress) in chapterProgresses {
            guard let chapterID = UUID(uuidString: chapterIDString) else { continue }
            await chapterActor?.setChapterProgress(clampedProgress(chapterProgress), for: chapterID)
        }

        PlaybackProgressDefaultsStore.removeProgress(for: snapshot.episodeURL)

        let shouldRequeueUnfinishedEpisode: Bool
        if snapshot.isArchived {
            AppDiagnostics.log("skip requeue on fast switch unload: archived episode \(snapshot.episodeURL.redactedPodcastURLString)")
            shouldRequeueUnfinishedEpisode = false
        } else if snapshot.isHistory {
            AppDiagnostics.log("skip requeue on fast switch unload: history episode \(snapshot.episodeURL.redactedPodcastURLString)")
            shouldRequeueUnfinishedEpisode = false
        } else if snapshot.isCompleted {
            AppDiagnostics.log("skip requeue on fast switch unload: completed episode \(snapshot.episodeURL.redactedPodcastURLString)")
            shouldRequeueUnfinishedEpisode = false
        } else {
            let activePlaylistActor = await activePlaybackPlaylistActor()
            shouldRequeueUnfinishedEpisode = (try? await activePlaylistActor?.containsEpisodeURL(snapshot.episodeURL)) ?? false
            if shouldRequeueUnfinishedEpisode == false {
            AppDiagnostics.log("skip requeue on fast switch unload: episode no longer queued \(snapshot.episodeURL.redactedPodcastURLString)")
            }
        }

        AppDiagnostics.log(
            "fastSwitchUnload url=\(snapshot.episodeURL.redactedPodcastURLString) playProgress=\(snapshot.playProgress)"
        )

        if snapshot.playProgress >= progressThreshold {
            await episodeActor?.setCompletionDate(episodeURL: snapshot.episodeURL)
            await episodeActor?.moveToHistory(episodeURL: snapshot.episodeURL)
        } else if shouldRequeueUnfinishedEpisode {
            if let activePlaylistActor = await activePlaybackPlaylistActor() {
                try? await activePlaylistActor.add(
                    episodeURL: snapshot.episodeURL,
                    to: .front,
                    origin: .automatic
                )
            }
        }

        WatchSyncCoordinator.refreshSoon(force: true)
    }

    private func unloadEpisode(episodeURL: URL, finishedPlayback: Bool = false) async {
        playEpisodeRequestGeneration &+= 1
        let wasPreviewing = isPreviewingPlaybackContinuation && currentEpisodeURL == episodeURL
        if currentEpisodeURL == episodeURL, finishedPlayback == false {
            await captureCurrentPlaybackStateFromEngine(force: true)
        } else if finishedPlayback {
            PlaybackProgressDefaultsStore.removeProgress(for: episodeURL)
        }

        let episode = (currentEpisode?.url == episodeURL) ? currentEpisode : await fetchEpisode(with: episodeURL)
        guard let episode else { return }
        let shouldRequeueUnfinishedEpisode = if wasPreviewing {
            false
        } else {
            await shouldRequeueEpisodeOnUnload(episode, episodeURL: episodeURL)
        }
        AppDiagnostics.log(
            "unloadEpisode url=\(episodeURL.redactedPodcastURLString) finishedPlayback=\(finishedPlayback) playProgress=\(episode.playProgress)"
        )

        stopPlaybackUpdates()
        adDetectionTask?.cancel()
        adDetectionTask = nil
        adDetectionEnabled = false
        currentEpisode = nil
        currentEpisodeURL = nil
        activePlaybackEpisodeURL = nil
        currentPlaybackPlaylistID = nil
        currentChapter = nil
        chapterProgress = nil
        nextChapter = nil
        chapters = []
        chapterTimeline = []
        currentChapterSegment = nil
        nextChapterSegment = nil
        advancePlaybackLoadGeneration()
        configureChapterBoundaryObserver()
        engine.removeOutroBoundaryTimeObserver()
        currentPlaybackSource = nil
        currentPlaybackUsesAlternateMedia = false
        mediaSelection = .primary
        introSkipSeconds = 0
        outroSkipSeconds = 0
        resetSilenceGapReduction(updateEngine: false)
        await flushSilenceGapTimeSaved()
#if !os(watchOS)
        currentAudioPlaybackProcessor = nil
        audioProcessedItem = nil
#endif
        lastProgressSaveDate = .distantPast
        isPreviewingPlaybackContinuation = false
        if let container = ModelContainerManager.shared.preparedContainer {
            await PlayNextWidgetSync.refresh(using: container, currentEpisodeURL: nil)
        }
        WatchSyncCoordinator.refreshSoon(force: true)

        guard wasPreviewing == false else { return }
        if finishedPlayback || episode.playProgress >= progressThreshold {
            await episodeActor?.setCompletionDate(episodeURL: episodeURL)
            await episodeActor?.moveToHistory(episodeURL: episodeURL)
        } else if shouldRequeueUnfinishedEpisode {
            if let activePlaylistActor = await activePlaybackPlaylistActor() {
                try? await activePlaylistActor.add(
                    episodeURL: episodeURL,
                    to: .front,
                    origin: .automatic
                )
            }
        }
    }

    /// Releases every model-backed playback reference before another context
    /// deletes the active episode (or its parent podcast). This must run while
    /// the row still exists: generated SwiftData accessors can trap after a
    /// cascade delete invalidates the model retained by the player.
    func prepareForLibraryDeletion(episodeURLs: Set<URL>) async {
        guard let episodeURL = currentEpisodeURL,
              episodeURLs.contains(episodeURL) else {
            return
        }

        await captureCurrentPlaybackStateFromEngine(force: true)
        engine.pause()
        engine.replaceCurrentItem(with: nil)
        activePlaybackEpisodeURL = nil
        isPlaying = false
        nowPlayingInfoActor.clear()
        await resetPlaybackStateForFinishedEpisode(refreshPresentation: true)
        PlaybackProgressDefaultsStore.removeProgress(for: episodeURL)
    }
    
    
    
    func playEpisode(
        _ episodeURL: URL?,
        playDirectly: Bool = true,
        startingAt time: Double? = nil,
        mediaSelection requestedMediaSelection: PlaybackMediaSelection? = nil,
        playbackOrigin: PlaybackRequestOrigin = .userInitiated,
        skipProtectionBehavior: SkipProtectionBehavior = .protect
    ) async {
        if playbackOrigin == .restoration, playDirectly == false, pendingPlaybackHandoffID != nil { return }
        if playbackOrigin != .restoration { localPlaybackActionGeneration &+= 1 }
        playbackStartsAtChosenPosition = time != nil
        pendingSiriMediaPlaybackSnapshot = nil
        playEpisodeRequestGeneration &+= 1
        let requestGeneration = playEpisodeRequestGeneration
        ordinaryEpisodeLoadRequest = requestGeneration
        playbackHandoffRevision &+= 1
        defer {
            if ordinaryEpisodeLoadRequest == requestGeneration {
                ordinaryEpisodeLoadRequest = nil
                playbackHandoffRevision &+= 1
            }
        }
        func isLatestRequest() -> Bool {
            requestGeneration == playEpisodeRequestGeneration
        }
        if playDirectly {
            playbackStartTimer = PlaybackStartTimer(
                kind: currentEpisodeURL == episodeURL ? "reload" : "episode"
            )
        }

        guard let episodeURL,
              let episode = await fetchEpisode(with: episodeURL),
              isLatestRequest() else { return }
        markPlaybackStart("lookup")

        // Do not let a manual switch discard a completion that still needs its
        // queue mutation. Retrying here also covers a transient store failure
        // without waiting for the next process launch.
        if PlaybackProgressDefaultsStore.pendingCompletion() != nil {
            await retryPendingFinishedEpisode()
            guard isLatestRequest() else { return }
        }

        let previousEpisodeURL = currentEpisodeURL
        let previousPodcastFeed = currentEpisode?.podcast?.feed
        let playbackPlaylistID = previousEpisodeURL == episodeURL
            ? currentPlaybackPlaylistID
            : await capturePlaybackPlaylistID(for: episodeURL)
        guard isLatestRequest() else { return }
        markPlaybackStart("playlist")
        let previousProtectionOrigin = pendingSkipProtectionOrigin
            ?? currentSkipProtectionOrigin()
        let fastSwitchUnloadSnapshot: EpisodeUnloadSnapshot?
        if let currentEpisodeURL, currentEpisodeURL != episodeURL {
            // Credit shortened pauses to the episode they belong to, while its
            // listening session is still the current one.
            resetSilenceGapReduction()
            let savedSeconds = pendingSilenceGapTimeSavedSeconds
            pendingSilenceGapTimeSavedSeconds = 0
            Task {
                await playSessionTracker?.recordSilenceGapTimeSaved(savedSeconds, episodeURL: currentEpisodeURL)
            }
            fastSwitchUnloadSnapshot = await snapshotCurrentEpisodeForFastSwitch(episodeURL: currentEpisodeURL)
        } else {
            fastSwitchUnloadSnapshot = nil
        }
        if let fastSwitchUnloadSnapshot {
            // Persist by the snapshot's captured identity immediately. A newer
            // Next request may supersede this load while preparation is suspended.
            Task(priority: .utility) {
                await finishFastSwitchUnload(fastSwitchUnloadSnapshot)
            }
        }
        guard isLatestRequest() else { return }

        if skipProtectionBehavior == .protect,
           previousEpisodeURL != episodeURL || time != nil,
           let previousProtectionOrigin {
            let origin: SkipProtectionOrigin
            if let fastSwitchUnloadSnapshot,
               pendingSkipProtectionOrigin == nil {
                origin = SkipProtectionOrigin(
                    episodeURL: previousProtectionOrigin.episodeURL,
                    episodeTitle: previousProtectionOrigin.episodeTitle,
                    position: fastSwitchUnloadSnapshot.playPosition,
                    mediaSelection: previousProtectionOrigin.mediaSelection,
                    wasPlaying: previousProtectionOrigin.wasPlaying
                )
            } else {
                origin = previousProtectionOrigin
            }

            let destinationPosition = sanitizedPosition(time)
            if SkipProtectionPolicy.shouldOfferUndo(
                from: origin.episodeURL,
                position: origin.position,
                to: episodeURL,
                position: destinationPosition
            ) {
                offerSkipProtectionUndo(from: origin)
            }
        }
        pendingSkipProtectionOrigin = nil

        let selectedMedia = normalizedMediaSelection(
            requestedMediaSelection ?? (previousEpisodeURL == episodeURL ? mediaSelection : .primary),
            for: episode
        )

        isPreviewingPlaybackContinuation = false
        currentEpisode = episode
        currentLiveItem = nil
        if currentPlaybackSource == .liveRemote {
            suspendedPlaybackContext = nil
            liveStreamStatusObservation?.invalidate()
            liveStreamStatusObservation = nil
        }
        currentEpisodeURL = episodeURL
        TranscriptSynchronizationStore.shared.removeTimeline(for: episodeURL)
        finishingEpisodeURL = nil
        currentPlaybackPlaylistID = playbackPlaylistID
        mediaSelection = selectedMedia
        markPlaybackStart("unload")
        // One settings read serves trim, skip buttons, audio processing and
        // speed. The speed token predates it so a newer user choice wins.
        let speedToken = previousPodcastFeed != episode.podcast?.feed ? beginPlaybackSpeedLoad() : nil
        let settings = await settingsActor?.effectiveSettings(for: episode.podcast?.feed)
        guard isLatestRequest() else { return }
        let playbackTrim = await loadPlaybackTrimSettings(
            for: episode.podcast?.feed,
            applyToCurrentPlayback: false,
            preloaded: settings
        )
        guard isLatestRequest() else { return }
        markPlaybackStart("settings")
        if playDirectly {
            if currentEpisode?.metaData == nil {
                let metadata = EpisodeMetaData()
                metadata.episode = currentEpisode
                currentEpisode?.metaData = metadata
            }
            currentEpisode?.metaData?.lastPlayed = Date()
            commitEpisodeChanges()
            Task {
                await episodeActor?.setLastPlayed(episodeURL: episodeURL)
            }
        }
        applySkipSettings(settings)
        lastProgressSaveDate = Date()

        updateChapters()

        guard let playback = playbackItem(for: episode, mediaSelection: selectedMedia) else { return }
        let playbackGeneration = advancePlaybackLoadGeneration()
        withdrawAdvertisementEvidence()
        ruleDerivedAdvertisementChapterIDs.removeAll()
        currentPlaybackSource = playback.source
        currentPlaybackUsesAlternateMedia = playback.usesAlternateMedia
        updateTranscriptPlaybackMetadata(for: episode, playback: playback)
        if playback.source != .local || playback.usesAlternateMedia {
            cancelTranscriptSynchronizationPreparation(reason: "media_ineligible")
        }
        let item = playback.item

        let duration = item.duration.seconds
        if duration.isNormal,
           let acceptedDuration = PlaybackTrimPolicy.validatedDuration(
                itemDuration: duration,
                expectedDuration: currentEpisode?.duration
           ),
           currentEpisode?.duration != acceptedDuration {
            currentEpisode?.duration = acceptedDuration
        }

        let snapshot = await episodeActor?.playbackStateSnapshot(for: episodeURL)
        guard isLatestRequest() else { return }
        markPlaybackStart("saved_position")
        let cachedProgress = cachedPlaybackProgress(for: episodeURL)
        if currentEpisode?.metaData == nil {
            let metadata = EpisodeMetaData()
            metadata.episode = currentEpisode
            currentEpisode?.metaData = metadata
        }
        if let cachedProgress {
            let cachedPosition = sanitizedPosition(cachedProgress.playPosition)
            currentEpisode?.metaData?.playPosition = cachedPosition
            currentEpisode?.metaData?.maxPlayposition = max(
                sanitizedPosition(currentEpisode?.metaData?.maxPlayposition),
                sanitizedPosition(snapshot?.maxPlayPosition),
                sanitizedPosition(cachedProgress.maxPlayPosition),
                cachedPosition
            )
        } else if let persistedPosition = snapshot?.playPosition {
            let sanitizedPersistedPosition = sanitizedPosition(persistedPosition)
            if sanitizedPersistedPosition > 0 || sanitizedPosition(currentEpisode?.metaData?.playPosition) <= 0 {
                currentEpisode?.metaData?.playPosition = sanitizedPersistedPosition
            }
        }
        if let persistedMaxPosition = snapshot?.maxPlayPosition {
            let sanitizedPersistedMaxPosition = sanitizedPosition(persistedMaxPosition)
            if sanitizedPersistedMaxPosition > (currentEpisode?.metaData?.maxPlayposition ?? 0) {
                currentEpisode?.metaData?.maxPlayposition = sanitizedPersistedMaxPosition
            }
        }
        commitEpisodeChanges()

        engine.pause()
        await resetPlaybackAudioProcessing(for: item)
        guard isLatestRequest() else { return }
        engine.replaceCurrentItem(with: item)
        activePlaybackEpisodeURL = episodeURL
        // Detection owns a separate analysis reader and must never delay
        // installation or activation of the normal playback item.
        Task { @MainActor [weak self] in
            await self?.configureAdvertisementDetection(for: episode, episodeURL: episodeURL)
        }
        configureChapterBoundaryObserver()
        configureOutroBoundaryObserver()
        schedulePlaybackAudioProcessing(
            for: item,
            episodeURL: episodeURL,
            generation: playbackGeneration,
            preloaded: settings
        )

        AppDiagnostics.log(
            "playing episode \(episode.title) - playPosition \(String(describing: currentEpisode?.metaData?.playPosition)) maxPosition \(String(describing: currentEpisode?.metaData?.maxPlayposition)) snapshotPosition \(String(describing: snapshot?.playPosition))"
        )
        let inMemoryResumePosition = (previousEpisodeURL == episodeURL) ? playPosition : nil
        var resumePosition = resolvedResumePosition(
            explicitTime: time,
            episodeDuration: currentEpisode?.duration,
            persistedPosition: cachedProgress?.playPosition ?? snapshot?.playPosition,
            persistedMaxPosition: max(
                sanitizedPosition(cachedProgress?.maxPlayPosition),
                sanitizedPosition(snapshot?.maxPlayPosition)
            ),
            metadataPosition: currentEpisode?.metaData?.playPosition,
            metadataMaxPosition: currentEpisode?.metaData?.maxPlayposition,
            inMemoryPosition: inMemoryResumePosition,
            completionDate: episode.metaData?.completionDate,
            explicitlyReplayed: playDirectly && time == nil
        )
        if playDirectly, time == nil, isInSharedListeningSession == false,
           playback.usesAlternateMedia == false {
            let sessions = PlaybackPositionPolicy.merged(rows: [:], beacons: PlaybackSessionBeaconStore.others())
            if let session = remoteContinuation(for: episode, at: resumePosition, in: sessions) {
                resumePosition = session.position
                noteRemoteSessionsConsidered(sessions, for: episode)
            }
        }
        let targetStartTime = PlaybackTrimPolicy.initialPosition(
            resumePosition: resumePosition,
            introSkipSeconds: playbackTrim.introSkipSeconds,
            duration: currentPlaybackDuration()
        )

        // When SharePlay loads an episode for this participant (without
        // playing it), the coordinator moves us to the group's position;
        // seeking to our own resume position would move the group instead.
        let loadingForSharedSession = isInSharedListeningSession && playDirectly == false
        isLoadingEpisodePosition = true
        markPlaybackStart("load_item")
        if targetStartTime > 0, loadingForSharedSession == false {
            await jumpTo(time: targetStartTime, protectLargeSeek: false)
            guard isLatestRequest() else { return }
        } else {
            playPosition = 0
            updateNowPlayingInfo()
            _ = updateCurrentChapter()
            updateChapterProgress()
            cacheCurrentPlaybackState()
        }
        markPlaybackStart("seek")
        _ = updateCurrentChapter()
        await skipOverChapters()
        guard isLatestRequest() else { return }
        isLoadingEpisodePosition = false
        if playDirectly == false {
            // Loading isn't listening, so it shouldn't count as a new session.
            lastPublishedPlaybackSession = (episodeURL, sanitizedPosition(playPosition), false)
        }
        setupStaticNowPlayingInfo()
        // Switching podcasts may select a different speed; ordinary pause/resume
        // must keep the current in-memory selection without reloading settings.
        if let speedToken, let settings {
            applySavedPlaybackSpeed(settings.playbackSpeed, using: speedToken)
        }
        if playDirectly {
            armSiriMediaPlaybackDonationIfNeeded(origin: playbackOrigin)
            await playPreparedEpisode()
            guard isLatestRequest() else { return }
        }
        if playback.source == .remote, playback.usesAlternateMedia == false {
            if episode.url?.pathExtension.lowercased() == "mp3",
               episode.duration.map({ $0.isFinite && $0 > 0 }) != true {
                Task(priority: .utility) { [weak self] in
                    await self?.fillMissingRemoteMP3Duration(
                        for: episodeURL,
                        generation: playbackGeneration,
                        item: item
                    )
                }
            }
            // Any remote enclosure: the loader detects MP3 or MPEG-4 from the
            // file itself, so extensionless and mislabelled URLs are covered.
            if (episode.chapters ?? []).contains(where: { $0.type == .mp3 || $0.type == .mp4 }) == false {
                let podcastFeed = episode.podcast?.feed
                Task(priority: .utility) { [weak self] in
                    await self?.loadRemoteEmbeddedChapters(
                        for: episodeURL,
                        podcastFeed: podcastFeed,
                        generation: playbackGeneration,
                        item: item
                    )
                }
            }
        }
        NotificationCenter.default.post(name: .inboxDidChange, object: nil)
        Task {
            await moveEpisodeToFrontOfActivePlaybackPlaylist(episodeURL)
            if let container = ModelContainerManager.shared.preparedContainer {
                await PlayNextWidgetSync.refresh(using: container, currentEpisodeURL: episodeURL)
            }
            WatchSyncCoordinator.refreshSoon(force: true)
        }

    }

    private func fillMissingRemoteMP3Duration(
        for episodeURL: URL,
        generation: UInt64,
        item: AVPlayerItem
    ) async {
        guard let duration = await RemoteMP3PlaybackDurationReader.duration(from: episodeURL),
              duration.isFinite, duration > 0,
              isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item),
              let episode = currentEpisode,
              episode.duration.map({ $0.isFinite && $0 > 0 }) != true else {
            return
        }

        episode.duration = duration
        episode.refresh.toggle()
        ModelContainerManager.shared.preparedContainer?.mainContext.saveIfNeeded()
        configureOutroBoundaryObserver()
        updateNowPlayingInfo()
    }

    private func loadRemoteEmbeddedChapters(
        for episodeURL: URL,
        podcastFeed: URL?,
        generation: UInt64,
        item: AVPlayerItem
    ) async {
        let remoteChapters = await ChapterExtractionHooks.loadRemoteEmbeddedChapters(
            episodeURL,
            currentEpisode.flatMap { accessProfile(for: $0) }
        )
        guard remoteChapters.isEmpty == false else { return }
        let skipRules = await settingsActor?.getChapterSkipKeywords(for: podcastFeed) ?? []
        guard isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item),
              let episode = currentEpisode else {
            return
        }

        EpisodeChapterMerger.replaceChapters(
            on: episode,
            replacingTypes: Set(remoteChapters.map(\.type)),
            with: remoteChapters
        )
        _ = ChapterSkipKeywordPolicy.apply(skipRules, to: episode.chapters ?? [])
        episode.refresh.toggle()
        ModelContainerManager.shared.preparedContainer?.mainContext.saveIfNeeded()
        updateChapters()
        _ = updateCurrentChapter()
        updateChapterProgress()
        await skipOverChapters()
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    func switchCurrentEpisodeMedia(to requestedSelection: PlaybackMediaSelection? = nil) async {
        playEpisodeRequestGeneration &+= 1
        guard let episode = currentEpisode,
              episode.hasAlternateVideo else { return }

        let nextSelection = normalizedMediaSelection(
            requestedSelection ?? (mediaSelection == .alternateVideo ? .primary : .alternateVideo),
            for: episode
        )
        guard nextSelection != mediaSelection else { return }

        await captureCurrentPlaybackStateFromEngine(force: true)
        guard let playback = playbackItem(for: episode, mediaSelection: nextSelection) else { return }

        let preservedPosition = max(0, playPosition)
        let wasPlaying = isPlaying
        let preservedRate = playbackRate
        let hadPlaybackUpdates = playbackTask != nil

        let playbackGeneration = advancePlaybackLoadGeneration()
        withdrawAdvertisementEvidence()
        ruleDerivedAdvertisementChapterIDs.removeAll()
        mediaSelection = nextSelection
        if let episodeURL = currentEpisodeURL {
            TranscriptSynchronizationStore.shared.removeTimeline(for: episodeURL)
            cancelTranscriptSynchronizationPreparation(reason: "media_changed")
            Task { await TranscriptSynchronizationService.shared.invalidateInputCache(for: episodeURL) }
        }
        lastTranscriptSynchronizationPosition = nil
        currentPlaybackSource = playback.source
        currentPlaybackUsesAlternateMedia = playback.usesAlternateMedia
        updateTranscriptPlaybackMetadata(for: episode, playback: playback)
        if playback.source != .local || playback.usesAlternateMedia {
            cancelTranscriptSynchronizationPreparation(reason: "media_ineligible")
        }
        await resetPlaybackAudioProcessing(for: playback.item)
        engine.replaceCurrentItem(with: playback.item)
        activePlaybackEpisodeURL = currentEpisodeURL
        if let currentEpisodeURL {
            Task { [weak self] in
                guard let self, let episode = self.currentEpisode else { return }
                await self.configureAdvertisementDetection(for: episode, episodeURL: currentEpisodeURL)
            }
        }
        configureChapterBoundaryObserver()
        if let episodeURL = currentEpisodeURL {
            schedulePlaybackAudioProcessing(
                for: playback.item,
                episodeURL: episodeURL,
                generation: playbackGeneration
            )
        }
        await engine.seek(to: CMTime(seconds: preservedPosition, preferredTimescale: 600))

        playPosition = preservedPosition
        updateNowPlayingInfo()
        _ = updateCurrentChapter()
        updateChapterProgress()

        if hadPlaybackUpdates {
            startPlaybackUpdates()
        }

        if wasPlaying {
            await engine.setRate(preservedRate)
        }
    }

    func playLiveItem(
        _ liveItem: PodcastLiveItem,
        podcastTitle: String,
        artworkURL: URL?,
        link: URL?
    ) async {
        guard liveItem.preferredStream != nil else {
            livePlaybackState = .unsupported
            return
        }

        playEpisodeRequestGeneration &+= 1

        await suspendNormalPlaybackIfNeeded()
        let preferredStream = liveItem.preferredStream!
        liveStreamSources = [preferredStream]
            + liveItem.streamSources.filter { $0 != preferredStream }
        liveStreamSourceIndex = 0
        let firstURL = preferredStream.url

        let liveEpisode = Episode(
            guid: liveItem.id,
            title: liveItem.title,
            publishDate: nil,
            url: firstURL,
            podcast: nil,
            duration: nil,
            author: podcastTitle
        )
        liveEpisode.imageURL = liveItem.artworkURL ?? artworkURL
        liveEpisode.link = link ?? liveItem.link
        currentEpisode = liveEpisode
        currentLiveItem = liveItem
        currentEpisodeURL = firstURL
        activePlaybackEpisodeURL = nil
        currentPlaybackPlaylistID = nil
        currentPlaybackSource = .liveRemote
        livePlaybackState = .connecting
        currentChapter = nil
        chapterProgress = nil
        nextChapter = nil
        chapters = []
        chapterTimeline = []
        currentChapterSegment = nil
        nextChapterSegment = nil
        advancePlaybackLoadGeneration()
        configureChapterBoundaryObserver()
        playPosition = 0
        lastProgressSaveDate = .distantPast

        await installLiveStreamSource(at: liveStreamSourceIndex)
        isPlayerSheetPresented = true
    }

    /// Compatibility entry point for callers that only have a single URL.
    func playLiveStream(
        url: URL,
        title: String,
        podcastTitle: String,
        artworkURL: URL?,
        link: URL?
    ) async {
        let item = PodcastLiveItem(
            id: url.absoluteString,
            guid: nil,
            title: title,
            status: .live,
            start: nil,
            end: nil,
            summary: nil,
            artworkURL: artworkURL,
            link: link,
            streamSources: [PodcastLiveItem.StreamSource(url: url, isDefault: true)],
            chat: [],
            contentLinks: []
        )
        await playLiveItem(item, podcastTitle: podcastTitle, artworkURL: artworkURL, link: link)
    }

    private func suspendNormalPlaybackIfNeeded() async {
        if currentPlaybackSource == .liveRemote {
            stopPlaybackUpdates()
            engine.pause()
            liveStreamStatusObservation?.invalidate()
            liveStreamStatusObservation = nil
            return
        }

        guard let episodeURL = currentEpisodeURL else { return }
        playPosition = sanitizedPosition(engine.currentTime())
        await saveCurrentPlaybackState(force: true)
        suspendedPlaybackContext = SuspendedPlaybackContext(
            episodeURL: episodeURL,
            wasPlaying: isPlaying,
            position: playPosition,
            mediaSelection: mediaSelection
        )
        stopPlaybackUpdates()
        engine.pause()
        isPlaying = false
    }

    private func installLiveStreamSource(at index: Int) async {
        guard liveStreamSources.indices.contains(index) else {
            livePlaybackState = .failed(String(localized: "No playable live source is available"))
            return
        }
        liveStreamSourceIndex = index
        let source = liveStreamSources[index]
        guard source.url.scheme?.lowercased() == "http" || source.url.scheme?.lowercased() == "https" else {
            await tryNextLiveStreamSource(after: index, error: String(localized: "Unsupported live stream URL"))
            return
        }
        guard let protectedURL = try? PodcastNetworkPrivacyPolicy.wireURL(for: source.url, purpose: .audio) else {
            await tryNextLiveStreamSource(after: index, error: String(localized: "This tracking link cannot be opened safely. Use the original stream link."))
            return
        }

        liveStreamStatusObservation?.invalidate()
        liveStreamStatusObservation = nil
        currentEpisodeURL = source.url
        activePlaybackEpisodeURL = source.url
        currentPlaybackSource = .liveRemote
        livePlaybackState = .connecting
        let item = authorizedPlayerItem(for: protectedURL, profile: nil)
        liveStreamStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentPlaybackSource == .liveRemote else { return }
                switch item.status {
                case .readyToPlay:
                    if self.livePlaybackState == .connecting {
                        self.livePlaybackState = .live
                    }
                case .failed:
                    await self.tryNextLiveStreamSource(
                        after: index,
                        error: item.error?.localizedDescription ?? String(localized: "The live stream failed")
                    )
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
        await resetPlaybackAudioProcessing(for: item)
        engine.replaceCurrentItem(with: item)
        activePlaybackEpisodeURL = source.url
        setupStaticNowPlayingInfo()
        play()
    }

    private func tryNextLiveStreamSource(after index: Int, error: String) async {
        guard currentPlaybackSource == .liveRemote else { return }
        let nextIndex = liveStreamSources[(index + 1)...].firstIndex { source in
            source.url.scheme?.lowercased() == "http" || source.url.scheme?.lowercased() == "https"
        }
        guard let nextIndex else {
            livePlaybackState = .failed(error)
            isPlaying = false
            stopPlaybackUpdates()
            return
        }
        await installLiveStreamSource(at: nextIndex)
    }

    func endLivePlayback() async {
        guard currentPlaybackSource == .liveRemote else { return }
        let context = suspendedPlaybackContext
        suspendedPlaybackContext = nil
        liveStreamStatusObservation?.invalidate()
        liveStreamStatusObservation = nil
        liveStreamSources = []
        stopPlaybackUpdates()
        engine.pause()
        currentPlaybackSource = nil
        currentEpisode = nil
        currentEpisodeURL = nil
        activePlaybackEpisodeURL = nil
        currentLiveItem = nil
        livePlaybackState = .ended
        isPlaying = false

        if let context {
            await playEpisode(
                context.episodeURL,
                playDirectly: context.wasPlaying,
                startingAt: context.position,
                mediaSelection: context.mediaSelection,
                playbackOrigin: .restoration,
                skipProtectionBehavior: .ignore
            )
        } else {
            isPlayerSheetPresented = false
        }
    }
    
    var progress: Double {
        get {
            guard let duration = currentEpisode?.duration, duration > 0 else { return 0.0 }
            return playPosition / duration
        }
        set {
            Task {
                guard let duration = currentEpisode?.duration, duration > 0 else { return }
                let seconds = newValue * duration
                let newTime = CMTime(seconds: seconds, preferredTimescale: 1)
                // Slider gestures record their origin and final value explicitly,
                // so intermediate drag updates must not create competing undo snapshots.
                await jumpTo(time: newTime.seconds, protectLargeSeek: false)
            }
        }
    }
    
    
    var maxPlayProgress: Double?{
        get{
           return currentEpisode?.maxPlayProgress
        }
    }
    
    var remaining: Double?{
        if let duration = currentEpisode?.duration{ // avplayer.currentItem?.duration.seconds ??
            return duration - playPosition
        }else{
            return  nil
        }
    }

    private func observeEnginePlaybackState() {
        playbackStatusObservation?.invalidate()
        playbackRateObservation?.invalidate()
        playbackStatusObservation = videoPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                self?.syncPlaybackStateFromObservedPlayer(player)
            }
        }

        playbackRateObservation = videoPlayer.observe(\.rate, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                self?.syncPlaybackStateFromObservedPlayer(player)
            }
        }
    }

    private func rebuildAudioEngine(reason: String) {
        guard currentPlaybackSource != .liveRemote,
              let episode = currentEpisode,
              let episodeURL = currentEpisodeURL,
              let oldItem = engine.avPlayer.currentItem,
              let attempt = playbackRecoveryCoordinator.begin() else {
            if playbackRecoveryCoordinator.isRecovering {
                AppDiagnostics.log("audio_engine_recovery reason=\(reason) result=coalesced attempt=\(playbackRecoveryCoordinator.attemptNumber)")
            }
            return
        }

        let oldPlayer = engine.avPlayer
        let generation = playbackLoadGeneration
        let identity = PlaybackRecoveryIdentity(
            generation: generation,
            episodeURL: episodeURL,
            itemID: ObjectIdentifier(oldItem),
            playerID: ObjectIdentifier(oldPlayer)
        )
        let selectedMedia = mediaSelection
        let position = PlaybackRecoveryPositionPolicy.preservedPosition(
            enginePosition: engine.currentTime(),
            savedPosition: playPosition
        )
        let itemID = String(describing: ObjectIdentifier(oldItem))
        let playerID = String(describing: ObjectIdentifier(oldPlayer))
        AppDiagnostics.log(
            "audio_engine_recovery reason=\(reason) attempt=\(attempt) result=started item=\(itemID) player=\(playerID)"
        )

        pauseForAudioRecovery(at: position)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.playbackRecoveryCoordinator.finish() }

            guard identity.matches(
                generation: self.playbackLoadGeneration,
                episodeURL: self.currentEpisodeURL,
                item: self.engine.avPlayer.currentItem,
                player: self.engine.avPlayer
            ), self.currentEpisode === episode else {
                self.logPlaybackRecoveryResult("obsolete", reason: reason, attempt: attempt, itemID: itemID, playerID: playerID)
                return
            }
            guard identity.matches(
                generation: self.playbackLoadGeneration,
                episodeURL: self.currentEpisodeURL,
                item: self.engine.avPlayer.currentItem,
                player: self.engine.avPlayer
            ), self.currentEpisode === episode else {
                self.logPlaybackRecoveryResult("obsolete", reason: reason, attempt: attempt, itemID: itemID, playerID: playerID)
                return
            }

            await self.resetPlaybackAudioProcessing(for: oldItem)
            guard identity.matches(
                generation: self.playbackLoadGeneration,
                episodeURL: self.currentEpisodeURL,
                item: self.engine.avPlayer.currentItem,
                player: self.engine.avPlayer
            ), self.currentEpisode === episode else {
                self.logPlaybackRecoveryResult("obsolete", reason: reason, attempt: attempt, itemID: itemID, playerID: playerID)
                return
            }

            guard let replacement = self.playbackItem(for: episode, mediaSelection: selectedMedia) else {
                self.observeEnginePlaybackState()
                self.logPlaybackRecoveryResult("item_unavailable", reason: reason, attempt: attempt, itemID: itemID, playerID: playerID)
                return
            }
            let replacementItemID = String(describing: ObjectIdentifier(replacement.item))
            self.playbackStatusObservation?.invalidate()
            self.playbackStatusObservation = nil
            self.playbackRateObservation?.invalidate()
            self.playbackRateObservation = nil
            let didRecover = await self.engine.rebuildPlayer(with: replacement.item, at: position)
            self.observeEnginePlaybackState()

            guard didRecover,
                  identity.generation == self.playbackLoadGeneration,
                  identity.episodeURL == self.currentEpisodeURL,
                  self.currentEpisode === episode,
                  self.engine.avPlayer.currentItem === replacement.item else {
                self.logPlaybackRecoveryResult("obsolete", reason: reason, attempt: attempt, itemID: replacementItemID, playerID: String(describing: ObjectIdentifier(self.engine.avPlayer)))
                return
            }

            self.activePlaybackEpisodeURL = episodeURL

            self.configureChapterBoundaryObserver()
            self.configureOutroBoundaryObserver()
            self.currentPlaybackSource = replacement.source
            self.currentPlaybackUsesAlternateMedia = replacement.usesAlternateMedia
            self.updateTranscriptPlaybackMetadata(for: episode, playback: replacement)
            self.playPosition = position
            self.currentEpisode?.metaData?.playPosition = position
            self.commitEpisodeChanges()
            self.cacheCurrentPlaybackState()
            self.schedulePlaybackAudioProcessing(
                for: replacement.item,
                episodeURL: episodeURL,
                generation: generation
            )
            self.updateNowPlayingInfo()
            self.logPlaybackRecoveryResult("success", reason: reason, attempt: attempt, itemID: replacementItemID, playerID: String(describing: ObjectIdentifier(self.engine.avPlayer)))
        }
    }

    private func logPlaybackRecoveryResult(_ result: String, reason: String, attempt: Int, itemID: String, playerID: String) {
        AppDiagnostics.log("audio_engine_recovery reason=\(reason) attempt=\(attempt) result=\(result) item=\(itemID) player=\(playerID)")
    }

    private func pauseForAudioRecovery(at position: TimeInterval) {
        unexpectedPauseReconciliationTask?.cancel()
        unexpectedPauseReconciliationTask = nil
        engine.pause()
        isPlaying = false
        resetSilenceGapReduction(updateEngine: false)
        stopPlaybackUpdates()
        playPosition = position
        currentEpisode?.metaData?.playPosition = position
        commitEpisodeChanges()
        cacheCurrentPlaybackState()
        updateNowPlayingInfo()

        Task {
            await PlayNextWidgetSync.publishPlaybackState()
            if currentEpisode != nil, currentPlaybackSource != .liveRemote {
                await flushSilenceGapTimeSaved()
                await playSessionTracker?.pauseSession(at: position)
            }
            WatchSyncCoordinator.refreshSoon(force: true)
        }
    }

    private func syncPlaybackStateFromObservedPlayer(_ observedPlayer: AVPlayer) {
        guard observedPlayer === videoPlayer else { return }
        if currentPlaybackSource == .liveRemote {
            switch observedPlayer.timeControlStatus {
            case .waitingToPlayAtSpecifiedRate:
                livePlaybackState = .buffering
            case .playing:
                livePlaybackState = .live
            case .paused:
                switch livePlaybackState {
                case .ended, .failed(_), .unsupported:
                    break
                default:
                    livePlaybackState = .paused
                }
            @unknown default:
                break
            }
            if observedPlayer.rate > 0 {
                isPlaying = true
            }
            return
        }

        if observedPlayer.rate > 0 || observedPlayer.timeControlStatus == .playing {
            unexpectedPauseReconciliationTask?.cancel()
            unexpectedPauseReconciliationTask = nil
            finishEpisodeTransitionBackgroundTask()
            donatePendingSiriMediaPlaybackIfNeeded()
            if isPlaying == false {
                // AVPlayer is already playing. In particular, never reactivate
                // the audio session from a KVO callback (including SharePlay).
                transitionToPlaying(
                    updateEngineRate: false,
                    preparePlaybackSource: false
                )
            }
        } else if PlaybackStateReconciliationPolicy.shouldMarkPaused(
            status: observedPlayer.timeControlStatus,
            rate: observedPlayer.rate,
            isPlaying: isPlaying,
            hasCurrentItem: observedPlayer.currentItem != nil,
            isActivatingPlayback: engine.isActivatingPlayback,
            isForeground: playbackPowerMode == .foreground
        ) {
            // iOS can pause AVPlayer without our interruption notification
            // arriving while the app is suspended. Debounce transient status
            // changes while a new item or audio session is being activated.
            scheduleUnexpectedPauseReconciliation()
        }
    }

    private func scheduleUnexpectedPauseReconciliation() {
        guard unexpectedPauseReconciliationTask == nil else { return }
        unexpectedPauseReconciliationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self else { return }
            self.unexpectedPauseReconciliationTask = nil
            guard Task.isCancelled == false else { return }
            let player = self.engine.avPlayer
            guard PlaybackStateReconciliationPolicy.shouldMarkPaused(
                status: player.timeControlStatus,
                rate: player.rate,
                isPlaying: self.isPlaying,
                hasCurrentItem: player.currentItem != nil,
                isActivatingPlayback: self.engine.isActivatingPlayback,
                isForeground: self.playbackPowerMode == .foreground
            ) else { return }
            self.transitionToPaused(pauseEngine: false)
        }
    }

    func enterBackgroundPlaybackMode() {
        guard playbackPowerMode != .background else { return }
        unexpectedPauseReconciliationTask?.cancel()
        unexpectedPauseReconciliationTask = nil
        playbackPowerMode = .background
        cancelTranscriptSynchronizationPreparation(reason: "background")
        restartPlaybackUpdatesIfNeeded()
        restartSleepTimerIfNeeded()
        updateNowPlayingInfo()

        Task {
            await captureCurrentPlaybackStateFromEngine(force: true)
        }
    }

    func enterForegroundPlaybackMode() async {
        // A background transition assertion is no longer needed once the app
        // is active. This also covers opening the app while a replacement item
        // is still buffering.
        finishEpisodeTransitionBackgroundTask()
        let powerModeChanged = playbackPowerMode != .foreground
        playbackPowerMode = .foreground
        restartSleepTimerIfNeeded()

        guard currentEpisodeURL != nil else { return }
        playPosition = sanitizedPosition(engine.currentTime())
        lastTranscriptSynchronizationPosition = nil
        requestTranscriptSynchronizationIfNeeded(at: playPosition)
        if currentEpisode?.chapters?.isEmpty == false {
            _ = updateCurrentChapter()
            updateChapterProgress()
        }
        updateNowPlayingInfo()
        if powerModeChanged {
            restartPlaybackUpdatesIfNeeded()
        }

        // Do not reactivate audio just because the previous UI said "playing".
        // YouTube or another app may have stopped AVPlayer while we were
        // suspended. Reconcile the actual state, then wait for an explicit
        // Play command or the system's permitted interruption resume event.
        syncPlaybackStateFromObservedPlayer(engine.avPlayer)
    }

    private func restartPlaybackUpdatesIfNeeded() {
        guard playbackTask != nil else { return }
        startPlaybackUpdates()
    }

    private func beginEpisodeTransitionBackgroundTask() {
#if canImport(UIKit)
        guard UIApplication.shared.applicationState == .background else { return }

        finishEpisodeTransitionBackgroundTask()
        let taskID = UIApplication.shared.beginBackgroundTask(
            withName: "StartNextPlaybackEpisode"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishEpisodeTransitionBackgroundTask()
            }
        }
        guard taskID != .invalid else {
            AppDiagnostics.log("Could not acquire background time for next episode")
            return
        }

        episodeTransitionBackgroundTaskID = taskID
        // This is a safety net, not the normal completion path. The task is
        // normally released by the AVPlayer rate/status observation above.
        episodeTransitionBackgroundTaskTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard Task.isCancelled == false else { return }
            self?.finishEpisodeTransitionBackgroundTask()
        }
#endif
    }

    private func finishEpisodeTransitionBackgroundTask() {
#if canImport(UIKit)
        episodeTransitionBackgroundTaskTimeout?.cancel()
        episodeTransitionBackgroundTaskTimeout = nil

        guard episodeTransitionBackgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(episodeTransitionBackgroundTaskID)
        episodeTransitionBackgroundTaskID = .invalid
#endif
    }

    private func restartSleepTimerIfNeeded() {
        guard sleepCountdown.endDate != nil || stopAfterChapterTarget != nil else { return }
        startSleepTimer()
    }

    private func transitionToPlaying(
        updateEngineRate: Bool,
        preparePlaybackSource: Bool,
        reloadSkipDurations: Bool = true
    ) {
        isPreviewingPlaybackContinuation = false
        if isPlaying == false {
            remoteCatchUpDeadline = playbackStartsAtChosenPosition ? nil : Date.now.addingTimeInterval(60)
            playbackStartsAtChosenPosition = false
        }
        playbackHandoffRevision &+= 1
        unexpectedPauseReconciliationTask?.cancel()
        unexpectedPauseReconciliationTask = nil
        let desiredRate = playbackRate
        let desiredEngineRate = silenceGapReductionActive
            ? AudioSilenceGapDetector.silenceReducedRate(for: desiredRate, level: silenceGapReductionLevel)
            : desiredRate

        // Start audio before caching progress or scheduling persistence/sync work.
        // In particular, MPRemoteCommandCenter invokes this path while the app is
        // backgrounded, where a queued main-actor task can otherwise be delayed
        // long enough to make AirPods and CarPlay appear unresponsive.
        if updateEngineRate {
            engine.resume(atRate: desiredEngineRate)
        }

        isPlaying = true
        updateNowPlayingInfo()
        Task { @MainActor in
            await PlayNextWidgetSync.publishPlaybackState()
            // First, so an outdated position is not published as the newest one.
            await catchUpWithRemotePlaybackIfNeeded()
            await publishPlaybackSessionIfChanged()
        }
        if reloadSkipDurations {
            loadSkipDurations()
        }
        startPlaybackUpdates()
        initRemoteCommandCenter()
        WatchSyncCoordinator.refreshSoon(force: true)

        let position = playPosition
        let currentEpisodeURL = currentEpisode?.url
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"

        Task {
            cacheCurrentPlaybackState()

            if preparePlaybackSource {
                await switchCurrentEpisodeToDownloadedCopyIfNeeded()
                await ensureDownloadForCurrentEpisodeIfNeeded()
            }

            if let currentEpisodeURL, currentPlaybackSource != .liveRemote {
                await playSessionTracker?.startOrUpdateSession(
                    episodeURL: currentEpisodeURL,
                    position: position,
                    rate: desiredRate,
                    appVersion: appVersion
                )
                await episodeActor?.addplaybackStartTimes(episodeURL: currentEpisodeURL, date: Date())
            }
        }
    }

    private func transitionToPaused(pauseEngine: Bool) {
        playbackHandoffRevision &+= 1
        unexpectedPauseReconciliationTask?.cancel()
        unexpectedPauseReconciliationTask = nil
        pendingSiriMediaPlaybackSnapshot = nil
        // Cancel pending activation before any late AVPlayer KVO can interpret
        // an explicitly requested pause as permission to start playback again.
        if pauseEngine {
            engine.pause()
        }
        isPlaying = false
        cancelTranscriptSynchronizationPreparation(reason: "paused")
        resetSilenceGapReduction(updateEngine: false)
        stopPlaybackUpdates()
        let pausePosition = sanitizedPosition(engine.currentTime())
        let pauseDuration = sanitizedPosition(engine.currentItemDuration())
        let pausedEpisode = currentPlaybackSource != .liveRemote && isPreviewingPlaybackContinuation == false
            ? currentEpisodeURL : nil
        if pausedEpisode != nil { publishPlaybackBeacon(at: pausePosition) }
        let pauseSilenceGapTimeSaved = pendingSilenceGapTimeSavedSeconds
        if pausedEpisode != nil { pendingSilenceGapTimeSavedSeconds = 0 }
        if pauseDuration > 0,
           pausePosition / pauseDuration >= 0.99,
           pausePosition < pauseDuration {
            AppDiagnostics.log(
                "Playback paused near end; retaining position \(pausePosition)s of \(pauseDuration)s"
            )
        }
        updateNowPlayingInfo()
        Task {
            if let pausedEpisode {
                if pausedEpisode == currentEpisodeURL, isPlaying {
                    await playSessionTracker?.recordSilenceGapTimeSaved(pauseSilenceGapTimeSaved, episodeURL: pausedEpisode)
                } else {
                    await playSessionTracker?.pauseSession(
                        at: pausePosition, episodeURL: pausedEpisode, silenceGapTimeSaved: pauseSilenceGapTimeSaved
                    )
                }
            }
            if let pausedEpisode, pausedEpisode == currentEpisodeURL, isPlaying == false {
                await captureCurrentPlaybackStateFromEngine(force: true)
            }
            await PlayNextWidgetSync.publishPlaybackState()
            WatchSyncCoordinator.refreshSoon(force: true)
        }
    }
    
    func listenToEvent() {
        engine.setInterruptionHandler { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.handleInterruptionBegan()
                case .pause:
                    self.pause()
                case .ended:
                    self.wasPlayingBeforeInterruption = false
                    AppDiagnostics.log("Interruption Ended Without Resume")
                case .resume:
                    let shouldResume = self.wasPlayingBeforeInterruption
                    self.wasPlayingBeforeInterruption = false
                    if shouldResume {
                        self.resumeAfterInterruption()
                    }
                case .activationFailed(let description):
                    // Error descriptions can include request details. Keep the
                    // diagnostic category-only; never persist a media URL or header.
                    AppDiagnostics.log("audio_session_activation_failed")
                    if self.currentPlaybackSource == .liveRemote {
                        self.livePlaybackState = .failed(description)
                    }
                    if self.isPlaying {
                        self.transitionToPaused(pauseEngine: true)
                    }
                    self.rebuildAudioEngine(reason: "activation_failed")
                case .mediaServicesReset:
                    self.rebuildAudioEngine(reason: "media_services_reset")
                case .finished:
                    self.handlePlaybackEndedEvent(source: "interruption_finished_event")
                }
            }
        }
    }

    private func handleInterruptionBegan(){
        AppDiagnostics.log("Interruption Began")
        pause()
    }
    
    private func resumeAfterInterruption(){
        AppDiagnostics.log("Interruption Ended")
        play(origin: .interruptionRecovery)
    }
    
    private func markPlaybackStart(_ stage: String) {
        playbackStartTimer?.mark(stage)
    }

    private func observePlaybackStartInEngine() {
        guard playbackStartTimer != nil else { return }
        engine.observeNextAudioStart { [weak self] stage in
            guard let self else { return }
            switch stage {
            case .sessionActive:
                markPlaybackStart("audio_session")
            case .audioStarted:
                markPlaybackStart("buffering")
                guard let summary = playbackStartTimer?.summary else { return }
                playbackStartTimer = nil
                AppDiagnostics.log("playback_start \(summary)")
                CrashBreadcrumbs.shared.record("playback_start", details: summary)
            }
        }
    }

    func play(origin: PlaybackRequestOrigin = .userInitiated){
        localPlaybackActionGeneration &+= 1
        StoreLaunchTimer.recordMilestone("play_command")
        playbackStartTimer = PlaybackStartTimer(kind: "resume")
        if origin == .userInitiated {
            armSiriMediaPlaybackDonationIfNeeded(origin: origin)
        } else {
            pendingSiriMediaPlaybackSnapshot = nil
        }
        observePlaybackStartInEngine()
        markPlaybackStart("prepare")
        transitionToPlaying(updateEngineRate: true, preparePlaybackSource: true)
    }

    private func armSiriMediaPlaybackDonationIfNeeded(origin: PlaybackRequestOrigin) {
        guard origin == .userInitiated,
              currentPlaybackSource != .liveRemote,
              let episode = currentEpisode else {
            pendingSiriMediaPlaybackSnapshot = nil
            return
        }

        siriMediaInteractionGeneration &+= 1
        let episodeIdentifier = SiriMediaIdentifier.episode(
            forStableIdentityKey: episode.stableEpisodeIdentityKey
        )
        let podcastIdentifier = episode.podcast.map {
            SiriMediaIdentifier.podcast(forStableIdentityKey: $0.stablePodcastIdentityKey)
        }
#if canImport(UIKit)
        let artworkData = currentArtworkImage?.jpegData(compressionQuality: 0.8)
#else
        let artworkData: Data? = nil
#endif
        pendingSiriMediaPlaybackSnapshot = SiriMediaPlaybackSnapshot(
            episodeIdentifier: episodeIdentifier,
            episodeTitle: episode.title,
            podcastIdentifier: podcastIdentifier,
            podcastTitle: episode.podcast?.title,
            podcastAuthor: episode.podcast?.author,
            artworkData: artworkData,
            resumePlayback: sanitizedPosition(playPosition) > 1,
            playbackSpeed: max(Double(playbackRate), 0.1),
            interactionGeneration: siriMediaInteractionGeneration
        )
    }

    private func donatePendingSiriMediaPlaybackIfNeeded() {
        guard let snapshot = pendingSiriMediaPlaybackSnapshot else { return }
        pendingSiriMediaPlaybackSnapshot = nil
        siriMediaInteractionDonationCoordinator.donateIfNeeded(snapshot)
    }

    private func playPreparedEpisode() async {
        observePlaybackStartInEngine()
        markPlaybackStart("prepare")
        engine.resume(atRate: playbackRate)
        transitionToPlaying(
            updateEngineRate: false,
            preparePlaybackSource: true,
            reloadSkipDurations: false
        )
    }
    
    

    func pause() {
        localPlaybackActionGeneration &+= 1
        transitionToPaused(pauseEngine: true)
    }
    
    func skipback(){
        guard currentPlaybackSource != .liveRemote else { return }
        jumpPlaypostion(by: -skipBackStep.seconds, protectLargeSeek: false)
        
    }
    
    func skipforward(){
        guard currentPlaybackSource != .liveRemote else { return }
        jumpPlaypostion(by: skipForwardStep.seconds, protectLargeSeek: false)
    }

    func remoteSkipBack() {
        guard currentPlaybackSource != .liveRemote else { return }
        if remoteSkipBackUsesChapter {
            Task {
                await skipToPreviousChapter(protectLargeSeek: false)
            }
            return
        }

        jumpPlaypostion(by: -skipBackStep.seconds, protectLargeSeek: false)
    }

    func remoteSkipForward() {
        guard currentPlaybackSource != .liveRemote else { return }
        if remoteSkipForwardUsesChapter {
            Task {
                await skipToNextChapter(protectLargeSeek: false)
            }
            return
        }

        jumpPlaypostion(by: skipForwardStep.seconds, protectLargeSeek: false)
    }
    
    func jumpPlaypostion(by seconds: Double, protectLargeSeek: Bool = true) {
        guard currentPlaybackSource != .liveRemote else { return }
        Task{
             let secondsToAdd = CMTimeMakeWithSeconds(seconds,preferredTimescale: 1)
             
             let now = CMTimeMakeWithSeconds(playPosition,preferredTimescale: 1)
             let jumpToTime = CMTimeAdd(now, secondsToAdd).seconds
             await jumpTo(time: jumpToTime, protectLargeSeek: protectLargeSeek)
         }
    }

    func jumpTo(time: Double, protectLargeSeek: Bool = true) async {
        guard currentPlaybackSource != .liveRemote else { return }
        localPlaybackActionGeneration &+= 1
        isPreviewingPlaybackContinuation = false
        if isLoadingEpisodePosition == false { remoteCatchUpDeadline = nil }
        let safeTime = max(0, time)
        cancelChapterSleepTimerForManualSeekIfNeeded(to: safeTime)
        if protectLargeSeek,
           pendingSkipProtectionOrigin == nil,
           let episodeURL = currentEpisodeURL {
            let enginePosition = sanitizedPosition(engine.currentTime())
            if let origin = currentSkipProtectionOrigin(position: enginePosition),
               SkipProtectionPolicy.shouldOfferUndo(
                from: origin.episodeURL,
                position: origin.position,
                to: episodeURL,
                position: safeTime
               ) {
                offerSkipProtectionUndo(from: origin)
            }
        }
        let cmTime = CMTime(seconds: safeTime, preferredTimescale: 600)

        await engine.seek(to: cmTime)

        playPosition = safeTime
        playbackHandoffRevision &+= 1
        updateNowPlayingInfo()
        await PlayNextWidgetSync.publishPlaybackState()
        _ = updateCurrentChapter()
        updateChapterProgress()
        cacheCurrentPlaybackState()
        await skipOverChapters()
        if isPlaying == false, isLoadingEpisodePosition == false {
            await saveCurrentPlaybackState(force: true)
        }
    }
    
    func setRate(_ rate: Float){
        localPlaybackActionGeneration &+= 1
        if rate > 0 { isPreviewingPlaybackContinuation = false }
        Task { await engine.setRate(rate) }
        isPlaying = rate > 0
        playbackRate = rate
        updateNowPlayingInfo()
        if isPlaying {
            startPlaybackUpdates()
        } else {
            cancelTranscriptSynchronizationPreparation(reason: "paused")
            stopPlaybackUpdates()
        }

    }


    
    private func stopPlaybackUpdates() {
        playbackTask?.cancel()
        playbackTask = nil
    }

    /// A publisher transcript for `episodeURL` appeared on screen: start
    /// enrichment now instead of waiting for the next playback interval.
    func transcriptTimingDemandDidChange(for episodeURL: URL) {
        guard episodeURL == currentEpisodeURL else { return }
        guard TranscriptSynchronizationStore.shared.isEnabled
                || TranscriptSynchronizationStore.shared.hasTimingDemand(for: episodeURL) else {
            cancelTranscriptSynchronizationPreparation(reason: "demand_lost")
            return
        }
        requestTranscriptSynchronizationIfNeeded(at: playPosition, force: true)
    }

    private func cancelTranscriptSynchronizationPreparation(reason: String, cancelService: Bool = true) {
        transcriptSynchronizationGeneration &+= 1
        let hadTask = transcriptSynchronizationTask != nil
        transcriptSynchronizationTask?.cancel()
        transcriptSynchronizationTask = nil
        if hadTask {
            AppDiagnostics.log("transcript_sync_prepare_cancel reason=\(reason)")
        }
        if cancelService {
            Task { await TranscriptSynchronizationService.shared.cancelAll() }
        }
    }

    private func transcriptPreparationIsEligible(
        generation: UInt64,
        episodeURL: URL,
        mediaURL: URL,
        containerID: ObjectIdentifier
    ) -> Bool {
        !Task.isCancelled
            && generation == transcriptSynchronizationGeneration
            && transcriptSynchronizationContainerID == containerID
            && currentEpisodeURL == episodeURL
            && transcriptPlaybackEligible
            && transcriptPlaybackMediaURL?.standardizedFileURL == mediaURL.standardizedFileURL
            && currentPlaybackSource == .local
            && isPlaying
            && playbackPowerMode == .foreground
            && hasActiveForegroundScene
            && (TranscriptSynchronizationStore.shared.isEnabled
                || TranscriptSynchronizationStore.shared.hasTimingDemand(for: episodeURL))
            && !EpisodeAIGenerationCoordinator.shared.isRunning(for: episodeURL)
            && !LiveTranscriptController.shared.isActive(episodeURL: episodeURL)
    }

    private func requestTranscriptSynchronizationIfNeeded(at audioTime: TimeInterval, force: Bool = false) {
        let episodeURL = currentEpisodeURL
        // Automatic while a publisher transcript is visible (#490); the
        // setting additionally enables it for all publisher playback.
        let onScreen = TranscriptSynchronizationStore.shared.hasTimingDemand(for: episodeURL)
        guard TranscriptSynchronizationStore.shared.isEnabled || onScreen,
              isPlaying,
              playbackPowerMode == .foreground,
              hasActiveForegroundScene,
              currentPlaybackSource == .local,
              currentPlaybackUsesAlternateMedia == false,
              mediaSelection == .primary,
              transcriptPlaybackEligible,
              let episodeURL,
              let mediaURL = transcriptPlaybackMediaURL,
              let libraryContainer = ModelContainerManager.shared.preparedContainer else {
            if transcriptSynchronizationTask != nil {
                cancelTranscriptSynchronizationPreparation(reason: "ineligible")
            }
            return
        }

        let containerID = ObjectIdentifier(libraryContainer)
        if let previousContainerID = transcriptSynchronizationContainerID,
           previousContainerID != containerID {
            cancelTranscriptSynchronizationPreparation(reason: "container_changed")
            Task { await TranscriptSynchronizationService.shared.invalidateInputCache(reason: "container_replaced") }
        }
        transcriptSynchronizationContainerID = containerID

        let episodeChanged = lastTranscriptSynchronizationEpisodeURL != episodeURL
        let previousPosition = lastTranscriptSynchronizationPosition
        let seekedBack = previousPosition.map { audioTime < $0 - 30 } ?? false
        let needsCoverage = !TranscriptSynchronizationStore.shared.hasVerifiedTimeline(for: episodeURL)
            || TranscriptSynchronizationStore.shared.isUnverifiedAudioTime(audioTime, episodeURL: episodeURL)
        // On screen, keep the rolling word-timing window ahead of the playhead.
        let interval: TimeInterval = onScreen || needsCoverage ? 15 : 240
        let intervalElapsed = previousPosition.map { audioTime - $0 >= interval } ?? (onScreen || audioTime >= 20)
        let seekedForward = onScreen && (previousPosition.map { audioTime > $0 + 45 } ?? false)
        guard force || episodeChanged || seekedBack || seekedForward || intervalElapsed else { return }
        // Optional work yields silently to Low Power Mode and heat; the next
        // tick retries once conditions recover.
        guard OptionalSpeechWorkPolicy.blocker() == nil else { return }
        // One Speech job per media: never alongside a full or live transcription.
        guard !EpisodeAIGenerationCoordinator.shared.isRunning(for: episodeURL),
              !LiveTranscriptController.shared.isActive(episodeURL: episodeURL) else { return }
        let playbackRate = playbackRate

        if let activeTask = transcriptSynchronizationTask,
           activeTask.isCancelled == false,
           lastTranscriptSynchronizationEpisodeURL == episodeURL,
           let lastPosition = lastTranscriptSynchronizationPosition,
           abs(audioTime - lastPosition) < 48 {
            return
        }
        // The service's own single-flight gate cancels the previous analysis
        // after this replacement has fetched its immutable input. Avoid
        // enqueueing a service-wide cancel concurrently with the new schedule.
        cancelTranscriptSynchronizationPreparation(reason: "superseded", cancelService: false)

        lastTranscriptSynchronizationEpisodeURL = episodeURL
        lastTranscriptSynchronizationPosition = audioTime
        transcriptSynchronizationGeneration &+= 1
        let generation = transcriptSynchronizationGeneration
        let mediaVariantID = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: mediaURL)
        AppDiagnostics.log("transcript_sync_prepare_queued forced=\(force)")
        transcriptSynchronizationTask = Task { [weak self] in
            guard let self else { return }
            let startedAt = Date()
            AppDiagnostics.log("transcript_sync_prepare_started")
            defer {
                let durationMilliseconds = max(0, Int(Date().timeIntervalSince(startedAt) * 1_000))
                AppDiagnostics.log("transcript_sync_prepare_finished duration_ms=\(durationMilliseconds)")
                if self.transcriptSynchronizationGeneration == generation {
                    self.transcriptSynchronizationTask = nil
                }
            }

            guard self.transcriptPreparationIsEligible(
                generation: generation,
                episodeURL: episodeURL,
                mediaURL: mediaURL,
                containerID: containerID
            ) else {
                AppDiagnostics.log("transcript_sync_prepare_stale stage=before_input")
                return
            }

            let service = TranscriptSynchronizationService.shared
            let input: TranscriptSynchronizationInput
            let worker: EpisodeActor
            switch await service.lookupInput(
                for: episodeURL,
                mediaVariantID: mediaVariantID,
                localMediaURL: mediaURL
            ) {
            case .hit(let cached):
                input = cached
                worker = await EpisodeActor.makeOffMain(modelContainer: libraryContainer)
            case .knownUnavailable:
                // Unchanged unavailable source: no actor, no database read.
                // Import, download, media replacement or library changes
                // invalidate this entry; otherwise it expires (#547).
                return
            case .miss(let cacheGeneration):
                AppDiagnostics.log("transcript_sync_input_fetch_started")
                worker = await EpisodeActor.makeOffMain(modelContainer: libraryContainer)
                guard self.transcriptPreparationIsEligible(
                    generation: generation,
                    episodeURL: episodeURL,
                    mediaURL: mediaURL,
                    containerID: containerID
                ) else {
                    AppDiagnostics.log("transcript_sync_prepare_stale stage=before_database")
                    return
                }
                let result = await worker.transcriptSynchronizationInputResult(for: episodeURL)
                // Rejected when any invalidation happened during the fetch.
                await service.recordInputResult(
                    result,
                    episodeURL: episodeURL,
                    mediaVariantID: mediaVariantID,
                    generation: cacheGeneration
                )
                switch result {
                case .available(let fetched):
                    input = fetched
                    AppDiagnostics.log("transcript_sync_input_fetch_finished result=success")
                case .unavailable(let reason):
                    AppDiagnostics.log("transcript_sync_input_fetch_finished result=unavailable reason=\(reason.rawValue)")
                    return
                }
            }

            guard self.transcriptPreparationIsEligible(
                generation: generation,
                episodeURL: episodeURL,
                mediaURL: mediaURL,
                containerID: containerID
            ) else {
                AppDiagnostics.log("transcript_sync_prepare_stale stage=before_schedule")
                return
            }

            await service.schedule(
                input: input,
                audioTime: audioTime,
                onScreen: TranscriptSynchronizationStore.shared.hasTimingDemand(for: episodeURL),
                playbackRate: playbackRate,
                libraryContainer: libraryContainer,
                episodeActor: worker,
                settingsActor: await self.settingsActor
            )
        }
    }
    
    

    private func startPlaybackUpdates() {
        stopPlaybackUpdates()
        let generation = playbackLoadGeneration
        let episodeURL = currentEpisodeURL
        let item = engine.avPlayer.currentItem
        playbackTask = Task { @MainActor [weak self] in
            guard let self,
                  let episodeURL,
                  let item,
                  self.isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item) else { return }
            let stream = engine.playbackStream(interval: playbackPowerMode.progressUpdateInterval)
            playbackEvents: for await event in stream {
                guard !Task.isCancelled,
                      self.isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item) else { break playbackEvents }
                switch event {
                case .position(let time):
                    let sanitizedTime = self.sanitizedPosition(time)
                    self.playPosition = sanitizedTime
                    await PlayNextWidgetSync.publishPlaybackPositionIfDue()
                    guard !Task.isCancelled,
                          self.isCurrentPlaybackLoad(generation, episodeURL: episodeURL, item: item) else { break playbackEvents }
                    self.requestTranscriptSynchronizationIfNeeded(at: sanitizedTime)
                    self.updateEpisodeProgress(to: sanitizedTime)
                    if self.finishAtOutroIfNeeded(
                        position: sanitizedTime,
                        source: "progress_update"
                    ) {
                        break
                    }
                case .ended:
                    let finalPosition = engine.currentTime()
                    let itemDuration = engine.currentItemDuration()
                    self.handlePlaybackEndedEvent(
                        source: "player_engine_stream",
                        observedPosition: finalPosition,
                        observedDuration: itemDuration,
                        trustedEndEvent: true
                    )
                }
            }
        }
    }

    private func handlePlaybackEndedEvent(
        source: String,
        observedPosition: Double? = nil,
        observedDuration: Double? = nil,
        trustedEndEvent: Bool = false
    ) {
        if currentPlaybackSource == .liveRemote {
            livePlaybackState = .ended
            isPlaying = false
            stopPlaybackUpdates()
            updateNowPlayingInfo()
            return
        }

        let episodeDuration = sanitizedPosition(currentEpisode?.duration)
        let itemDuration = sanitizedPosition(observedDuration)
        let observedPlaybackPosition = sanitizedPosition(observedPosition)
        let resolvedDuration = PlaybackTrimPolicy.validatedDuration(
            itemDuration: itemDuration > 0 ? itemDuration : nil,
            expectedDuration: episodeDuration > 0 ? episodeDuration : nil
        ) ?? 0
        let resolvedPosition = max(playPosition, observedPlaybackPosition)

        guard resolvedDuration > 0 else {
            AppDiagnostics.log("Ignoring ended event from \(source): episode duration unavailable")
            return
        }

        let finishThreshold = max(resolvedDuration * progressThreshold, resolvedDuration - 2.0)
        guard resolvedPosition >= finishThreshold else {
            playPosition = resolvedPosition
            cacheCurrentPlaybackState()
            let episodeToken = currentEpisodeURL.map {
                SHA256.hash(data: Data($0.absoluteString.utf8)).prefix(6)
                    .map { String(format: "%02x", $0) }.joined()
            } ?? "none"
            CrashBreadcrumbs.shared.record(
                "playback_early_end_ignored",
                details: "episode=\(episodeToken) source=\(source) position=\(resolvedPosition) item_duration=\(itemDuration) expected_duration=\(episodeDuration)"
            )
            AppDiagnostics.log(
                "early_end_ignored source=\(source) position=\(resolvedPosition) duration=\(resolvedDuration) item_duration=\(itemDuration) episode_duration=\(episodeDuration) trusted_signal=\(trustedEndEvent)"
            )
            return
        }

        playPosition = resolvedPosition
        AppDiagnostics.log(
            "playback_end_detected source=\(source) remaining=\(max(resolvedDuration - resolvedPosition, 0))s"
        )
        handlePlaybackFinished()
    }
    
    
    
    private var lastProgressSaveDate = Date.distantPast
    private var lastNowPlayingInfoUpdateDate = Date.distantPast
    
    private func updateEpisodeProgress(to time: Double) {
        guard isPlaying == true else { return }
        updateChapterEndSleepTimer(position: time)

        if let chapters, chapters.isEmpty == false {
            playPosition = chapterEvaluationPosition(for: time, snappingToUpcomingBoundary: true)
            let chapterChange = updateCurrentChapter()
            if playbackPowerMode.keepsContinuousUIProgress {
                updateChapterProgress()
            }
            if chapterChange {
                Task {
                    await skipIfNeeded(chapterChange: chapterChange)
                }
            }
        }

        let now = Date()
        if now.timeIntervalSince(lastProgressSaveDate) >= playbackPowerMode.progressSaveInterval {
            cacheCurrentPlaybackState()
            lastProgressSaveDate = now
            // Covers a device that is still playing, or was closed while it did.
            if PlaybackSessionBeaconStore.own.map({ now.timeIntervalSince($0.updatedAt) >= 120 }) ?? true {
                publishPlaybackBeacon(at: sanitizedPosition(playPosition))
            }
        }
    }

    private func updateChapterEndSleepTimer(position: Double) {
        guard let target = stopAfterChapterTarget,
              stopAfterChapterEpisodeURL == currentEpisodeURL,
              position >= target - 0.2 else { return }
        finishChapterSleepTimer(at: target)
    }
    
    // Helper to cascade skip consecutive skipped chapters and handle last skipped chapter
    private func skipIfNeeded(chapterChange: Bool) async {
        guard chapterChange else { return }
        await skipOverChapters()
    }

    private func skipOverChapters() async {
        guard isSkippingChapters == false, isInSharedListeningSession == false else { return }
        guard let segment = chapterSkipPlan.segment(at: playPosition) else { return }

        isSkippingChapters = true
        defer { isSkippingChapters = false }

        let chapterActor = await self.chapterActor
        for id in segment.chapterIDs {
            Task.detached(priority: .background) {
                await chapterActor?.markChapterAsSkipped(id)
            }
        }

        guard let resumeAt = segment.resumeAt else {
            guard segment.isExplicitlyBounded == false else { return }
            handlePlaybackFinished()
            return
        }

        guard segment.isExplicitlyBounded
            || resumeAt < (currentEpisode?.duration ?? .greatestFiniteMagnitude) else {
            handlePlaybackFinished()
            return
        }

        if let target = stopAfterChapterTarget,
           stopAfterChapterEpisodeURL == currentEpisodeURL,
           resumeAt >= target - 0.2 {
            finishChapterSleepTimer(at: target)
            return
        }

        // This seek is app-directed: the listener explicitly marked these
        // chapters as "don't play". It must never create skip-protection UI or
        // an undo notification, regardless of the skipped segment's length.
        await jumpTo(time: resumeAt, protectLargeSeek: false)
    }

    func chapterPlaybackPreferenceChanged(_ chapter: Marker, shouldPlay: Bool) {
        if let id = chapter.uuid {
            ruleDerivedAdvertisementChapterIDs.remove(id)
        }
        if shouldPlay == false && chapter.shouldPlay {
            ChapterSkipRecognition.shared.recordManuallySkippedChapter(chapter)
        }
        chapter.shouldPlay = shouldPlay
        rebuildChapterSkipPlan()
        configureChapterBoundaryObserver()

        if let id = chapter.uuid {
            Task(priority: .background) {
                let chapterActor = await self.chapterActor
                await chapterActor?.setShouldPlay(shouldPlay, for: id)
            }
        }

        guard shouldPlay == false,
              chapter == currentChapter else {
            return
        }

        Task {
            await skipOverChapters()
        }
    }
    
    
    func skipTo(chapter: Marker) async{
        guard let start = chapter.start else { return }

        if chapter.episode?.url == currentEpisodeURL {
            await jumpTo(time: start)
            return
        }

        if let newEpisode = chapter.episode {
            await playEpisode(newEpisode.url, playDirectly: true, startingAt: start)
        }
    }

    func skipTo(segment: ChapterTimelineSegment, in episode: Episode) async {
        guard segment.start.isFinite else { return }
        guard episode.url == currentEpisodeURL else {
            if let episodeURL = episode.url {
                await playEpisode(episodeURL, playDirectly: true, startingAt: segment.start)
            }
            return
        }
        await jumpTo(time: segment.start)
    }
    
    func skipToNextChapter(protectLargeSeek: Bool = true) async {
        if let segment = chapterSkipPlan.segment(at: playPosition),
           segment.isExplicitlyBounded,
           let resumeAt = segment.resumeAt {
            await jumpTo(time: resumeAt, protectLargeSeek: protectLargeSeek)
            return
        }

        let nextChapterSegment = chapterTimeline.first(where: { $0.start > playPosition + 0.5 })

        if let start = nextChapterSegment?.start {
            if let currentChapter,
               currentChapter.episode?.url == currentEpisodeURL,
               let chapterStart = currentChapter.start,
               ChapterSkipRecognition.isDeliberateNextChapterSkip(
                   position: playPosition,
                   chapterStart: chapterStart,
                   chapterEnd: start
               ) {
                ChapterSkipRecognition.shared.recordManuallySkippedChapter(currentChapter)
            }
             await jumpTo(time: start, protectLargeSeek: protectLargeSeek)
        }else if let end = currentChapterSegment?.end {
            await jumpTo(time: end, protectLargeSeek: protectLargeSeek)
        }
    }

    func skipToPreviousChapter(protectLargeSeek: Bool = true) async {
        guard chapterTimeline.isEmpty == false else { return }

        guard let targetChapter = chapterTimeline.last(where: { segment in
            segment.start < playPosition - 0.5
        }) ?? chapterTimeline.first else {
            return
        }

        await jumpTo(
            time: targetChapter.start,
            protectLargeSeek: protectLargeSeek
        )
    }
    
    func skipToChapterStart(protectLargeSeek: Bool = true) async {
        guard currentChapterSegment != nil else {
            return
        }
        if let start = currentChapterSegment?.start {
             await jumpTo(time: start, protectLargeSeek: protectLargeSeek)
        }
    }


    private func handlePlaybackFinished() {
        guard isPreviewingPlaybackContinuation == false else { return }
        stopPlaybackUpdates()
        let finishedEpisodeURL = currentEpisodeURL
        guard let finishedEpisodeURL else {
            finishingEpisodeURL = nil
            return
        }
        guard finishingEpisodeURL != finishedEpisodeURL else {
            AppDiagnostics.log("Ignoring duplicate playback finish for \(finishedEpisodeURL.redactedPodcastURLString)")
            return
        }
        finishingEpisodeURL = finishedEpisodeURL
        playbackHandoffRevision &+= 1
        let finalPlaybackPosition = max(playPosition, currentEpisode?.duration ?? 0.0)
        let playbackPlaylistID = currentPlaybackPlaylistID
        let episodeToken = SHA256.hash(data: Data(finishedEpisodeURL.absoluteString.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        AppDiagnostics.log(
            "completion_transaction_started episode=\(episodeToken) playlist=\(playbackPlaylistID?.uuidString ?? "none")"
        )
        PlaybackProgressDefaultsStore.savePendingCompletion(
            episodeURL: finishedEpisodeURL,
            playlistID: playbackPlaylistID,
            finalPlaybackPosition: finalPlaybackPosition
        )
        beginEpisodeTransitionBackgroundTask()

        Task {
            let continuePlaying = await settingsActor?.getContiniousPlay() ?? true
            let sleepTimerContinuePlaying = !stopAfterEpisode

            let queuedSuccessor: URL?
            do {
                queuedSuccessor = try await commitFinishedEpisode(
                    episodeURL: finishedEpisodeURL,
                    finalPlaybackPosition: finalPlaybackPosition,
                    playlistID: playbackPlaylistID
                )
            } catch {
                // Keep the episode and exact final position available for retry.
                // The durable pending marker remains the recovery source.
                AppDiagnostics.log(
                    "completion_transaction_failed error=\(String(describing: type(of: error)))"
                )
                finishingEpisodeURL = nil
                finishEpisodeTransitionBackgroundTask()
                return
            }

            let nextEpisodeURL: URL?
            if sleepTimerContinuePlaying,
               continuePlaying,
               isInSharedListeningSession == false,
               queuedSuccessor != nil {
                nextEpisodeURL = queuedSuccessor
            } else {
                // In a SharePlay session each participant's queue differs, so
                // auto-advancing would split the group; stop at the end instead.
                nextEpisodeURL = nil
            }

            // Clear the in-memory playback state only after the durable completion
            // phase. A failed phase leaves a retry marker in UserDefaults and does
            // not silently advance to a successor.
            await resetPlaybackStateForFinishedEpisode(refreshPresentation: nextEpisodeURL == nil)

            if let nextEpisodeURL {
                AppDiagnostics.log(
                    "Successor activated after completion commit: \(nextEpisodeURL.redactedPodcastURLString)"
                )
                await playEpisode(
                    nextEpisodeURL,
                    playDirectly: true,
                    playbackOrigin: .automatic,
                    skipProtectionBehavior: .ignore
                )

                // Keep the lease while the replacement item activates its
                // audio session. If loading failed before it installed the
                // next item, there is nothing left for the lease to protect.
                if currentEpisodeURL != nextEpisodeURL {
                    finishEpisodeTransitionBackgroundTask()
                }
            } else {
                // Nothing follows, so there is nothing left to stop.
                if currentEpisodeURL == nil {
                    if isSleepTimerActive { endSleepTimer() }
                    isPlaying = false
                }
                finishingEpisodeURL = nil
                finishEpisodeTransitionBackgroundTask()
            }
        }
    }

    /// Completes the finished episode before playback state is cleared or the
    /// transition lease is released. A failed queue mutation is left in the
    /// pending-completion store so the next launch retries it before restoring
    /// playback.
    private func commitFinishedEpisode(
        episodeURL: URL,
        finalPlaybackPosition: Double,
        playlistID: UUID?
    ) async throws -> URL? {
        guard let episodeActor = await episodeActor else {
            throw EpisodeCompletionError.episodeNotFound(episodeURL)
        }

        AppDiagnostics.log("completion_episode_state_started")
        try await episodeActor.commitFinishedEpisode(
            episodeURL: episodeURL,
            finalPlaybackPosition: finalPlaybackPosition
        )
        AppDiagnostics.log("episode_state_committed")

        let successor: URL?
        if let playlistID {
            guard let container = ModelContainerManager.shared.preparedContainer else {
                throw PlaylistCompletionError.playbackPlaylistUnavailable
            }
            let playlistActor: PlaylistModelActor? = await ModelActorBootstrap.makeOffMain(label: "PlayerPlaylistActor") {
                try? PlaylistModelActor(modelContainer: container, playlistID: playlistID)
            }
            guard let playlistActor else {
                throw PlaylistCompletionError.playbackPlaylistUnavailable
            }
            successor = try await playlistActor.dequeueFinishedEpisodeAndReturnNext(
                after: episodeURL
            )
            AppDiagnostics.log("local_playlist_removal_committed playlist=\(playlistID.uuidString)")
        } else {
            // This episode was not supplied by the selected queue. Remove
            // any stale copies without inventing a successor.
            guard let container = ModelContainerManager.shared.preparedContainer else {
                throw PlaylistCompletionError.playbackPlaylistUnavailable
            }
            let playlistActor: PlaylistModelActor? = await ModelActorBootstrap.makeOffMain(label: "PlayerPlaylistActor") {
                try? PlaylistModelActor(modelContainer: container)
            }
            guard let playlistActor else {
                throw PlaylistCompletionError.playbackPlaylistUnavailable
            }
            try await playlistActor.removeFromAllPlaylists(episodeURL: episodeURL)
            successor = nil
        }

        PlaybackProgressDefaultsStore.removeProgress(for: episodeURL)
        PlaybackProgressDefaultsStore.removePendingCompletion(for: episodeURL)
        AppDiagnostics.log("completion_transaction_committed")
        NotificationCenter.default.post(name: .inboxDidChange, object: nil)
        WatchSyncCoordinator.refreshSoon(force: true)
        return successor
    }

    private func retryPendingFinishedEpisode() async {
        for pending in PlaybackProgressDefaultsStore.allPendingCompletions() {
            AppDiagnostics.log(
                "pending_completion_recovered episode=\(pending.episodeURL.redactedPodcastURLString)"
            )
            do {
                _ = try await commitFinishedEpisode(
                    episodeURL: pending.episodeURL,
                    finalPlaybackPosition: pending.finalPlaybackPosition,
                    playlistID: pending.playlistID
                )
            } catch {
                AppDiagnostics.log(
                    "pending_completion_retry_failed error=\(String(describing: type(of: error)))"
                )
                break
            }
        }
    }

    /// Resets the in-memory state left behind by the episode that just finished, so the next
    /// episode can be loaded without inheriting stale chapters/artwork/audio-processing state.
    private func resetPlaybackStateForFinishedEpisode(refreshPresentation: Bool) async {
        stopPlaybackUpdates()
        adDetectionTask?.cancel()
        adDetectionTask = nil
        adDetectionEnabled = false
        currentEpisode = nil
        currentEpisodeURL = nil
        activePlaybackEpisodeURL = nil
        currentPlaybackPlaylistID = nil
        currentChapter = nil
        chapterProgress = nil
        nextChapter = nil
        chapters = []
        chapterTimeline = []
        currentChapterSegment = nil
        nextChapterSegment = nil
        ruleDerivedAdvertisementChapterIDs.removeAll()
        advancePlaybackLoadGeneration()
        configureChapterBoundaryObserver()
        currentPlaybackSource = nil
        currentPlaybackUsesAlternateMedia = false
        mediaSelection = .primary
        transcriptPlaybackMediaURL = nil
        transcriptPlaybackEligible = false
        cancelTranscriptSynchronizationPreparation(reason: "playback_reset")
        resetSilenceGapReduction(updateEngine: false)
        await flushSilenceGapTimeSaved()
#if !os(watchOS)
        currentAudioPlaybackProcessor = nil
        audioProcessedItem = nil
#endif
        lastProgressSaveDate = .distantPast

        // Only refresh the widget/watch for an "empty" state when there is no next episode.
        // When a next episode follows, `playEpisode` refreshes them with the correct URL.
        if refreshPresentation {
            if let container = ModelContainerManager.shared.preparedContainer {
                await PlayNextWidgetSync.refresh(using: container, currentEpisodeURL: nil)
            }
            WatchSyncCoordinator.refreshSoon(force: true)
        }
    }

    private func ensureDownloadForCurrentEpisodeIfNeeded() async {
        guard playbackPowerMode == .foreground else { return }
        guard currentPlaybackSource == .remote,
              currentPlaybackUsesAlternateMedia == false,
              let episode = currentEpisode,
              episode.metaData?.calculatedIsAvailableLocally != true,
              let remoteURL = episode.url else {
            return
        }

        _ = await DownloadManager.shared.download(
            from: remoteURL,
            saveTo: episode.localFile,
            profile: accessProfile(for: episode),
            networkTrackingProtectionEnabled: PodcastNetworkPrivacyPolicy.isEnabled(forPodcast: episode.podcast)
        )
    }

    private func handleDownloadFinished(for episodeURL: URL) async {
        // A completed download can turn a known "missing local media"
        // transcript input into an available one, for any episode.
        await TranscriptSynchronizationService.shared.invalidateInputCache(
            for: episodeURL,
            reason: "download_finished"
        )
        guard currentEpisodeURL == episodeURL else { return }
        // The completed file can contain a local cover even when the feed image
        // request failed earlier. Reconcile artwork independently of audio swap.
        scheduleCurrentArtworkUpdate()
        await switchCurrentEpisodeToDownloadedCopyIfNeeded()
    }

    /// Replaces a streamed primary item with its completed local copy while
    /// preserving playback state. Transcription uses this before matching
    /// timed recognition to the audio currently being heard.
    func switchCurrentEpisodeToDownloadedCopyIfNeeded() async {
        guard currentPlaybackSource == .remote,
              currentPlaybackUsesAlternateMedia == false,
              let episode = currentEpisode,
              let localFile = episode.localFile,
              FileManager.default.fileExists(atPath: localFile.path) else {
            return
        }

        let replacementItem = PreciseMediaAsset.playerItem(url: localFile)
        let replacementDuration = replacementItem.duration.seconds
        if replacementDuration.isNormal,
           let acceptedDuration = PlaybackTrimPolicy.validatedDuration(
                itemDuration: replacementDuration,
                expectedDuration: currentEpisode?.duration
           ),
           currentEpisode?.duration != acceptedDuration {
            currentEpisode?.duration = acceptedDuration
        }

        let preservedPosition = max(0, playPosition)
        let wasPlaying = isPlaying
        let preservedRate = playbackRate
        let hadPlaybackUpdates = playbackTask != nil
        let playbackGeneration = advancePlaybackLoadGeneration()

        cancelTranscriptSynchronizationPreparation(reason: "media_changed")
        if let currentEpisodeURL {
            Task { await TranscriptSynchronizationService.shared.invalidateInputCache(for: currentEpisodeURL) }
        }

        await resetPlaybackAudioProcessing(for: replacementItem)
        engine.replaceCurrentItem(with: replacementItem)
        activePlaybackEpisodeURL = currentEpisodeURL
        currentPlaybackSource = .local
        updateTranscriptPlaybackMetadata(
            for: episode,
            playback: (item: replacementItem, source: .local, usesAlternateMedia: false)
        )
        if let episodeURL = currentEpisodeURL {
            schedulePlaybackAudioProcessing(
                for: replacementItem,
                episodeURL: episodeURL,
                generation: playbackGeneration
            )
        }
        await engine.seek(to: CMTime(seconds: preservedPosition, preferredTimescale: 600))

        playPosition = preservedPosition
        updateNowPlayingInfo()
        _ = updateCurrentChapter()
        updateChapterProgress()

        if hadPlaybackUpdates {
            startPlaybackUpdates()
        }

        if wasPlaying {
            await engine.setRate(preservedRate)
        }

        // Derived chapters belong to a media file, and this is a different one.
        if let episodeURL = currentEpisodeURL, currentEpisode === episode {
            updateChapters()
            await configureAdvertisementDetection(for: episode, episodeURL: episodeURL)
        }
    }
    

    
    // Always call this function to update nowPlayingInfo—when artwork, position, or rate changes.
    private func updateNowPlayingInfo(artwork: MPMediaItemArtwork? = nil) {
        guard let episode = currentEpisode else { return }
        let effectivePlaybackRate: Float = isPlaying ? playbackRate : 0.0
        lastNowPlayingInfoUpdateDate = Date()
    
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist:  episode.displayPodcastTitle ?? episode.podcast?.author ?? episode.author ?? "",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: playPosition,
            MPNowPlayingInfoPropertyPlaybackRate: effectivePlaybackRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let duration = episode.duration, duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        nowPlayingInfoActor.updateInfo(info)
    }
    
    func setupStaticNowPlayingInfo() {
        updateNowPlayingInfo()
    }
    
    func initRemoteCommandCenter(){
        _ = RemoteCommandCenter.shared
        RemoteCommandCenter.shared.updateCommandAvailability()
    }

    private func updateRemoteCommandAvailabilityIfInitialized() {
        guard RemoteCommandCenter.didInitialize else { return }
        RemoteCommandCenter.shared.updateCommandAvailability()
    }
    
    func createBookmark() async throws {
        guard let currentEpisodeURL,
              let container = ModelContainerManager.shared.preparedContainer else {
            throw BookmarkSaveError.episodeUnavailable
        }
        try await EpisodeActor.makeOffMain(modelContainer: container)
            .createBookmark(for: currentEpisodeURL, at: playPosition)
    }
    
  
    /// Keeps one resolved artwork image for both the in-app player and Now Playing.
    /// The only synchronous operation here is an in-memory cache lookup; decoding,
    /// disk access, and downloads stay outside the main actor.
    private func scheduleCurrentArtworkUpdate() {
        artworkLoadGeneration &+= 1
        let generation = artworkLoadGeneration
        artworkLoadTask?.cancel()
        artworkLoadTask = nil

        guard let episode = currentEpisode else {
            currentArtworkEpisodeURL = nil
            applyCurrentArtwork(nil, identity: nil)
            return
        }
        let episodeIdentityURL = episode.url ?? currentEpisodeURL
        if currentArtworkEpisodeURL != episodeIdentityURL {
            currentArtworkEpisodeURL = episodeIdentityURL
            // Never carry a previous episode's image into the new episode.
            applyCurrentArtwork(nil, identity: nil)
        }

        let chapter = currentChapter.flatMap { candidate in
            episode.preferredChapters.contains { episodeChapter in
                episodeChapter === candidate ||
                    (candidate.uuid != nil && episodeChapter.uuid == candidate.uuid)
            } ? candidate : nil
        }
        let chapterData = chapter?.imageData.flatMap { $0.isEmpty ? nil : $0 }
        let podcastImageURL = episode.podcast?.imageURL
        let preferredImageURLs = PlayerArtworkUpdatePolicy.orderedImageURLs(
            chapterURL: chapter?.image,
            episodeURL: episode.imageURL,
            podcastURL: podcastImageURL
        )
        let profile = SharedImageRepository.artworkProfile(accessProfile(for: episode))
        let localArtworkURL: URL? = {
            guard mediaSelection == .primary,
                  episode.source == .sideLoaded || episode.metaData?.isAvailableLocally == true,
                  let localFile = episode.localFile else { return nil }
            return localFile
        }()

        if chapterData == nil,
           let primaryURL = preferredImageURLs.first,
           let cachedImage = SharedImageRepository.cachedImage(
               for: primaryURL,
               profileID: profile?.id
           ) {
            applyCurrentArtwork(
                cachedImage,
                identity: Self.artworkIdentity(for: primaryURL, profileID: profile?.id)
            )
            return
        }

        artworkLoadTask = Task(priority: .userInitiated) { [weak self] in
            var attempt = 0
            let chapterHasArtworkCandidate = chapterData != nil || chapter?.image != nil
            var localFallbackAttempted = false
            if !chapterHasArtworkCandidate, let localArtworkURL,
               let image = await EmbeddedAudioArtworkService.shared.thumbnail(for: localArtworkURL) {
                localFallbackAttempted = true
                let identity = await Task.detached(priority: .utility) {
                    Self.embeddedArtworkIdentity(for: localArtworkURL)
                }.value
                guard Task.isCancelled == false,
                      let self,
                      artworkLoadGeneration == generation else { return }
                if let identity {
                    if case .chapterData = currentArtworkIdentity {
                        // Existing chapter image remains the most specific source.
                    } else {
                        applyCurrentArtwork(image, identity: .embeddedFile(identity))
                    }
                }
            }
            while !Task.isCancelled {
                let resolvedArtwork = await Self.loadCurrentArtwork(
                    chapterData: chapterData,
                    imageURLs: preferredImageURLs,
                    profile: profile
                )
                guard Task.isCancelled == false,
                      let self,
                      artworkLoadGeneration == generation else { return }
                var retryURLs = preferredImageURLs
                if let resolvedArtwork {
                    applyCurrentArtwork(resolvedArtwork.image, identity: resolvedArtwork.identity)
                    retryURLs = PlayerArtworkUpdatePolicy.higherPriorityImageURLs(
                        than: resolvedArtwork.identity,
                        among: preferredImageURLs,
                        profileID: profile?.id
                    )
                    if retryURLs.isEmpty {
                        artworkLoadTask = nil
                        return
                    }
                } else if !localFallbackAttempted, let localArtworkURL {
                    localFallbackAttempted = true
                    if let image = await EmbeddedAudioArtworkService.shared.thumbnail(for: localArtworkURL) {
                        let identity = await Task.detached(priority: .utility) {
                            Self.embeddedArtworkIdentity(for: localArtworkURL)
                        }.value
                        guard Task.isCancelled == false,
                              artworkLoadGeneration == generation else { return }
                        if let identity {
                            if case .chapterData = currentArtworkIdentity {
                                // Keep an already visible chapter image stable.
                            } else {
                                applyCurrentArtwork(image, identity: .embeddedFile(identity))
                            }
                        }
                    }
                }

                let retryKeys = retryURLs.map {
                    SharedImageRepository.recoveryKey(for: $0, profileID: profile?.id)
                }
                var delays: [TimeInterval] = []
                for key in retryKeys {
                    if let delay = await ArtworkRecoveryCoordinator.shared.retryDelayRemaining(for: key) {
                        delays.append(delay)
                    }
                }
                guard !delays.isEmpty else {
                    artworkLoadTask = nil
                    return
                }
                attempt += 1
                let policyDelay = ArtworkRetryPolicy.transientDelay(attempt: attempt)
                let wait = max(delays.min() ?? policyDelay, ArtworkRetryPolicy.minimumConnectivityGap)
                do {
                    try await Task.sleep(for: .seconds(wait))
                } catch {
                    return
                }
            }
        }
    }

    private func applyCurrentArtwork(_ image: UIImage?, identity: PlayerArtworkIdentity?) {
        if PlayerArtworkUpdatePolicy.shouldApply(
            resolvedIdentity: identity,
            currentIdentity: currentArtworkIdentity,
            hasImage: image != nil
        ) == false {
            return
        }

        currentArtworkIdentity = identity
        currentArtworkImage = image
        if let image {
            nowPlayingInfoActor.setArtwork(image)
        } else {
            nowPlayingInfoActor.setArtwork(nil)
        }
        Task { @MainActor in
            await PlayNextWidgetSync.publishPlaybackState()
        }
    }

    nonisolated private static func artworkIdentity(for url: URL, profileID: String?) -> PlayerArtworkIdentity {
        .url(url.absoluteString, profileID: profileID)
    }

    nonisolated private static func embeddedArtworkIdentity(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        return "\(url.standardizedFileURL.path)|\(size)|\(modified.timeIntervalSince1970)"
    }

    nonisolated private static func loadCurrentArtwork(
        chapterData: Data?,
        imageURLs: [URL],
        profile: PodcastAccessProfile?
    ) async -> ResolvedArtwork? {
        if let chapterData,
           let chapterImage = await Task.detached(priority: .userInitiated, operation: {
               ImageLoaderAndCache.makeUIImage(from: chapterData)
           }).value {
            let digest = SHA256.hash(data: chapterData).map { String(format: "%02x", $0) }.joined()
            return ResolvedArtwork(image: chapterImage, identity: .chapterData(digest))
        }

        var loadedURLs = Set<URL>()
        for imageURL in imageURLs where loadedURLs.insert(imageURL).inserted {
            if Task.isCancelled { return nil }
            if let image = await ImageLoaderAndCache.loadUIImage(
                from: imageURL,
                profile: profile
            ) {
                return ResolvedArtwork(
                    image: image,
                    identity: artworkIdentity(for: imageURL, profileID: profile?.id)
                )
            }
        }
        return nil
    }
}
