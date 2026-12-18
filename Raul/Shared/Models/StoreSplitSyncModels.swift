import Foundation
import SwiftData
import CryptoKit

/// Every model of the synced `UserState.sqlite` store. The iPhone, iPad, Mac and
/// Apple TV apps mirror the same CloudKit schema, so they share this one list.
enum UserStateSchema {
    static var models: [any PersistentModel.Type] {
        [
            SubscriptionSync.self,
            EpisodeStateSync.self,
            QueueEntrySync.self,
            PlaylistSync.self,
            PlaylistEntrySync.self,
            BookmarkSync.self,
            PodcastPreferenceSync.self,
            ListeningBaselineSync.self,
            ListeningHistorySync.self,
            PlaybackSessionSync.self,
            CollectionSync.self,
            CollectionMembershipSync.self,
            SubscriptionProfileSync.self,
            SubscriptionProfileAssignmentSync.self
        ]
    }
}

/// What one device was last doing with the player. Syncs through UserState so
/// another device can follow along while it is paused.
struct PlaybackSessionSnapshot: Codable, Sendable, Equatable {
    let identity: EpisodeStableIdentity
    let episodeURL: String
    let position: Double
    let isPlaying: Bool
}

/// One row per device, keyed by its installation ID. See `PlaybackSessionSyncPolicy`.
@Model
final class PlaybackSessionSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var episodeURL: String = ""
    var position: Double = 0
    var isPlaying: Bool = false
    var updatedAt: Date = Date.distantPast

    init(deviceID: String, snapshot: PlaybackSessionSnapshot, updatedAt: Date) {
        self.id = deviceID
        self.feedURL = snapshot.identity.feedURL
        self.episodeID = snapshot.identity.episodeID
        self.episodeURL = snapshot.episodeURL
        self.position = snapshot.position
        self.isPlaying = snapshot.isPlaying
        self.updatedAt = updatedAt
    }
}

@Model
final class SubscriptionSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    /// Non-secret access-profile reference. Credentials remain in Keychain.
    var accessProfileID: String?
    var accessKindRawValue: String?
    var accessProviderID: String?
    var isSubscribed: Bool = true
    var titleOverride: String?
    var displaySettingsRawValue: String?
    var subscribedAt: Date = Date.distantPast
    var unsubscribedAt: Date?
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        feedURL: String,
        accessProfileID: String? = nil,
        accessKindRawValue: String? = nil,
        accessProviderID: String? = nil,
        isSubscribed: Bool = true,
        titleOverride: String? = nil,
        displaySettingsRawValue: String? = nil,
        subscribedAt: Date = .now,
        unsubscribedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = feedURL
        self.feedURL = feedURL
        self.accessProfileID = accessProfileID
        self.accessKindRawValue = accessKindRawValue
        self.accessProviderID = accessProviderID
        self.isSubscribed = isSubscribed
        self.titleOverride = titleOverride
        self.displaySettingsRawValue = displaySettingsRawValue
        self.subscribedAt = subscribedAt
        self.unsubscribedAt = unsubscribedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class EpisodeStateSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var playPosition: Double = 0
    var maxPlayPosition: Double = 0
    var duration: Double?
    var isPlayed: Bool = false
    var isArchived: Bool = false
    var wasSkipped: Bool = false
    var isSavedForLater: Bool = false
    var isFavorite: Bool = false
    var completedAt: Date?
    var archivedAt: Date?
    var firstPlayedAt: Date?
    var lastPlayedAt: Date?
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        feedURL: String,
        episodeID: String,
        playPosition: Double = 0,
        maxPlayPosition: Double = 0,
        duration: Double? = nil,
        isPlayed: Bool = false,
        isArchived: Bool = false,
        wasSkipped: Bool = false,
        isSavedForLater: Bool = false,
        isFavorite: Bool = false,
        completedAt: Date? = nil,
        archivedAt: Date? = nil,
        firstPlayedAt: Date? = nil,
        lastPlayedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = StableIdentityKey.make(feedURL, episodeID)
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.playPosition = playPosition
        self.maxPlayPosition = maxPlayPosition
        self.duration = duration
        self.isPlayed = isPlayed
        self.isArchived = isArchived
        self.wasSkipped = wasSkipped
        self.isSavedForLater = isSavedForLater
        self.isFavorite = isFavorite
        self.completedAt = completedAt
        self.archivedAt = archivedAt
        self.firstPlayedAt = firstPlayedAt
        self.lastPlayedAt = lastPlayedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class QueueEntrySync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var sortIndex: Int = 0
    var addedAt: Date = Date.distantPast
    var isDeleted: Bool = false
    var deletedAt: Date?
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        feedURL: String,
        episodeID: String,
        sortIndex: Int,
        addedAt: Date = .now,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = StableIdentityKey.make(feedURL, episodeID)
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.sortIndex = sortIndex
        self.addedAt = addedAt
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class PlaylistSync: Identifiable {
    var id: String = ""
    var title: String = ""
    var symbolName: String = ""
    var sortIndex: Int = 0
    var kindRawValue: String = ""
    var smartFilterRawValue: String?
    var isHidden: Bool = false
    var autoDownloadEnabled: Bool = false
    var autoDownloadEpisodeLimit: Int?
    var removesEpisodesPlayedElsewhere: Bool = true
    var isDeleted: Bool = false
    var deletedAt: Date?
    var createdAt: Date = Date.distantPast
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        id: String,
        title: String,
        symbolName: String,
        sortIndex: Int,
        kindRawValue: String,
        smartFilterRawValue: String? = nil,
        isHidden: Bool = false,
        autoDownloadEnabled: Bool = false,
        autoDownloadEpisodeLimit: Int? = nil,
        removesEpisodesPlayedElsewhere: Bool = true,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
        self.sortIndex = sortIndex
        self.kindRawValue = kindRawValue
        self.smartFilterRawValue = smartFilterRawValue
        self.isHidden = isHidden
        self.autoDownloadEnabled = autoDownloadEnabled
        self.autoDownloadEpisodeLimit = autoDownloadEpisodeLimit
        self.removesEpisodesPlayedElsewhere = removesEpisodesPlayedElsewhere
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class PlaylistEntrySync: Identifiable {
    var id: String = ""
    var playlistID: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var sortIndex: Int = 0
    var addedAt: Date = Date.distantPast
    var isDeleted: Bool = false
    var deletedAt: Date?
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        playlistID: String,
        feedURL: String,
        episodeID: String,
        sortIndex: Int,
        addedAt: Date = .now,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = StableIdentityKey.make(playlistID, feedURL, episodeID)
        self.playlistID = playlistID
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.sortIndex = sortIndex
        self.addedAt = addedAt
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class BookmarkSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var time: Double = 0
    var title: String?
    var note: String?
    var createdAt: Date = Date.distantPast
    var isDeleted: Bool = false
    var deletedAt: Date?
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        id: String = UUID().uuidString,
        feedURL: String,
        episodeID: String,
        time: Double,
        title: String? = nil,
        note: String? = nil,
        createdAt: Date = .now,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = id
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.time = time
        self.title = title
        self.note = note
        self.createdAt = createdAt
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

/// Portable playback and presentation preferences plus per-feed download
/// policy. Downloaded files, diagnostics, voices, transcription capability,
/// and the currently selected playlist remain device-local.
/// A row is either global (`feedURL == nil`) or scoped to one normalized feed.
@Model
final class PodcastPreferenceSync: Identifiable {
    var id: String = ""
    var feedURL: String?
    var isEnabled: Bool = true
    var playNextPositionRawValue: String = ""
    /// PlaylistSync identity; import maps it back to this device's local UUID.
    var defaultPlaylistID: String?
    // Optional so records written by older app versions preserve the local value
    // when imported instead of resetting it to a model default.
    var autoDownload: Bool?
    var autoDownloadEpisodeCount: Int?
    var autoDownloadSelectionRawValue: String?
    var autoDownloadNetworkModeRawValue: String?
    var autoDownloadIncludesArchivedEpisodes: Bool?
    var archiveFileRetentionDays: Int?
    var playbackSpeed: Double?
    var reduceSilenceGapsEnabled: Bool = false
    var silenceGapReductionLevelRawValue: String?
    var voiceEnhancementEnabled: Bool = false
    var equalizerPresetRawValue: String?
    var autoSkipKeywordsJSON: String = "[]"
    var autoDownloadFilterJSON: String?
    var cutFront: Double?
    var cutEnd: Double?
    var skipForwardSeconds: Int = 30
    var skipBackSeconds: Int = 15
    var skipForwardBehaviorRawValue: String?
    var skipBackBehaviorRawValue: String?
    var markAsPlayedAfterSubscribe: Bool = true
    var playSumAdjustedByPlaySpeed: Bool = false
    var accountForSkippedChaptersInTimeDisplay: Bool = false
    var enableLockscreenSlider: Bool = true
    var enableInAppSlider: Bool = true
    var continuousPlayEnabled: Bool = true
    var showLivePodcasts: Bool = true
    var liveItemNotificationsEnabled: Bool = true
    var networkTrackingProtectionEnabled: Bool?
    var sleepTimerAddMinutes: Double = 10
    var sleepTimerDurationToReactivate: Double = 300
    var sleepTimerVoiceFeedbackEnabled: Bool = true
    var sleepTimerText: String = "Sleep Timer extended"
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?
    /// Additive Phase 6 payloads. Older clients ignore these fields and keep
    /// the legacy preference values intact; newer clients preserve them when
    /// importing an older record.
    var schemaVersion: Int = 1
    var fieldOverridesJSON: String?
    var automaticRoutesJSON: String?
    var assignedProfileSyncID: String?

    init(
        feedURL: String?,
        isEnabled: Bool = true,
        playNextPositionRawValue: String = "",
        defaultPlaylistID: String? = nil,
        autoDownload: Bool? = nil,
        autoDownloadEpisodeCount: Int? = nil,
        autoDownloadSelectionRawValue: String? = nil,
        autoDownloadNetworkModeRawValue: String? = nil,
        autoDownloadIncludesArchivedEpisodes: Bool? = nil,
        archiveFileRetentionDays: Int? = nil,
        playbackSpeed: Double? = nil,
        reduceSilenceGapsEnabled: Bool = false,
        silenceGapReductionLevelRawValue: String? = nil,
        voiceEnhancementEnabled: Bool = false,
        equalizerPresetRawValue: String? = nil,
        autoSkipKeywordsJSON: String = "[]",
        autoDownloadFilterJSON: String? = nil,
        cutFront: Double? = nil,
        cutEnd: Double? = nil,
        skipForwardSeconds: Int = 30,
        skipBackSeconds: Int = 15,
        skipForwardBehaviorRawValue: String? = nil,
        skipBackBehaviorRawValue: String? = nil,
        markAsPlayedAfterSubscribe: Bool = true,
        playSumAdjustedByPlaySpeed: Bool = false,
        accountForSkippedChaptersInTimeDisplay: Bool = false,
        enableLockscreenSlider: Bool = true,
        enableInAppSlider: Bool = true,
        continuousPlayEnabled: Bool = true,
        showLivePodcasts: Bool = true,
        liveItemNotificationsEnabled: Bool = true,
        networkTrackingProtectionEnabled: Bool? = nil,
        sleepTimerAddMinutes: Double = 10,
        sleepTimerDurationToReactivate: Double = 300,
        sleepTimerVoiceFeedbackEnabled: Bool = true,
        sleepTimerText: String = "Sleep Timer extended",
        schemaVersion: Int = 1,
        fieldOverridesJSON: String? = nil,
        automaticRoutesJSON: String? = nil,
        assignedProfileSyncID: String? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = feedURL.map { StableIdentityKey.make("feed", $0) }
            ?? StableIdentityKey.make("global")
        self.feedURL = feedURL
        self.isEnabled = isEnabled
        self.playNextPositionRawValue = playNextPositionRawValue
        self.defaultPlaylistID = defaultPlaylistID
        self.autoDownload = autoDownload
        self.autoDownloadEpisodeCount = autoDownloadEpisodeCount
        self.autoDownloadSelectionRawValue = autoDownloadSelectionRawValue
        self.autoDownloadNetworkModeRawValue = autoDownloadNetworkModeRawValue
        self.autoDownloadIncludesArchivedEpisodes = autoDownloadIncludesArchivedEpisodes
        self.archiveFileRetentionDays = archiveFileRetentionDays
        self.playbackSpeed = playbackSpeed
        self.reduceSilenceGapsEnabled = reduceSilenceGapsEnabled
        self.silenceGapReductionLevelRawValue = silenceGapReductionLevelRawValue
        self.voiceEnhancementEnabled = voiceEnhancementEnabled
        self.equalizerPresetRawValue = equalizerPresetRawValue
        self.autoSkipKeywordsJSON = autoSkipKeywordsJSON
        self.autoDownloadFilterJSON = autoDownloadFilterJSON
        self.cutFront = cutFront
        self.cutEnd = cutEnd
        self.skipForwardSeconds = skipForwardSeconds
        self.skipBackSeconds = skipBackSeconds
        self.skipForwardBehaviorRawValue = skipForwardBehaviorRawValue
        self.skipBackBehaviorRawValue = skipBackBehaviorRawValue
        self.markAsPlayedAfterSubscribe = markAsPlayedAfterSubscribe
        self.playSumAdjustedByPlaySpeed = playSumAdjustedByPlaySpeed
        self.accountForSkippedChaptersInTimeDisplay = accountForSkippedChaptersInTimeDisplay
        self.enableLockscreenSlider = enableLockscreenSlider
        self.enableInAppSlider = enableInAppSlider
        self.continuousPlayEnabled = continuousPlayEnabled
        self.showLivePodcasts = showLivePodcasts
        self.liveItemNotificationsEnabled = liveItemNotificationsEnabled
        self.networkTrackingProtectionEnabled = networkTrackingProtectionEnabled
        self.sleepTimerAddMinutes = sleepTimerAddMinutes
        self.sleepTimerDurationToReactivate = sleepTimerDurationToReactivate
        self.sleepTimerVoiceFeedbackEnabled = sleepTimerVoiceFeedbackEnabled
        self.sleepTimerText = sleepTimerText
        self.schemaVersion = schemaVersion
        self.fieldOverridesJSON = fieldOverridesJSON
        self.automaticRoutesJSON = automaticRoutesJSON
        self.assignedProfileSyncID = assignedProfileSyncID
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

/// Portable, user-owned podcast collections. These records deliberately keep
/// only stable feed identities; feed metadata and episode relationships remain
/// in the local SharedDatabase projection.
@Model
final class CollectionSync: Identifiable {
    var id: String = ""
    var name: String = ""
    var symbolName: String = "folder"
    var sortIndex: Int = 0
    var schemaVersion: Int = 1
    var isDeleted: Bool = false
    var deletedAt: Date?
    var createdAt: Date = Foundation.Date.distantPast
    var updatedAt: Date = Foundation.Date.distantPast
    var sourceDeviceID: String?

    init(
        id: String,
        name: String,
        symbolName: String = "folder",
        sortIndex: Int = 0,
        schemaVersion: Int = 1,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.symbolName = symbolName
        self.sortIndex = sortIndex
        self.schemaVersion = schemaVersion
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

/// Many-to-many collection membership keyed by collection ID and normalized
/// stable podcast feed identity. A tombstone is retained for convergence.
@Model
final class CollectionMembershipSync: Identifiable {
    var id: String = ""
    var collectionID: String = ""
    var feedURL: String = ""
    var schemaVersion: Int = 1
    var isDeleted: Bool = false
    var deletedAt: Date?
    var updatedAt: Date = Foundation.Date.distantPast
    var sourceDeviceID: String?

    init(
        collectionID: String,
        feedURL: String,
        schemaVersion: Int = 1,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.collectionID = collectionID
        self.feedURL = URL(string: feedURL).map(PodcastFeedIdentity.normalizedFeedURLString) ?? feedURL
        self.id = StableIdentityKey.make("collection-membership", collectionID, self.feedURL)
        self.schemaVersion = schemaVersion
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

/// Reusable subscription policy definitions. The payload is a typed, versioned
/// partial-settings document; it is not a second settings authority.
@Model
final class SubscriptionProfileSync: Identifiable {
    var id: String = ""
    var name: String = ""
    var overridesJSON: String = "{}"
    var schemaVersion: Int = 1
    var isBuiltIn: Bool = false
    var isDeleted: Bool = false
    var deletedAt: Date?
    var createdAt: Date = Foundation.Date.distantPast
    var updatedAt: Date = Foundation.Date.distantPast
    var sourceDeviceID: String?

    init(
        id: String,
        name: String,
        overridesJSON: String = "{}",
        schemaVersion: Int = 1,
        isBuiltIn: Bool = false,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.overridesJSON = overridesJSON
        self.schemaVersion = schemaVersion
        self.isBuiltIn = isBuiltIn
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class SubscriptionProfileAssignmentSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var profileID: String = ""
    var schemaVersion: Int = 1
    var isDeleted: Bool = false
    var deletedAt: Date?
    var updatedAt: Date = Foundation.Date.distantPast
    var sourceDeviceID: String?

    init(
        feedURL: String,
        profileID: String,
        schemaVersion: Int = 1,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.feedURL = URL(string: feedURL).map(PodcastFeedIdentity.normalizedFeedURLString) ?? feedURL
        self.profileID = profileID
        self.id = StableIdentityKey.make("profile-assignment", self.feedURL)
        self.schemaVersion = schemaVersion
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

struct PersonalCollectionSnapshot: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let symbolName: String
    let sortIndex: Int
    let isDeleted: Bool
    let memberFeedURLs: [String]

    var memberCount: Int { memberFeedURLs.count }
}

#if !os(tvOS)
/// The single actor-owned mutation boundary for collections. It operates on
/// UserState records only and returns immutable snapshots to UI/library code.
@ModelActor
actor PersonalCollectionModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PersonalCollectionModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    @discardableResult
    func upsertCollection(
        id: String = UUID().uuidString,
        name: String,
        symbolName: String = "folder",
        sortIndex: Int = 0,
        at date: Date = .now
    ) throws -> String {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedName.isEmpty == false else { return id }
        let descriptor = FetchDescriptor<CollectionSync>(predicate: #Predicate { $0.id == id })
        if let existing = try modelContext.fetch(descriptor).first {
            guard date >= existing.updatedAt else { return id }
            existing.name = normalizedName
            existing.symbolName = symbolName
            existing.sortIndex = sortIndex
            existing.isDeleted = false
            existing.deletedAt = nil
            existing.updatedAt = date
        } else {
            modelContext.insert(CollectionSync(
                id: id,
                name: normalizedName,
                symbolName: symbolName,
                sortIndex: sortIndex,
                createdAt: date,
                updatedAt: date,
                sourceDeviceID: ListeningDeviceIdentity.current().id
            ))
        }
        try modelContext.commitChangesIfNeeded()
        return id
    }

    func deleteCollection(id: String, at date: Date = .now) throws {
        let descriptor = FetchDescriptor<CollectionSync>(predicate: #Predicate { $0.id == id })
        guard let collection = try modelContext.fetch(descriptor).first else { return }
        guard date >= collection.updatedAt else { return }
        collection.isDeleted = true
        collection.deletedAt = date
        collection.updatedAt = date
        try modelContext.commitChangesIfNeeded()
    }

    func assign(feedURLs: [URL], to collectionID: String, at date: Date = .now) throws {
        let collectionDescriptor = FetchDescriptor<CollectionSync>(predicate: #Predicate { $0.id == collectionID })
        guard let collection = try modelContext.fetch(collectionDescriptor).first,
              collection.isDeleted == false else { return }
        for feedURL in feedURLs {
            let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
            let id = StableIdentityKey.make("collection-membership", collectionID, feedKey)
            let descriptor = FetchDescriptor<CollectionMembershipSync>(predicate: #Predicate { $0.id == id })
            if let current = try modelContext.fetch(descriptor).first {
                guard date >= current.updatedAt else { continue }
                current.feedURL = feedKey
                current.collectionID = collectionID
                current.isDeleted = false
                current.deletedAt = nil
                current.updatedAt = date
            } else {
                modelContext.insert(CollectionMembershipSync(collectionID: collectionID, feedURL: feedKey, updatedAt: date, sourceDeviceID: ListeningDeviceIdentity.current().id))
            }
        }
        try modelContext.commitChangesIfNeeded()
    }

    func remove(feedURLs: [URL], from collectionID: String, at date: Date = .now) throws {
        for feedURL in feedURLs {
            let feedKey = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
            let id = StableIdentityKey.make("collection-membership", collectionID, feedKey)
            let descriptor = FetchDescriptor<CollectionMembershipSync>(predicate: #Predicate { $0.id == id })
            if let current = try modelContext.fetch(descriptor).first {
                guard date >= current.updatedAt else { continue }
                current.isDeleted = true
                current.deletedAt = date
                current.updatedAt = date
            }
        }
        try modelContext.commitChangesIfNeeded()
    }

    func snapshots(includeDeleted: Bool = false) throws -> [PersonalCollectionSnapshot] {
        let collections = try modelContext.fetch(FetchDescriptor<CollectionSync>(sortBy: [SortDescriptor(\.sortIndex), SortDescriptor(\.id)]))
        let memberships = try modelContext.fetch(FetchDescriptor<CollectionMembershipSync>())
        let membersByCollection = Dictionary(grouping: memberships.filter { !$0.isDeleted }, by: \.collectionID)
        return collections
            .filter { includeDeleted || !$0.isDeleted }
            .map { collection in
                PersonalCollectionSnapshot(
                    id: collection.id,
                    name: collection.name,
                    symbolName: collection.symbolName,
                    sortIndex: collection.sortIndex,
                    isDeleted: collection.isDeleted,
                    memberFeedURLs: (membersByCollection[collection.id] ?? []).map(\.feedURL).sorted()
                )
            }
    }
}
#endif

/// The one number the split cannot recompute: how much listening happened before
/// this account migrated.
///
/// Raw `PlaySession` rows are pruned after 30 days
/// (`PlaySessionTrackerActor.rawSessionRetentionDays`), so the pre-split era
/// survives only as legacy aggregates. One row per feed captures it, written once
/// at migration and never touched again — not republished, not merged, not
/// recomputed. That is what keeps it from becoming an input to its own
/// derivation, which is how per-period, per-device rollups turned one device's
/// wrong total into the account's permanent one.
///
/// Everything after the capture is derived locally from `ListeningHistorySync`,
/// so this record is a constant rather than a running total. It is also the
/// reason `ListeningHistorySync.isLegacyMigrated` still matters: migrated session
/// rows are already inside this number and must never be added to it.
@Model
final class ListeningBaselineSync: Identifiable {
    /// The normalized feed this baseline covers, or `__all_podcasts__`.
    var id: String = ""
    var feedURL: String = ""
    var podcastName: String?
    var totalSeconds: Double = 0
    var silenceGapTimeSavedSeconds: Double = 0
    var playbackRateTimeSavedSeconds: Double = 0
    /// Which device captured the snapshot, and when. Both are for support and
    /// display only; neither takes part in any total.
    var capturedAt: Date = Date.distantPast
    var capturedByDeviceID: String?

    init(
        feedURL: String,
        podcastName: String? = nil,
        totalSeconds: Double,
        silenceGapTimeSavedSeconds: Double = 0,
        playbackRateTimeSavedSeconds: Double = 0,
        capturedAt: Date = .now,
        capturedByDeviceID: String? = nil
    ) {
        self.id = feedURL
        self.feedURL = feedURL
        self.podcastName = podcastName
        self.totalSeconds = totalSeconds
        self.silenceGapTimeSavedSeconds = silenceGapTimeSavedSeconds
        self.playbackRateTimeSavedSeconds = playbackRateTimeSavedSeconds
        self.capturedAt = capturedAt
        self.capturedByDeviceID = capturedByDeviceID
    }
}

extension ListeningBaselineSync {
    /// The feed key used for the account-wide baseline row.
    static let allPodcastsFeedURL = "__all_podcasts__"

    /// CloudKit can't keep `id` unique, so two devices can each publish a row for a
    /// feed. They describe the same listening: totals count the latest one only.
    static func oncePerFeed(_ rows: [ListeningBaselineSync]) -> [ListeningBaselineSync] {
        Dictionary(grouping: rows, by: \.feedURL).values.compactMap { copies in
            copies.max { ($0.capturedAt, $0.totalSeconds) < ($1.capturedAt, $1.totalSeconds) }
        }
    }
}

@Model
final class ListeningHistorySync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var podcastName: String?
    var episodeTitle: String?
    var sourceDeviceID: String = ""
    var sourceDeviceName: String?
    var deviceModel: String?
    var startedAt: Date = Date.distantPast
    var endedAt: Date = Date.distantPast
    var startPosition: Double = 0
    var endPosition: Double = 0
    var listenedSeconds: Double = 0
    var silenceGapTimeSavedSeconds: Double = 0
    var playbackRateTimeSavedSeconds: Double = 0
    var endedCleanly: Bool = false
    /// True only for rows copied from SharedDatabase during the store split.
    /// Live per-device summaries exclude these rows because the migrated
    /// `__legacy_shared__` summary already accounts for their contribution.
    var isLegacyMigrated: Bool = false
    var updatedAt: Date = Date.distantPast

    init(
        id: String,
        feedURL: String,
        episodeID: String,
        podcastName: String? = nil,
        episodeTitle: String? = nil,
        sourceDeviceID: String,
        sourceDeviceName: String? = nil,
        deviceModel: String? = nil,
        startedAt: Date,
        endedAt: Date,
        startPosition: Double = 0,
        endPosition: Double = 0,
        listenedSeconds: Double,
        silenceGapTimeSavedSeconds: Double = 0,
        playbackRateTimeSavedSeconds: Double = 0,
        endedCleanly: Bool = false,
        isLegacyMigrated: Bool = false,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.podcastName = podcastName
        self.episodeTitle = episodeTitle
        self.sourceDeviceID = sourceDeviceID
        self.sourceDeviceName = sourceDeviceName
        self.deviceModel = deviceModel
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.startPosition = startPosition
        self.endPosition = endPosition
        self.listenedSeconds = listenedSeconds
        self.silenceGapTimeSavedSeconds = silenceGapTimeSavedSeconds
        self.playbackRateTimeSavedSeconds = playbackRateTimeSavedSeconds
        self.endedCleanly = endedCleanly
        self.isLegacyMigrated = isLegacyMigrated
        self.updatedAt = updatedAt
    }
}

@Model
final class AITranscriptSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var revisionID: String = ""
    var localeIdentifier: String?
    var chunkCount: Int = 0
    var lineCount: Int = 0
    var contentHash: String = ""
    var generatedAt: Date = Date.distantPast
    var deletedAt: Date?
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        feedURL: String,
        episodeID: String,
        revisionID: String,
        localeIdentifier: String? = nil,
        chunkCount: Int,
        lineCount: Int,
        contentHash: String,
        generatedAt: Date,
        deletedAt: Date? = nil,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = StableIdentityKey.make(feedURL, episodeID)
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.revisionID = revisionID
        self.localeIdentifier = localeIdentifier
        self.chunkCount = chunkCount
        self.lineCount = lineCount
        self.contentHash = contentHash
        self.generatedAt = generatedAt
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

@Model
final class AITranscriptChunkSync: Identifiable {
    var id: String = ""
    var transcriptID: String = ""
    var revisionID: String = ""
    var chunkIndex: Int = 0
    var payloadJSON: String = ""
    var contentHash: String = ""
    var updatedAt: Date = Date.distantPast

    init(
        transcriptID: String,
        revisionID: String,
        chunkIndex: Int,
        payloadJSON: String,
        contentHash: String,
        updatedAt: Date = .now
    ) {
        self.id = StableIdentityKey.make(
            transcriptID,
            revisionID,
            String(chunkIndex)
        )
        self.transcriptID = transcriptID
        self.revisionID = revisionID
        self.chunkIndex = chunkIndex
        self.payloadJSON = payloadJSON
        self.contentHash = contentHash
        self.updatedAt = updatedAt
    }
}

@Model
final class AIChapterSetSync: Identifiable {
    var id: String = ""
    var feedURL: String = ""
    var episodeID: String = ""
    var revisionID: String = ""
    var payloadJSON: String = ""
    var chapterCount: Int = 0
    var contentHash: String = ""
    var generatedAt: Date = Date.distantPast
    var updatedAt: Date = Date.distantPast
    var sourceDeviceID: String?

    init(
        feedURL: String,
        episodeID: String,
        revisionID: String,
        payloadJSON: String,
        chapterCount: Int,
        contentHash: String,
        generatedAt: Date,
        updatedAt: Date = .now,
        sourceDeviceID: String? = nil
    ) {
        self.id = StableIdentityKey.make(feedURL, episodeID)
        self.feedURL = feedURL
        self.episodeID = episodeID
        self.revisionID = revisionID
        self.payloadJSON = payloadJSON
        self.chapterCount = chapterCount
        self.contentHash = contentHash
        self.generatedAt = generatedAt
        self.updatedAt = updatedAt
        self.sourceDeviceID = sourceDeviceID
    }
}

struct AITranscriptLineValue: Codable, Equatable, Sendable {
    let speaker: String?
    let text: String
    let startTime: Double
    let endTime: Double?
}

struct AIChapterValue: Codable, Equatable, Sendable {
    let title: String
    let startTime: Double
    let duration: Double?
    let typeRawValue: String?
    let analysisVariantID: String?

    init(
        title: String,
        startTime: Double,
        duration: Double?,
        typeRawValue: String? = nil,
        analysisVariantID: String? = nil
    ) {
        self.title = title
        self.startTime = startTime
        self.duration = duration
        self.typeRawValue = typeRawValue
        self.analysisVariantID = analysisVariantID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        startTime = try container.decode(Double.self, forKey: .startTime)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        typeRawValue = try container.decodeIfPresent(String.self, forKey: .typeRawValue)
        analysisVariantID = try container.decodeIfPresent(String.self, forKey: .analysisVariantID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encode(startTime, forKey: .startTime)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(typeRawValue, forKey: .typeRawValue)
        try container.encodeIfPresent(analysisVariantID, forKey: .analysisVariantID)
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case startTime
        case duration
        case typeRawValue
        case analysisVariantID
    }
}

struct AITranscriptEncodedRevision: Equatable, Sendable {
    let revisionID: String
    let contentHash: String
    let chunks: [String]
    let lineCount: Int
}

enum AIContentSyncCodec {
    static let maximumTranscriptChunkBytes = 128 * 1024

    static func encodeTranscript(
        _ lines: [AITranscriptLineValue],
        maximumChunkBytes: Int = maximumTranscriptChunkBytes
    ) throws -> AITranscriptEncodedRevision {
        let orderedLines = lines.sorted {
            if $0.startTime != $1.startTime {
                return $0.startTime < $1.startTime
            }
            return $0.text < $1.text
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fullData = try encoder.encode(orderedLines)
        let contentHash = sha256Hex(fullData)
        var chunks: [String] = []
        var currentLines: [AITranscriptLineValue] = []

        for line in orderedLines {
            let candidate = currentLines + [line]
            let candidateData = try encoder.encode(candidate)
            if candidateData.count > maximumChunkBytes, currentLines.isEmpty == false {
                chunks.append(String(decoding: try encoder.encode(currentLines), as: UTF8.self))
                currentLines = [line]
            } else {
                currentLines = candidate
            }
        }

        if currentLines.isEmpty == false || orderedLines.isEmpty {
            chunks.append(String(decoding: try encoder.encode(currentLines), as: UTF8.self))
        }

        return AITranscriptEncodedRevision(
            revisionID: contentHash,
            contentHash: contentHash,
            chunks: chunks,
            lineCount: orderedLines.count
        )
    }

    static func decodeTranscript(
        chunks: [String],
        expectedLineCount: Int,
        expectedContentHash: String
    ) throws -> [AITranscriptLineValue] {
        let decoder = JSONDecoder()
        let lines = try chunks.flatMap {
            try decoder.decode([AITranscriptLineValue].self, from: Data($0.utf8))
        }
        guard lines.count == expectedLineCount else {
            throw AIContentSyncCodecError.lineCountMismatch
        }

        let encoded = try encodeTranscript(lines)
        guard encoded.contentHash == expectedContentHash else {
            throw AIContentSyncCodecError.contentHashMismatch
        }
        return lines
    }

    static func encodeChapters(_ chapters: [AIChapterValue]) throws -> (payload: String, hash: String) {
        let ordered = chapters.sorted {
            if $0.startTime != $1.startTime {
                return $0.startTime < $1.startTime
            }
            return $0.title < $1.title
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ordered)
        return (String(decoding: data, as: UTF8.self), sha256Hex(data))
    }

    static func decodeChapters(
        payloadJSON: String,
        expectedContentHash: String
    ) throws -> [AIChapterValue] {
        let data = Data(payloadJSON.utf8)
        guard sha256Hex(data) == expectedContentHash else {
            throw AIContentSyncCodecError.contentHashMismatch
        }
        return try JSONDecoder().decode([AIChapterValue].self, from: data)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum AIContentSyncCodecError: Error {
    case lineCountMismatch
    case contentHashMismatch
}

struct GlobalListeningStatistics: Equatable, Sendable {
    var totalSeconds: Double
    var silenceGapTimeSavedSeconds: Double
    var playbackRateTimeSavedSeconds: Double
    var sessionCount: Int
}

enum ListeningHistoryIdentity {
    private static func normalizedFeedURL(_ feedURL: String) -> String {
        URL(string: feedURL).map {
            $0.podcastFeedComparisonKeys.sorted().first
                ?? PodcastFeedIdentity.normalizedFeedURLString($0)
        } ?? feedURL
    }

    static func make(
        feedURL: String,
        episodeID: String,
        startedAt: Date,
        endedAt: Date,
        startPosition: Double,
        endPosition: Double
    ) -> String {
        let normalizedFeedURL = normalizedFeedURL(feedURL)
        return StableIdentityKey.make(
            normalizedFeedURL,
            episodeID,
            String(Int(startedAt.timeIntervalSince1970.rounded())),
            String(Int(endedAt.timeIntervalSince1970.rounded())),
            String(Int((startPosition * 10).rounded())),
            String(Int((endPosition * 10).rounded()))
        )
    }

    static func make(for record: ListeningHistorySync) -> String {
        make(
            feedURL: record.feedURL,
            episodeID: record.episodeID,
            startedAt: record.startedAt,
            endedAt: record.endedAt,
            startPosition: record.startPosition,
            endPosition: record.endPosition
        )
    }

    static func canonicalAggregationKey(
        feedURL: String,
        episodeID: String,
        startedAt: Date,
        endedAt: Date,
        listenedSeconds: Double
    ) -> String {
        StableIdentityKey.make(
            normalizedFeedURL(feedURL),
            episodeID,
            String(Int(startedAt.timeIntervalSince1970.rounded())),
            String(Int(endedAt.timeIntervalSince1970.rounded())),
            String(Int(listenedSeconds.rounded()))
        )
    }

    static func canonicalAggregationKey(for record: ListeningHistorySync) -> String {
        canonicalAggregationKey(
            feedURL: record.feedURL,
            episodeID: record.episodeID,
            startedAt: record.startedAt,
            endedAt: record.endedAt,
            listenedSeconds: record.listenedSeconds
        )
    }
}

enum ListeningHistoryAggregation {
    static func deduplicated(
        _ records: [ListeningHistorySync],
        sourceDeviceID: String? = nil
    ) -> [ListeningHistorySync] {
        var newestByIdentity: [String: ListeningHistorySync] = [:]

        for record in records {
            guard sourceDeviceID == nil || record.sourceDeviceID == sourceDeviceID else {
                continue
            }
            let identity = ListeningHistoryIdentity.canonicalAggregationKey(for: record)
            if let existing = newestByIdentity[identity],
               !prefers(record, over: existing) {
                continue
            }
            newestByIdentity[identity] = record
        }

        return newestByIdentity.values.sorted {
            if $0.startedAt != $1.startedAt {
                return $0.startedAt > $1.startedAt
            }
            return $0.id < $1.id
        }
    }

    static func globalStatistics(
        from records: [ListeningHistorySync],
        sourceDeviceID: String? = nil
    ) -> GlobalListeningStatistics {
        deduplicated(records, sourceDeviceID: sourceDeviceID).reduce(
            into: GlobalListeningStatistics(
                totalSeconds: 0,
                silenceGapTimeSavedSeconds: 0,
                playbackRateTimeSavedSeconds: 0,
                sessionCount: 0
            )
        ) { result, record in
            result.totalSeconds += max(0, record.listenedSeconds)
            result.silenceGapTimeSavedSeconds += max(0, record.silenceGapTimeSavedSeconds)
            result.playbackRateTimeSavedSeconds += max(0, record.playbackRateTimeSavedSeconds)
            result.sessionCount += 1
        }
    }

    private static func prefers(
        _ candidate: ListeningHistorySync,
        over existing: ListeningHistorySync
    ) -> Bool {
        if candidate.updatedAt != existing.updatedAt {
            return candidate.updatedAt > existing.updatedAt
        }
        if candidate.endedAt != existing.endedAt {
            return candidate.endedAt > existing.endedAt
        }
        if candidate.listenedSeconds != existing.listenedSeconds {
            return candidate.listenedSeconds > existing.listenedSeconds
        }
        return candidate.sourceDeviceID < existing.sourceDeviceID
    }
}

struct DeviceListeningShare: Equatable, Sendable {
    let deviceID: String
    let seconds: Double
    /// Fraction of the account total, 0...1.
    let share: Double
}

/// The arithmetic behind per-account listening statistics.
///
/// It lives here rather than in the statistics view because it is the invariant
/// the synced schema is shaped around, not a presentation detail: the account
/// total is the frozen pre-split baseline plus the sessions recorded since, and
/// the per-device shares are the same sessions grouped by the device that
/// recorded them. One set of rows, two readings, so the total and the shares
/// cannot disagree.
enum AccountListeningTotals {
    /// Lifetime seconds for the account.
    ///
    /// `migratedSeconds` are the sessions the migration copied out of the legacy
    /// store. The baseline was computed from aggregates that already contain
    /// them, so they are counted only when this account has no baseline — on a
    /// device that installed after the split, they are the sole record of the
    /// pre-split era.
    static func lifetimeSeconds(
        baselineSeconds: Double?,
        liveSeconds: Double,
        migratedSeconds: Double
    ) -> Double {
        guard let baselineSeconds else {
            return max(0, liveSeconds) + max(0, migratedSeconds)
        }
        return max(0, baselineSeconds) + max(0, liveSeconds)
    }

    /// Per-device shares of one period's listening.
    ///
    /// The baseline predates device attribution, so when it is included it is
    /// attributed to `baselineDeviceID` — a pseudo-device the statistics view
    /// labels "Migrated history". Shares are computed against the sum of exactly
    /// the rows returned, so they always add to 1.
    static func deviceShares(
        secondsByDevice: [String: Double],
        baselineSeconds: Double? = nil,
        baselineDeviceID: String = ListeningDeviceIdentity.legacySharedID
    ) -> [DeviceListeningShare] {
        var totals = secondsByDevice.compactMapValues { $0 > 0 ? $0 : nil }
        if let baselineSeconds, baselineSeconds > 0 {
            totals[baselineDeviceID] = baselineSeconds
        }
        let total = totals.values.reduce(0, +)
        guard total > 0 else { return [] }
        return totals
            .map {
                DeviceListeningShare(
                    deviceID: $0.key,
                    seconds: $0.value,
                    share: $0.value / total
                )
            }
            .sorted {
                if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
                return $0.deviceID < $1.deviceID
            }
    }
}
