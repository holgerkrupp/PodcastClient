//
//  Settings.swift
//  Raul
//
//  Created by Holger Krupp on 29.06.25.
//


import Foundation
import CryptoKit
import SwiftData
import Observation
import AVFoundation
import UniformTypeIdentifiers

extension Notification.Name {
    static let podcastSettingsDidChange = Notification.Name("podcastSettingsDidChange")
    static let livePodcastNotificationTapped = Notification.Name("livePodcastNotificationTapped")
}

/// Stable keys for the field-level override document. Keep this list additive:
/// older clients ignore unknown keys while newer clients preserve them.
enum PodcastSettingsOverrideField: String, Codable, CaseIterable, Sendable {
    case playbackSpeed
    case reduceSilenceGapsEnabled
    case silenceGapReductionLevel
    case voiceEnhancementEnabled
    case equalizerPreset
    case cutFront
    case cutEnd
    case skipForward
    case skipBack
    case skipForwardBehavior
    case skipBackBehavior
    case autoDownload
    case autoDownloadEpisodeCount
    case autoDownloadSelection
    case autoDownloadNetworkMode
    case autoDownloadIncludesArchivedEpisodes
    case autoDownloadFilterJSON
    case archiveFileRetentionDays
    case playnextPosition
    case ignoresNewEpisodes
    case defaultPlaylistSyncID
    case autoSkipKeywords
    case networkTrackingProtectionEnabled
    case enableAdvertisementDetection
    case enableLiveItemNotifications
}

struct PodcastSettingsOverridePayload: Codable, Hashable, Sendable {
    var schemaVersion: Int = 1
    var values: [String: String] = [:]

    var encodedString: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    init(encodedString: String?) {
        guard let encodedString,
              let data = encodedString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Self.self, from: data) else {
            self.init()
            return
        }
        self = payload
    }

    init(schemaVersion: Int = 1, values: [String: String] = [:]) {
        self.schemaVersion = schemaVersion
        self.values = values
    }

    subscript(field: PodcastSettingsOverrideField) -> String? {
        get { values[field.rawValue] }
        set { values[field.rawValue] = newValue }
    }

    static func allCustomizableFields(from settings: PodcastSettings) -> Self {
        var result = Self()
        result[.playbackSpeed] = settings.playbackSpeed.map { String(describing: $0) } ?? ""
        result[.reduceSilenceGapsEnabled] = String(settings.reduceSilenceGapsEnabled)
        result[.silenceGapReductionLevel] = settings.silenceGapReductionLevel.rawValue
        result[.voiceEnhancementEnabled] = String(settings.voiceEnhancementEnabled)
        result[.equalizerPreset] = settings.equalizerPreset.rawValue
        result[.cutFront] = String(settings.cutFront ?? 0)
        result[.cutEnd] = String(settings.cutEnd ?? 0)
        result[.skipForward] = String(settings.skipForward.rawValue)
        result[.skipBack] = String(settings.skipBack.rawValue)
        result[.skipForwardBehavior] = settings.skipForwardBehavior.rawValue
        result[.skipBackBehavior] = settings.skipBackBehavior.rawValue
        result[.autoDownload] = String(settings.autoDownload)
        result[.autoDownloadEpisodeCount] = String(settings.autoDownloadEpisodeCount)
        result[.autoDownloadSelection] = settings.autoDownloadSelection.rawValue
        result[.autoDownloadNetworkMode] = settings.autoDownloadNetworkMode.rawValue
        result[.autoDownloadIncludesArchivedEpisodes] = String(settings.autoDownloadIncludesArchivedEpisodes)
        result[.autoDownloadFilterJSON] = settings.autoDownloadFilterJSON ?? ""
        result[.archiveFileRetentionDays] = String(settings.archiveFileRetentionDays)
        result[.playnextPosition] = (try? String(decoding: JSONEncoder().encode(settings.playnextPosition), as: UTF8.self))
        result[.ignoresNewEpisodes] = String(settings.ignoresNewEpisodes)
        result[.defaultPlaylistSyncID] = settings.defaultPlaylistSyncID ?? ""
        result[.autoSkipKeywords] = try? String(decoding: JSONEncoder().encode(settings.autoSkipKeywords), as: UTF8.self)
        result[.networkTrackingProtectionEnabled] = settings.networkTrackingProtectionEnabled.map(String.init) ?? ""
        result[.enableAdvertisementDetection] = String(settings.enableAdvertisementDetection)
        result[.enableLiveItemNotifications] = String(settings.enableLiveItemNotifications)
        return result
    }
}

enum EqualizerPreset: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case flat
    case speechClarity
    case warm
    case bassCut

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flat: String(localized: "Flat")
        case .speechClarity: String(localized: "Speech Clarity")
        case .warm: String(localized: "Warm")
        case .bassCut: String(localized: "Bass Cut")
        }
    }
}


/// The "New episodes go to" choice. "Do Nothing" is kept in the override
/// payload because a new `Playlist.Position` case would change the frozen
/// library schema.
enum NewEpisodeDestination: CaseIterable, Hashable, Sendable {
    case inbox, top, bottom, nothing
}

extension PodcastSettings {
    var ignoresNewEpisodes: Bool {
        PodcastSettingsOverridePayload(encodedString: fieldOverridesJSON)[.ignoresNewEpisodes] == "true"
    }

    var newEpisodeDestination: NewEpisodeDestination {
        get {
            if ignoresNewEpisodes { return .nothing }
            return switch playnextPosition {
            case .none: .inbox
            case .front: .top
            case .end: .bottom
            }
        }
        set {
            // A podcast row without a payload still counts all of its stored
            // values as its own; keep them when creating one.
            var payload = fieldOverridesJSON == nil && podcast != nil
                ? PodcastSettingsOverridePayload.allCustomizableFields(from: self)
                : PodcastSettingsOverridePayload(encodedString: fieldOverridesJSON)
            playnextPosition = switch newValue {
            case .inbox, .nothing: .none
            case .top: .front
            case .bottom: .end
            }
            payload[.playnextPosition] = (try? JSONEncoder().encode(playnextPosition))
                .map { String(decoding: $0, as: UTF8.self) }
            payload[.ignoresNewEpisodes] = String(newValue == .nothing)
            fieldOverridesJSON = payload.encodedString
        }
    }
}

/// Device-local storage for settings added after the library schema was frozen.
/// Observable, so SwiftUI refreshes as it would for a stored model property.
final class LocalSettingFlags: Observable, Sendable {
    static let shared = LocalSettingFlags()

    private let registrar = ObservationRegistrar()
    private var revision: Int { 0 }

    subscript(key: String) -> Bool {
        get {
            registrar.access(self, keyPath: \.revision)
            return UserDefaults.standard.bool(forKey: key)
        }
        set {
            guard UserDefaults.standard.bool(forKey: key) != newValue else { return }
            registrar.withMutation(of: self, keyPath: \.revision) {
                UserDefaults.standard.set(newValue, forKey: key)
            }
        }
    }
}

@Model
class PodcastSettings {
    static let globalSettingsTitle = "de.holgerkrupp.podbay.queue"

    var id = UUID()
    var title:String?
    var isEnabled:Bool = true
    /// Per-podcast override for the app-wide network tracking protection preference.
    /// Nil keeps older/custom records inheriting the current global value.
    var networkTrackingProtectionEnabled: Bool?
    
    var autoDownload:Bool = false
    var autoDownloadEpisodeCount: Int = 3
    var autoDownloadSelectionRawValue: String? = AutoDownloadSelection.newestUnplayed.rawValue
    var autoDownloadNetworkModeRawValue: String? = AutoDownloadNetworkMode.wifiAndCellular.rawValue
    var autoDownloadIncludesArchivedEpisodes: Bool = true
    /// JSON keeps the optional policy backward-compatible with existing stores.
    var autoDownloadFilterJSON: String?
    var playnextPosition:Playlist.Position = Playlist.Position.none
    var defaultPlaylistID: UUID?
    /// Cross-device identity (`Playlist.storeSplitSyncID`) of the playlist the
    /// user chose for automatic routing. When set it is authoritative:
    /// `defaultPlaylistID` is only this device's resolved local UUID and is nil
    /// while the chosen playlist has not reached this device. Local-only
    /// (SharedDatabase); never a CloudKit field. Resolve targets through
    /// `PodcastPlaylistTargetResolver` rather than reading either field alone.
    var defaultPlaylistSyncID: String?
    /// Versioned field-level overrides. A missing key inherits the global or
    /// assigned profile value; a present key may encode an explicit OFF or
    /// explicit nil without copying unrelated settings.
    var settingsSchemaVersion: Int = 1
    var fieldOverridesJSON: String?
    /// Stable route definitions are portable; the local UUID is only a cache.
    var automaticRoutesJSON: String?
    var assignedProfileSyncID: String?
    var playbackSpeed:Float? = 1.0
    var reduceSilenceGapsEnabled: Bool = false
    var silenceGapReductionLevelRawValue: String? = SilenceGapReductionLevel.low.rawValue
    var voiceEnhancementEnabled: Bool = false
    var equalizerPresetRawValue: String? = EqualizerPreset.flat.rawValue
    var equalizerPreset: EqualizerPreset {
        get { EqualizerPreset(rawValue: equalizerPresetRawValue ?? "") ?? .flat }
        set { equalizerPresetRawValue = newValue.rawValue }
    }
    var autoSkipKeywords:[skipKey] = [] // to create a function to skip chapters with specific keywords
    /// Seconds automatically skipped when an episode starts from its beginning.
    /// Optional storage is retained for compatibility with existing SwiftData stores;
    /// a missing value is treated as zero everywhere.
    var cutFront:Float? = 0
    /// Seconds before the media end at which an episode is treated as finished.
    var cutEnd:Float? = 0
    
    var skipForward:SkipSteps = SkipSteps.thirty
    var skipBack: SkipSteps = SkipSteps.fifteen
    var skipForwardBehaviorRawValue: String? = SkipButtonBehavior.seconds.rawValue
    var skipBackBehaviorRawValue: String? = SkipButtonBehavior.seconds.rawValue

    /// Number of days archived episode files should be kept locally before cleanup may delete them.
    var archiveFileRetentionDays: Int = 7
    
    
    // Secret Settings that should only be applied on global way:
    var markAsPlayedAfterSubscribe: Bool = true
    var playSumAdjustedbyPlayspeed: Bool = false
    /// Presentation-only duration projection; media timestamps stay unchanged.
    /// Deliberately not a stored attribute: the library schema is frozen (see AGENTS.md).
    var accountForSkippedChaptersInTimeDisplay: Bool {
        get { LocalSettingFlags.shared[skippedChaptersTimeDisplayKey] }
        set { LocalSettingFlags.shared[skippedChaptersTimeDisplayKey] = newValue }
    }
    private var skippedChaptersTimeDisplayKey: String {
        let scope = title == Self.globalSettingsTitle ? "global" : id.uuidString
        return "podcastSettings.accountForSkippedChaptersInTimeDisplay.\(scope)"
    }
    var enableLockscreenSlider:Bool = true
    var enableInAppSlider:Bool = true
    var enableSkipProtection: Bool = false
    var enableSkipProtectionNotifications: Bool = false
    var getContinuousPlay:Bool = true
    var enableTranscriptions: Bool = true
    var enableAutomaticOnDeviceTranscriptions: Bool = true
    /// Publisher transcript timing alignment is an independent, explicit opt-in.
    var enablePublisherTranscriptSynchronization: Bool = false
    /// Whether validated transcript/audio gaps should appear as local chapters.
    var createTranscriptGapChapters: Bool = false
    /// Master playback rule for transcript/audio gap chapters.
    var automaticallySkipTranscriptGapChapters: Bool = false
    var limitAutomaticOnDeviceTranscriptionsToCharging: Bool = false
    /// Dynamic advertisement detection is deliberately opt-in and independent
    /// from transcript generation and automatic skipping.
    var enableAdvertisementDetection: Bool = false
    var showDetectedAdvertisements: Bool = false
    var enableAutomaticAdvertisementSkipping: Bool = false
    /// Preserve the existing transcript-chapter behavior while allowing users
    /// to turn automatic generated chapter materialization off independently.
    var automaticallyGenerateChaptersWhenUnavailable: Bool = true
    /// Master gate for all live-podcast discovery, live-specific refresh work,
    /// and companion actions. Notification opt-in remains separate.
    var showLivePodcasts: Bool = true
    var enableLiveItemNotifications: Bool = true
    /// Upper limit for each generated transcript snippet to improve playback alignment.
    var transcriptionMaxSnippetDurationSeconds: Double = 1.2

    var sleepTimerAddMinutes: Double = 10 // 10 minutes
    var sleepTimerDurationToReactivate: Double = 300 // 5 minutes * 60 seconds
    var sleepTimerVoiceFeedbackEnabled: Bool = true
    var sleepTimerText: String = "Sleep Timer extended"
    var sleepTimerVoice: String = "com.apple.speech.voice.Alex"
    
    var voices: [String:[String:String]]?
    
    @Relationship var podcast:Podcast?
    
    
    
    init(){}
    
    init(podcast: Podcast){
        title = podcast.title
        self.podcast = podcast
        isEnabled = false
        // print("INIT SETTINGS WITH: \(podcast.title) - \(podcast.id)")
    }
    
    init(defaultSettings: Bool){
        if defaultSettings{
            self.title = "de.holgerkrupp.podbay.queue"
        }
    }

    /// Creates enabled podcast settings using the current global values for
    /// every preference that can be customized per podcast. Global-only
    /// controls deliberately remain global.
    static func makeCustomSettings(for podcast: Podcast, inheriting global: PodcastSettings) -> PodcastSettings {
        let settings = PodcastSettings(podcast: podcast)
        settings.isEnabled = true
        settings.playbackSpeed = global.playbackSpeed
        settings.reduceSilenceGapsEnabled = global.reduceSilenceGapsEnabled
        settings.silenceGapReductionLevel = global.silenceGapReductionLevel
        settings.voiceEnhancementEnabled = global.voiceEnhancementEnabled
        settings.equalizerPreset = global.equalizerPreset
        settings.cutFront = global.cutFront ?? 0
        settings.cutEnd = global.cutEnd ?? 0
        settings.skipForward = global.skipForward
        settings.skipBack = global.skipBack
        settings.skipForwardBehavior = global.skipForwardBehavior
        settings.skipBackBehavior = global.skipBackBehavior
        settings.playnextPosition = global.playnextPosition
        settings.autoSkipKeywords = global.autoSkipKeywords
        settings.autoDownload = global.autoDownload
        settings.autoDownloadEpisodeCount = global.autoDownloadEpisodeCount
        settings.autoDownloadSelection = global.autoDownloadSelection
        settings.autoDownloadNetworkMode = global.autoDownloadNetworkMode
        settings.autoDownloadIncludesArchivedEpisodes = global.autoDownloadIncludesArchivedEpisodes
        settings.autoDownloadFilterJSON = global.autoDownloadFilterJSON
        settings.defaultPlaylistID = global.defaultPlaylistID
        settings.defaultPlaylistSyncID = global.defaultPlaylistSyncID
        settings.archiveFileRetentionDays = global.archiveFileRetentionDays
        settings.enableLiveItemNotifications = global.enableLiveItemNotifications
        settings.networkTrackingProtectionEnabled = PodcastNetworkPrivacyPolicy.isEnabled
        settings.settingsSchemaVersion = 1
        // New custom rows inherit field-by-field. The raw properties remain a
        // compatibility projection for older callers, while the empty
        // versioned payload is the authoritative mask for new consumers.
        settings.fieldOverridesJSON = PodcastSettingsOverridePayload().encodedString
        if global.ignoresNewEpisodes {
            settings.newEpisodeDestination = .nothing
        }
        return settings
    }

    var autoDownloadSelection: AutoDownloadSelection {
        get {
            AutoDownloadSelection(rawValue: autoDownloadSelectionRawValue ?? "") ?? .newestUnplayed
        }
        set {
            autoDownloadSelectionRawValue = newValue.rawValue
        }
    }

    var autoDownloadNetworkMode: AutoDownloadNetworkMode {
        get {
            AutoDownloadNetworkMode(rawValue: autoDownloadNetworkModeRawValue ?? "") ?? .wifiAndCellular
        }
        set {
            autoDownloadNetworkModeRawValue = newValue.rawValue
        }
    }

    @Transient
    var skipForwardBehavior: SkipButtonBehavior {
        get {
            SkipButtonBehavior(rawValue: skipForwardBehaviorRawValue ?? "") ?? .seconds
        }
        set {
            skipForwardBehaviorRawValue = newValue.rawValue
        }
    }

    @Transient
    var skipBackBehavior: SkipButtonBehavior {
        get {
            SkipButtonBehavior(rawValue: skipBackBehaviorRawValue ?? "") ?? .seconds
        }
        set {
            skipBackBehaviorRawValue = newValue.rawValue
        }
    }

    @Transient
    var silenceGapReductionLevel: SilenceGapReductionLevel {
        get {
            SilenceGapReductionLevel(rawValue: silenceGapReductionLevelRawValue ?? "") ?? .low
        }
        set {
            silenceGapReductionLevelRawValue = newValue.rawValue
        }
    }
}

struct PodcastPlaybackTrim: Equatable, Sendable {
    let introSkipSeconds: TimeInterval
    let outroSkipSeconds: TimeInterval

    init(introSkipSeconds: TimeInterval = 0, outroSkipSeconds: TimeInterval = 0) {
        self.introSkipSeconds = Self.sanitized(introSkipSeconds)
        self.outroSkipSeconds = Self.sanitized(outroSkipSeconds)
    }

    private static func sanitized(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return 0 }
        return max(value, 0)
    }
}

enum SilenceGapReductionLevel: String, Codable, CaseIterable, Hashable, Sendable {
    case low
    case medium
    case high

    var settingsLabel: String {
        switch self {
        case .low: return String(localized: "Gentle")
        case .medium: return String(localized: "Strong")
        case .high: return String(localized: "Extreme")
        }
    }
}

enum AutoDownloadSelection: String, Codable, CaseIterable, Hashable, Sendable {
    case newestUnplayed
    case oldestUnplayed
}

enum AutoDownloadNetworkMode: String, Codable, CaseIterable, Hashable, Sendable {
    case wifiAndCellular
    case wifiOnly
}

enum Operator: Codable, CaseIterable, Hashable {
    case Is, Contains, StartsWith, EndsWith
}

struct skipKey:Codable, Sendable{
    
    var keyWord:String?
    var keyOperator:Operator = .Contains
}

enum SkipSteps:Int, Codable, CaseIterable{
    case five = 5
    case ten = 10
    case fifteen = 15
    case thirty = 30
    case fortyfive = 45
    case sixty = 60
    case seventyfive = 75
    case ninety = 90
    
    var float:Float {
        return Float(rawValue)
    }

    var seconds: Double {
        Double(rawValue)
    }

    var settingsLabel: String {
        String(localized: "\(rawValue) seconds")
    }

    var accessibilityValue: String {
        String(localized: "\(rawValue) seconds")
    }
    
    var backString:String{
        return "gobackward.".appending(rawValue.description)
    }
    
    var forwardString:String{
        return "goforward.".appending(rawValue.description)
    }

    var triangleBackString: String {
        "\(rawValue).arrow.trianglehead.counterclockwise"
    }

    var triangleForwardString: String {
        "\(rawValue).arrow.trianglehead.clockwise"
    }
}

enum SkipButtonBehavior: String, Codable, CaseIterable, Hashable {
    case seconds
    case chapter

    var settingsLabel: String {
        switch self {
        case .seconds:
            return String(localized: "Seconds")
        case .chapter:
            return String(localized: "Chapter")
        }
    }
}

extension Notification.Name {
    static let sideLoadedDidChange = Notification.Name("sideLoadedDidChange")
}

enum SideloadingConfiguration {
    static let enabledKey = "SideloadingEnabled"
    static let refreshDebounceNanoseconds: UInt64 = 2_000_000_000
    static let missingArchiveGracePeriod: TimeInterval = 15 * 60
    static let missingStateDefaultsKey = "SideloadingMissingEpisodes.v1"
    static let visibilityMarkerFileName = ".upnext-sideloading-marker"

    static let supportedExtensions: Set<String> = [
        "aac",
        "aif",
        "aiff",
        "caf",
        "m4a",
        "m4b",
        "m4p",
        "m4r",
        "mp3",
        "mp4",
        "wav"
    ]
}

enum SideloadingError: LocalizedError {
    case iCloudUnavailable
    case containerUnavailable
    case folderCreationFailed(URL)

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            return String(localized: "iCloud Drive is not available on this device.")
        case .containerUnavailable:
            return String(localized: "The app's iCloud Drive container root could not be located. Make sure iCloud Drive is enabled and the app is signed for iCloud Documents.")
        case .folderCreationFailed(let url):
            return String(localized: "The app's iCloud Drive container could not be prepared at \(url.path).")
        }
    }
}

struct SideLoadedAudioMetadata: Sendable {
    let title: String
    let author: String?
    let subtitle: String?
    let description: String?
    let publishDate: Date?
    let duration: Double?
    let fileSize: Int64?
    let imageURL: URL?
}

private struct CollectedSideLoadedFiles {
    let presentFileURLs: [URL]
    let availableFileURLs: [URL]
    let notDownloadedFileURLs: [URL]
}

private struct SideLoadedMissingEpisodeState: Codable {
    var missingSinceByURL: [String: TimeInterval] = [:]

    mutating func clear(for url: URL) -> Bool {
        missingSinceByURL.removeValue(forKey: Self.normalizedKey(for: url)) != nil
    }

    mutating func markMissing(for url: URL, at date: Date) -> Bool {
        let key = Self.normalizedKey(for: url)
        guard missingSinceByURL[key] == nil else {
            return false
        }

        missingSinceByURL[key] = date.timeIntervalSince1970
        return true
    }

    func missingSince(for url: URL) -> Date? {
        missingSinceByURL[Self.normalizedKey(for: url)].map(Date.init(timeIntervalSince1970:))
    }

    static func load(defaults: UserDefaults = .standard) -> SideLoadedMissingEpisodeState {
        guard let data = defaults.data(forKey: SideloadingConfiguration.missingStateDefaultsKey) else {
            return SideLoadedMissingEpisodeState()
        }

        return (try? JSONDecoder().decode(SideLoadedMissingEpisodeState.self, from: data)) ?? SideLoadedMissingEpisodeState()
    }

    func save(defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: SideloadingConfiguration.missingStateDefaultsKey)
    }

    private static func normalizedKey(for url: URL) -> String {
        url.standardizedFileURL.absoluteString
    }
}

final class SideloadingFolderPresenter: NSObject, NSFilePresenter {
    private let folderURL: URL
    private let operationQueue: OperationQueue
    private let onChange: @Sendable () -> Void

    init(folderURL: URL, onChange: @escaping @Sendable () -> Void) {
        self.folderURL = folderURL.standardizedFileURL
        self.onChange = onChange
        let queue = OperationQueue()
        queue.name = "SideloadingFolderPresenter"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.operationQueue = queue
    }

    var presentedItemURL: URL? {
        folderURL
    }

    var presentedItemOperationQueue: OperationQueue {
        operationQueue
    }

    func presentedItemDidChange() {
        onChange()
    }

    func presentedItemDidMove(to newURL: URL) {
        onChange()
    }

    func presentedSubitemDidAppear(at url: URL) {
        onChange()
    }

    func presentedSubitemDidChange(at url: URL) {
        // iCloud can emit very frequent "did change" callbacks while file data is
        // syncing/downloading. We handle appearance/moves/deletions separately, so
        // skipping this noisy callback avoids repeated expensive reconciliation.
    }

    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        onChange()
    }

    func presentedSubitemDidDisappear(at url: URL) {
        onChange()
    }

    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        onChange()
        completionHandler(nil)
    }
}

@MainActor
final class SideloadingCoordinator: NSObject {
    static let shared = SideloadingCoordinator()

    private let fileManager = FileManager.default
    private var refreshTask: Task<Void, Never>?
    private var refreshInFlight = false
    private var refreshQueuedWhileRunning = false
    private var pendingDownloadRequests: Set<URL> = []
    private var folderPresenter: SideloadingFolderPresenter?

    /// The container root; discovery scans it recursively so older layouts keep working.
    private(set) var folderURL: URL?
    /// What iCloud Drive shows in Files as "Up Next" is the container's
    /// `Documents` directory, so new files and imports go there.
    var userVisibleFolderURL: URL? {
        folderURL?.appendingPathComponent("Documents", isDirectory: true)
    }
    private(set) var isRunning = false
    /// True when the last attempt to prepare the iCloud folder failed.
    private(set) var enableFailed = false
    private(set) var isMonitoring = false

    func syncEnabledState(_ enabled: Bool) async throws {
        if enabled {
            try await enable()
        } else {
            disable()
        }
    }

    func enable() async throws {
        if isRunning {
            return
        }

        let folderURL: URL
        do {
            folderURL = try await resolveFolderURL()
        } catch {
            enableFailed = true
            throw error
        }
        enableFailed = false
        let visibleFolderURL = folderURL.appendingPathComponent("Documents", isDirectory: true)
        try createFolderIfNeeded(at: visibleFolderURL)
        try createVisibilityMarkerIfNeeded(at: visibleFolderURL)
        self.folderURL = folderURL
        isRunning = true
        clearMissingState()
        // The in-memory runtime has no sideloaded episodes after a relaunch, and
        // nothing else rediscovers them. Reconciling only adds rows; files stay.
        scheduleRefresh(immediate: true)
    }

    func disable() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshQueuedWhileRunning = false
        pendingDownloadRequests.removeAll()
        clearMissingState()
        if let folderPresenter {
            NSFileCoordinator.removeFilePresenter(folderPresenter)
        }
        folderPresenter = nil
        folderURL = nil
        isRunning = false
    }

    func refreshNow() async {
        await refreshFromFolder()
    }

    func resumeMonitoringIfEnabled() {
        guard isRunning, let folderURL else { return }

        if folderPresenter == nil {
            let presenter = SideloadingFolderPresenter(folderURL: folderURL) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleRefresh()
                }
            }

            folderPresenter = presenter
            NSFileCoordinator.addFilePresenter(presenter)
            isMonitoring = true
        }

        scheduleRefresh(immediate: true)
    }

    func pauseMonitoring() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshInFlight = false
        refreshQueuedWhileRunning = false

        if let presenter = folderPresenter {
            NSFileCoordinator.removeFilePresenter(presenter)
            folderPresenter = nil
        }

        isMonitoring = false
    }

    private func resolveFolderURL() async throws -> URL {
        try await Task.detached(priority: .utility) {
            let fileManager = FileManager.default

            guard fileManager.ubiquityIdentityToken != nil else {
                throw SideloadingError.iCloudUnavailable
            }

            guard let containerURL = fileManager.url(forUbiquityContainerIdentifier: nil) else {
                throw SideloadingError.containerUnavailable
            }

            return containerURL
        }.value
    }

    private func createFolderIfNeeded(at folderURL: URL) throws {
        do {
            try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
        } catch {
            throw SideloadingError.folderCreationFailed(folderURL)
        }
    }

    private func createVisibilityMarkerIfNeeded(at folderURL: URL) throws {
        // iCloud Drive can keep a public container hidden until it contains at least one file.
        let markerURL = folderURL.appendingPathComponent(SideloadingConfiguration.visibilityMarkerFileName)
        guard fileManager.fileExists(atPath: markerURL.path) == false else { return }

        let created = fileManager.createFile(
            atPath: markerURL.path,
            contents: Data("Up Next sideloading enabled.\n".utf8),
            attributes: nil
        )

        if created == false {
            throw SideloadingError.folderCreationFailed(folderURL)
        }
    }

    private func scheduleRefresh(immediate: Bool = false) {
        guard isRunning else { return }
        guard refreshInFlight == false else {
            refreshQueuedWhileRunning = true
            return
        }

        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            if immediate == false {
                try? await Task.sleep(nanoseconds: SideloadingConfiguration.refreshDebounceNanoseconds)
            }
            await self?.refreshFromFolder()
        }
    }

    private func refreshFromFolder() async {
        guard refreshInFlight == false else {
            refreshQueuedWhileRunning = true
            return
        }

        refreshInFlight = true
        refreshTask = nil
        defer {
            refreshInFlight = false
            if refreshQueuedWhileRunning {
                refreshQueuedWhileRunning = false
                scheduleRefresh()
            }
        }

        guard isRunning,
              let folderURL else {
            return
        }

        let collected = await collectedFileURLs(from: folderURL)
        for fileURL in collected.notDownloadedFileURLs {
            requestDownloadIfNeeded(for: fileURL)
        }

        pendingDownloadRequests.formIntersection(Set(collected.notDownloadedFileURLs.map(\.standardizedFileURL)))

        let didChange = await SideLoadedLibraryActor(modelContainer: ModelContainerManager.shared.container)
            .reconcile(
                presentFileURLs: collected.presentFileURLs,
                availableFileURLs: collected.availableFileURLs
            )

        if didChange {
            WatchSyncCoordinator.refreshSoon(force: true)
        }
        // The list also re-reads after an unchanged scan, so it can leave
        // "looking for files" once the first scan has finished.
        NotificationCenter.default.post(name: .sideLoadedDidChange, object: nil)
    }

    private func collectedFileURLs(from folderURL: URL) async -> CollectedSideLoadedFiles {
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            let standardizedFolderURL = folderURL.standardizedFileURL
            let folderPath = standardizedFolderURL.path.hasSuffix("/")
                ? standardizedFolderURL.path
                : standardizedFolderURL.path + "/"

            let keys: [URLResourceKey] = [
                .isRegularFileKey,
                .isDirectoryKey,
                .ubiquitousItemDownloadingStatusKey
            ]

            var presentFileURLs: [URL] = []
            var availableFileURLs: [URL] = []
            var notDownloadedFileURLs: [URL] = []

            if let enumerator = fileManager.enumerator(
                at: standardizedFolderURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) {
                while let url = enumerator.nextObject() as? URL {
                    let standardizedURL = url.standardizedFileURL
                    guard standardizedURL.path.hasPrefix(folderPath) else { continue }
                    guard isSupportedAudioFile(standardizedURL) else { continue }
                    presentFileURLs.append(standardizedURL)

                    if let status = try? standardizedURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
                       status == .notDownloaded {
                        notDownloadedFileURLs.append(standardizedURL)
                        continue
                    }

                    availableFileURLs.append(standardizedURL)
                }
            }

            let present = Array(Set(presentFileURLs)).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let available = Array(Set(availableFileURLs)).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let notDownloaded = Array(Set(notDownloadedFileURLs)).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            return CollectedSideLoadedFiles(
                presentFileURLs: present,
                availableFileURLs: available,
                notDownloadedFileURLs: notDownloaded
            )
        }.value
    }

    private func requestDownloadIfNeeded(for fileURL: URL) {
        let standardizedURL = fileURL.standardizedFileURL
        guard pendingDownloadRequests.insert(standardizedURL).inserted else { return }

        do {
            try fileManager.startDownloadingUbiquitousItem(at: standardizedURL)
        } catch {
            pendingDownloadRequests.remove(standardizedURL)
        }
    }

    private func clearMissingState() {
        UserDefaults.standard.removeObject(forKey: SideloadingConfiguration.missingStateDefaultsKey)
    }
}

private func isSupportedAudioFile(_ url: URL) -> Bool {
    let extensionName = url.pathExtension.lowercased()
    guard extensionName.isEmpty == false else { return false }
    if SideloadingConfiguration.supportedExtensions.contains(extensionName) {
        return true
    }

    return UTType(filenameExtension: extensionName)?.conforms(to: .audio) == true
}

@ModelActor
actor SideLoadedLibraryActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "SideLoadedLibraryActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    lazy var episodeActor: EpisodeActor = EpisodeActor(modelContainer: self.modelContainer)

    func reconcile(presentFileURLs: [URL], availableFileURLs: [URL]) async -> Bool {
        let presentURLs = Set(presentFileURLs.map { $0.standardizedFileURL })
        let activeURLs = Set(availableFileURLs.map { $0.standardizedFileURL })
        let now = Date()
        let gracePeriod = SideloadingConfiguration.missingArchiveGracePeriod
        var missingState = SideLoadedMissingEpisodeState.load()

        // Fetch only side-loaded episodes via a predicate on the stored raw value.
        // Faulting the entire Episode table here loads every episode's heavy
        // text/URL fields and is a major source of memory pressure.
        let sideLoadedRawValue = EpisodeSource.sideLoaded.rawValue
        let sideLoadedDescriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.sourceRawValue == sideLoadedRawValue }
        )
        let sideLoadedEpisodes = (try? modelContext.fetch(sideLoadedDescriptor)) ?? []
        let episodesByURL: [URL: Episode] = Dictionary(
            sideLoadedEpisodes.compactMap { episode in
                guard let url = episode.url?.standardizedFileURL else { return nil }
                return (url, episode)
            },
            uniquingKeysWith: { existing, _ in existing }
        )

        var didChange = false
        var missingStateDidChange = false

        for episode in sideLoadedEpisodes {
            guard let episodeURL = episode.url?.standardizedFileURL else { continue }
            if presentURLs.contains(episodeURL) {
                missingStateDidChange = missingState.clear(for: episodeURL) || missingStateDidChange
                continue
            }

            if FileManager.default.fileExists(atPath: episodeURL.path) {
                missingStateDidChange = missingState.clear(for: episodeURL) || missingStateDidChange
                continue
            }

            missingStateDidChange = missingState.markMissing(for: episodeURL, at: now) || missingStateDidChange
            guard let missingSince = missingState.missingSince(for: episodeURL) else { continue }
            guard now.timeIntervalSince(missingSince) >= gracePeriod else { continue }
            guard episode.metaData?.isArchived != true else { continue }

            if episode.metaData?.systemSuppressionReason != .missingSideload {
                await episodeActor.suppressEpisodeFromInbox(
                    episode.url,
                    reason: .missingSideload
                )
                didChange = true
            }
            missingStateDidChange = missingState.clear(for: episodeURL) || missingStateDidChange
        }

        for fileURL in presentURLs {
            guard let existingEpisode = episodesByURL[fileURL] else {
                let metadata = await loadMetadata(for: fileURL, canLoadMediaMetadata: activeURLs.contains(fileURL))
                let isAvailableLocally = activeURLs.contains(fileURL)
                let episode = Episode(
                    sideLoadedURL: fileURL,
                    title: metadata.title,
                    publishDate: metadata.publishDate,
                    duration: metadata.duration,
                    author: metadata.author
                )
                episode.subtitle = metadata.subtitle
                episode.desc = metadata.description
                episode.fileSize = metadata.fileSize
                episode.imageURL = metadata.imageURL
                episode.metaData?.isInbox = true
                episode.metaData?.isArchived = false
                episode.metaData?.status = .inbox
                episode.metaData?.systemSuppressionReason = nil
                episode.metaData?.isAvailableLocally = isAvailableLocally
                modelContext.insert(episode)
                modelContext.saveIfNeeded()
                if isAvailableLocally {
                    await episodeActor.markEpisodeAvailable(fileURL: fileURL)
                }
                didChange = true
                continue
            }

            let isAvailableLocally = activeURLs.contains(fileURL)
            let wasAvailableLocally = existingEpisode.metaData?.isAvailableLocally ?? false
            guard existingEpisode.metaData?.isArchived != true else {
                if existingEpisode.metaData?.isAvailableLocally != isAvailableLocally {
                    existingEpisode.metaData?.isAvailableLocally = isAvailableLocally
                    modelContext.saveIfNeeded()
                    didChange = true
                }

                // Avoid repeatedly reprocessing unchanged local files on each refresh.
                if isAvailableLocally && wasAvailableLocally == false {
                    await episodeActor.markEpisodeAvailable(fileURL: fileURL)
                    didChange = true
                }
                continue
            }

            if existingEpisode.metaData?.systemSuppressionReason == .missingSideload {
                existingEpisode.metaData?.systemSuppressionReason = nil
                existingEpisode.metaData?.isInbox = true
                existingEpisode.metaData?.status = .inbox
                existingEpisode.metaData?.archivedAt = nil
                didChange = true
            }

            let metadata = await loadMetadata(for: fileURL, canLoadMediaMetadata: isAvailableLocally)
            var episodeDidChange = false

            if existingEpisode.title != metadata.title {
                existingEpisode.title = metadata.title
                episodeDidChange = true
            }

            if existingEpisode.author != metadata.author {
                existingEpisode.author = metadata.author
                episodeDidChange = true
            }

            if existingEpisode.subtitle != metadata.subtitle {
                existingEpisode.subtitle = metadata.subtitle
                episodeDidChange = true
            }

            if existingEpisode.desc != metadata.description {
                existingEpisode.desc = metadata.description
                episodeDidChange = true
            }

            if existingEpisode.publishDate != metadata.publishDate {
                existingEpisode.publishDate = metadata.publishDate
                episodeDidChange = true
            }

            if existingEpisode.fileSize != metadata.fileSize {
                existingEpisode.fileSize = metadata.fileSize
                episodeDidChange = true
            }

            if isAvailableLocally, existingEpisode.imageURL != metadata.imageURL {
                existingEpisode.imageURL = metadata.imageURL
                episodeDidChange = true
            }

            if existingEpisode.guid != fileURL.absoluteString {
                existingEpisode.guid = fileURL.absoluteString
                episodeDidChange = true
            }

            if existingEpisode.source != EpisodeSource.sideLoaded {
                existingEpisode.source = EpisodeSource.sideLoaded
                episodeDidChange = true
            }

            if existingEpisode.podcast != nil {
                existingEpisode.podcast = nil
                episodeDidChange = true
            }

            if existingEpisode.url?.standardizedFileURL != fileURL {
                existingEpisode.url = fileURL
                episodeDidChange = true
            }

            if episodeDidChange {
                modelContext.saveIfNeeded()
                didChange = true
            }

            if existingEpisode.metaData?.isAvailableLocally != isAvailableLocally {
                existingEpisode.metaData?.isAvailableLocally = isAvailableLocally
                episodeDidChange = true
            }

            // Only run expensive "available" processing when a file becomes newly available.
            if isAvailableLocally && wasAvailableLocally == false {
                await episodeActor.markEpisodeAvailable(fileURL: fileURL)
                didChange = true
            } else if episodeDidChange {
                modelContext.saveIfNeeded()
                didChange = true
            }
        }

        if didChange {
            await MainActor.run {
                NotificationCenter.default.post(name: .inboxDidChange, object: nil)
            }
        }

        if missingStateDidChange {
            missingState.save()
        }

        return didChange
    }

    private func loadMetadata(for fileURL: URL, canLoadMediaMetadata: Bool) async -> SideLoadedAudioMetadata {
        let fallbackTitle = Self.fallbackTitle(for: fileURL)
        let resourceValues = try? fileURL.resourceValues(forKeys: [
            .creationDateKey,
            .contentModificationDateKey,
            .fileSizeKey
        ])

        let metadataItems: [AVMetadataItem]
        let duration: Double?
        if canLoadMediaMetadata {
            let asset = AVURLAsset(url: fileURL)
            metadataItems = (try? await asset.load(.metadata)) ?? []
            duration = (try? await asset.load(.duration)).flatMap { time -> Double? in
                let seconds = CMTimeGetSeconds(time)
                guard seconds.isFinite, seconds > 0 else { return nil }
                return seconds
            }
        } else {
            metadataItems = []
            duration = nil
        }

        let artworkURL = await loadArtworkURL(
            for: fileURL,
            canLoadMediaMetadata: canLoadMediaMetadata
        )

        func firstString(for keys: [AVMetadataKey]) async -> String? {
            guard metadataItems.isEmpty == false else { return nil }

            for key in keys {
                guard let item = metadataItems.first(where: { $0.commonKey == key }) else { continue }
                guard let value = try? await item.load(.value) as? String else { continue }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty == false {
                    return trimmed
                }
            }

            return nil
        }

        let title = await firstString(for: [.commonKeyTitle, .commonKeyAlbumName, .commonKeyCreator]) ?? fallbackTitle

        let author = await firstString(for: [.commonKeyArtist, .commonKeyCreator])

        let subtitle = await firstString(for: [.commonKeyAlbumName, .commonKeyArtist, .commonKeyCreator])

        return SideLoadedAudioMetadata(
            title: title,
            author: author,
            subtitle: subtitle,
            description: nil,
            publishDate: resourceValues?.creationDate
                ?? resourceValues?.contentModificationDate,
            duration: duration,
            fileSize: resourceValues?.fileSize.map(Int64.init),
            imageURL: artworkURL
        )
    }

    private static func fallbackTitle(for fileURL: URL) -> String {
        let rawName = fileURL.deletingPathExtension().lastPathComponent
        let cleaned = rawName.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return cleaned.isEmpty ? fileURL.lastPathComponent : cleaned
    }

    private func loadArtworkURL(
        for fileURL: URL,
        canLoadMediaMetadata: Bool
    ) async -> URL? {
        guard canLoadMediaMetadata else { return nil }
        guard let embeddedArtwork = await EmbeddedAudioArtworkService.artworkData(
            from: fileURL,
            includeChapterArtwork: true
        ),
              let cachedURL = cacheArtworkData(embeddedArtwork) else {
            return nil
        }

        return cachedURL
    }

    private func cacheArtworkData(_ data: Data) -> URL? {
        guard let directoryURL = artworkCacheDirectoryURL() else { return nil }

        let fileName = "\(Self.artworkCacheKey(for: data)).img"
        let artworkURL = directoryURL.appendingPathComponent(fileName)

        if FileManager.default.fileExists(atPath: artworkURL.path) == false {
            do {
                try data.write(to: artworkURL, options: [.atomic])
            } catch {
                return nil
            }
        }

        return artworkURL
    }

    private func artworkCacheDirectoryURL() -> URL? {
        guard let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }

        let directoryURL = cachesURL.appendingPathComponent("SideLoadedArtwork", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        return directoryURL
    }

    private static func artworkCacheKey(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

}
