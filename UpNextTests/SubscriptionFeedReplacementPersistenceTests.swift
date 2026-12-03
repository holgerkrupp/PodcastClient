import XCTest
import SwiftData
@testable import UpNext

final class SubscriptionFeedReplacementPersistenceTests: XCTestCase {
    private let previous = URL(string: "https://example.com/old.xml")!
    private let replacement = URL(string: "https://example.com/current.xml")!

    @MainActor
    func testValidatedPublicReplacementPreservesPortableKeysAndOriginalSubscription() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let originalDate = Date(timeIntervalSince1970: 1_000)
        let oldKey = PodcastFeedIdentity.normalizedFeedURLString(previous)
        let subscription = SubscriptionSync(
            feedURL: oldKey, titleOverride: "My show", displaySettingsRawValue: "fixture",
            subscribedAt: originalDate, updatedAt: originalDate
        )
        let state = EpisodeStateSync(
            feedURL: oldKey, episodeID: "guid:trailer", playPosition: 42,
            isPlayed: true, isArchived: true, updatedAt: originalDate
        )
        userState.mainContext.insert(subscription)
        userState.mainContext.insert(state)
        try userState.mainContext.save()
        let writer = StoreSplitSubscriptionSyncWriter(modelContainer: userState)
        let profile = try await writer.linkValidatedFeedReplacement(
            from: previous, to: replacement, profile: nil,
            at: Date(timeIntervalSince1970: 2_000)
        )
        _ = try await writer.linkValidatedFeedReplacement(
            from: previous, to: replacement, profile: profile,
            at: Date(timeIntervalSince1970: 3_000)
        )

        let context = ModelContext(userState)
        let rows = try context.fetch(FetchDescriptor<SubscriptionSync>())
        XCTAssertEqual(rows.count, 2, "repeating a migration keeps one row per endpoint")
        XCTAssertTrue(rows.allSatisfy { $0.isSubscribed && $0.unsubscribedAt == nil })
        XCTAssertTrue(rows.allSatisfy { $0.accessProfileID == profile.id })
        let current = try XCTUnwrap(rows.first { $0.feedURL == replacement.absoluteString })
        XCTAssertEqual(current.subscribedAt, originalDate)
        XCTAssertEqual(current.titleOverride, "My show")
        XCTAssertEqual(current.displaySettingsRawValue, "fixture")
        XCTAssertEqual(profile.kind, .publicFeed)
        let states = try context.fetch(FetchDescriptor<EpisodeStateSync>())
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.feedURL, oldKey)
        XCTAssertEqual(states.first?.playPosition, 42)
        XCTAssertEqual(states.first?.isArchived, true)

        let library = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let result = await StoreSplitUserStateImporter.apply(
            legacyContainer: library, userStateContainer: userState,
            credentialStore: InMemoryPodcastCredentialStore(),
            changedStreams: [.subscriptions], cursorSuiteName: nil
        )
        XCTAssertEqual(result.failed, 0)
        let podcasts = try ModelContext(library).fetch(FetchDescriptor<Podcast>())
        XCTAssertEqual(podcasts.count, 1, "both endpoint keys restore one canonical subscription")
        XCTAssertEqual(podcasts.first?.feed, replacement)
    }

    @MainActor
    func testReplacementCannotReviveAnUnsubscribedEndpoint() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        userState.mainContext.insert(SubscriptionSync(
            feedURL: previous.absoluteString, isSubscribed: false,
            unsubscribedAt: Date(timeIntervalSince1970: 1_000)
        ))
        try userState.mainContext.save()
        do {
            _ = try await StoreSplitSubscriptionSyncWriter(modelContainer: userState)
                .linkValidatedFeedReplacement(from: previous, to: replacement, profile: nil)
            XCTFail("a verified catalogue does not override an unsubscribe")
        } catch PodcastSubscriptionMutationError.supersededByNewerState {
            // Expected: the subscription, not discovery, owns this decision.
        }
        let rows = try ModelContext(userState).fetch(FetchDescriptor<SubscriptionSync>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.isSubscribed, false)
        XCTAssertNil(rows.first?.accessProfileID)
    }

    @MainActor
    func testReplacementKeepsPrivateProfileReferenceWithoutCopyingCredentials() async throws {
        let userState = try ModelContainerManager.makeUserStateContainer(isStoredInMemoryOnly: true)
        let profile = PodcastAccessProfile(id: "fixture-private-profile", kind: .httpBasic, resourceURL: previous)
        let migrated = try await StoreSplitSubscriptionSyncWriter(modelContainer: userState)
            .linkValidatedFeedReplacement(from: previous, to: replacement, profile: profile)
        XCTAssertEqual(migrated.id, profile.id)
        XCTAssertEqual(migrated.kind, profile.kind)
        XCTAssertEqual(migrated.resourceURL, replacement)
        let rows = try ModelContext(userState).fetch(FetchDescriptor<SubscriptionSync>())
        XCTAssertTrue(rows.allSatisfy { $0.accessProfileID == profile.id })
    }
}
