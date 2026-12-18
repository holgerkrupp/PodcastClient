//  PodcastSettingsModelActor.swift
//  Raul
//
//  Created by Holger Krupp on 29.06.25.
//

import Foundation
import SwiftData

/// Actor-safe value projection for the settings consumers. The JSON payload is
/// a field mask: an absent key inherits, while a present false/empty value is
/// an explicit choice. Legacy enabled rows are projected once as explicit
/// values by `migrateLegacyFieldOverridesIfNeeded()` below.
struct EffectivePodcastSettings: Sendable {
    var playbackSpeed: Float = 1
    var reduceSilenceGapsEnabled = false
    var silenceGapReductionLevelRawValue = SilenceGapReductionLevel.low.rawValue
    var voiceEnhancementEnabled = false
    var equalizerPresetRawValue = EqualizerPreset.flat.rawValue
    var cutFront: Float = 0
    var cutEnd: Float = 0
    var skipForward: Int = SkipSteps.thirty.rawValue
    var skipBack: Int = SkipSteps.fifteen.rawValue
    var skipForwardBehaviorRawValue = SkipButtonBehavior.seconds.rawValue
    var skipBackBehaviorRawValue = SkipButtonBehavior.seconds.rawValue
    var autoDownload = false
    var autoDownloadEpisodeCount = 3
    var autoDownloadSelectionRawValue = AutoDownloadSelection.newestUnplayed.rawValue
    var autoDownloadNetworkModeRawValue = AutoDownloadNetworkMode.wifiAndCellular.rawValue
    var autoDownloadIncludesArchivedEpisodes = true
    var autoDownloadFilterJSON: String?
    var archiveFileRetentionDays = 7
    var playnextPositionRawValue = ""
    /// "Do Nothing": new episodes reach neither Inbox nor a playlist.
    var ignoresNewEpisodes = false
    var defaultPlaylistID: UUID?
    var defaultPlaylistSyncID: String?
    var networkTrackingProtectionEnabled = false
    var automaticRoutesJSON: String?
    var assignedProfileSyncID: String?
    /// Advertisement detection is explicit per podcast and never inherited.
    var enableAdvertisementDetection = false
    var enableLiveItemNotifications = true

    init(global: PodcastSettings) {
        playbackSpeed = global.playbackSpeed ?? 1
        reduceSilenceGapsEnabled = global.reduceSilenceGapsEnabled
        silenceGapReductionLevelRawValue = global.silenceGapReductionLevel.rawValue
        voiceEnhancementEnabled = global.voiceEnhancementEnabled
        equalizerPresetRawValue = global.equalizerPreset.rawValue
        cutFront = global.cutFront ?? 0
        cutEnd = global.cutEnd ?? 0
        skipForward = global.skipForward.rawValue
        skipBack = global.skipBack.rawValue
        skipForwardBehaviorRawValue = global.skipForwardBehavior.rawValue
        skipBackBehaviorRawValue = global.skipBackBehavior.rawValue
        autoDownload = global.autoDownload
        autoDownloadEpisodeCount = global.autoDownloadEpisodeCount
        autoDownloadSelectionRawValue = global.autoDownloadSelection.rawValue
        autoDownloadNetworkModeRawValue = global.autoDownloadNetworkMode.rawValue
        autoDownloadIncludesArchivedEpisodes = global.autoDownloadIncludesArchivedEpisodes
        autoDownloadFilterJSON = global.autoDownloadFilterJSON
        archiveFileRetentionDays = global.archiveFileRetentionDays
        playnextPositionRawValue = (try? String(decoding: JSONEncoder().encode(global.playnextPosition), as: UTF8.self)) ?? ""
        ignoresNewEpisodes = global.ignoresNewEpisodes
        defaultPlaylistID = global.defaultPlaylistID
        defaultPlaylistSyncID = global.defaultPlaylistSyncID
        automaticRoutesJSON = global.automaticRoutesJSON
        networkTrackingProtectionEnabled = global.networkTrackingProtectionEnabled ?? PodcastNetworkPrivacyPolicy.isEnabled
        enableLiveItemNotifications = global.enableLiveItemNotifications
    }

    static func resolve(
        global: PodcastSettings,
        profile: PodcastSettingsOverridePayload? = nil,
        podcast: PodcastSettings? = nil
    ) -> Self {
        var result = Self(global: global)
        if let profile { result.apply(profile) }
        if let podcast {
            let payload = PodcastSettingsOverridePayload(
                encodedString: podcast.fieldOverridesJSON
            )
            if podcast.fieldOverridesJSON == nil {
                result.apply(PodcastSettingsOverridePayload.allCustomizableFields(from: podcast))
            } else {
                result.apply(payload)
            }
            if let routes = podcast.automaticRoutesJSON {
                result.automaticRoutesJSON = routes
            }
            result.defaultPlaylistID = podcast.defaultPlaylistID
            result.assignedProfileSyncID = podcast.assignedProfileSyncID
            // Consent only reads from the podcast payload. Missing means OFF.
            result.enableAdvertisementDetection = payload[.enableAdvertisementDetection]
                .flatMap(Bool.init) ?? false
            result.enableLiveItemNotifications = payload[.enableLiveItemNotifications]
                .flatMap(Bool.init) ?? result.enableLiveItemNotifications
        }
        return result
    }

    mutating func apply(_ payload: PodcastSettingsOverridePayload) {
        if let value = payload[.playbackSpeed].flatMap(Float.init) { playbackSpeed = value }
        if let value = payload[.reduceSilenceGapsEnabled].flatMap(Bool.init) { reduceSilenceGapsEnabled = value }
        if let value = payload[.silenceGapReductionLevel] { silenceGapReductionLevelRawValue = value }
        if let value = payload[.voiceEnhancementEnabled].flatMap(Bool.init) { voiceEnhancementEnabled = value }
        if let value = payload[.equalizerPreset] { equalizerPresetRawValue = value }
        if let value = payload[.cutFront].flatMap(Float.init) { cutFront = value }
        if let value = payload[.cutEnd].flatMap(Float.init) { cutEnd = value }
        if let value = payload[.skipForward].flatMap(Int.init) { skipForward = value }
        if let value = payload[.skipBack].flatMap(Int.init) { skipBack = value }
        if let value = payload[.skipForwardBehavior] { skipForwardBehaviorRawValue = value }
        if let value = payload[.skipBackBehavior] { skipBackBehaviorRawValue = value }
        if let value = payload[.autoDownload].flatMap(Bool.init) { autoDownload = value }
        if let value = payload[.autoDownloadEpisodeCount].flatMap(Int.init) { autoDownloadEpisodeCount = value }
        if let value = payload[.autoDownloadSelection] { autoDownloadSelectionRawValue = value }
        if let value = payload[.autoDownloadNetworkMode] { autoDownloadNetworkModeRawValue = value }
        if let value = payload[.autoDownloadIncludesArchivedEpisodes].flatMap(Bool.init) { autoDownloadIncludesArchivedEpisodes = value }
        if payload.values.keys.contains(PodcastSettingsOverrideField.autoDownloadFilterJSON.rawValue) {
            autoDownloadFilterJSON = payload[.autoDownloadFilterJSON].flatMap { $0.isEmpty ? nil : $0 }
        }
        if let value = payload[.archiveFileRetentionDays].flatMap(Int.init) { archiveFileRetentionDays = value }
        if let value = payload[.playnextPosition] {
            playnextPositionRawValue = value
            // An own destination replaces an inherited "Do Nothing".
            ignoresNewEpisodes = false
        }
        if let value = payload[.ignoresNewEpisodes].flatMap(Bool.init) { ignoresNewEpisodes = value }
        if payload.values.keys.contains(PodcastSettingsOverrideField.defaultPlaylistSyncID.rawValue) {
            defaultPlaylistSyncID = payload[.defaultPlaylistSyncID].flatMap { $0.isEmpty ? nil : $0 }
        }
        if let value = payload[.networkTrackingProtectionEnabled] {
            networkTrackingProtectionEnabled = Bool(value) ?? networkTrackingProtectionEnabled
        }
        if let value = payload[.enableLiveItemNotifications].flatMap(Bool.init) {
            enableLiveItemNotifications = value
        }
    }

    var autoDownloadSelection: AutoDownloadSelection {
        AutoDownloadSelection(rawValue: autoDownloadSelectionRawValue) ?? .newestUnplayed
    }

    var autoDownloadNetworkMode: AutoDownloadNetworkMode {
        AutoDownloadNetworkMode(rawValue: autoDownloadNetworkModeRawValue) ?? .wifiAndCellular
    }

    var autoDownloadFilter: AutoDownloadEpisodeFilter {
        guard let autoDownloadFilterJSON,
              let data = autoDownloadFilterJSON.data(using: .utf8),
              let filter = try? JSONDecoder().decode(AutoDownloadEpisodeFilter.self, from: data) else {
            return .none
        }
        return filter
    }

    var playnextPosition: Playlist.Position {
        guard ignoresNewEpisodes == false,
              let data = playnextPositionRawValue.data(using: .utf8),
              let position = try? JSONDecoder().decode(Playlist.Position.self, from: data) else {
            return .none
        }
        return position
    }

    var skipForwardBehavior: SkipButtonBehavior {
        SkipButtonBehavior(rawValue: skipForwardBehaviorRawValue) ?? .seconds
    }

    var skipBackBehavior: SkipButtonBehavior {
        SkipButtonBehavior(rawValue: skipBackBehaviorRawValue) ?? .seconds
    }
}

/// A subscribed podcast whose new episodes land in one particular playlist.
struct PlaylistRoutedPodcast: Sendable, Identifiable, Hashable {
    /// The feed URL, which is how podcasts are addressed everywhere else here —
    /// `Podcast.id` is a `PersistentIdentifier` and cannot leave its context.
    let id: URL
    let title: String
    let imageURL: URL?
    let position: Playlist.Position
    /// Whether the routing comes from this podcast's own settings rather than
    /// from the global default.
    let usesCustomSettings: Bool
}

struct AutoDownloadPolicySnapshot: Sendable {
    let keepCount: Int
    let selection: AutoDownloadSelection
    let queuePosition: Playlist.Position
    let playlistID: UUID?
    let networkMode: AutoDownloadNetworkMode
    let includesArchivedEpisodes: Bool
    let episodeFilter: AutoDownloadEpisodeFilter
}

struct AutomaticEpisodeRoutingSnapshot: Sendable {
    let position: Playlist.Position
    let playlistID: UUID?
    let routes: [PodcastAutomaticResolvedRoute]
    let hasConfiguredRoutes: Bool

    let ignoresNewEpisodes: Bool

    init(
        position: Playlist.Position,
        playlistID: UUID?,
        routes: [PodcastAutomaticResolvedRoute] = [],
        hasConfiguredRoutes: Bool = false,
        ignoresNewEpisodes: Bool = false
    ) {
        self.ignoresNewEpisodes = ignoresNewEpisodes
        self.position = position
        self.playlistID = playlistID
        self.routes = routes
        self.hasConfiguredRoutes = hasConfiguredRoutes
    }
}

@ModelActor
actor PodcastSettingsModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PodcastSettingsModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    private static let includeArchivedEpisodesMigrationKey = "PodcastSettings.autoDownloadIncludesArchivedEpisodes.v1"

    private func logAutoDownload(_ message: String) async {
        await MainActor.run {
            AppDiagnostics.log("[AutoDL] \(message)")
        }
    }

    /// Where automatically added episodes for these settings go. See
    /// `PodcastPlaylistTargetResolver`: an unavailable or pending choice
    /// routes to the built-in queue without being rewritten.
    private func routingPlaylistID(
        settings: PodcastSettings?,
        global: PodcastSettings,
        defaultQueueID: UUID
    ) throws -> UUID {
        PodcastPlaylistTargetResolver.routingPlaylistID(
            settings: settings,
            global: global,
            playlists: try modelContext.fetch(FetchDescriptor<Playlist>()),
            defaultQueueID: defaultQueueID
        )
    }

    private func manualPlaylistExists(id: UUID) throws -> Bool {
        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.id == id }
        )
        guard let playlist = try modelContext.fetch(descriptor).first else {
            return false
        }
        return playlist.isSmartPlaylist == false
    }

    private func migrateAutoDownloadIncludeArchivedSettingIfNeeded() throws {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.includeArchivedEpisodesMigrationKey) == false else {
            return
        }

        let settings = try modelContext.fetch(FetchDescriptor<PodcastSettings>())
        for setting in settings {
            setting.autoDownloadIncludesArchivedEpisodes = true
        }
        try modelContext.commitChangesIfNeeded()
        defaults.set(true, forKey: Self.includeArchivedEpisodesMigrationKey)
    }

    /// Legacy enabled podcast rows stored a complete copied snapshot. Freeze
    /// that snapshot as explicit field values once, so future global changes
    /// affect only rows whose field is absent from the override document.
    /// Disabled rows are intentionally left untouched and remain inactive.
    private func migrateLegacyFieldOverridesIfNeeded() throws {
        let settings = try modelContext.fetch(FetchDescriptor<PodcastSettings>())
        var changed = false
        for setting in settings {
            guard setting.podcast != nil,
                  setting.isEnabled,
                  setting.fieldOverridesJSON == nil else { continue }
            setting.settingsSchemaVersion = 1
            setting.fieldOverridesJSON = PodcastSettingsOverridePayload
                .allCustomizableFields(from: setting)
                .encodedString
            changed = true
        }
        if changed {
            try modelContext.commitChangesIfNeeded()
        }
    }

    private func defaultQueueID() throws -> UUID {
        let defaultQueueTitle = Playlist.defaultQueueTitle
        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.title == defaultQueueTitle }
        )

        if let playlist = try modelContext.fetch(descriptor).first {
            var changed = false
            if playlist.deleteable {
                playlist.deleteable = false
                changed = true
            }
            if playlist.hidden {
                playlist.hidden = false
                changed = true
            }
            if playlist.kind != .manual {
                playlist.kind = .manual
                changed = true
            }
            if playlist.sortIndex != 0 {
                playlist.sortIndex = 0
                changed = true
            }
            if playlist.symbolName.isEmpty || playlist.symbolName == Playlist.defaultManualSymbolName {
                playlist.symbolName = Playlist.defaultQueueSymbolName
                changed = true
            }
            if playlist.smartFilter != nil {
                playlist.smartFilter = nil
                changed = true
            }
            if changed {
                try modelContext.commitChangesIfNeeded()
            }
            return playlist.id
        }

        let defaultQueueDisplayName = Playlist.defaultQueueDisplayName
        let legacyDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { $0.title == defaultQueueDisplayName }
        )

        if let legacyPlaylist = try modelContext.fetch(legacyDescriptor).first {
            legacyPlaylist.title = Playlist.defaultQueueTitle
            legacyPlaylist.deleteable = false
            legacyPlaylist.hidden = false
            legacyPlaylist.kind = .manual
            legacyPlaylist.sortIndex = 0
            legacyPlaylist.symbolName = Playlist.defaultQueueSymbolName
            legacyPlaylist.smartFilter = nil
            try modelContext.commitChangesIfNeeded()
            return legacyPlaylist.id
        }

        let playlist = Playlist()
        modelContext.insert(playlist)
        try modelContext.commitChangesIfNeeded()
        return playlist.id
    }

    func ensureStandardSettingsExists() async throws {
        try migrateAutoDownloadIncludeArchivedSettingIfNeeded()
        try migrateLegacyFieldOverridesIfNeeded()
        _ = try fetchOrCreateStandardSettings()
    }
    
    /// Returns a standard global PodcastSettings object (for use as app-wide default)
    func standardSettings() async -> PodcastSettings {
        do {
            try migrateAutoDownloadIncludeArchivedSettingIfNeeded()
            try migrateLegacyFieldOverridesIfNeeded()
            return try fetchOrCreateStandardSettings()
        } catch {
            AppDiagnostics.log("Could not load standard settings: \(error.localizedDescription)")
            CrashBreadcrumbs.shared.record("standard_settings_read_failed", details: error.localizedDescription)
            // Return an ephemeral value. A failed read must never create durable
            // replacement settings or a replacement default queue.
            return PodcastSettings()
        }
    }

    /// Resolves one immutable snapshot using global → assigned profile →
    /// podcast field-mask precedence. The model actor owns the read so every
    /// consumer observes the same values for one evaluation.
    func effectiveSettings(for podcastFeed: URL?) async -> EffectivePodcastSettings {
        let global = await standardSettings()
        let custom: PodcastSettings?
        if let podcastFeed {
            custom = try? await fetchPodcastSettings(for: podcastFeed)
        } else {
            custom = nil
        }
        let profile = await profileOverridePayload(for: custom?.assignedProfileSyncID)
        return EffectivePodcastSettings.resolve(global: global, profile: profile, podcast: custom)
    }

    private func profileOverridePayload(for profileID: String?) async -> PodcastSettingsOverridePayload? {
        guard let profileID, profileID.isEmpty == false else { return nil }
        return await MainActor.run {
            guard let container = ModelContainerManager.shared.preparedUserStateContainer else {
                return nil
            }
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<SubscriptionProfileSync>(
                predicate: #Predicate<SubscriptionProfileSync> { profile in
                    profile.id == profileID && profile.isDeleted == false
                }
            )
            let profiles = (try? context.fetch(descriptor)) ?? []
            guard let profile = profiles.first else { return nil }
            return PodcastSettingsOverridePayload(encodedString: profile.overridesJSON)
        }
    }

    private func fetchOrCreateStandardSettings() throws -> PodcastSettings {
        let defaultSettingsTitle = "de.holgerkrupp.podbay.queue"
        var descriptor = FetchDescriptor<PodcastSettings>(
            predicate: #Predicate { $0.title == defaultSettingsTitle }
        )
        descriptor.fetchLimit = 1
        // Read settings before repairing or creating the default queue. A
        // transient settings fetch failure must not create replacement data.
        let existingSettings = try modelContext.fetch(descriptor).first
        let defaultPlaylistID = try defaultQueueID()
        if let result = existingSettings {
            if result.defaultPlaylistID == nil {
                result.defaultPlaylistID = defaultPlaylistID
                try modelContext.commitChangesIfNeeded()
            }
            return result
        } else {
            let newDefaultSettings = PodcastSettings()
            newDefaultSettings.title = defaultSettingsTitle
            newDefaultSettings.defaultPlaylistID = defaultPlaylistID
            modelContext.insert(newDefaultSettings)
            try modelContext.commitChangesIfNeeded()
            return newDefaultSettings
        }
    }
    
    /// Every subscribed podcast whose new episodes are queued into `playlistID`.
    ///
    /// Mirrors what `EpisodeActor.processAfterCreation` actually does: a podcast's
    /// own settings win only while they are enabled, a queue position of `.none`
    /// means the podcast is not queued anywhere, and a target playlist that no
    /// longer exists falls back to the built-in queue the same way the insert
    /// path does.
    func podcastsRouted(toPlaylistID playlistID: UUID) async -> [PlaylistRoutedPodcast] {
        let resolvedDefaultQueueID: UUID
        do { resolvedDefaultQueueID = try defaultQueueID() } catch {
            AppDiagnostics.log("Could not resolve default queue for playlist routing: \(error.localizedDescription)")
            return []
        }
        guard let allPlaylists = try? modelContext.fetch(FetchDescriptor<Playlist>()) else {
            AppDiagnostics.log("Could not read playlists for playlist routing")
            return []
        }

        // One fetch for every podcast's settings instead of one per podcast.
        guard let customSettings = try? modelContext.fetch(
            FetchDescriptor<PodcastSettings>(
                predicate: #Predicate<PodcastSettings> { $0.isEnabled == true }
            )
        ), let podcasts = try? modelContext.fetch(FetchDescriptor<Podcast>()) else {
            AppDiagnostics.log("Could not read settings or podcasts for playlist routing")
            return []
        }
        let customSettingsByFeed = customSettings.reduce(into: [URL: PodcastSettings]()) { partialResult, settings in
            guard let feed = settings.podcast?.feed else { return }
            partialResult[feed] = settings
        }

        var routed: [PlaylistRoutedPodcast] = []

        for podcast in podcasts {
            guard podcast.isSubscribed, let feed = podcast.feed else { continue }

            let customSettings = customSettingsByFeed[feed]
            let effective = await effectiveSettings(for: feed)
            if let routesJSON = effective.automaticRoutesJSON {
                let document = PodcastAutomaticRoutesDocument(encodedString: routesJSON)
                let matches = PodcastPlaylistTargetResolver.resolve(document: document, playlists: allPlaylists)
                    .availableRoutes
                    .filter { $0.playlistID == playlistID && $0.position != .none }
                for route in matches {
                    routed.append(
                        PlaylistRoutedPodcast(
                            id: feed,
                            title: podcast.title,
                            imageURL: podcast.imageURL,
                            position: route.position,
                            usesCustomSettings: true
                        )
                    )
                }
                continue
            }

            let position = effective.playnextPosition
            guard position != .none else { continue }

            let resolvedPlaylistID = PodcastPlaylistTargetResolver.routingPlaylistID(
                syncID: effective.defaultPlaylistSyncID,
                localID: effective.defaultPlaylistID,
                playlists: allPlaylists,
                defaultQueueID: resolvedDefaultQueueID
            )
            guard resolvedPlaylistID == playlistID else { continue }

            routed.append(
                PlaylistRoutedPodcast(
                    id: feed,
                    title: podcast.title,
                    imageURL: podcast.imageURL,
                    position: position,
                    usesCustomSettings: PodcastPlaylistTargetResolver.hasOwnTarget(customSettings)
                )
            )
        }

        return routed.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    /// The network preference every automatic download is gated on.
    ///
    /// `standardSettings()` hands back a model object, which cannot leave this
    /// actor, so callers outside it ask for the resolved value instead.
    func globalAutoDownloadNetworkMode() async -> AutoDownloadNetworkMode {
        await standardSettings().autoDownloadNetworkMode
    }

    /// Example: Update a settings object (edit as needed for your app's settings editing UI)
    func updateSettings(_ settingsID: PersistentIdentifier, apply changes: (PodcastSettings) -> Void) throws {
        guard let settings: PodcastSettings = modelContext.existingModel(for: settingsID) else { return }
        changes(settings)
        try modelContext.commitChangesIfNeeded()
    }
    
    /// Fetch PodcastSettings by PersistentIdentifier
    func fetchSettings(_ settingsID: PersistentIdentifier) -> PodcastSettings? {
        modelContext.existingModel(for: settingsID)
    }
    
    func fetchPodcast(_ podcastFeed: URL) throws -> Podcast? {
        let predicate = #Predicate<Podcast> { podcast in
            podcast.feed == podcastFeed
        }
        let results = try modelContext.fetch(FetchDescriptor<Podcast>(predicate: predicate))
        return results.first
    }
    
    
    /// Create and insert a new PodcastSettings (optionally for a podcast)
    func createSettings(for podcastFeed: URL) async throws -> PodcastSettings? {
        // print("PodcastSettingsModelActor - createSettings for podcastID: \(podcastID)")
        if let settings = try await fetchPodcastSettings(for: podcastFeed) {
            return settings
        } else if let podcast = try fetchPodcast(podcastFeed) {
            let settings = PodcastSettings(podcast: podcast)
            modelContext.insert(settings)
            podcast.settings = settings

            try modelContext.commitChangesIfNeeded()
            return settings
        }else{
            return nil
        }
    }
    
    /// Example: Delete a PodcastSettings object
    func deleteSettings(_ settingsID: PersistentIdentifier) throws {
        guard let settings: PodcastSettings = modelContext.existingModel(for: settingsID) else { return }
        modelContext.delete(settings)
        try modelContext.commitChangesIfNeeded()
    }
    

    func fetchAllPodcastSettings() async -> [PodcastSettings] {
        // print("FETCHING ALL PODCASTSETTINGS")
        do {
            let results = try modelContext.fetch(FetchDescriptor<PodcastSettings>())
            // print("----")
            return results
        } catch {
            // print("❌ Error fetching episode for episode ID: \(error)")
            return []
        }
    }
    
    
    func fetchPodcastSettings(for podcastFeed: URL) async throws -> PodcastSettings? {
    //    await fetchAllPodcastSettings()
       //  AppDiagnostics.log("Fetching custom Settings for Podcast with ID: \(podcastID)")
        let predicate = #Predicate<PodcastSettings> { setting in
            setting.podcast?.feed == podcastFeed &&
            setting.isEnabled == true
        }

        do {
            let results = try modelContext.fetch(FetchDescriptor<PodcastSettings>(predicate: predicate))
            // print(predicate.debugDescription)
           //  AppDiagnostics.log("Found \(results.count) custom Settings for Podcast with ID: (\(podcastID) - \(results.first?.title ?? "nil")")
            return results.first
        } catch {
            throw error
        }
    }
    
    /// Enable custom settings for a podcast (creates or re-enables custom settings)
    func enableCustomSettings(for podcastFeed: URL) async {
        guard let podcast = try? fetchPodcast(podcastFeed) else { return }

        // Try to find existing settings for this podcast
        let predicate = #Predicate<PodcastSettings> {
            $0.podcast?.feed == podcastFeed
        }
        let existingSettings: PodcastSettings?
        do {
            existingSettings = try modelContext.fetch(FetchDescriptor<PodcastSettings>(predicate: predicate)).first
        } catch {
            AppDiagnostics.log("Could not read custom settings for \(podcastFeed.redactedPodcastURLString): \(error.localizedDescription)")
            return
        }

        if let settings = existingSettings {
            settings.isEnabled = true
            if settings.fieldOverridesJSON == nil {
                settings.fieldOverridesJSON = PodcastSettingsOverridePayload
                    .allCustomizableFields(from: settings)
                    .encodedString
            }
            podcast.settings = settings
            if settings.title == nil || settings.title?.isEmpty == true {
                settings.title = podcast.title
            }
            settings.podcast = podcast
        } else {
            let standardSettings = await standardSettings()
            let newSettings = PodcastSettings.makeCustomSettings(for: podcast, inheriting: standardSettings)
            modelContext.insert(newSettings)
            podcast.settings = newSettings
        }
        do { try modelContext.commitChangesIfNeeded() } catch {
            modelContext.rollback()
            AppDiagnostics.log("Could not enable custom settings: \(error.localizedDescription)")
            return
        }
        if let settings = podcast.settings {
            await publishPortablePreferences(settings, feedURL: podcastFeed)
        }
    }

    /// Disable custom settings for a podcast
    func disableCustomSettings(for podcastFeed: URL) async {
        guard let podcast = try? fetchPodcast(podcastFeed) else { return }
        if let settings = podcast.settings {
            settings.isEnabled = false
            do { try modelContext.commitChangesIfNeeded() } catch {
                modelContext.rollback()
                AppDiagnostics.log("Could not disable custom settings: \(error.localizedDescription)")
                return
            }
            await publishPortablePreferences(settings, feedURL: podcastFeed)
            return
        }
        do { try modelContext.commitChangesIfNeeded() } catch {
            AppDiagnostics.log("Could not commit custom settings: \(error.localizedDescription)")
        }
    }
    
    func getChapterSkipKeywords(for podcastFeed: URL?) async -> [skipKey]?{
        guard let podcastFeed,
              let settings = try? await fetchPodcastSettings(for: podcastFeed) else {
            return await standardSettings().autoSkipKeywords
        }
        let payload = PodcastSettingsOverridePayload(encodedString: settings.fieldOverridesJSON)
        guard let encoded = payload[.autoSkipKeywords],
              let data = encoded.data(using: .utf8),
              let rules = try? JSONDecoder().decode([skipKey].self, from: data) else {
            return await standardSettings().autoSkipKeywords
        }
        return rules
    }
    
    func setChapterSkipKeywords(for podcastFeed: URL?, to value: [skipKey]) async {
        guard let podcastFeed  else {
           //  AppDiagnostics.log("no PodcastID - not saving")
            return
        }
        guard let settings = try? await fetchPodcastSettings(for: podcastFeed) else {
           //  AppDiagnostics.log("no Podcast Settings - not saving")
            return
        }
        
        settings.autoSkipKeywords = value
        do { try modelContext.commitChangesIfNeeded() } catch {
            modelContext.rollback()
            AppDiagnostics.log("Could not save chapter skip keywords: \(error.localizedDescription)")
            return
        }
        await publishPortablePreferences(settings, feedURL: podcastFeed)
    }
    
    
    func getPlaybackSpeed(for podcastFeed: URL?) async -> Float{
        await effectiveSettings(for: podcastFeed).playbackSpeed
    }

    func getReduceSilenceGapsEnabled(for podcastFeed: URL?) async -> Bool {
        await effectiveSettings(for: podcastFeed).reduceSilenceGapsEnabled
    }

    func getSilenceGapReductionLevel(for podcastFeed: URL?) async -> SilenceGapReductionLevel {
        let raw = await effectiveSettings(for: podcastFeed).silenceGapReductionLevelRawValue
        return SilenceGapReductionLevel(rawValue: raw) ?? .low
    }

    func getVoiceEnhancementEnabled(for podcastFeed: URL?) async -> Bool {
        await effectiveSettings(for: podcastFeed).voiceEnhancementEnabled
    }

    func getEqualizerPreset(for podcastFeed: URL?) async -> EqualizerPreset {
        let raw = await effectiveSettings(for: podcastFeed).equalizerPresetRawValue
        return EqualizerPreset(rawValue: raw) ?? .flat
    }

    func getPlaybackTrim(for podcastFeed: URL?) async -> PodcastPlaybackTrim {
        let settings = await effectiveSettings(for: podcastFeed)
        return PodcastPlaybackTrim(
            introSkipSeconds: Double(settings.cutFront),
            outroSkipSeconds: Double(settings.cutEnd)
        )
    }

    func getSkipForwardStep(for podcastFeed: URL?) async -> SkipSteps {
        let raw = await effectiveSettings(for: podcastFeed).skipForward
        return SkipSteps(rawValue: raw) ?? .thirty
    }

    func getSkipBackStep(for podcastFeed: URL?) async -> SkipSteps {
        let raw = await effectiveSettings(for: podcastFeed).skipBack
        return SkipSteps(rawValue: raw) ?? .fifteen
    }

    func getSkipForwardBehavior(for podcastFeed: URL?) async -> SkipButtonBehavior {
        await effectiveSettings(for: podcastFeed).skipForwardBehavior
    }

    func getSkipBackBehavior(for podcastFeed: URL?) async -> SkipButtonBehavior {
        await effectiveSettings(for: podcastFeed).skipBackBehavior
    }
    
    func setPlaybackSpeed(for podcastFeed: URL?, to value: Float) async{
        let settings: PodcastSettings
        if let podcastFeed, let setting = try? await fetchPodcastSettings(for: podcastFeed) {
            settings = setting
        } else {
            settings = await standardSettings()
        }
        settings.playbackSpeed = value
        do { try modelContext.commitChangesIfNeeded() } catch {
            modelContext.rollback()
            AppDiagnostics.log("Could not save playback speed: \(error.localizedDescription)")
            return
        }
        await publishPortablePreferences(settings, feedURL: podcastFeed)
    }
    
    func getPlaynextposition(for podcastFeed: URL?) async -> Playlist.Position{
        await effectiveSettings(for: podcastFeed).playnextPosition
    }

    func getDefaultPlaylistID(for podcastFeed: URL?) async -> UUID? {
        await effectiveSettings(for: podcastFeed).defaultPlaylistID
    }

    /// Resolves automatic episode routing in one actor turn. A versioned route
    /// document is authoritative when present: pending/deleted/smart targets
    /// are reported as unresolved and never silently replaced by Up Next.
    /// Legacy single-target rows retain their historical queue fallback.
    func automaticEpisodeRouting(for podcastFeed: URL?) async -> AutomaticEpisodeRoutingSnapshot {
        do {
            let defaultQueueID = try defaultQueueID()
            let effective = await effectiveSettings(for: podcastFeed)
            let position = effective.playnextPosition
            guard position != .none else {
                return AutomaticEpisodeRoutingSnapshot(
                    position: .none, playlistID: nil,
                    ignoresNewEpisodes: effective.ignoresNewEpisodes
                )
            }

            let playlists = try modelContext.fetch(FetchDescriptor<Playlist>())
            if let routesJSON = effective.automaticRoutesJSON {
                let document = PodcastAutomaticRoutesDocument(encodedString: routesJSON)
                let resolution = PodcastPlaylistTargetResolver.resolve(
                    document: document,
                    playlists: playlists
                )
                let routes = resolution.availableRoutes.filter { $0.position != .none }
                return AutomaticEpisodeRoutingSnapshot(
                    position: routes.first?.position ?? .none,
                    playlistID: routes.first?.playlistID,
                    routes: routes,
                    hasConfiguredRoutes: true
                )
            }

            let targetID = PodcastPlaylistTargetResolver.routingPlaylistID(
                syncID: effective.defaultPlaylistSyncID,
                localID: effective.defaultPlaylistID,
                playlists: playlists,
                defaultQueueID: defaultQueueID
            )
            return AutomaticEpisodeRoutingSnapshot(position: position, playlistID: targetID)
        } catch {
            CrashBreadcrumbs.shared.record(
                "episode_automatic_routing_settings_failed",
                details: "code=\((error as NSError).code)"
            )
            return AutomaticEpisodeRoutingSnapshot(position: .none, playlistID: nil)
        }
    }

    private func fetchPodcastSettingsSync(for podcastFeed: URL) throws -> PodcastSettings? {
        let predicate = #Predicate<PodcastSettings> { setting in
            setting.podcast?.feed == podcastFeed && setting.isEnabled == true
        }
        var descriptor = FetchDescriptor<PodcastSettings>(predicate: predicate)
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }
    
    func getContiniousPlay() async -> Bool{
        return await standardSettings().getContinuousPlay
    }
    
    func getAppSliderEnable() async -> Bool{
        return await standardSettings().enableInAppSlider
    }
    
    func getLockScreenSliderEnable() async -> Bool{
        return await standardSettings().enableLockscreenSlider

    }

    func getSkipProtectionEnabled() async -> Bool {
        await standardSettings().enableSkipProtection
    }

    func getSkipProtectionNotificationsEnabled() async -> Bool {
        await standardSettings().enableSkipProtectionNotifications
    }

    func getTranscriptionsEnabled() async -> Bool {
        await standardSettings().enableTranscriptions
    }

    func getAutomaticOnDeviceTranscriptionsEnabled() async -> Bool {
        await standardSettings().enableAutomaticOnDeviceTranscriptions
    }

    func getPublisherTranscriptSynchronizationEnabled() async -> Bool {
        await standardSettings().enablePublisherTranscriptSynchronization
    }

    func getCreateTranscriptGapChaptersEnabled() async -> Bool {
        await standardSettings().createTranscriptGapChapters
    }

    func getAutomaticallySkipTranscriptGapChaptersEnabled() async -> Bool {
        await standardSettings().automaticallySkipTranscriptGapChapters
    }

    func getAutomaticOnDeviceTranscriptionsRequiresCharging() async -> Bool {
        await standardSettings().limitAutomaticOnDeviceTranscriptionsToCharging
    }

    func getAdvertisementDetectionEnabled() async -> Bool {
        // Advertisement detection is a per-podcast, device-local choice. The
        // old global value remains readable for store compatibility, but must
        // never enable production analysis.
        false
    }

    func getDetectedAdvertisementsVisible() async -> Bool {
#if DEBUG
        await standardSettings().showDetectedAdvertisements
#else
        false
#endif
    }

    func getAutomaticAdvertisementSkippingEnabled() async -> Bool {
#if DEBUG
        await standardSettings().enableAutomaticAdvertisementSkipping
#else
        false
#endif
    }

    /// Returns the local opt-in for one podcast without consulting the global
    /// settings row or enabling the podcast's unrelated inherited preferences.
    func getAdvertisementDetectionEnabled(for podcastFeed: URL?) async -> Bool {
        await effectiveSettings(for: podcastFeed).enableAdvertisementDetection
    }

    /// Stores only the local advertisement-detection choice. A settings row is
    /// allowed to remain disabled so the rest of the podcast still inherits
    /// global playback and chapter rules.
    @discardableResult
    func setAdvertisementDetectionEnabled(for podcastFeed: URL?, to enabled: Bool) async -> Bool {
        guard let podcastFeed,
              let podcast = try? fetchPodcast(podcastFeed) else { return false }

        let settings: PodcastSettings
        if let existing = podcast.settings {
            settings = existing
        } else {
            let created = PodcastSettings(podcast: podcast)
            modelContext.insert(created)
            podcast.settings = created
            settings = created
        }

        settings.enableAdvertisementDetection = enabled
        var overrides = PodcastSettingsOverridePayload(encodedString: settings.fieldOverridesJSON)
        overrides[.enableAdvertisementDetection] = String(enabled)
        settings.fieldOverridesJSON = overrides.encodedString
        do {
            try modelContext.commitChangesIfNeeded()
            return true
        } catch {
            modelContext.rollback()
            AppDiagnostics.log("Could not save local advertisement detection setting: \(error.localizedDescription)")
            return false
        }
    }

    func getAutomaticChapterGenerationEnabled() async -> Bool {
        await standardSettings().automaticallyGenerateChaptersWhenUnavailable
    }

    func getTranscriptionMaxSnippetDurationSeconds() async -> Double {
        let configuredValue = await standardSettings().transcriptionMaxSnippetDurationSeconds
        return min(max(configuredValue, 0.4), 8.0)
    }

    func getLiveItemNotificationsEnabled(for podcastFeed: URL?) async -> Bool {
        guard (await standardSettings()).enableLiveItemNotifications else { return false }
        return await effectiveSettings(for: podcastFeed).enableLiveItemNotifications
    }

    func getShowLivePodcastsEnabled() async -> Bool {
        await standardSettings().showLivePodcasts
    }

    func getArchiveFileRetentionDays(for podcastFeed: URL?) async -> Int {
        max(await effectiveSettings(for: podcastFeed).archiveFileRetentionDays, 0)
    }

    func podcastFeedsRequiringAutoDownloadReconciliationOnWiFi() async -> [URL] {
        let descriptor = FetchDescriptor<Podcast>()
        guard let podcasts = try? modelContext.fetch(descriptor),
              podcasts.isEmpty == false else {
            return []
        }

        var feeds = Set<URL>()

        for podcast in podcasts {
            guard let feed = await autoDownloadCandidateFeed(
                for: podcast,
                requireWiFiOnly: true
            ) else {
                continue
            }
            feeds.insert(feed)
        }

        return Array(feeds)
    }

    func podcastFeedsRequiringAutoDownloadReconciliation() async -> [URL] {
        let descriptor = FetchDescriptor<Podcast>()
        guard let podcasts = try? modelContext.fetch(descriptor),
              podcasts.isEmpty == false else {
            return []
        }

        var feeds = Set<URL>()

        for podcast in podcasts {
            guard let feed = await autoDownloadCandidateFeed(
                for: podcast,
                requireWiFiOnly: false
            ) else {
                continue
            }
            feeds.insert(feed)
        }

        return Array(feeds)
    }

    private func autoDownloadCandidateFeed(
        for podcast: Podcast,
        requireWiFiOnly: Bool
    ) async -> URL? {
        guard podcast.isSubscribed,
              let feed = podcast.feed else {
            return nil
        }

        let resolvedSettings = await effectiveSettings(for: feed)
        guard resolvedSettings.autoDownload else {
            return nil
        }

        if requireWiFiOnly,
           resolvedSettings.autoDownloadNetworkMode != .wifiOnly {
            return nil
        }

        return feed
    }

    private func publishPortablePreferences(
        _ settings: PodcastSettings,
        feedURL: URL?
    ) async {
        let publicationDate = Date.now
        let snapshot = PortablePodcastPreferenceSnapshot.make(
            settings: settings,
            feedURL: feedURL,
            defaultPlaylistSyncID: StoreSplitPlaylistSnapshotBuilder.syncID(
                for: settings.defaultPlaylistID,
                in: modelContext
            )
        )
        await ModelContainerManager.shared.prepareSplitStores()
        guard let userStateContainer = await MainActor.run(body: {
            ModelContainerManager.shared.preparedUserStateContainer
        }) else { return }
        let saved = await StoreSplitPreferenceSyncWriter(modelContainer: userStateContainer)
            .upsert(snapshot, at: publicationDate)
        if saved == false {
            AppDiagnostics.log("Portable settings sync failed after local settings commit")
        }
    }

    func autoDownloadPolicy(for podcastFeed: URL) async -> AutoDownloadPolicySnapshot? {
        await logAutoDownload("policy-resolution/start feed=\(podcastFeed.redactedPodcastURLString)")
        guard let podcast = (try? fetchPodcast(podcastFeed)) ?? nil else {
            await logAutoDownload("policy-resolution/none feed=\(podcastFeed.redactedPodcastURLString) source=podcast reason=podcast-not-found")
            return nil
        }

        guard podcast.isSubscribed else {
            await logAutoDownload("policy-resolution/none feed=\(podcastFeed.redactedPodcastURLString) source=podcast reason=podcast-unsubscribed")
            return nil
        }

        let customSettings = try? await fetchPodcastSettings(for: podcastFeed)
        let globalSettings = await standardSettings()
        let effective = await effectiveSettings(for: podcastFeed)
        let settings = (customSettings?.isEnabled == true) ? customSettings! : globalSettings
        let source = (customSettings?.isEnabled == true) ? "podcast" : "global"

        guard effective.autoDownload else {
            await logAutoDownload("policy-resolution/none feed=\(podcastFeed.redactedPodcastURLString) source=\(source) reason=auto-download-disabled")
            return nil
        }

        // "Do Nothing" for new episodes also means not downloading them. It is
        // the listener's choice, so it must not be repaired like Inbox below.
        guard effective.ignoresNewEpisodes == false else {
            await logAutoDownload("policy-resolution/none feed=\(podcastFeed.redactedPodcastURLString) source=\(source) reason=new-episodes-ignored")
            return nil
        }

        var didMutateSettings = false

        let ensuredDefaultQueueID: UUID
        do { ensuredDefaultQueueID = try defaultQueueID() } catch {
            await logAutoDownload("policy-resolution/failed feed=\(podcastFeed.redactedPodcastURLString) reason=queue-read-failed")
            return nil
        }
        var resolvedQueuePosition = effective.playnextPosition
        if resolvedQueuePosition == .none {
            resolvedQueuePosition = .end
            settings.playnextPosition = .end
            if customSettings?.isEnabled == true {
                var overrides = PodcastSettingsOverridePayload(encodedString: settings.fieldOverridesJSON)
                overrides[.playnextPosition] = (try? String(decoding: JSONEncoder().encode(Playlist.Position.end), as: UTF8.self)) ?? ""
                settings.fieldOverridesJSON = overrides.encodedString
            }
            didMutateSettings = true
            await logAutoDownload("policy-resolution/repair-queue-position feed=\(podcastFeed.redactedPodcastURLString) action=none-to-end")
        }

        // Resolve without rewriting the stored choice: a playlist that is not
        // on this device yet (or is hidden) routes to the built-in queue until
        // it is available again.
        let playlists = (try? modelContext.fetch(FetchDescriptor<Playlist>())) ?? []
        let resolvedPlaylistID: UUID
        if let routesJSON = effective.automaticRoutesJSON {
            let document = PodcastAutomaticRoutesDocument(encodedString: routesJSON)
            guard let first = PodcastPlaylistTargetResolver.resolve(document: document, playlists: playlists)
                .availableRoutes.first(where: { $0.position != .none }) else {
                await logAutoDownload("policy-resolution/none feed=\(podcastFeed.redactedPodcastURLString) source=\(source) reason=route-unresolved")
                return nil
            }
            resolvedPlaylistID = first.playlistID
            resolvedQueuePosition = first.position
        } else {
            resolvedPlaylistID = PodcastPlaylistTargetResolver.routingPlaylistID(
                syncID: effective.defaultPlaylistSyncID,
                localID: effective.defaultPlaylistID,
                playlists: playlists,
                defaultQueueID: ensuredDefaultQueueID
            )
        }

        if didMutateSettings {
            do { try modelContext.commitChangesIfNeeded() } catch {
                modelContext.rollback()
                await logAutoDownload("policy-resolution/save-failed feed=\(podcastFeed.redactedPodcastURLString) error=\(error.localizedDescription)")
                return nil
            }
            await logAutoDownload("policy-resolution/persisted-repairs feed=\(podcastFeed.redactedPodcastURLString)")
        }

        await logAutoDownload(
            "policy-resolution/result feed=\(podcastFeed.redactedPodcastURLString) source=\(source) keep=\(max(effective.autoDownloadEpisodeCount, 1)) selection=\(effective.autoDownloadSelection.rawValue) queuePosition=\(resolvedQueuePosition) playlistID=\(resolvedPlaylistID.uuidString) network=\(effective.autoDownloadNetworkMode.rawValue) includeBackCatalog=\(effective.autoDownloadIncludesArchivedEpisodes)"
        )

        return AutoDownloadPolicySnapshot(
            keepCount: max(effective.autoDownloadEpisodeCount, 1),
            selection: effective.autoDownloadSelection,
            queuePosition: resolvedQueuePosition,
            playlistID: resolvedPlaylistID,
            networkMode: effective.autoDownloadNetworkMode,
            includesArchivedEpisodes: effective.autoDownloadIncludesArchivedEpisodes,
            episodeFilter: effective.autoDownloadFilter
        )
    }
}
