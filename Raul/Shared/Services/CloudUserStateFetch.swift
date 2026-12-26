import CloudKit
import Foundation
import SwiftData

/// Reads the records a new device needs straight from iCloud.
///
/// Core Data keeps everything it ever synced in one zone and imports that zone
/// from start to end. Accounts that used the former full-library sync still have
/// every podcast, episode, chapter and transcript in it, so the first import of
/// `UserState.sqlite` can run for a very long time before it reaches a single
/// record this app still uses. A query by record type skips all of that.
///
/// The result lives in memory and is only projected onto the local library. It
/// is never written to `UserState.sqlite`: Core Data would export the same
/// records again as new ones.
enum CloudUserStateFetch {
    /// The zone `NSPersistentCloudKitContainer` uses for a private database.
    static let zoneID = CKRecordZone.ID(
        zoneName: "com.apple.coredata.cloudkit.zone", ownerName: CKCurrentUserDefaultName
    )

    /// Subscriptions, playlists and playlist entries: enough to show Up Next.
    static func fetchMembership(into container: ModelContainer) async throws {
        async let subscriptions = records(of: "SubscriptionSync")
        async let playlists = records(of: "PlaylistSync")
        async let entries = records(of: "PlaylistEntrySync")
        try insert(await subscriptions + playlists + entries, into: container)
    }

    /// Played state and positions. Larger, so it follows the membership.
    static func fetchEpisodeStates(into container: ModelContainer) async throws {
        try insert(await records(of: "EpisodeStateSync"), into: container)
    }

    private static func records(of entity: String) async throws -> [CKRecord] {
        let database = CKContainer(identifier: DeleteAllDataService.cloudContainerID).privateCloudDatabase
        let query = CKQuery(
            recordType: "CD_\(entity)",
            predicate: NSPredicate(format: "CD_entityName == %@", entity)
        )
        var records: [CKRecord] = []
        let startedAt = ContinuousClock.now
        do {
            var page = try await database.records(matching: query, inZoneWith: zoneID)
            records += page.matchResults.compactMap { try? $0.1.get() }
            while let cursor = page.queryCursor {
                try Task.checkCancellation()
                page = try await database.records(continuingMatchFrom: cursor)
                records += page.matchResults.compactMap { try? $0.1.get() }
            }
        } catch let error as CKError where error.code == .unknownItem {
            // This account's environment has never stored a record of this type.
            return []
        }
        if let step = LibraryRestoreTimings.Step(entity: entity) {
            await LibraryRestoreTimings.finished(step, since: startedAt, items: records.count)
        }
        return records
    }

    // MARK: Mapping

    static func insert(_ records: [CKRecord], into container: ModelContainer) throws {
        let context = ModelContext(container)
        for record in records {
            guard let model = model(from: Fields(record: record)) else { continue }
            context.insert(model)
        }
        try context.save()
    }

    private struct Fields {
        let record: CKRecord

        func string(_ name: String) -> String? { record["CD_\(name)"] as? String }
        func date(_ name: String) -> Date? { record["CD_\(name)"] as? Date }
        func double(_ name: String) -> Double? { (record["CD_\(name)"] as? NSNumber)?.doubleValue }
        func int(_ name: String) -> Int? { (record["CD_\(name)"] as? NSNumber)?.intValue }
        func bool(_ name: String) -> Bool? { (record["CD_\(name)"] as? NSNumber)?.boolValue }
    }

    private static func model(from fields: Fields) -> (any PersistentModel)? {
        let updatedAt = fields.date("updatedAt") ?? .distantPast
        let device = fields.string("sourceDeviceID")
        switch fields.record.recordType {
        case "CD_SubscriptionSync":
            guard let feedURL = fields.string("feedURL") else { return nil }
            let model = SubscriptionSync(
                feedURL: feedURL,
                accessProfileID: fields.string("accessProfileID"),
                accessKindRawValue: fields.string("accessKindRawValue"),
                accessProviderID: fields.string("accessProviderID"),
                isSubscribed: fields.bool("isSubscribed") ?? true,
                titleOverride: fields.string("titleOverride"),
                displaySettingsRawValue: fields.string("displaySettingsRawValue"),
                subscribedAt: fields.date("subscribedAt") ?? .distantPast,
                unsubscribedAt: fields.date("unsubscribedAt"),
                updatedAt: updatedAt,
                sourceDeviceID: device
            )
            model.id = fields.string("id") ?? model.id
            return model
        case "CD_PlaylistSync":
            guard let id = fields.string("id") else { return nil }
            return PlaylistSync(
                id: id,
                title: fields.string("title") ?? "",
                symbolName: fields.string("symbolName") ?? "",
                sortIndex: fields.int("sortIndex") ?? 0,
                kindRawValue: fields.string("kindRawValue") ?? "",
                smartFilterRawValue: fields.string("smartFilterRawValue"),
                isHidden: fields.bool("isHidden") ?? false,
                autoDownloadEnabled: fields.bool("autoDownloadEnabled") ?? false,
                autoDownloadEpisodeLimit: fields.int("autoDownloadEpisodeLimit"),
                removesEpisodesPlayedElsewhere: fields.bool("removesEpisodesPlayedElsewhere") ?? true,
                isDeleted: fields.bool("isDeleted") ?? false,
                deletedAt: fields.date("deletedAt"),
                createdAt: fields.date("createdAt") ?? .distantPast,
                updatedAt: updatedAt,
                sourceDeviceID: device
            )
        case "CD_PlaylistEntrySync":
            guard let playlistID = fields.string("playlistID"),
                  let feedURL = fields.string("feedURL"),
                  let episodeID = fields.string("episodeID") else { return nil }
            let model = PlaylistEntrySync(
                playlistID: playlistID,
                feedURL: feedURL,
                episodeID: episodeID,
                sortIndex: fields.int("sortIndex") ?? 0,
                addedAt: fields.date("addedAt") ?? .distantPast,
                isDeleted: fields.bool("isDeleted") ?? false,
                deletedAt: fields.date("deletedAt"),
                updatedAt: updatedAt,
                sourceDeviceID: device
            )
            model.id = fields.string("id") ?? model.id
            return model
        case "CD_EpisodeStateSync":
            guard let feedURL = fields.string("feedURL"),
                  let episodeID = fields.string("episodeID") else { return nil }
            let model = EpisodeStateSync(
                feedURL: feedURL,
                episodeID: episodeID,
                playPosition: fields.double("playPosition") ?? 0,
                maxPlayPosition: fields.double("maxPlayPosition") ?? 0,
                duration: fields.double("duration"),
                isPlayed: fields.bool("isPlayed") ?? false,
                isArchived: fields.bool("isArchived") ?? false,
                wasSkipped: fields.bool("wasSkipped") ?? false,
                isSavedForLater: fields.bool("isSavedForLater") ?? false,
                isFavorite: fields.bool("isFavorite") ?? false,
                completedAt: fields.date("completedAt"),
                archivedAt: fields.date("archivedAt"),
                firstPlayedAt: fields.date("firstPlayedAt"),
                lastPlayedAt: fields.date("lastPlayedAt"),
                updatedAt: updatedAt,
                sourceDeviceID: device
            )
            model.id = fields.string("id") ?? model.id
            return model
        default:
            return nil
        }
    }

    // MARK: Local edits

    /// Copies playlist and subscription decisions made on this device since the
    /// fetch, so projecting the fetched copy never undoes one of them.
    static func addLocalChanges(from userState: ModelContainer, to container: ModelContainer) throws {
        let source = ModelContext(userState)
        let target = ModelContext(container)

        let entries = Dictionary(
            try target.fetch(FetchDescriptor<PlaylistEntrySync>()).map { ($0.id, $0.updatedAt) },
            uniquingKeysWith: max
        )
        for row in try source.fetch(FetchDescriptor<PlaylistEntrySync>())
        where row.updatedAt > entries[row.id] ?? .distantPast {
            let copy = PlaylistEntrySync(
                playlistID: row.playlistID, feedURL: row.feedURL, episodeID: row.episodeID,
                sortIndex: row.sortIndex, addedAt: row.addedAt, isDeleted: row.isDeleted,
                deletedAt: row.deletedAt, updatedAt: row.updatedAt, sourceDeviceID: row.sourceDeviceID
            )
            copy.id = row.id
            target.insert(copy)
        }

        let subscriptions = Dictionary(
            try target.fetch(FetchDescriptor<SubscriptionSync>()).map { ($0.id, $0.updatedAt) },
            uniquingKeysWith: max
        )
        for row in try source.fetch(FetchDescriptor<SubscriptionSync>())
        where row.updatedAt > subscriptions[row.id] ?? .distantPast {
            let copy = SubscriptionSync(
                feedURL: row.feedURL, accessProfileID: row.accessProfileID,
                accessKindRawValue: row.accessKindRawValue, accessProviderID: row.accessProviderID,
                isSubscribed: row.isSubscribed, titleOverride: row.titleOverride,
                displaySettingsRawValue: row.displaySettingsRawValue, subscribedAt: row.subscribedAt,
                unsubscribedAt: row.unsubscribedAt, updatedAt: row.updatedAt,
                sourceDeviceID: row.sourceDeviceID
            )
            copy.id = row.id
            target.insert(copy)
        }
        if target.hasChanges { try target.save() }
    }
}
