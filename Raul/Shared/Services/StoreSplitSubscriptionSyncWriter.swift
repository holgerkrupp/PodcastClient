import Foundation
import SwiftData

enum PodcastFeedSwitchError: LocalizedError {
    case feedAlreadyExists

    var errorDescription: String? {
        switch self {
        case .feedAlreadyExists:
            return String(localized: "Another podcast already uses this feed URL.")
        }
    }
}

enum PodcastSubscriptionMutationError: LocalizedError {
    case missingPodcast
    case authoritativeStoreUnavailable
    case legacyProjectionFailed(Error)
    case supersededByNewerState

    var errorDescription: String? {
        switch self {
        case .missingPodcast:
            return String(localized: "This podcast no longer has a usable feed and cannot change subscription state.")
        case .authoritativeStoreUnavailable:
            return String(localized: "Subscription storage is temporarily unavailable. Please try again.")
        case .legacyProjectionFailed:
            return String(localized: "The subscription was not fully applied to the library. Please try again.")
        case .supersededByNewerState:
            return String(localized: "A newer subscription change was received. Refresh the podcast state and try again.")
        }
    }
}

#if !os(tvOS)
/// Shared entry point for subscription writes from both model actors and
/// feed-discovery routes. The split store is prepared before an outcome is
/// reported so callers never mistake a manifest-only write for a commit.
enum PodcastSubscriptionPersistence {
    static func isSubscribed(
        feedURL: URL,
        legacyContainer: ModelContainer
    ) async -> Bool {
        await ModelContainerManager.shared.prepareSplitStores()
        if let userStateContainer = await MainActor.run(body: {
            ModelContainerManager.shared.preparedUserStateContainer
        }) {
            let context = ModelContext(userStateContainer)
            var newestRecord: SubscriptionSync?
            for key in feedURL.podcastFeedComparisonKeys {
                let descriptor = FetchDescriptor<SubscriptionSync>(
                    predicate: #Predicate<SubscriptionSync> { $0.id == key }
                )
                if let record = try? context.fetch(descriptor).first,
                   newestRecord.map({ $0.updatedAt < record.updatedAt }) ?? true {
                    newestRecord = record
                }
            }
            if let newestRecord {
                return newestRecord.isSubscribed && newestRecord.unsubscribedAt == nil
            }
        }

        let legacyContext = ModelContext(legacyContainer)
        let requestedKeys = feedURL.podcastFeedComparisonKeys
        for key in requestedKeys {
            guard let candidate = URL(string: key) else { continue }
            let descriptor = FetchDescriptor<Podcast>(
                predicate: #Predicate<Podcast> { $0.feed == candidate }
            )
            if let podcast = try? legacyContext.fetch(descriptor).first,
               podcast.isSubscribed {
                return true
            }
        }
        return false
    }

    static func setSubscribed(
        feedURL: URL,
        isSubscribed: Bool,
        accessProfile: PodcastAccessProfile? = nil
    ) async throws -> StoreSplitSubscriptionSyncWriter.Result {
        await ModelContainerManager.shared.prepareSplitStores()
        guard let userStateContainer = await MainActor.run(body: {
            ModelContainerManager.shared.preparedUserStateContainer
        }) else {
            CrashBreadcrumbs.shared.record(
                "store_split_subscription_write_deferred",
                details: PodcastFeedIdentity.normalizedFeedURLString(feedURL)
            )
            throw PodcastSubscriptionMutationError.authoritativeStoreUnavailable
        }

        return try await StoreSplitSubscriptionSyncWriter(
            modelContainer: userStateContainer
        ).setSubscribed(
            feedURL: feedURL,
            isSubscribed: isSubscribed,
            accessProfile: accessProfile
        )
    }

    static func upsertAccessProfile(
        for feedURL: URL,
        profile: PodcastAccessProfile
    ) async throws -> StoreSplitSubscriptionSyncWriter.Result {
        await ModelContainerManager.shared.prepareSplitStores()
        guard let userStateContainer = await MainActor.run(body: {
            ModelContainerManager.shared.preparedUserStateContainer
        }) else {
            throw PodcastSubscriptionMutationError.authoritativeStoreUnavailable
        }
        return try await StoreSplitSubscriptionSyncWriter(modelContainer: userStateContainer)
            .upsertAccessProfile(for: feedURL, profile: profile)
    }

    /// Stamps `profile` on the record of the URL a podcast used before the
    /// user replaced it, so every device maps both URLs to one podcast.
    static func linkPreviousFeedURL(
        _ previousFeedURL: URL,
        to profile: PodcastAccessProfile
    ) async throws {
        await ModelContainerManager.shared.prepareSplitStores()
        guard let userStateContainer = await MainActor.run(body: {
            ModelContainerManager.shared.preparedUserStateContainer
        }) else {
            throw PodcastSubscriptionMutationError.authoritativeStoreUnavailable
        }
        try await StoreSplitSubscriptionSyncWriter(modelContainer: userStateContainer)
            .linkPreviousFeedURL(previousFeedURL, to: profile)
    }

    /// Retains both feed keys as aliases. Episode state and playlist entries
    /// already synchronized under the previous key remain authoritative.
    static func linkValidatedFeedReplacement(
        from previousURL: URL,
        to endpoint: URL,
        profile: PodcastAccessProfile?,
        subscriptionDate: Date? = nil,
        userStateContainer: ModelContainer? = nil
    ) async throws -> PodcastAccessProfile {
        let container: ModelContainer
        if let userStateContainer {
            container = userStateContainer
        } else {
            await ModelContainerManager.shared.prepareSplitStores()
            guard let prepared = await MainActor.run(body: {
                ModelContainerManager.shared.preparedUserStateContainer
            }) else {
                throw PodcastSubscriptionMutationError.authoritativeStoreUnavailable
            }
            container = prepared
        }
        return try await StoreSplitSubscriptionSyncWriter(modelContainer: container)
            .linkValidatedFeedReplacement(
                from: previousURL, to: endpoint, profile: profile,
                subscriptionDate: subscriptionDate
            )
    }
}

func storedPodcastAccessProfile(for podcast: Podcast) -> PodcastAccessProfile? {
    guard let metadata = podcast.metaData,
          let profileID = metadata.accessProfileID,
          let rawKind = metadata.accessKindRawValue,
          let kind = PodcastAccessKind(rawValue: rawKind),
          let feedURL = podcast.feed else {
        return nil
    }
    return PodcastAccessProfile(
        id: profileID,
        kind: kind,
        resourceURL: feedURL,
        providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
    )
}
#endif

@ModelActor
actor StoreSplitSubscriptionSyncWriter {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "StoreSplitSubscriptionSyncWriter")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    enum WriteError: LocalizedError {
        case fetchFailed(Error)
        case saveFailed(Error)

        var errorDescription: String? {
            switch self {
            case .fetchFailed:
                return String(localized: "The subscription could not be read from local sync storage.")
            case .saveFailed:
                return String(localized: "The subscription could not be saved locally.")
            }
        }
    }

    struct Result: Sendable {
        let feedKey: String
        let isSubscribed: Bool
        let didChange: Bool
        let committedAt: Date
    }

    /// The caller has validated the endpoint against the existing catalogue.
    /// Keep a shared non-secret profile reference rather than rewriting every
    /// feed-keyed playback, bookmark, history, preference and playlist record.
    func linkValidatedFeedReplacement(
        from previousURL: URL,
        to endpoint: URL,
        profile: PodcastAccessProfile?,
        subscriptionDate: Date? = nil,
        at date: Date = .now
    ) throws -> PodcastAccessProfile {
        let previousKey = PodcastFeedIdentity.normalizedFeedURLString(previousURL)
        let nextKey = PodcastFeedIdentity.normalizedFeedURLString(endpoint)
        do {
            var oldQuery = FetchDescriptor<SubscriptionSync>(predicate: #Predicate { $0.id == previousKey })
            oldQuery.fetchLimit = 1
            var nextQuery = FetchDescriptor<SubscriptionSync>(predicate: #Predicate { $0.id == nextKey })
            nextQuery.fetchLimit = 1
            let previous = try modelContext.fetch(oldQuery).first
            let next = try modelContext.fetch(nextQuery).first
            for record in [previous, next].compactMap({ $0 }) {
                guard record.isSubscribed, record.unsubscribedAt == nil else {
                    throw PodcastSubscriptionMutationError.supersededByNewerState
                }
            }
            let profileID = profile?.id ?? previous?.accessProfileID
                ?? PodcastAccessProfile.make(for: previousURL, kind: .publicFeed).id
            if let previousProfile = previous?.accessProfileID, previousProfile != profileID {
                throw PodcastSubscriptionMutationError.supersededByNewerState
            }
            if let nextProfile = next?.accessProfileID, nextProfile != profileID {
                throw PodcastFeedSwitchError.feedAlreadyExists
            }
            let replacement = PodcastAccessProfile(
                id: profileID,
                kind: profile?.kind
                    ?? previous?.accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:))
                    ?? .publicFeed,
                resourceURL: endpoint,
                providerID: profile?.providerID
                    ?? previous?.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
            )
            let originalDate = previous?.subscribedAt ?? subscriptionDate ?? date
            let old = previous ?? SubscriptionSync(
                feedURL: previousKey, subscribedAt: originalDate, updatedAt: .distantPast
            )
            let current = next ?? (previousKey == nextKey ? old : SubscriptionSync(
                feedURL: nextKey, subscribedAt: originalDate, updatedAt: .distantPast
            ))
            if previous == nil { modelContext.insert(old) }
            if next == nil, current !== old { modelContext.insert(current) }
            let changedAt = max(date, max(old.updatedAt, current.updatedAt))
            for row in [old, current] {
                row.accessProfileID = replacement.id
                row.accessKindRawValue = replacement.kind.rawValue
                row.accessProviderID = replacement.providerID?.rawValue
                row.sourceDeviceID = ListeningDeviceIdentity.current().id
            }
            // The replacement wins on a new device; old records remain valid
            // aliases without reviving an unsubscribe tombstone.
            old.updatedAt = changedAt
            current.updatedAt = changedAt.addingTimeInterval(0.001)
            current.subscribedAt = originalDate
            current.titleOverride = old.titleOverride ?? current.titleOverride
            current.displaySettingsRawValue = old.displaySettingsRawValue ?? current.displaySettingsRawValue
            try modelContext.save()
            return replacement
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    func setSubscribed(
        feedURL: URL,
        isSubscribed: Bool,
        accessProfile: PodcastAccessProfile? = nil,
        at date: Date = .now
    ) throws -> Result {
        let normalizedFeedURL = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        let profile = accessProfile ?? Self.legacyAccessProfile(for: feedURL)
        if accessProfile == nil, let profile {
            try? Self.saveCredential(for: feedURL, profile: profile)
        }
        let descriptor = FetchDescriptor<SubscriptionSync>(
            predicate: #Predicate<SubscriptionSync> { $0.id == normalizedFeedURL }
        )
        let deviceID = ListeningDeviceIdentity.current().id

        let existingSubscription: SubscriptionSync?
        do {
            existingSubscription = try modelContext.fetch(descriptor).first
        } catch {
            throw WriteError.fetchFailed(error)
        }

        if let subscription = existingSubscription {
            guard date >= subscription.updatedAt else {
                return Result(
                    feedKey: normalizedFeedURL,
                    isSubscribed: subscription.isSubscribed,
                    didChange: false,
                    committedAt: subscription.updatedAt
                )
            }
            let stateIsConsistent = isSubscribed
                ? subscription.unsubscribedAt == nil
                : subscription.unsubscribedAt != nil
            let profileIsConsistent = profile == nil || (
                subscription.accessProfileID == profile?.id
                    && subscription.accessKindRawValue == profile?.kind.rawValue
                    && subscription.accessProviderID == profile?.providerID?.rawValue
            )
            if subscription.isSubscribed == isSubscribed, stateIsConsistent, profileIsConsistent {
                return Result(
                    feedKey: normalizedFeedURL,
                    isSubscribed: subscription.isSubscribed,
                    didChange: false,
                    committedAt: subscription.updatedAt
                )
            }
            subscription.feedURL = normalizedFeedURL
            if let profile {
                subscription.accessProfileID = profile.id
                subscription.accessKindRawValue = profile.kind.rawValue
                subscription.accessProviderID = profile.providerID?.rawValue
            }
            // Report metadata-only updates as committed changes too. Callers
            // use this result to acknowledge and schedule downstream work; a
            // new credential profile must not look like a no-op merely because
            // the subscription's Boolean state was already correct.
            let subscriptionStateChanged = subscription.isSubscribed != isSubscribed
            let didChange = subscriptionStateChanged
                || stateIsConsistent == false
                || profileIsConsistent == false
            subscription.isSubscribed = isSubscribed
            subscription.unsubscribedAt = isSubscribed ? nil : date
            if isSubscribed {
                if subscriptionStateChanged {
                    subscription.subscribedAt = date
                }
            }
            subscription.updatedAt = max(date, subscription.updatedAt)
            subscription.sourceDeviceID = deviceID
            do {
                try modelContext.save()
            } catch {
                throw WriteError.saveFailed(error)
            }
            return Result(
                feedKey: normalizedFeedURL,
                isSubscribed: isSubscribed,
                didChange: didChange,
                committedAt: subscription.updatedAt
            )
        } else {
            modelContext.insert(
                SubscriptionSync(
                    feedURL: normalizedFeedURL,
                    accessProfileID: profile?.id,
                    accessKindRawValue: profile?.kind.rawValue,
                    accessProviderID: profile?.providerID?.rawValue,
                    isSubscribed: isSubscribed,
                    subscribedAt: isSubscribed ? date : .distantPast,
                    unsubscribedAt: isSubscribed ? nil : date,
                    updatedAt: date,
                    sourceDeviceID: deviceID
                )
            )
            do {
                try modelContext.save()
            } catch {
                throw WriteError.saveFailed(error)
            }
            return Result(
                feedKey: normalizedFeedURL,
                isSubscribed: isSubscribed,
                didChange: true,
                committedAt: date
            )
        }
    }

    /// Updates only synchronized access metadata, preserving subscription
    /// status and its original subscription timestamp.
    func upsertAccessProfile(
        for feedURL: URL,
        profile: PodcastAccessProfile,
        at date: Date = .now
    ) throws -> Result {
        let key = PodcastFeedIdentity.normalizedFeedURLString(feedURL)
        let descriptor = FetchDescriptor<SubscriptionSync>(
            predicate: #Predicate<SubscriptionSync> { $0.id == key }
        )
        let subscription: SubscriptionSync
        do {
            guard let record = try modelContext.fetch(descriptor).first else {
                // The library may have been restored before the first
                // authoritative UserState projection. Recreate only that
                // missing sync row, keeping it subscribed and attaching the
                // non-secret profile reference.
                return try setSubscribed(
                    feedURL: feedURL,
                    isSubscribed: true,
                    accessProfile: profile,
                    at: date
                )
            }
            subscription = record
        } catch let error as WriteError {
            throw error
        } catch {
            throw WriteError.fetchFailed(error)
        }
        guard subscription.accessProfileID != profile.id
                || subscription.accessKindRawValue != profile.kind.rawValue
                || subscription.accessProviderID != profile.providerID?.rawValue else {
            return Result(feedKey: key, isSubscribed: subscription.isSubscribed, didChange: false, committedAt: subscription.updatedAt)
        }
        subscription.accessProfileID = profile.id
        subscription.accessKindRawValue = profile.kind.rawValue
        subscription.accessProviderID = profile.providerID?.rawValue
        subscription.updatedAt = max(date, subscription.updatedAt)
        subscription.sourceDeviceID = ListeningDeviceIdentity.current().id
        do {
            try modelContext.save()
        } catch {
            throw WriteError.saveFailed(error)
        }
        return Result(feedKey: key, isSubscribed: subscription.isSubscribed, didChange: true, committedAt: subscription.updatedAt)
    }

    /// Links the record of a replaced feed URL to the podcast's access profile.
    ///
    /// Only the profile reference changes: the record keeps its subscription
    /// state, so the old URL is never tombstoned and no device unsubscribes.
    /// A missing record stays missing and an unsubscribed one is left alone,
    /// so linking can never make a tombstone the newest record of a podcast.
    @discardableResult
    func linkPreviousFeedURL(
        _ previousFeedURL: URL,
        to profile: PodcastAccessProfile,
        at date: Date = .now
    ) throws -> Bool {
        let key = PodcastFeedIdentity.normalizedFeedURLString(previousFeedURL)
        let descriptor = FetchDescriptor<SubscriptionSync>(
            predicate: #Predicate<SubscriptionSync> { $0.id == key }
        )
        let record: SubscriptionSync?
        do {
            record = try modelContext.fetch(descriptor).first
        } catch {
            throw WriteError.fetchFailed(error)
        }
        guard let record,
              record.isSubscribed,
              record.unsubscribedAt == nil,
              record.accessProfileID != profile.id
                || record.accessKindRawValue != profile.kind.rawValue
                || record.accessProviderID != profile.providerID?.rawValue else {
            return false
        }
        record.accessProfileID = profile.id
        record.accessKindRawValue = profile.kind.rawValue
        record.accessProviderID = profile.providerID?.rawValue
        record.updatedAt = max(date, record.updatedAt)
        record.sourceDeviceID = ListeningDeviceIdentity.current().id
        do {
            try modelContext.save()
        } catch {
            throw WriteError.saveFailed(error)
        }
        return true
    }

    private static func legacyAccessProfile(for feedURL: URL) -> PodcastAccessProfile? {
        guard feedURL.isLikelyPrivatePodcastURL else { return nil }
        let kind: PodcastAccessKind = feedURL.user != nil || feedURL.password != nil
            ? .httpBasic
            : .privateURL
        return PodcastAccessProfile.make(for: feedURL, kind: kind)
    }

    private static func saveCredential(
        for feedURL: URL,
        profile: PodcastAccessProfile
    ) throws {
        let credential: PodcastCredential
        switch profile.kind {
        case .privateURL:
            credential = .privateURL(feedURL)
        case .httpBasic:
            let basicCredential = feedURL.podcastBasicCredential
            credential = .httpBasic(
                username: basicCredential.username,
                password: basicCredential.password
            )
        case .publicFeed, .bearerToken:
            return
        }
        try PodcastCredentialStoreProvider.current.save(credential, for: profile)
    }
}
