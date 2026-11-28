//  PodcastSettingsModelActor.swift
//  Raul
//
//  Created by Holger Krupp on 29.06.25.
//

import Foundation
import SwiftData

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
}

@ModelActor
actor PodcastSettingsModelActor {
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
        _ = try fetchOrCreateStandardSettings()
    }
    
    /// Returns a standard global PodcastSettings object (for use as app-wide default)
    func standardSettings() async -> PodcastSettings {
        do {
            try migrateAutoDownloadIncludeArchivedSettingIfNeeded()
            return try fetchOrCreateStandardSettings()
        } catch {
            AppDiagnostics.log("Could not load standard settings: \(error.localizedDescription)")
            CrashBreadcrumbs.shared.record("standard_settings_read_failed", details: error.localizedDescription)
            // Return an ephemeral value. A failed read must never create durable
            // replacement settings or a replacement default queue.
            return PodcastSettings()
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
        let globalSettings = await standardSettings()
        let resolvedDefaultQueueID: UUID
        do { resolvedDefaultQueueID = try defaultQueueID() } catch {
            AppDiagnostics.log("Could not resolve default queue for playlist routing: \(error.localizedDescription)")
            return []
        }
        let globalPosition = globalSettings.playnextPosition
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
            let position = customSettings?.playnextPosition ?? globalPosition
            guard position != .none else { continue }

            let resolvedPlaylistID = PodcastPlaylistTargetResolver.routingPlaylistID(
                settings: customSettings,
                global: globalSettings,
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
        guard let podcastFeed ,let playbackSpeed = try? await fetchPodcastSettings(for: podcastFeed)?.autoSkipKeywords  else {
           //  AppDiagnostics.log("getChapterSkipKeywords no PodcastID -> standard")
            return await standardSettings().autoSkipKeywords
        }
        return playbackSpeed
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
        
        guard let podcastFeed  else {
           //  AppDiagnostics.log("no PodcastID - standard PlaybackSpeed")
            return await standardSettings().playbackSpeed ?? 1.0 // is no podcastID is given, the global Settings are returned
        }
        guard let playbackSpeed = try? await fetchPodcastSettings(for: podcastFeed)?.playbackSpeed else {
           //  AppDiagnostics.log("no Podcast Settings - standard PlaybackSpeed")

            return await standardSettings().playbackSpeed ?? 1.0 // is no podcastID is found, the global Settings are returned
        }
       //  AppDiagnostics.log("custom PlaybackSpeed: \(playbackSpeed.formatted())")

        return playbackSpeed
    }

    func getReduceSilenceGapsEnabled(for podcastFeed: URL?) async -> Bool {
        if let podcastFeed,
           let settings = try? await fetchPodcastSettings(for: podcastFeed),
           settings.isEnabled {
            return settings.reduceSilenceGapsEnabled
        }

        return await standardSettings().reduceSilenceGapsEnabled
    }

    func getSilenceGapReductionLevel(for podcastFeed: URL?) async -> SilenceGapReductionLevel {
        if let podcastFeed,
           let settings = try? await fetchPodcastSettings(for: podcastFeed),
           settings.isEnabled {
            return settings.silenceGapReductionLevel
        }

        return await standardSettings().silenceGapReductionLevel
    }

    func getVoiceEnhancementEnabled(for podcastFeed: URL?) async -> Bool {
        if let podcastFeed,
           let settings = try? await fetchPodcastSettings(for: podcastFeed),
           settings.isEnabled {
            return settings.voiceEnhancementEnabled
        }

        return await standardSettings().voiceEnhancementEnabled
    }

    func getEqualizerPreset(for podcastFeed: URL?) async -> EqualizerPreset {
        if let podcastFeed,
           let settings = try? await fetchPodcastSettings(for: podcastFeed),
           settings.isEnabled {
            return settings.equalizerPreset
        }
        return await standardSettings().equalizerPreset
    }

    func getPlaybackTrim(for podcastFeed: URL?) async -> PodcastPlaybackTrim {
        let settings: PodcastSettings
        if let podcastFeed,
           let customSettings = try? await fetchPodcastSettings(for: podcastFeed) {
            settings = customSettings
        } else {
            settings = await standardSettings()
        }

        return PodcastPlaybackTrim(
            introSkipSeconds: Double(settings.cutFront ?? 0),
            outroSkipSeconds: Double(settings.cutEnd ?? 0)
        )
    }

    func getSkipForwardStep(for podcastFeed: URL?) async -> SkipSteps {
        if let podcastFeed,
           let customValue = try? await fetchPodcastSettings(for: podcastFeed)?.skipForward {
            return customValue
        }

        return await standardSettings().skipForward
    }

    func getSkipBackStep(for podcastFeed: URL?) async -> SkipSteps {
        if let podcastFeed,
           let customValue = try? await fetchPodcastSettings(for: podcastFeed)?.skipBack {
            return customValue
        }

        return await standardSettings().skipBack
    }

    func getSkipForwardBehavior(for podcastFeed: URL?) async -> SkipButtonBehavior {
        if let podcastFeed,
           let customValue = try? await fetchPodcastSettings(for: podcastFeed)?.skipForwardBehavior {
            return customValue
        }

        return await standardSettings().skipForwardBehavior
    }

    func getSkipBackBehavior(for podcastFeed: URL?) async -> SkipButtonBehavior {
        if let podcastFeed,
           let customValue = try? await fetchPodcastSettings(for: podcastFeed)?.skipBackBehavior {
            return customValue
        }

        return await standardSettings().skipBackBehavior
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
       //  AppDiagnostics.log("getPlaynextposition for PodcastID: \(String(describing: podcastID))")
        guard let podcastFeed else {
           //  AppDiagnostics.log("getPlaynextposition no PodcastID - standard Playnextposition")
            return await standardSettings().playnextPosition
        }
        if let position =  try? await fetchPodcastSettings(for: podcastFeed)?.playnextPosition {
           //  AppDiagnostics.log("getPlaynextposition PodcastID - position: \(position)")

            return position
        }else{
           //  AppDiagnostics.log("getPlaynextposition no result - standard Playnextposition 2")

            return await standardSettings().playnextPosition
        }
    }

    func getDefaultPlaylistID(for podcastFeed: URL?) async -> UUID? {
        guard let podcastFeed else {
            return await standardSettings().defaultPlaylistID
        }

        if let playlistID = try? await fetchPodcastSettings(for: podcastFeed)?.defaultPlaylistID {
            return playlistID
        }

        return await standardSettings().defaultPlaylistID
    }

    /// Resolves automatic episode routing in one actor turn so a settings
    /// change cannot pair a position from one preference read with a playlist
    /// from another. Invalid, deleted, and smart playlist targets fall back to
    /// the built-in manual queue. `.none` deliberately has no target.
    func automaticEpisodeRouting(for podcastFeed: URL?) async -> AutomaticEpisodeRoutingSnapshot {
        do {
            let globalSettings = try fetchOrCreateStandardSettings()
            let defaultQueueID = try defaultQueueID()
            let customSettings = try podcastFeed.flatMap { try fetchPodcastSettingsSync(for: $0) }
            let position = customSettings?.playnextPosition ?? globalSettings.playnextPosition
            guard position != .none else {
                return AutomaticEpisodeRoutingSnapshot(position: .none, playlistID: nil)
            }

            let targetID = try routingPlaylistID(
                settings: customSettings,
                global: globalSettings,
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
        guard let podcastFeed,
              let podcast = try? fetchPodcast(podcastFeed) else { return false }
        return podcast.settings?.enableAdvertisementDetection == true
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
        let globalSettings = await standardSettings()
        guard globalSettings.enableLiveItemNotifications else {
            return false
        }

        guard let podcastFeed,
              let customSettings = try? await fetchPodcastSettings(for: podcastFeed),
              customSettings.isEnabled else {
            return true
        }

        return customSettings.enableLiveItemNotifications
    }

    func getShowLivePodcastsEnabled() async -> Bool {
        await standardSettings().showLivePodcasts
    }

    func getArchiveFileRetentionDays(for podcastFeed: URL?) async -> Int {
        if let podcastFeed,
           let customValue = try? await fetchPodcastSettings(for: podcastFeed)?.archiveFileRetentionDays {
            return max(customValue, 0)
        }

        return max(await standardSettings().archiveFileRetentionDays, 0)
    }

    func podcastFeedsRequiringAutoDownloadReconciliationOnWiFi() async -> [URL] {
        let descriptor = FetchDescriptor<Podcast>()
        guard let podcasts = try? modelContext.fetch(descriptor),
              podcasts.isEmpty == false else {
            return []
        }

        let globalSettings = await standardSettings()
        var feeds = Set<URL>()

        for podcast in podcasts {
            guard let feed = autoDownloadCandidateFeed(
                for: podcast,
                globalSettings: globalSettings,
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

        let globalSettings = await standardSettings()
        var feeds = Set<URL>()

        for podcast in podcasts {
            guard let feed = autoDownloadCandidateFeed(
                for: podcast,
                globalSettings: globalSettings,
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
        globalSettings: PodcastSettings,
        requireWiFiOnly: Bool
    ) -> URL? {
        guard podcast.isSubscribed,
              let feed = podcast.feed else {
            return nil
        }

        let resolvedSettings: PodcastSettings
        if let customSettings = podcast.settings,
           customSettings.isEnabled {
            resolvedSettings = customSettings
        } else {
            resolvedSettings = globalSettings
        }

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
        let settings = (customSettings?.isEnabled == true) ? customSettings : globalSettings
        let source = (customSettings?.isEnabled == true) ? "podcast" : "global"

        guard let settings,
              settings.autoDownload else {
            await logAutoDownload("policy-resolution/none feed=\(podcastFeed.redactedPodcastURLString) source=\(source) reason=auto-download-disabled")
            return nil
        }

        var didMutateSettings = false

        let ensuredDefaultQueueID: UUID
        do { ensuredDefaultQueueID = try defaultQueueID() } catch {
            await logAutoDownload("policy-resolution/failed feed=\(podcastFeed.redactedPodcastURLString) reason=queue-read-failed")
            return nil
        }
        var resolvedQueuePosition = settings.playnextPosition
        if resolvedQueuePosition == .none {
            resolvedQueuePosition = .end
            settings.playnextPosition = .end
            didMutateSettings = true
            await logAutoDownload("policy-resolution/repair-queue-position feed=\(podcastFeed.redactedPodcastURLString) action=none-to-end")
        }

        // Resolve without rewriting the stored choice: a playlist that is not
        // on this device yet (or is hidden) routes to the built-in queue until
        // it is available again.
        let resolvedPlaylistID: UUID
        do {
            resolvedPlaylistID = try routingPlaylistID(
                settings: customSettings?.isEnabled == true ? customSettings : nil,
                global: globalSettings,
                defaultQueueID: ensuredDefaultQueueID
            )
        } catch {
            await logAutoDownload("policy-resolution/failed feed=\(podcastFeed.redactedPodcastURLString) reason=target-playlist-read-failed")
            return nil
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
            "policy-resolution/result feed=\(podcastFeed.redactedPodcastURLString) source=\(source) keep=\(max(settings.autoDownloadEpisodeCount, 1)) selection=\(settings.autoDownloadSelection.rawValue) queuePosition=\(resolvedQueuePosition) playlistID=\(resolvedPlaylistID.uuidString) network=\(settings.autoDownloadNetworkMode.rawValue) includeBackCatalog=\(settings.autoDownloadIncludesArchivedEpisodes)"
        )

        return AutoDownloadPolicySnapshot(
            keepCount: max(settings.autoDownloadEpisodeCount, 1),
            selection: settings.autoDownloadSelection,
            queuePosition: resolvedQueuePosition,
            playlistID: resolvedPlaylistID,
            networkMode: settings.autoDownloadNetworkMode,
            includesArchivedEpisodes: settings.autoDownloadIncludesArchivedEpisodes,
            episodeFilter: settings.autoDownloadFilter
        )
    }
}
