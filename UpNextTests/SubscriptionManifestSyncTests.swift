import XCTest
import SwiftData
@testable import UpNext

final class SubscriptionManifestSyncTests: XCTestCase {
    private let feed = URL(string: "https://example.com/feed.xml")!

    private func makeContainer() throws -> ModelContainer {
        // CloudKit mirroring is off: the test host has the app's iCloud
        // entitlements, and an in-memory store that tries to mirror tears itself
        // down on a simulator with no account.
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(
            for: Podcast.self,
            PodcastMetaData.self,
            Episode.self,
            EpisodeMetaData.self,
            Playlist.self,
            PlaylistEntry.self,
            Marker.self,
            Bookmark.self,
            RateSegment.self,
            PlaySession.self,
            ListeningStat.self,
            PlaySessionSummary.self,
            TranscriptionRecord.self,
            configurations: configuration
        )
    }

    @discardableResult
    private func insertPodcastWithEpisodes(in context: ModelContext) -> Podcast {
        let podcast = Podcast(feed: feed)
        podcast.title = "Example"
        context.insert(podcast)

        let dates: [(String, TimeInterval)] = [
            ("older", 1_000),
            ("newest", 3_000),
            ("middle", 2_000)
        ]

        for (name, timestamp) in dates {
            let episode = Episode(
                guid: name,
                title: name,
                publishDate: Date(timeIntervalSince1970: timestamp),
                url: URL(string: "https://example.com/\(name).mp3")!
            )
            context.insert(episode)
            episode.podcast = podcast
        }

        try? context.save()
        return podcast
    }

    func testManifestReportsNewestEpisodeFromTheStore() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertPodcastWithEpisodes(in: context)

        let manifest = await SubscriptionManifestModelActor(modelContainer: container)
            .makeManifest()

        let entry = try XCTUnwrap(manifest.entries.first)
        XCTAssertEqual(manifest.entries.count, 1)
        XCTAssertEqual(entry.lastEpisodeDate, Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(entry.lastEpisodeURL, "https://example.com/newest.mp3")
    }

    func testManifestReusesPublishedEpisodeWhileTheFeedIsUnchanged() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let podcast = insertPodcastWithEpisodes(in: context)
        let lastRefresh = Date(timeIntervalSince1970: 5_000)
        podcast.metaData?.lastRefresh = lastRefresh
        try context.save()

        let cached = SubscriptionManifestEntry(
            feedURL: feed.absoluteString,
            title: "Example",
            author: nil,
            description: nil,
            artworkURL: nil,
            lastRefresh: lastRefresh,
            lastEpisodeDate: Date(timeIntervalSince1970: 9_000),
            lastEpisodeURL: "https://example.com/cached.mp3"
        )
        let previousEntries = [feed.absoluteString: cached]
        let actor = SubscriptionManifestModelActor(modelContainer: container)

        let reusedManifest = await actor.makeManifest(previousEntries: previousEntries)
        let reused = try XCTUnwrap(reusedManifest.entries.first)
        XCTAssertEqual(reused.lastEpisodeURL, "https://example.com/cached.mp3")

        // A refresh invalidates the cached pointer, so the store decides again.
        podcast.metaData?.lastRefresh = Date(timeIntervalSince1970: 6_000)
        try context.save()

        let refreshedManifest = await actor.makeManifest(previousEntries: previousEntries)
        let refreshed = try XCTUnwrap(refreshedManifest.entries.first)
        XCTAssertEqual(refreshed.lastEpisodeURL, "https://example.com/newest.mp3")
    }

    func testManifestOmitsEpisodeURLForPrivateAccessProfiles() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let podcast = Podcast(feed: feed)
        podcast.title = "Private Example"
        podcast.metaData?.accessProfileID = PodcastAccessProfile.make(
            for: feed,
            kind: .privateURL
        ).id
        podcast.metaData?.accessKindRawValue = PodcastAccessKind.privateURL.rawValue
        context.insert(podcast)

        let episode = Episode(
            guid: "private-episode",
            title: "Private episode",
            publishDate: Date(timeIntervalSince1970: 3_000),
            url: URL(string: "https://example.com/episode.mp3?token=fake-token")!
        )
        context.insert(episode)
        episode.podcast = podcast
        try context.save()

        let manifest = await SubscriptionManifestModelActor(modelContainer: container)
            .makeManifest()
        let entry = try XCTUnwrap(manifest.entries.first)

        XCTAssertEqual(entry.feedURL, feed.absoluteString)
        XCTAssertNil(entry.lastEpisodeURL)
    }

    func testRestoreKeepsPrivateSubscriptionWhenCredentialIsMissing() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let feed = URL(string: "https://fresh-device-(UUID().uuidString).example/private.xml")!
        let profile = PodcastAccessProfile.make(for: feed, kind: .privateURL)
        let manifest = SubscriptionManifest(
            entries: [
                SubscriptionManifestEntry(
                    feedURL: feed.absoluteString,
                    accessProfileID: profile.id,
                    accessKindRawValue: PodcastAccessKind.privateURL.rawValue,
                    accessProviderID: profile.providerID?.rawValue,
                    title: "Private Example"
                )
            ]
        )

        let restoreResult = await SubscriptionManifestModelActor(modelContainer: container)
            .restoreWithStatus(manifest)

        XCTAssertTrue(restoreResult.feedsToBootstrap.isEmpty)
        XCTAssertEqual(restoreResult.feedsAwaitingCredentials, [feed])
        XCTAssertEqual(restoreResult.credentialRequiredProfileIDs, [profile.id])
        let podcast = try XCTUnwrap(try context.fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertEqual(podcast.feed, feed)
        XCTAssertEqual(podcast.metaData?.isSubscribed, true)
        XCTAssertEqual(podcast.metaData?.accessProfileID, profile.id)
        XCTAssertEqual(podcast.metaData?.credentialState, .missing)
    }

    func testRestoreUsesInjectedCredentialStoreWhenPrivateCredentialIsAvailable() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let feed = URL(string: "https://scoped-device-(UUID().uuidString).example/private.xml")!
        let privateURL = URL(string: feed.absoluteString + "?token=restored")!
        let profile = PodcastAccessProfile.make(for: feed, kind: .privateURL)
        let credentialStore = InMemoryPodcastCredentialStore()
        try credentialStore.save(.privateURL(privateURL), for: profile)
        let manifest = SubscriptionManifest(
            entries: [
                SubscriptionManifestEntry(
                    feedURL: feed.absoluteString,
                    accessProfileID: profile.id,
                    accessKindRawValue: PodcastAccessKind.privateURL.rawValue,
                    title: "Private Example"
                )
            ]
        )

        let restoreResult = await SubscriptionManifestModelActor(modelContainer: container)
            .restoreWithStatus(manifest, credentialStore: credentialStore)

        XCTAssertEqual(restoreResult.feedsToBootstrap, [privateURL])
        XCTAssertTrue(restoreResult.feedsAwaitingCredentials.isEmpty)
        let podcast = try XCTUnwrap(try context.fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertEqual(podcast.feed, feed)
        XCTAssertEqual(podcast.metaData?.credentialState, .available)
    }

    func testManifestWithoutAccessMetadataDoesNotEraseLocalPrivateProfile() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let privateFeed = URL(string: "https://example.com/private-existing.xml")!
        let podcast = Podcast(feed: privateFeed)
        podcast.title = "Private Example"
        let profile = PodcastAccessProfile.make(for: privateFeed, kind: .httpBasic)
        podcast.metaData?.accessProfileID = profile.id
        podcast.metaData?.accessKindRawValue = profile.kind.rawValue
        podcast.metaData?.credentialState = .available
        context.insert(podcast)
        let store = InMemoryPodcastCredentialStore()
        try store.save(.httpBasic(username: "fixture", password: "fixture-password"), for: profile)
        try context.save()

        let manifest = SubscriptionManifest(entries: [
            SubscriptionManifestEntry(feedURL: privateFeed.absoluteString, title: "Private Example")
        ])
        _ = await SubscriptionManifestModelActor(modelContainer: container)
            .restoreWithStatus(manifest, credentialStore: store)

        XCTAssertEqual(podcast.metaData?.accessProfileID, profile.id)
        XCTAssertEqual(podcast.metaData?.accessKindRawValue, PodcastAccessKind.httpBasic.rawValue)
        XCTAssertEqual(try store.credential(for: profile), .httpBasic(username: "fixture", password: "fixture-password"))
    }

    func testRestoreScopesPremiumCredentialByCurrentUser() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let feed = URL(string: "https://current-user-(UUID().uuidString.lowercased()).example/private.xml")!
        let privateURL = URL(string: feed.absoluteString + "?token=user-a")!
        let profile = PodcastAccessProfile.make(for: feed, kind: .privateURL)
        let backing = InMemoryPodcastCredentialStore()
        let userAStore = ScopedPodcastCredentialStore(scopeID: "apple-tv-user-a", backing: backing)
        let userBStore = ScopedPodcastCredentialStore(scopeID: "apple-tv-user-b", backing: backing)
        try userAStore.save(.privateURL(privateURL), for: profile)

        let manifest = SubscriptionManifest(
            entries: [
                SubscriptionManifestEntry(
                    feedURL: feed.absoluteString,
                    accessProfileID: profile.id,
                    accessKindRawValue: PodcastAccessKind.privateURL.rawValue,
                    title: "Shared premium subscription"
                )
            ]
        )

        let userBResult = await SubscriptionManifestModelActor(modelContainer: container)
            .restoreWithStatus(manifest, credentialStore: userBStore)
        XCTAssertTrue(userBResult.feedsToBootstrap.isEmpty)
        XCTAssertEqual(userBResult.feedsAwaitingCredentials, [feed])

        let userAResult = await SubscriptionManifestModelActor(modelContainer: container)
            .restoreWithStatus(manifest, credentialStore: userAStore)
        XCTAssertEqual(userAResult.feedsToBootstrap, [privateURL])
        XCTAssertTrue(userAResult.feedsAwaitingCredentials.isEmpty)

        let podcast = try XCTUnwrap(try context.fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertEqual(podcast.feed, feed)
        XCTAssertEqual(podcast.metaData?.isSubscribed, true)
    }

    func testManifestOmitsAFeedDeletedAfterItWasSubscribed() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let podcast = insertPodcastWithEpisodes(in: context)
        podcast.metaData?.subscriptionDate = Date(timeIntervalSince1970: 1_000)
        try context.save()

        let actor = SubscriptionManifestModelActor(modelContainer: container)
        let deletedFeeds = [feed.absoluteString: Date(timeIntervalSince1970: 2_000)]

        let afterDeletion = await actor.makeManifest(deletedFeeds: deletedFeeds)
        XCTAssertTrue(afterDeletion.entries.isEmpty)

        // Subscribing again out-dates the deletion and publishes the feed.
        podcast.metaData?.subscriptionDate = Date(timeIntervalSince1970: 3_000)
        try context.save()

        let afterResubscribing = await actor.makeManifest(deletedFeeds: deletedFeeds)
        XCTAssertEqual(afterResubscribing.entries.count, 1)
    }

    func testRestoreSkipsAFeedDeletedAfterTheManifestWasWritten() async throws {
        let container = try makeContainer()
        let entry = SubscriptionManifestEntry(
            feedURL: feed.absoluteString,
            title: "Example",
            author: nil,
            description: nil,
            artworkURL: nil,
            lastRefresh: nil,
            lastEpisodeDate: nil,
            lastEpisodeURL: nil
        )
        let manifest = SubscriptionManifest(
            updatedAt: Date(timeIntervalSince1970: 1_000),
            entries: [entry]
        )
        let actor = SubscriptionManifestModelActor(modelContainer: container)

        let feeds = await actor.restore(
            manifest,
            deletedFeeds: [feed.absoluteString: Date(timeIntervalSince1970: 2_000)]
        )

        XCTAssertTrue(feeds.isEmpty)
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 0)
    }

    func testRestoreAcceptsAManifestWrittenAfterTheDeletion() async throws {
        let container = try makeContainer()
        let entry = SubscriptionManifestEntry(
            feedURL: feed.absoluteString,
            title: "Example",
            author: nil,
            description: nil,
            artworkURL: nil,
            lastRefresh: nil,
            lastEpisodeDate: nil,
            lastEpisodeURL: nil
        )
        let manifest = SubscriptionManifest(
            updatedAt: Date(timeIntervalSince1970: 3_000),
            entries: [entry]
        )
        let actor = SubscriptionManifestModelActor(modelContainer: container)

        let feeds = await actor.restore(
            manifest,
            deletedFeeds: [feed.absoluteString: Date(timeIntervalSince1970: 2_000)]
        )

        XCTAssertEqual(feeds, [feed])
    }

    @MainActor
    func testStaleManifestCannotOverrideAuthoritativeUnsubscribeTombstone() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(
            isStoredInMemoryOnly: true
        )
        let tombstoneDate = Date(timeIntervalSince1970: 2_000)
        userState.mainContext.insert(
            SubscriptionSync(
                feedURL: PodcastFeedIdentity.normalizedFeedURLString(feed),
                isSubscribed: false,
                subscribedAt: Date(timeIntervalSince1970: 1_000),
                unsubscribedAt: tombstoneDate,
                updatedAt: tombstoneDate
            )
        )
        try userState.mainContext.save()

        let staleEntry = SubscriptionManifestEntry(
            feedURL: feed.absoluteString,
            title: "Example",
            author: nil,
            description: nil,
            artworkURL: nil,
            lastRefresh: nil,
            lastEpisodeDate: nil,
            lastEpisodeURL: nil
        )
        let staleManifest = SubscriptionManifest(
            updatedAt: Date(timeIntervalSince1970: 1_500),
            entries: [staleEntry]
        )

        let filteredStaleManifest = SubscriptionManifestSync.filteringKnownSubscriptionTombstones(
            in: staleManifest,
            userStateContainer: userState
        )
        XCTAssertTrue(filteredStaleManifest.entries.isEmpty)

        let resubscribeDate = Date(timeIntervalSince1970: 3_000)
        let writer = StoreSplitSubscriptionSyncWriter(modelContainer: userState)
        _ = try await writer.setSubscribed(
            feedURL: feed,
            isSubscribed: true,
            at: resubscribeDate
        )
        let filteredNewManifest = SubscriptionManifestSync.filteringKnownSubscriptionTombstones(
            in: staleManifest,
            userStateContainer: userState
        )
        XCTAssertEqual(filteredNewManifest.entries.count, 1)
    }

    @MainActor
    func testBootstrapManifestUsesNewestSubscriptionAcrossKnownFeedAliases() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let changedFeed = URL(string: "https://example.com/new.xml")!
        let profile = PodcastAccessProfile.make(for: changedFeed, kind: .publicFeed)
        let oldDate = Date(timeIntervalSince1970: 1_000)
        let deletedAt = Date(timeIntervalSince1970: 2_000)
        for (url, isSubscribed, date) in [(feed, true, oldDate), (changedFeed, false, deletedAt)] {
            userState.mainContext.insert(SubscriptionSync(
                feedURL: url.absoluteString,
                accessProfileID: profile.id,
                isSubscribed: isSubscribed,
                subscribedAt: oldDate,
                unsubscribedAt: isSubscribed ? nil : date,
                updatedAt: date
            ))
        }
        try userState.mainContext.save()

        let manifest = SubscriptionManifest(entries: [
            SubscriptionManifestEntry(feedURL: feed.absoluteString),
            SubscriptionManifestEntry(feedURL: changedFeed.absoluteString)
        ])
        let deleted = SubscriptionManifestSync.filteringKnownSubscriptionTombstones(in: manifest, userStateContainer: userState)
        XCTAssertTrue(deleted.entries.isEmpty)

        let subscribed = StoreSplitSubscriptionSyncWriter(modelContainer: userState)
        _ = try await subscribed.setSubscribed(
            feedURL: changedFeed, isSubscribed: true, accessProfile: profile, at: deletedAt.addingTimeInterval(1)
        )
        let added = SubscriptionManifestSync.filteringKnownSubscriptionTombstones(in: manifest, userStateContainer: userState)
        XCTAssertEqual(added.entries.map(\.feedURL), [changedFeed.absoluteString])
    }

    @MainActor
    func testBootstrapManifestRequiresAnActiveRecordForACaseSensitiveEndpoint() throws {
        let account = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let feedURL = "https://example.com/Show/Feed.xml"
        let manifest = SubscriptionManifest(entries: [SubscriptionManifestEntry(feedURL: feedURL)])
        func confirmedFeeds() -> [String] {
            SubscriptionManifestSync.filteringKnownSubscriptionTombstones(in: manifest, userStateContainer: account)
                .entries.map(\.feedURL)
        }
        XCTAssertTrue(confirmedFeeds().isEmpty)

        let subscription = SubscriptionSync(feedURL: feedURL)
        account.mainContext.insert(subscription)
        try account.mainContext.save()
        XCTAssertEqual(confirmedFeeds(), [feedURL])

        subscription.isSubscribed = false
        subscription.unsubscribedAt = .now
        try account.mainContext.save()
        XCTAssertTrue(confirmedFeeds().isEmpty)
    }
}
