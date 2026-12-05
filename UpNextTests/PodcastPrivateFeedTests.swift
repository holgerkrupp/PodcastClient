import Foundation
import Network
import SwiftData
import XCTest
@testable import UpNext

private final class UnavailablePodcastCredentialStore: PodcastCredentialStore, @unchecked Sendable {
    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        throw PodcastCredentialStoreError.unavailable
    }

    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential? {
        throw PodcastCredentialStoreError.unavailable
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        throw PodcastCredentialStoreError.unavailable
    }
}

private final class RequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: URLRequest?

    func store(_ request: URLRequest) {
        lock.lock()
        value = request
        lock.unlock()
    }

    func load() -> URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private struct RequestCaptureTransport: PodcastHTTPTransport {
    let capture: RequestCapture

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) async throws -> (Data, URLResponse) {
        capture.store(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/rss+xml"]
        )!
        return (Data("<rss><channel><title>Fixture</title></channel></rss>".utf8), response)
    }
}

private struct StatusFixtureTransport: PodcastHTTPTransport {
    let statusCode: Int
    let wwwAuthenticate: String?

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: wwwAuthenticate.map { ["WWW-Authenticate": $0] }
        )!
        return (Data(), response)
    }
}

private struct BasicAuthenticationFixtureTransport: PodcastHTTPTransport {
    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) async throws -> (Data, URLResponse) {
        let accepted = request.value(forHTTPHeaderField: "Authorization")
            == "Basic Zml4dHVyZTpwYXNzd29yZA=="
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: accepted ? 200 : 401,
            httpVersion: nil,
            headerFields: accepted
                ? ["Content-Type": "application/rss+xml"]
                : ["WWW-Authenticate": "Basic realm=\"Local podcast fixture\""]
        )!
        return (
            accepted ? Data("<rss><channel><title>Fixture private podcast</title></channel></rss>".utf8) : Data(),
            response
        )
    }
}

final class PodcastPrivateFeedTests: XCTestCase {
    private struct FixtureTransport: PodcastHTTPTransport {
        let fixture: Data

        func data(
            for request: URLRequest,
            profile: PodcastAccessProfile?,
            resolver: PodcastAccessResolver
        ) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/rss+xml"]
            )!
            return (fixture, response)
        }
    }

    func testHTTPClientFetchesTheSameFixtureThroughEveryAccessMode() async throws {
        let fixture = Data("<rss><channel><title>Fixture</title></channel></rss>".utf8)
        let endpoint = URL(string: "https://example.com/private.xml")!
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let client = PodcastHTTPClient(
            resolver: resolver,
            transport: FixtureTransport(fixture: fixture)
        )

        let publicResult = try await client.data(for: endpoint)
        XCTAssertEqual(publicResult.0, fixture)

        let privateProfile = PodcastAccessProfile(id: "private", kind: .privateURL, resourceURL: endpoint)
        try store.save(.privateURL(URL(string: "https://example.com/private.xml?token=fake-token")!), for: privateProfile)
        let privateResult = try await client.data(for: endpoint, profile: privateProfile)
        XCTAssertEqual(privateResult.0, fixture)

        let basicProfile = PodcastAccessProfile(id: "basic", kind: .httpBasic, resourceURL: endpoint)
        try store.save(.httpBasic(username: "alice", password: "s3cret"), for: basicProfile)
        let basicResult = try await client.data(for: endpoint, profile: basicProfile)
        XCTAssertEqual(basicResult.0, fixture)

        let bearerProfile = PodcastAccessProfile(id: "bearer", kind: .bearerToken, resourceURL: endpoint)
        try store.save(.bearerToken("fake-bearer"), for: bearerProfile)
        let bearerResult = try await client.data(for: endpoint, profile: bearerProfile)
        XCTAssertEqual(bearerResult.0, fixture)
    }

    func testBasicAuthenticationFixtureAcceptsValidAndRejectsIncorrectCredential() async throws {
        let endpoint = URL(string: "https://fixture.invalid/private/0")!
        let profile = PodcastAccessProfile(id: "fixture-basic", kind: .httpBasic, resourceURL: endpoint)
        let store = InMemoryPodcastCredentialStore()
        let client = PodcastHTTPClient(
            resolver: PodcastAccessResolver(credentialStore: store),
            transport: BasicAuthenticationFixtureTransport()
        )

        try store.save(.httpBasic(username: "fixture", password: "password"), for: profile)
        let (body, _) = try await client.data(for: endpoint, profile: profile)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Fixture private podcast"))

        try store.save(.httpBasic(username: "fixture", password: "wrong"), for: profile)
        do {
            _ = try await client.data(for: endpoint, profile: profile)
            XCTFail("Incorrect credentials must be rejected by the fixture")
        } catch let error as PodcastHTTPError {
            guard case .httpStatus(let code, _, let challenge, _) = error else {
                return XCTFail("Expected an HTTP authentication failure")
            }
            XCTAssertEqual(code, 401)
            XCTAssertEqual(challenge, "Basic realm=\"Local podcast fixture\"")
        }
    }

    func testHTTPClientRequestOverloadRebuildsRotatedAuthorization() async throws {
        let endpoint = URL(string: "https://example.com/private.xml")!
        let profile = PodcastAccessProfile(id: "rotating-request", kind: .httpBasic, resourceURL: endpoint)
        let store = InMemoryPodcastCredentialStore()
        try store.save(.httpBasic(username: "alice", password: "old-password"), for: profile)
        let capture = RequestCapture()
        let client = PodcastHTTPClient(
            resolver: PodcastAccessResolver(credentialStore: store),
            transport: RequestCaptureTransport(capture: capture)
        )

        var request = URLRequest(podcastFeedURL: endpoint)
        request.httpMethod = "HEAD"
        request.setValue("Basic stale-header", forHTTPHeaderField: "Authorization")
        request.setValue("fixture-header", forHTTPHeaderField: "X-Fixture")

        _ = try await client.data(for: request, profile: profile)
        XCTAssertEqual(capture.load()?.httpMethod, "HEAD")
        XCTAssertEqual(capture.load()?.value(forHTTPHeaderField: "X-Fixture"), "fixture-header")
        XCTAssertEqual(
            capture.load()?.value(forHTTPHeaderField: "Authorization"),
            "Basic YWxpY2U6b2xkLXBhc3N3b3Jk"
        )

        try store.save(.httpBasic(username: "alice", password: "new-password"), for: profile)
        _ = try await client.data(for: request, profile: profile)
        XCTAssertEqual(
            capture.load()?.value(forHTTPHeaderField: "Authorization"),
            "Basic YWxpY2U6bmV3LXBhc3N3b3Jk"
        )
    }

    func testAccessProfileRedactsPrivateURLAndUsesStableNonSecretIdentity() {
        let privateURL = URL(string: "https://alice:s3cret@example.com/private.xml?token=fake-token")!
        let profile = PodcastAccessProfile.make(for: privateURL)

        XCTAssertEqual(profile.kind, .privateURL)
        XCTAssertEqual(profile.resourceURL?.absoluteString, "https://example.com/private.xml")
        XCTAssertFalse(profile.resourceURL?.absoluteString.contains("fake-token") == true)
        XCTAssertFalse(privateURL.redactedPodcastURLString.contains("fake-token"))
        XCTAssertTrue(privateURL.redactedPodcastURLString.localizedCaseInsensitiveContains("redacted"))
    }

    func testPublicFeedQueryIsPreservedAndNotClassifiedAsPrivate() {
        let publicURL = URL(string: "https://example.com/feed.xml?format=rss")!
        let podcast = Podcast(feed: publicURL)
        let profile = PodcastAccessProfile.make(for: publicURL)

        XCTAssertFalse(publicURL.isLikelyPrivatePodcastURL)
        XCTAssertEqual(podcast.feed, publicURL)
        XCTAssertNil(podcast.metaData?.accessKindRawValue)
        XCTAssertEqual(profile.kind, .publicFeed)
        XCTAssertEqual(profile.resourceURL, publicURL)
        XCTAssertEqual(PodcastFeedIdentity.normalizedFeedURLString(publicURL), publicURL.absoluteString)
    }

    func testPodcastFeedModelPreservesPublicQueryButSanitizesExplicitPrivateQuery() {
        let publicURL = URL(string: "https://example.com/feed.xml?format=rss")!
        let publicPodcast = Podcast(from: PodcastFeed(url: publicURL, accessKind: .publicFeed))
        XCTAssertEqual(publicPodcast.feed, publicURL)

        let privateURL = URL(string: "https://example.com/feed.xml?subscription_code=fake-code")!
        let privatePodcast = Podcast(
            from: PodcastFeed(url: privateURL, accessKind: .privateURL)
        )
        XCTAssertEqual(privatePodcast.feed, privateURL.podcastNonSecretURL)
        XCTAssertFalse(privatePodcast.feed?.absoluteString.contains("fake-code") == true)
    }

    func testExplicitPrivateProfileStripsUnknownCredentialQueryParameter() {
        let privateURL = URL(string: "https://example.com/feed.xml?subscription_code=fake-code")!
        let profile = PodcastAccessProfile.make(for: privateURL, kind: .privateURL)

        XCTAssertEqual(profile.resourceURL?.absoluteString, "https://example.com/feed.xml")
        XCTAssertEqual(profile.kind, .privateURL)
    }

    func testHeaderCredentialRetryPreservesOrdinaryFeedQuery() {
        let input = URL(string: "https://example.com/feed.xml?format=rss&page=1")!
        XCTAssertEqual(
            PodcastFeedResolver.requestBaseURL(for: input, kind: .httpBasic),
            input
        )
        XCTAssertEqual(
            PodcastFeedResolver.requestBaseURL(for: input, kind: .bearerToken),
            input
        )
        XCTAssertEqual(
            PodcastFeedResolver.requestBaseURL(for: input, kind: .privateURL),
            URL(string: "https://example.com/feed.xml")!
        )
    }

    func testAccessResolverSupportsPrivateURLBasicAndBearerCredentials() throws {
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let endpoint = URL(string: "https://example.com/private.xml")!

        let privateProfile = PodcastAccessProfile(
            id: "private-profile",
            kind: .privateURL,
            resourceURL: endpoint
        )
        try store.save(
            .privateURL(URL(string: "https://example.com/private.xml?token=fake-token")!),
            for: privateProfile
        )
        let privateRequest = try resolver.request(for: endpoint, profile: privateProfile)
        XCTAssertEqual(privateRequest.url?.absoluteString, "https://example.com/private.xml?token=fake-token")

        let basicProfile = PodcastAccessProfile(id: "basic-profile", kind: .httpBasic, resourceURL: endpoint)
        try store.save(.httpBasic(username: "alice", password: "s3cret"), for: basicProfile)
        let basicRequest = try resolver.request(for: endpoint, profile: basicProfile)
        XCTAssertEqual(
            basicRequest.value(forHTTPHeaderField: "Authorization"),
            "Basic YWxpY2U6czNjcmV0"
        )

        let bearerProfile = PodcastAccessProfile(id: "bearer-profile", kind: .bearerToken, resourceURL: endpoint)
        try store.save(.bearerToken("fake-bearer"), for: bearerProfile)
        let bearerRequest = try resolver.request(for: endpoint, profile: bearerProfile)
        XCTAssertEqual(bearerRequest.value(forHTTPHeaderField: "Authorization"), "Bearer fake-bearer")
    }

    func testCredentialRotationUsesTheLatestCredentialWithoutChangingProfileIdentity() throws {
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let feedURL = URL(string: "https://example.com/private.xml")!
        let firstURL = URL(string: "https://example.com/private.xml?token=first")!
        let rotatedURL = URL(string: "https://example.com/private.xml?token=rotated")!
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .privateURL)

        try store.save(.privateURL(firstURL), for: profile)
        XCTAssertEqual(
            try resolver.request(for: feedURL, profile: profile).url,
            firstURL
        )

        try store.save(.privateURL(rotatedURL), for: profile)
        XCTAssertEqual(
            try resolver.request(for: feedURL, profile: profile).url,
            rotatedURL
        )
        XCTAssertEqual(profile.id, PodcastAccessProfile.make(for: rotatedURL, kind: .privateURL).id)
    }

    func testBasicCredentialResolutionKeepsTheSyncedFeedIdentityCredentialFree() throws {
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let feedURL = URL(string: "https://example.com/private.xml")!
        let profile = PodcastAccessProfile(
            id: "basic-identity-profile",
            kind: .httpBasic,
            resourceURL: feedURL
        )
        try store.save(
            .httpBasic(username: "alice@example.com", password: "p@ss:word"),
            for: profile
        )

        XCTAssertEqual(
            try resolver.resolvedURL(for: profile, fallbackURL: feedURL),
            feedURL
        )
    }

    func testLegacyHTTPBasicCredentialRecoversAfterCanonicalTrailingSlash() throws {
        // The original username/password URL is never persisted. This fixture
        // models an older Keychain entry whose feed was later canonicalized by
        // the server from /feed/plus to /feed/plus/.
        let legacyURL = URL(
            string: "http://fixture%40example.com:p%40ss%3Aword@www.example.com/feed/plus"
        )!
        let canonicalURL = URL(string: "http://www.example.com/feed/plus/")!
        let legacyProfile = PodcastAccessProfile.make(for: legacyURL, kind: .httpBasic)
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        try store.save(
            .httpBasic(username: "fixture@example.com", password: "p@ss:word"),
            for: legacyProfile
        )

        let recovered = try XCTUnwrap(
            resolver.recoverLegacyHTTPBasicProfile(for: canonicalURL)
        )
        let request = try resolver.request(for: canonicalURL, profile: recovered)

        XCTAssertEqual(recovered.id, legacyProfile.id)
        XCTAssertEqual(recovered.kind, .httpBasic)
        XCTAssertEqual(recovered.resourceURL, canonicalURL)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Basic Zml4dHVyZUBleGFtcGxlLmNvbTpwQHNzOndvcmQ="
        )
        XCTAssertFalse(recovered.resourceURL?.absoluteString.contains("fixture") == true)
        XCTAssertFalse(recovered.resourceURL?.absoluteString.contains("p%40ss") == true)
    }

    func testProtectedArtworkCacheScopeIsSeparateFromPublicArtwork() {
        let artworkURL = URL(string: "https://example.com/artwork.jpg")!
        XCTAssertNotEqual(
            SharedImageRepository.imageCacheKey(for: artworkURL, maxPixelSize: 400),
            SharedImageRepository.imageCacheKey(
                for: artworkURL,
                maxPixelSize: 400,
                profileID: "private-profile"
            )
        )
        XCTAssertNotEqual(
            SharedImageRepository.blurredCacheKey(
                for: artworkURL,
                radius: 8,
                maxPixelSize: 400
            ),
            SharedImageRepository.blurredCacheKey(
                for: artworkURL,
                radius: 8,
                maxPixelSize: 400,
                profileID: "private-profile"
            )
        )
    }

    func testPrivateProviderRegistryDetectsKnownHostsWithoutUsingHostAsSecurityBoundary() {
        let zeitURL = URL(string: "https://www.zeit.de/podcasts/show/rss-podcatcher?token=fake")!
        let genericURL = URL(string: "https://feeds.example.com/private.xml?token=fake")!

        XCTAssertEqual(
            PremiumPodcastProviderRegistry.detectProviderID(for: zeitURL),
            .zeit
        )
        XCTAssertEqual(
            PremiumPodcastProviderRegistry.descriptor(for: genericURL).id,
            .genericPrivateFeed
        )

        let profile = PodcastAccessProfile.make(for: zeitURL, kind: .privateURL)
        XCTAssertEqual(profile.providerID, .zeit)
    }

    func testMembershipProvidersUseTheSameTokenizedPrivateFeedFlow() {
        for descriptor in PremiumPodcastProviderRegistry.descriptors where descriptor.id != .genericPrivateFeed {
            let host = descriptor.hosts[0]
            let firstURL = URL(string: "https://rss.\(host)/show.xml?token=fake-one")!
            let rotatedURL = URL(string: "https://rss.\(host)/show.xml?token=fake-two")!

            XCTAssertEqual(PremiumPodcastProviderRegistry.detectProviderID(for: firstURL), descriptor.id)
            XCTAssertEqual(
                PodcastAccessProfile.make(for: firstURL).id,
                PodcastAccessProfile.make(for: rotatedURL).id
            )
        }
    }

    func testMockProviderCanAuthorizeResolveAndSignOut() async throws {
        let feedURLs = [
            URL(string: "https://example.com/private-one.xml?token=fake-one")!,
            URL(string: "https://example.com/private-two.xml?token=fake-two")!
        ]
        let adapter = MockPremiumPodcastProviderAdapter(feedURLs: feedURLs)

        let account = try await adapter.authorize()
        XCTAssertEqual(account.entitlement, "active")
        let resolvedFeeds = try await adapter.resolveFeeds(for: account)
        XCTAssertEqual(resolvedFeeds, feedURLs)
        let resolvedFeed = try await adapter.resolveFeed(for: account)
        XCTAssertEqual(resolvedFeed, feedURLs.first)

        try await adapter.signOut()
        do {
            _ = try await adapter.resolveFeed(for: account)
            XCTFail("A signed-out provider must not resolve a feed")
        } catch let error as PremiumPodcastProviderAuthError {
            XCTAssertEqual(error, .revoked)
        }
    }

    func testProviderLifecycleCoversExpiredRefreshCancellationRenewalAndRevocation() async throws {
        let feedURL = URL(string: "https://example.com/member.xml?token=fixture")!
        let adapter = MockPremiumPodcastProviderAdapter(feedURL: feedURL)
        let account = try await adapter.authorize()

        await adapter.failNextReauthorization(with: .expired)
        do {
            _ = try await adapter.reauthorize()
            XCTFail("An expired provider session must be surfaced")
        } catch let error as PremiumPodcastProviderAuthError {
            XCTAssertEqual(error, .expired)
        }

        let refreshed = try await adapter.reauthorize()
        XCTAssertEqual(refreshed.entitlement, "active")
        let refreshedFeed = try await adapter.resolveFeed(for: refreshed)
        XCTAssertEqual(refreshedFeed, feedURL)

        await adapter.setEntitlement("cancelled")
        do {
            _ = try await adapter.resolveFeed(for: refreshed)
            XCTFail("A cancelled membership must not resolve protected feeds")
        } catch let error as PremiumPodcastProviderAuthError {
            XCTAssertEqual(error, .notEntitled)
        }

        await adapter.setEntitlement("active")
        let renewed = try await adapter.reauthorize()
        let renewedFeed = try await adapter.resolveFeed(for: renewed)
        XCTAssertEqual(renewedFeed, feedURL)

        try await adapter.signOut()
        do {
            _ = try await adapter.resolveFeed(for: account)
            XCTFail("Signing out must revoke the local provider session")
        } catch let error as PremiumPodcastProviderAuthError {
            XCTAssertEqual(error, .revoked)
        }
    }

    func testMissingCredentialStateIsRecoverableWithoutChangingPodcastIdentity() throws {
        let feedURL = URL(string: "https://example.com/private.xml?token=fake")!
        let podcast = Podcast(feed: feedURL)
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .privateURL)
        let store = InMemoryPodcastCredentialStore()
        try store.save(.privateURL(feedURL), for: profile)
        try store.removeCredential(for: profile)

        XCTAssertEqual(PodcastAccessResolver(credentialStore: store).credentialState(for: profile), .missing)
        XCTAssertEqual(podcast.feed, feedURL.podcastNonSecretURL)
        XCTAssertEqual(podcast.metaData?.accessProfileID, profile.id)
    }

    func testBootstrapDecisionExposesCredentialRequirementWithoutLeakingSecret() throws {
        let protectedURL = URL(string: "https://example.com/private.xml?token=not-for-logs")!
        let profile = PodcastAccessProfile.make(for: protectedURL, kind: .privateURL)
        let resolver = PodcastAccessResolver(credentialStore: InMemoryPodcastCredentialStore())

        let decision = resolver.bootstrapDecision(for: profile, fallbackURL: profile.resourceURL!)

        XCTAssertEqual(
            decision,
            .credentialsRequired(profileID: profile.id, feedURL: profile.resourceURL!)
        )
        if case .credentialsRequired(_, let feedURL) = decision {
            XCTAssertNil(URLComponents(url: feedURL, resolvingAgainstBaseURL: false)?.query)
            XCTAssertFalse(feedURL.absoluteString.contains("not-for-logs"))
        } else {
            XCTFail("A missing credential must not start protected bootstrap")
        }
    }

    func testUnavailableCredentialStoreProducesRecoverableCredentialRequiredState() {
        let feedURL = URL(string: "https://example.com/keychain-unavailable.xml")!
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .privateURL)
        let resolver = PodcastAccessResolver(credentialStore: UnavailablePodcastCredentialStore())

        XCTAssertEqual(
            resolver.bootstrapDecision(for: profile, fallbackURL: feedURL),
            .credentialsRequired(profileID: profile.id, feedURL: feedURL)
        )
        XCTAssertEqual(resolver.credentialState(for: profile), .storageUnavailable)
    }

    func testPrivatePodcastCreationReportsStorageUnavailableWhenSecureStoreRejectsCredential() {
        let feedURL = URL(string: "https://example.com/fresh-device.xml?token=fake-token")!
        let unavailableStore = UnavailablePodcastCredentialStore()
        defer {
            PodcastCredentialStoreProvider.configure(
                currentUserScopeID: nil,
                backing: KeychainPodcastCredentialStore.shared
            )
        }

        PodcastCredentialStoreProvider.configure(
            currentUserScopeID: nil,
            backing: unavailableStore
        )
        let podcast = Podcast(feed: feedURL)

        // #544: a failed secure-store write is a storage problem, never
        // `.available`, and stays distinguishable from a missing credential.
        XCTAssertEqual(podcast.metaData?.credentialState, .storageUnavailable)
        XCTAssertEqual(podcast.feed, feedURL.podcastNonSecretURL)
        XCTAssertEqual(
            podcast.metaData?.accessProfileID,
            PodcastAccessProfile.make(for: feedURL, kind: .privateURL).id
        )
    }

    func testDownloadAssociationSurvivesPrivateURLTokenRotation() {
        let first = URL(string: "https://example.com/episode.mp3?token=old-token")!
        let rotated = URL(string: "https://example.com/episode.mp3?token=new-token")!

        let firstKey = PodcastDownloadAssociationKey.url(for: first)
        let rotatedKey = PodcastDownloadAssociationKey.url(for: rotated)

        XCTAssertEqual(firstKey, rotatedKey)
        XCTAssertFalse(firstKey.absoluteString.contains("old-token"))
        XCTAssertFalse(firstKey.absoluteString.contains("new-token"))
    }

    func testProtectedDownloadAuthFailuresPreserveExplicitRetryAssociation() {
        XCTAssertTrue(PodcastDownloadCompletionPolicy.preservesAuthorization(for: 401))
        XCTAssertTrue(PodcastDownloadCompletionPolicy.preservesAuthorization(for: 403))
        XCTAssertFalse(PodcastDownloadCompletionPolicy.preservesAuthorization(for: 404))
        XCTAssertFalse(PodcastDownloadCompletionPolicy.preservesAuthorization(for: nil))
    }

    func testAccessResolverRejectsCrossOriginCredentialForwarding() throws {
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let profile = PodcastAccessProfile(
            id: "basic-profile",
            kind: .httpBasic,
            resourceURL: URL(string: "https://example.com/private.xml")!
        )
        try store.save(.httpBasic(username: "alice", password: "s3cret"), for: profile)

        XCTAssertThrowsError(
            try resolver.request(
                for: URL(string: "https://cdn.example.net/episode.mp3")!,
                profile: profile
            )
        ) { error in
            XCTAssertEqual(error as? PodcastAccessError, .unauthorizedResource(URL(string: "https://cdn.example.net/episode.mp3")!))
        }
    }

    func testRedirectsDoNotForwardCredentialsAcrossOrigins() throws {
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let feedURL = URL(string: "https://example.com/private.xml")!
        let profile = PodcastAccessProfile(
            id: "redirect-profile",
            kind: .httpBasic,
            resourceURL: feedURL
        )
        try store.save(.httpBasic(username: "alice", password: "p@ss:word"), for: profile)

        let sameOrigin = try resolver.request(
            for: URL(string: "https://example.com/episode.mp3")!,
            profile: profile,
            redirectingFrom: feedURL
        )
        XCTAssertEqual(
            sameOrigin.value(forHTTPHeaderField: "Authorization"),
            "Basic YWxpY2U6cEBzczp3b3Jk"
        )

        let crossOrigin = try resolver.request(
            for: URL(string: "https://cdn.example.net/episode.mp3")!,
            profile: profile,
            redirectingFrom: feedURL
        )
        XCTAssertNil(crossOrigin.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(crossOrigin.url?.user)
        XCTAssertNil(crossOrigin.url?.password)
    }

    func testSynchronizedFeedIdentityAndManifestNeverContainPrivateToken() throws {
        let privateURL = URL(string: "https://example.com/private.xml?token=fake-token")!
        let identity = PodcastFeedIdentity.normalizedFeedURLString(privateURL)
        XCTAssertEqual(identity, "https://example.com/private.xml")

        let profile = PodcastAccessProfile.make(for: privateURL)
        let entry = SubscriptionManifestEntry(
            feedURL: identity,
            accessProfileID: profile.id,
            accessKindRawValue: profile.kind.rawValue,
            title: "Private Show"
        )
        let encoded = try JSONEncoder().encode(entry)
        let payload = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(payload.contains("fake-token"))
        XCTAssertTrue(payload.contains(profile.id))
    }

    func testSynchronizedProfileMetadataSurvivesSafeFeedMigration() {
        let sourceURL = URL(string: "https://example.com/private.xml?token=fake-token")!
        let podcast = Podcast(feed: sourceURL)

        let profile = storedPodcastAccessProfile(for: podcast)

        XCTAssertEqual(profile?.kind, .privateURL)
        XCTAssertEqual(profile?.resourceURL, sourceURL.podcastNonSecretURL)
        XCTAssertEqual(profile?.id, podcast.metaData?.accessProfileID)
        XCTAssertFalse(profile?.synchronizableCredential == true)
    }

    func testCredentialSyncPolicyKeepsCurrentCredentialKindsDeviceOnly() {
        XCTAssertFalse(PodcastCredentialSyncPolicy.allowsSynchronizableStorage(for: .privateURL, providerID: .zeit))
        XCTAssertFalse(PodcastCredentialSyncPolicy.allowsSynchronizableStorage(for: .httpBasic, providerID: .genericPrivateFeed))
        XCTAssertFalse(PodcastCredentialSyncPolicy.allowsSynchronizableStorage(for: .bearerToken, providerID: .patreon))
    }

    func testCredentialStoreScopesSecretsByCurrentUser() throws {
        let backing = InMemoryPodcastCredentialStore()
        let firstUser = ScopedPodcastCredentialStore(scopeID: "tv-user-a", backing: backing)
        let secondUser = ScopedPodcastCredentialStore(scopeID: "tv-user-b", backing: backing)
        let profile = PodcastAccessProfile.make(
            for: URL(string: "https://example.com/private.xml")!,
            kind: .privateURL
        )
        let firstCredential = PodcastCredential.privateURL(
            URL(string: "https://example.com/private.xml?token=first")!
        )
        let secondCredential = PodcastCredential.privateURL(
            URL(string: "https://example.com/private.xml?token=second")!
        )

        try firstUser.save(firstCredential, for: profile)
        XCTAssertNil(try secondUser.credential(for: profile))

        try secondUser.save(secondCredential, for: profile)
        XCTAssertEqual(try firstUser.credential(for: profile), firstCredential)
        XCTAssertEqual(try secondUser.credential(for: profile), secondCredential)

        try firstUser.removeCredential(for: profile)
        XCTAssertNil(try firstUser.credential(for: profile))
        XCTAssertEqual(try secondUser.credential(for: profile), secondCredential)
    }

    func testCredentialStoreProviderRoutesProductionAccessThroughCurrentUserScope() throws {
        let feedURL = URL(string: "https://example.com/provider-scope.xml")!
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .privateURL)
        let backing = InMemoryPodcastCredentialStore()
        let credential = PodcastCredential.privateURL(
            URL(string: feedURL.absoluteString + "?token=provider-scope")!
        )
        defer {
            PodcastCredentialStoreProvider.configure(
                currentUserScopeID: nil,
                backing: KeychainPodcastCredentialStore.shared
            )
        }

        PodcastCredentialStoreProvider.configure(
            currentUserScopeID: "tv-user-provider-scope",
            backing: backing
        )
        try PodcastCredentialStoreProvider.current.save(credential, for: profile)

        XCTAssertEqual(
            try ScopedPodcastCredentialStore(
                scopeID: "tv-user-provider-scope",
                backing: backing
            ).credential(for: profile),
            credential
        )
        XCTAssertNil(
            try ScopedPodcastCredentialStore(
                scopeID: "different-tv-user",
                backing: backing
            ).credential(for: profile)
        )
    }

    func testDefaultResolverFollowsCurrentUserScopeAfterInitialization() throws {
        let feedURL = URL(string: "https://example.com/scope-switch.xml")!
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .privateURL)
        let backing = InMemoryPodcastCredentialStore()
        let userAURL = URL(string: feedURL.absoluteString + "?token=user-a")!
        let userACredential = PodcastCredential.privateURL(userAURL)
        defer {
            PodcastCredentialStoreProvider.configure(
                currentUserScopeID: nil,
                backing: KeychainPodcastCredentialStore.shared
            )
        }

        PodcastCredentialStoreProvider.configure(currentUserScopeID: "scope-a", backing: backing)
        try PodcastCredentialStoreProvider.current.save(userACredential, for: profile)
        let resolver = PodcastAccessResolver()
        XCTAssertEqual(resolver.credentialState(for: profile), .available)

        PodcastCredentialStoreProvider.configure(currentUserScopeID: "scope-b", backing: backing)
        XCTAssertEqual(
            resolver.bootstrapDecision(for: profile, fallbackURL: feedURL),
            .credentialsRequired(profileID: profile.id, feedURL: feedURL)
        )

        PodcastCredentialStoreProvider.configure(currentUserScopeID: "scope-a", backing: backing)
        XCTAssertEqual(
            try resolver.request(for: feedURL, profile: profile).url,
            userAURL
        )
    }

    func testPremiumBootstrapPlannerDistinguishesMissingReadyAndPublicStates() throws {
        let privateURL = URL(string: "https://example.com/tv-private.xml")!
        let privateProfileID = "tv-private-profile"
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)

        let missing = PodcastPremiumBootstrapPlanner.plan(
            feedURL: privateURL,
            title: "Private fixture",
            accessProfileID: privateProfileID,
            accessKindRawValue: PodcastAccessKind.privateURL.rawValue,
            accessProviderIDRawValue: PremiumPodcastProviderID.genericPrivateFeed.rawValue,
            resolver: resolver
        )
        XCTAssertEqual(
            missing.decision,
            .credentialsRequired(profileID: privateProfileID, feedURL: privateURL)
        )

        let profile = missing.profile
        let authorizedURL = URL(string: "https://example.com/tv-private.xml?token=fake-tv")!
        try store.save(.privateURL(authorizedURL), for: profile)
        let ready = PodcastPremiumBootstrapPlanner.plan(
            feedURL: privateURL,
            title: "Private fixture",
            accessProfileID: privateProfileID,
            accessKindRawValue: PodcastAccessKind.privateURL.rawValue,
            accessProviderIDRawValue: PremiumPodcastProviderID.genericPrivateFeed.rawValue,
            resolver: resolver
        )
        XCTAssertEqual(ready.decision, .ready(authorizedURL))

        let publicURL = URL(string: "https://example.com/public.xml?format=rss")!
        let publicPlan = PodcastPremiumBootstrapPlanner.plan(
            feedURL: publicURL,
            title: nil,
            accessProfileID: nil,
            accessKindRawValue: PodcastAccessKind.publicFeed.rawValue,
            accessProviderIDRawValue: nil,
            resolver: resolver
        )
        XCTAssertEqual(publicPlan.decision, .publicFeed(publicURL))
    }

    func testCredentialStoreRemovalLeavesProfileMetadataUsable() throws {
        let store = InMemoryPodcastCredentialStore()
        let profile = PodcastAccessProfile.make(
            for: URL(string: "https://example.com/private.xml?token=fake-token")!
        )
        try store.save(.privateURL(URL(string: "https://example.com/private.xml?token=fake-token")!), for: profile)
        XCTAssertEqual(PodcastAccessResolver(credentialStore: store).credentialState(for: profile), .available)

        try store.removeCredential(for: profile)
        XCTAssertEqual(PodcastAccessResolver(credentialStore: store).credentialState(for: profile), .missing)
        XCTAssertEqual(profile.kind, .privateURL)
    }

    func testPodcastModelStoresOnlyCredentialFreeFeedURL() {
        let sourceURL = URL(string: "https://example.com/private.xml?token=fake-token")!
        let podcast = Podcast(feed: sourceURL)

        XCTAssertEqual(podcast.feed?.absoluteString, "https://example.com/private.xml")
        XCTAssertEqual(podcast.metaData?.accessKindRawValue, PodcastAccessKind.privateURL.rawValue)
        XCTAssertFalse(podcast.feed?.absoluteString.contains("fake-token") == true)
    }

    func testLegacyHTTPBasicPodcastRecordMigratesToSafeHTTPIdentity() throws {
        let legacyURL = URL(string: "http://alice%40example.com:p%40ss%3Aword@example.com/feed/plus")!
        let safeURL = legacyURL.podcastNonSecretURL
        let podcast = Podcast(feed: legacyURL)

        XCTAssertEqual(podcast.feed, safeURL)
        XCTAssertEqual(podcast.metaData?.accessKindRawValue, PodcastAccessKind.httpBasic.rawValue)
        XCTAssertEqual(
            podcast.metaData?.accessProfileID,
            PodcastAccessProfileID.make(for: safeURL)
        )

        // The production initializer writes the decoded credential to
        // Keychain. Keep this host test deterministic by asserting the
        // migration boundary only; reading a real macOS Keychain item can
        // block the XCTest host behind an interactive security prompt.
    }

    func testLegacyHTTPBasicMigrationStoresDecodedCredentialInInjectedStore() throws {
        let legacyURL = URL(string: "http://alice%40example.com:p%40ss%3Aword@example.com/feed/plus")!
        let store = InMemoryPodcastCredentialStore()
        defer {
            PodcastCredentialStoreProvider.configure(
                currentUserScopeID: nil,
                backing: KeychainPodcastCredentialStore.shared
            )
        }
        PodcastCredentialStoreProvider.configure(currentUserScopeID: nil, backing: store)

        let podcast = Podcast(feed: legacyURL)
        let profile = PodcastAccessProfile.make(for: legacyURL, kind: .httpBasic)

        XCTAssertEqual(
            try store.credential(for: profile),
            .httpBasic(username: "alice@example.com", password: "p@ss:word")
        )
        XCTAssertEqual(podcast.feed, legacyURL.podcastNonSecretURL)
        XCTAssertFalse(podcast.feed?.absoluteString.contains("alice") == true)
        XCTAssertFalse(podcast.feed?.absoluteString.contains("p%40ss") == true)
    }

    func testLegacyHTTPBasicURLMatchesItsCredentialFreeMigratedIdentity() {
        let legacyURL = URL(string: "http://alice%40example.com:p%40ss%3Aword@www.bitsundso.de/feed/plus")!
        let safeURL = legacyURL.podcastNonSecretURL

        XCTAssertFalse(
            legacyURL.podcastFeedComparisonKeys
                .intersection(safeURL.podcastFeedComparisonKeys)
                .isEmpty
        )
    }

    func testPrivateFeedTokenSurvivesCanonicalSelfURL() async throws {
        let requestedURL = URL(string: "https://example.com/private.xml?freebie=secret")!
        let xml = """
        <rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
          <channel>
            <title>Private Show</title>
            <description>Private</description>
            <atom:link rel="self" href="https://example.com/private.xml" />
          </channel>
        </rss>
        """

        let page = try await PodcastParser.parsePage(
            from: PodcastFeedDocument(
                data: Data(xml.utf8),
                sourceURL: requestedURL,
                requestedURL: requestedURL
            )
        )

        XCTAssertEqual(page.feed.url, requestedURL)
    }

    func testPrivateFeedTokenSurvivesPagedFeedLinks() async throws {
        let requestedURL = URL(string: "https://example.com/private.xml?freebie=secret")!
        let xml = """
        <rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
          <channel>
            <title>Private Show</title>
            <atom:link rel="next" href="/private.xml?page=2" />
          </channel>
        </rss>
        """

        let page = try await PodcastParser.parsePage(
            from: PodcastFeedDocument(
                data: Data(xml.utf8),
                sourceURL: requestedURL,
                requestedURL: requestedURL
            )
        )

        XCTAssertEqual(
            page.nextPageURL?.absoluteString,
            "https://example.com/private.xml?page=2&freebie=secret"
        )
    }

    func testBasicAuthenticationSurvivesCanonicalSelfURLAndIsSentOnRequests() async throws {
        let requestedURL = URL(string: "https://alice:s3cret@example.com/private.xml")!
        let xml = """
        <rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
          <channel>
            <title>Private Show</title>
            <atom:link rel="self" href="https://example.com/private.xml" />
          </channel>
        </rss>
        """

        let page = try await PodcastParser.parsePage(
            from: PodcastFeedDocument(
                data: Data(xml.utf8),
                sourceURL: requestedURL,
                requestedURL: requestedURL
            )
        )
        let request = URLRequest(podcastFeedURL: requestedURL)

        XCTAssertEqual(page.feed.url, requestedURL)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Basic YWxpY2U6czNjcmV0"
        )
        XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("UpNext/") == true)
        XCTAssertTrue(request.value(forHTTPHeaderField: "Accept")?.contains("application/rss+xml") == true)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
    }

    func testBasicAuthenticationDecodesReservedCharactersFromURLUserInfo() {
        let requestedURL = URL(string: "https://alice%40example.com:p%40ss%3Aword@example.com/private.xml")!
        let request = URLRequest(podcastFeedURL: requestedURL)

        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Basic YWxpY2VAZXhhbXBsZS5jb206cEBzczp3b3Jk"
        )
    }

    func testAuthenticationPromptRequiresAnHTTPBasicChallenge() {
        let blocked = PodcastHTTPError.httpStatus(
            code: 403,
            url: URL(string: "https://example.com/private.xml")!,
            wwwAuthenticate: nil
        )
        XCTAssertFalse(blocked.advertisesHTTPBasicAuthentication)

        let basicChallenge = PodcastHTTPError.httpStatus(
            code: 401,
            url: URL(string: "https://example.com/private.xml")!,
            wwwAuthenticate: "Basic realm=\"podcast\""
        )
        XCTAssertTrue(basicChallenge.advertisesHTTPBasicAuthentication)
    }

    func testAuthenticationAttentionRequiresKnownProtectedAccessKind() {
        let missing = PodcastAuthenticationAttention.resolve(
            credentialState: .missing,
            accessProfileID: nil,
            accessKindRawValue: PodcastAccessKind.httpBasic.rawValue
        )
        XCTAssertEqual(missing?.actionTitle, "Enter credentials")
        XCTAssertEqual(missing?.message, "Sign in to this podcast on this device to receive new episodes.")

        let publicFailure = PodcastAuthenticationAttention.resolve(
            credentialState: .needsLogin,
            accessProfileID: nil,
            accessKindRawValue: PodcastAccessKind.publicFeed.rawValue
        )
        XCTAssertNil(publicFailure)

        let expired = PodcastAuthenticationAttention.resolve(
            credentialState: .expired,
            accessProfileID: "profile",
            accessKindRawValue: PodcastAccessKind.bearerToken.rawValue
        )
        XCTAssertEqual(expired?.actionTitle, "Sign in again")

        let unavailable = PodcastAuthenticationAttention.resolve(
            credentialState: .storageUnavailable,
            accessProfileID: "profile",
            accessKindRawValue: PodcastAccessKind.httpBasic.rawValue
        )
        XCTAssertEqual(unavailable?.actionTitle, "Retry credential access")
    }

    func testRefreshFailureClassifierDoesNotPromptForAmbiguousPublicFailures() {
        XCTAssertFalse(
            PodcastRefreshFailureClassifier.isAuthenticationFailure(
                statusCode: 401,
                explicitAuthenticationFailure: false,
                accessKindRawValue: nil
            )
        )
        XCTAssertFalse(
            PodcastRefreshFailureClassifier.isAuthenticationFailure(
                statusCode: 403,
                explicitAuthenticationFailure: false,
                accessKindRawValue: PodcastAccessKind.publicFeed.rawValue
            )
        )
        XCTAssertTrue(
            PodcastRefreshFailureClassifier.isAuthenticationFailure(
                statusCode: 403,
                explicitAuthenticationFailure: false,
                accessKindRawValue: PodcastAccessKind.httpBasic.rawValue
            )
        )
        XCTAssertTrue(
            PodcastRefreshFailureClassifier.isAuthenticationFailure(
                statusCode: 401,
                explicitAuthenticationFailure: true,
                accessKindRawValue: nil
            )
        )
    }

    func testResolverDoesNotShowAuthenticationPromptFor403WithoutChallenge() async throws {
        let endpoint = URL(string: "https://example.com/no-auth.xml")!
        let client = PodcastHTTPClient(
            transport: StatusFixtureTransport(statusCode: 403, wwwAuthenticate: nil)
        )

        do {
            _ = try await PodcastFeedResolver.resolve(
                url: endpoint,
                allowAuthenticationPrompt: true,
                client: client
            )
            XCTFail("A 403 without an authentication challenge must not open the credential form")
        } catch let error as PodcastFeedResolverError {
            guard case .httpStatus(let failedURL, let statusCode, _) = error else {
                return XCTFail("Unexpected resolver error: \(error)")
            }
            XCTAssertEqual(failedURL, endpoint)
            XCTAssertEqual(statusCode, 403)
        }
    }

    func testPodcastLiveItemRetainsSourcesAndCompanionLinks() async throws {
        let feedURL = URL(string: "https://example.com/shows/live/feed.xml")!
        let xml = """
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Live Show</title>
            <podcast:liveItem status="pending" start="2030-10-28T20:00:00Z">
              <podcast:guid>event-42</podcast:guid>
              <podcast:title>Election night live</podcast:title>
              <podcast:description>Publisher description</podcast:description>
              <podcast:image href="art/live.png" />
              <podcast:alternateEnclosure type="audio/mpeg" default="true">
                <podcast:source uri="streams/audio.mp3" contentType="audio/mpeg" bitrate="128000" />
                <podcast:source uri="https://cdn.example.com/live.m3u8" contentType="application/x-mpegURL" />
              </podcast:alternateEnclosure>
              <podcast:contentLink href="https://example.com/live" type="video/webm">Watch</podcast:contentLink>
              <podcast:chat url="https://chat.example.com/room" protocol="irc">Join chat</podcast:chat>
            </podcast:liveItem>
          </channel>
        </rss>
        """

        let page = try await PodcastParser.parsePage(
            from: PodcastFeedDocument(
                data: Data(xml.utf8),
                sourceURL: feedURL,
                requestedURL: feedURL
            )
        )

        let item = try XCTUnwrap(page.feed.liveItems.first)
        XCTAssertEqual(item.id, "event-42")
        XCTAssertEqual(item.status, .pending)
        XCTAssertEqual(item.title, "Election night live")
        XCTAssertEqual(item.artworkURL?.absoluteString, "https://example.com/shows/live/art/live.png")
        XCTAssertEqual(item.streamSources.count, 2)
        XCTAssertEqual(item.streamSources[0].url.absoluteString, "https://example.com/shows/live/streams/audio.mp3")
        XCTAssertTrue(item.preferredStream?.isHLS == true)
        XCTAssertEqual(item.chat.first?.url.absoluteString, "https://chat.example.com/room")
        XCTAssertEqual(item.contentLinks.first?.label, "Watch")
    }

    func testPodcastLiveItemUsesStableIdentityAndIgnoresUnsafeCompanionURLs() {
        let node = NamespaceNode(
            name: "podcast:liveItem",
            attributes: ["status": "future-status", "start": "not-a-date"],
            children: [
                NamespaceNode(name: "podcast:title", value: "Preview"),
                NamespaceNode(name: "podcast:contentLink", attributes: ["href": "javascript:alert(1)"]),
                NamespaceNode(name: "podcast:chat", attributes: ["url": "file:///tmp/chat"])
            ]
        )

        let first = PodcastLiveItem(node: node, baseURL: URL(string: "https://example.com/feed.xml"))
        let second = PodcastLiveItem(node: node, baseURL: URL(string: "https://example.com/feed.xml"))
        XCTAssertEqual(first?.id, second?.id)
        XCTAssertEqual(first?.status, .unknown("future-status"))
        XCTAssertTrue(first?.contentLinks.isEmpty == true)
        XCTAssertTrue(first?.chat.isEmpty == true)
        XCTAssertNil(first?.start)
    }
}

// MARK: - #544 private-feed credential lifecycle

/// A real HTTP server on the loopback interface. Production clients build
/// their own ephemeral `URLSession`s, which ignore globally registered
/// `URLProtocol`s, so lifecycle tests drive the unmodified network stack
/// against this fixture instead. Every credential here is synthetic.
private final class LocalPodcastFixtureServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let host: String
        let authorization: String?
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()
    }

    typealias Handler = @Sendable (Request, UInt16) -> Response

    private let listener: NWListener
    private let queue = DispatchQueue(label: "upnext.tests.podcast-fixture-server")
    private let handler: Handler
    private let lock = NSLock()
    private var recorded: [Request] = []
    private var boundPort: UInt16 = 0

    private init(handler: @escaping Handler) throws {
        self.listener = try NWListener(using: .tcp, on: .any)
        self.handler = handler
    }

    static func start(handler: @escaping Handler) async throws -> LocalPodcastFixtureServer {
        let server = try LocalPodcastFixtureServer(handler: handler)
        try await server.run()
        return server
    }

    var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    func url(_ path: String, host: String = "127.0.0.1", userInfo: String? = nil) -> URL {
        let credentials = userInfo.map { $0 + "@" } ?? ""
        return URL(string: "http://\(credentials)\(host):\(port)\(path)")!
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func resetRequests() {
        lock.lock()
        recorded.removeAll()
        lock.unlock()
    }

    func stop() {
        listener.cancel()
    }

    private func run() async throws {
        let resumed = LockedFlag()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let self, let port = self.listener.port?.rawValue {
                        self.lock.lock()
                        self.boundPort = port
                        self.lock.unlock()
                    }
                    if resumed.setOnce() { continuation.resume() }
                case .failed(let error):
                    if resumed.setOnce() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: accumulated[..<headerEnd.lowerBound], as: UTF8.self)
                self.respond(to: head, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: accumulated)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ").map(String.init) ?? []
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(
            method: requestLine.first ?? "GET",
            path: requestLine.count > 1 ? requestLine[1] : "/",
            host: (headers["host"] ?? "").components(separatedBy: ":").first ?? "",
            authorization: headers["authorization"]
        )
        lock.lock()
        recorded.append(request)
        lock.unlock()

        let response = handler(request, port)
        var text = "HTTP/1.1 \(response.status) Fixture\r\n"
        var responseHeaders = response.headers
        responseHeaders["Content-Length"] = String(response.body.count)
        responseHeaders["Connection"] = "close"
        for (name, value) in responseHeaders {
            text += "\(name): \(value)\r\n"
        }
        text += "\r\n"
        var payload = Data(text.utf8)
        if request.method != "HEAD" {
            payload.append(response.body)
        }
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func setOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard value == false else { return false }
        value = true
        return true
    }
}

/// Reads keep working, but every write fails, like a locked device's
/// Keychain. Used to prove a failed commit leaves the old credential intact.
private final class SaveFailingCredentialStore: PodcastCredentialStore, @unchecked Sendable {
    let backing = InMemoryPodcastCredentialStore()

    func save(_ credential: PodcastCredential, for profile: PodcastAccessProfile) throws {
        throw PodcastCredentialStoreError.unavailable
    }

    func credential(for profile: PodcastAccessProfile) throws -> PodcastCredential? {
        try backing.credential(for: profile)
    }

    func removeCredential(for profile: PodcastAccessProfile) throws {
        throw PodcastCredentialStoreError.unavailable
    }
}

/// Records every outgoing request and answers with an RSS fixture.
private final class RSSCaptureTransport: PodcastHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [URLRequest] = []
    let body: Data

    init(body: Data) {
        self.body = body
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func data(
        for request: URLRequest,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) async throws -> (Data, URLResponse) {
        lock.withLock { captured.append(request) }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/rss+xml"]
        )!
        return (body, response)
    }
}

private enum PrivateFeedFixture {
    static let username = "fixture-user"
    static let password = "p@ss:word"
    static let credential = PodcastCredential.httpBasic(username: username, password: password)
    static let authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    static let token = "fixture-token"

    static let realEpisodeGUIDs = ["fixture-episode-1", "fixture-episode-2", "fixture-episode-3"]
    static let membershipGUID = "fixture-membership-check"

    static func rss(host: String, port: UInt16, includeRealEpisodes: Bool) -> Data {
        let items: [(guid: String, title: String, day: Int)] = includeRealEpisodes
            ? realEpisodeGUIDs.enumerated().map { ($0.element, "Episode \($0.offset + 1)", $0.offset + 1) }
            : [(membershipGUID, "Membership check", 4)]
        let itemXML = items.map { item in
            """
            <item>
              <title>\(item.title)</title>
              <guid isPermaLink="false">\(item.guid)</guid>
              <pubDate>Mon, 0\(item.day) Jun 2026 08:00:00 +0000</pubDate>
              <itunes:duration>600</itunes:duration>
              <enclosure url="http://\(host):\(port)/media/\(item.guid).mp3" length="1000" type="audio/mpeg"/>
            </item>
            """
        }.joined(separator: "\n")
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Fixture private podcast</title>
            <description>Synthetic private feed</description>
            <link>http://\(host):\(port)/</link>
            \(itemXML)
          </channel>
        </rss>
        """.utf8)
    }

    /// `/challenge/…` answers 401 with a Basic challenge without valid
    /// credentials. `/restricted/…` answers HTTP 200 with a one-item
    /// membership catalogue instead (the #544 report). `/token/…` needs the
    /// fixture token in its query. `/redirect/…` hands off to another origin.
    static func handler(_ request: LocalPodcastFixtureServer.Request, port: UInt16) -> LocalPodcastFixtureServer.Response {
        let authorized = request.authorization == authorization
        let path = request.path
        let rssHeaders = ["Content-Type": "application/rss+xml"]
        if path.hasPrefix("/challenge/") {
            guard authorized else {
                return .init(status: 401, headers: ["WWW-Authenticate": "Basic realm=\"Fixture\""])
            }
            return .init(status: 200, headers: rssHeaders, body: rss(host: request.host, port: port, includeRealEpisodes: true))
        }
        if path.hasPrefix("/restricted/") {
            return .init(status: 200, headers: rssHeaders, body: rss(host: request.host, port: port, includeRealEpisodes: authorized))
        }
        if path.hasPrefix("/token/") {
            guard path.contains("key=\(token)") else { return .init(status: 403) }
            return .init(status: 200, headers: rssHeaders, body: rss(host: request.host, port: port, includeRealEpisodes: true))
        }
        if path.hasPrefix("/redirect/") {
            return .init(status: 302, headers: ["Location": "http://localhost:\(port)/public/feed.xml"])
        }
        if path.hasPrefix("/public/") {
            return .init(status: 200, headers: rssHeaders, body: rss(host: request.host, port: port, includeRealEpisodes: true))
        }
        return .init(status: 200, headers: ["Content-Type": "audio/mpeg"])
    }
}

final class PodcastPrivateFeedLifecycleTests: XCTestCase {
    private var server: LocalPodcastFixtureServer!
    private var productionStore: InMemoryPodcastCredentialStore!

    override func setUp() async throws {
        server = try await LocalPodcastFixtureServer.start(handler: PrivateFeedFixture.handler)
        productionStore = InMemoryPodcastCredentialStore()
        // An empty production store, as on a fresh install (#544 item 6).
        PodcastCredentialStoreProvider.configure(currentUserScopeID: nil, backing: productionStore)
    }

    override func tearDown() async throws {
        PodcastCredentialStoreProvider.configure(
            currentUserScopeID: nil,
            backing: KeychainPodcastCredentialStore.shared
        )
        server?.stop()
        server = nil
        productionStore = nil
    }

    private func feedRequests(path prefix: String) -> [LocalPodcastFixtureServer.Request] {
        server.requests.filter { $0.path.hasPrefix(prefix) }
    }

    private func episodes(in container: ModelContainer) throws -> [Episode] {
        try ModelContext(container).fetch(FetchDescriptor<Episode>())
    }

    private func podcast(in context: ModelContext, feed: URL) throws -> Podcast {
        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        return try XCTUnwrap(podcasts.first { $0.feed == feed })
    }

    // Items 1, 6, 7, 8: clean URL -> Basic challenge -> form credential ->
    // preview -> commit into an empty production store -> "relaunch" with a
    // fresh actor -> manual and background refresh through the profile.
    func testFormCredentialSubscribeRelaunchAndRefreshImportFullCatalogueThroughProfile() async throws {
        let feedURL = server.url("/challenge/feed.xml")

        let challenge = try await PodcastFeedResolver.resolve(
            url: feedURL,
            allowAuthenticationPrompt: true,
            client: PodcastHTTPClient()
        )
        guard case .requiresBasicAuth(let protectedURL) = challenge else {
            return XCTFail("A Basic challenge must open the credential form")
        }
        XCTAssertEqual(protectedURL, feedURL)

        let resolution = try await PodcastFeedResolver.resolve(url: feedURL, credential: PrivateFeedFixture.credential)
        guard case .podcast(let feed) = resolution else {
            return XCTFail("Valid form credentials must resolve the preview")
        }
        XCTAssertEqual(feed.url, feedURL)
        XCTAssertEqual(feed.accessKind, .httpBasic)
        XCTAssertEqual(feedRequests(path: "/challenge/").last?.authorization, PrivateFeedFixture.authorization)
        let expectedProfile = PodcastAccessProfile.make(for: feedURL, kind: .httpBasic)
        XCTAssertEqual(feed.transientAccess?.profile.id, expectedProfile.id)
        // Preview never writes the production store.
        XCTAssertNil(try productionStore.credential(for: expectedProfile))

        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        _ = try await SubscriptionManager(modelContainer: container)
            .addToLibrary(feed, subscribe: false, feedWasValidated: true)

        XCTAssertEqual(try productionStore.credential(for: expectedProfile), PrivateFeedFixture.credential)
        let context = ModelContext(container)
        let stored = try podcast(in: context, feed: feedURL)
        XCTAssertNil(stored.feed?.user)
        XCTAssertNil(stored.feed?.password)
        XCTAssertEqual(stored.metaData?.accessProfileID, expectedProfile.id)
        XCTAssertEqual(stored.metaData?.accessKindRawValue, PodcastAccessKind.httpBasic.rawValue)
        XCTAssertEqual(stored.metaData?.credentialState, .available)
        // Stands in for the authoritative subscription commit, which writes
        // the app's shared UserState store and is out of scope here.
        stored.metaData?.isSubscribed = true
        try context.save()

        // Relaunch: a new actor and new HTTP clients; only the persisted
        // profile and the production credential store remain.
        server.resetRequests()
        let manual = try await PodcastModelActor(modelContainer: container)
            .updatePodcastWithSummary(feedURL, policy: .manualSingle, silent: true)
        XCTAssertFalse(manual.requiresCredentialRepair)
        let manualFeedRequests = feedRequests(path: "/challenge/")
        XCTAssertFalse(manualFeedRequests.isEmpty)
        XCTAssertTrue(manualFeedRequests.allSatisfy { $0.authorization == PrivateFeedFixture.authorization })
        XCTAssertTrue(manualFeedRequests.allSatisfy { $0.host == "127.0.0.1" })
        XCTAssertEqual(
            Set(try episodes(in: container).compactMap(\.guid)),
            Set(PrivateFeedFixture.realEpisodeGUIDs)
        )

        server.resetRequests()
        let background = try await PodcastModelActor(modelContainer: container)
            .updatePodcastWithSummary(feedURL, policy: .regular, silent: true)
        XCTAssertFalse(background.requiresCredentialRepair)
        XCTAssertTrue(feedRequests(path: "/challenge/").allSatisfy { $0.authorization == PrivateFeedFixture.authorization })
        XCTAssertEqual(try episodes(in: container).count, PrivateFeedFixture.realEpisodeGUIDs.count)
    }

    // Items 2, 9: embedded user-info reaches the same typed credential and
    // profile identity as the form, and receives the authorized catalogue
    // rather than the HTTP 200 restricted one.
    func testEmbeddedUserInfoUsesSameIdentityAndAuthorizedCatalogue() async throws {
        let cleanURL = server.url("/restricted/feed.xml")
        let embeddedURL = server.url("/restricted/feed.xml", userInfo: "fixture-user:p%40ss%3Aword")

        let resolution = try await PodcastFeedResolver.resolve(url: embeddedURL, allowAuthenticationPrompt: true)
        guard case .podcast(let feed) = resolution else {
            return XCTFail("Embedded credentials must resolve without a prompt")
        }
        XCTAssertEqual(feed.url, cleanURL)
        XCTAssertEqual(feed.accessCredential, PrivateFeedFixture.credential)
        XCTAssertEqual(feed.accessKind, .httpBasic)
        XCTAssertEqual(
            feed.transientAccess?.profile.id,
            PodcastTransientAccess(url: cleanURL, credential: PrivateFeedFixture.credential).profile.id
        )
        let requests = feedRequests(path: "/restricted/")
        XCTAssertEqual(requests.last?.authorization, PrivateFeedFixture.authorization)
        XCTAssertNil(try productionStore.credential(for: PodcastAccessProfile.make(for: cleanURL, kind: .httpBasic)))

        // The same endpoint without credentials is a valid but restricted
        // HTTP 200 catalogue; it must stay a public-kind feed, not claim auth.
        let anonymous = try await PodcastFeedResolver.resolve(url: cleanURL, allowAuthenticationPrompt: true, client: PodcastHTTPClient())
        guard case .podcast(let publicFeed) = anonymous else {
            return XCTFail("An unauthenticated HTTP 200 feed must resolve as a public feed")
        }
        XCTAssertNil(publicFeed.accessCredential)
        XCTAssertNil(publicFeed.transientAccess)
        XCTAssertNil(feedRequests(path: "/restricted/").last?.authorization)
    }

    // Item 3: the dedicated private field expresses intent, not a mechanism.
    func testPrivateFieldClassifiesUserInfoTokenAndCleanURLs() async throws {
        let userInfo = try await PodcastFeedResolver.resolvePrivateURL(
            server.url("/challenge/feed.xml", userInfo: "fixture-user:p%40ss%3Aword")
        )
        guard case .podcast(let basicFeed) = userInfo else {
            return XCTFail("User-info must resolve as HTTP Basic")
        }
        XCTAssertEqual(basicFeed.accessKind, .httpBasic)
        XCTAssertEqual(basicFeed.url, server.url("/challenge/feed.xml"))

        let tokenURL = server.url("/token/feed.xml?key=\(PrivateFeedFixture.token)")
        let tokenized = try await PodcastFeedResolver.resolvePrivateURL(tokenURL)
        guard case .podcast(let tokenFeed) = tokenized else {
            return XCTFail("A query with an unknown parameter name must resolve as a private URL")
        }
        XCTAssertEqual(tokenFeed.accessKind, .privateURL)
        XCTAssertFalse(tokenFeed.url?.absoluteString.contains(PrivateFeedFixture.token) == true)

        let clean = try await PodcastFeedResolver.resolvePrivateURL(server.url("/challenge/feed.xml"))
        guard case .requiresBasicAuth = clean else {
            return XCTFail("A clean URL with a Basic challenge must prompt")
        }
    }

    // Items 9, 10: a legacy subscription that only ever received the HTTP 200
    // membership-check catalogue is repaired in place; the full catalogue is
    // imported without duplicates and existing user state survives.
    func testCredentialRepairImportsFullCatalogueWithoutLosingRestrictedItemState() async throws {
        let feedURL = server.url("/restricted/feed.xml")
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let setup = ModelContext(container)
        setup.insert(Podcast(feed: feedURL))
        try setup.save()

        _ = try await PodcastModelActor(modelContainer: container)
            .updatePodcastWithSummary(feedURL, policy: .manualSingle, silent: true)
        var imported = try episodes(in: container)
        XCTAssertEqual(imported.map(\.guid), [PrivateFeedFixture.membershipGUID])

        let stateContext = ModelContext(container)
        let membership = try XCTUnwrap(try stateContext.fetch(FetchDescriptor<Episode>()).first)
        membership.metaData?.playPosition = 42
        try stateContext.save()

        // Repair UI: validated credential committed, then metadata updated.
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .httpBasic)
        try PodcastCredentialStoreProvider.current.save(PrivateFeedFixture.credential, for: profile)
        let metadataContext = ModelContext(container)
        let podcast = try podcast(in: metadataContext, feed: feedURL)
        podcast.metaData?.accessProfileID = profile.id
        podcast.metaData?.accessKindRawValue = profile.kind.rawValue
        try metadataContext.save()

        server.resetRequests()
        let summary = try await PodcastModelActor(modelContainer: container)
            .completeCredentialRepair(feedURL: feedURL)
        XCTAssertFalse(summary.requiresCredentialRepair)
        let repairRequests = feedRequests(path: "/restricted/")
        XCTAssertFalse(repairRequests.isEmpty)
        XCTAssertTrue(repairRequests.allSatisfy { $0.authorization == PrivateFeedFixture.authorization })

        imported = try episodes(in: container)
        let guids = imported.compactMap(\.guid)
        XCTAssertEqual(guids.count, Set(guids).count, "Repair must not duplicate episodes")
        XCTAssertEqual(Set(guids), Set(PrivateFeedFixture.realEpisodeGUIDs + [PrivateFeedFixture.membershipGUID]))
        XCTAssertEqual(
            imported.first { $0.guid == PrivateFeedFixture.membershipGUID }?.metaData?.playPosition,
            42
        )
    }

    // Item 11: a protected subscription with no readable credential is
    // skipped with an actionable state and no unauthenticated request.
    func testProtectedSubscriptionWithMissingCredentialIsNotRequested() async throws {
        let feedURL = server.url("/restricted/feed.xml")
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let podcast = Podcast(feed: feedURL)
        context.insert(podcast)
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .httpBasic)
        podcast.metaData?.accessProfileID = profile.id
        podcast.metaData?.accessKindRawValue = profile.kind.rawValue
        try context.save()

        let summary = try await PodcastModelActor(modelContainer: container)
            .updatePodcastWithSummary(feedURL, policy: .manualSingle, silent: true)

        XCTAssertTrue(summary.requiresCredentialRepair)
        XCTAssertEqual(summary.skipReason, PodcastUpdateSummary.credentialsUnavailableSkipReason)
        XCTAssertTrue(feedRequests(path: "/restricted/").isEmpty)
        XCTAssertTrue(try episodes(in: container).isEmpty)
        XCTAssertNotEqual(try self.podcast(in: ModelContext(container), feed: feedURL).metaData?.credentialState, .available)
    }

    // Item 11: wrong credentials are rejected without touching a stored one.
    func testWrongCredentialsDoNotReplaceTheCommittedCredential() async throws {
        let feedURL = server.url("/challenge/feed.xml")
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .httpBasic)
        try productionStore.save(PrivateFeedFixture.credential, for: profile)

        do {
            _ = try await PodcastFeedResolver.resolve(
                url: feedURL,
                credential: .httpBasic(username: PrivateFeedFixture.username, password: "wrong")
            )
            XCTFail("Wrong credentials must not resolve")
        } catch PodcastFeedResolverError.authenticationRequired {
            // Expected.
        }
        XCTAssertEqual(try productionStore.credential(for: profile), PrivateFeedFixture.credential)
    }

    // Items 6, 11: a secure-store failure never yields an authenticated
    // subscription, and a failed rotation leaves the valid credential.
    func testCredentialStorageFailureNeitherSubscribesNorOverwrites() async throws {
        let feedURL = server.url("/challenge/feed.xml")
        let failing = SaveFailingCredentialStore()
        PodcastCredentialStoreProvider.configure(currentUserScopeID: nil, backing: failing)
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)

        let newFeed = PodcastFeed(url: feedURL)
        newFeed.accessCredential = PrivateFeedFixture.credential
        newFeed.accessKind = .httpBasic
        do {
            _ = try await SubscriptionManager(modelContainer: container)
                .addToLibrary(newFeed, subscribe: false, feedWasValidated: true)
            XCTFail("A failed secure-store write must surface")
        } catch is SubscriptionManager.PrivateFeedCredentialCommitError {
            // Expected.
        }
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Podcast>()), 0)

        // Rotation of an existing, working subscription.
        let profile = PodcastAccessProfile.make(for: feedURL, kind: .httpBasic)
        try failing.backing.save(PrivateFeedFixture.credential, for: profile)
        let context = ModelContext(container)
        let existing = Podcast(feed: feedURL)
        context.insert(existing)
        existing.metaData?.accessProfileID = profile.id
        existing.metaData?.accessKindRawValue = profile.kind.rawValue
        existing.metaData?.credentialState = .available
        try context.save()

        let rotation = PodcastFeed(url: feedURL)
        rotation.accessCredential = .httpBasic(username: PrivateFeedFixture.username, password: "rotated")
        rotation.accessKind = .httpBasic
        do {
            _ = try await SubscriptionManager(modelContainer: container)
                .addToLibrary(rotation, subscribe: false, feedWasValidated: true)
            XCTFail("A failed secure-store write must surface")
        } catch is SubscriptionManager.PrivateFeedCredentialCommitError {
            // Expected.
        }
        XCTAssertEqual(try failing.credential(for: profile), PrivateFeedFixture.credential)
        let reloaded = try podcast(in: ModelContext(container), feed: feedURL)
        XCTAssertEqual(reloaded.metaData?.accessProfileID, profile.id)
    }

    // Item 14: a transient client follows a cross-origin redirect without
    // forwarding the Authorization header.
    func testCrossOriginRedirectDropsAuthorization() async throws {
        let access = PodcastTransientAccess(
            url: server.url("/redirect/feed.xml"),
            credential: PrivateFeedFixture.credential
        )
        _ = try await access.client.data(for: access.requestURL, profile: access.profile)

        let origin = feedRequests(path: "/redirect/")
        let target = feedRequests(path: "/public/")
        XCTAssertEqual(origin.last?.authorization, PrivateFeedFixture.authorization)
        XCTAssertEqual(target.last?.host, "localhost")
        XCTAssertNil(target.last?.authorization)
    }
}

/// Fast checks of the transient context and protected request shapes.
final class PodcastPrivateFeedAccessShapeTests: XCTestCase {
    private static let rss = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>Fixture</title><description>Fixture</description>
    <item><title>One</title><guid>one</guid><enclosure url="https://example.com/one.mp3" type="audio/mpeg" length="1"/></item>
    </channel></rss>
    """.utf8)

    // Items 2, 12: form and embedded entry share credential and identity;
    // percent-encoded user-info decodes once; ordinary query is kept for
    // header credentials and the profile/stored URL is credential-free.
    func testEmbeddedAndFormCredentialsShareIdentityAndKeepOrdinaryQuery() throws {
        let embedded = try XCTUnwrap(PodcastTransientAccess.embeddedBasicCredential(
            in: URL(string: "https://alice%40example.com:p%40ss%3Aword@example.com/feed.xml?format=rss")!
        ))
        XCTAssertEqual(embedded.credential, .httpBasic(username: "alice@example.com", password: "p@ss:word"))
        XCTAssertEqual(embedded.url.absoluteString, "https://example.com/feed.xml?format=rss")

        let fromEmbedded = PodcastTransientAccess(url: embedded.url, credential: embedded.credential)
        let fromForm = PodcastTransientAccess(
            url: URL(string: "https://example.com/feed.xml?format=rss")!,
            credential: .httpBasic(username: "alice@example.com", password: "p@ss:word")
        )
        XCTAssertEqual(fromEmbedded.profile.id, fromForm.profile.id)
        XCTAssertEqual(fromEmbedded.profile.kind, .httpBasic)
        XCTAssertEqual(fromEmbedded.requestURL.absoluteString, "https://example.com/feed.xml?format=rss")
        XCTAssertEqual(fromEmbedded.profile.resourceURL?.absoluteString, "https://example.com/feed.xml")
        XCTAssertEqual(
            fromEmbedded.profile.id,
            PodcastAccessProfile.make(for: URL(string: "https://example.com/feed.xml")!, kind: .httpBasic).id
        )
        XCTAssertNil(PodcastTransientAccess.embeddedBasicCredential(in: URL(string: "https://example.com/feed.xml")!))

        let tokenized = PodcastTransientAccess(
            url: URL(string: "https://example.com/feed.xml?anything=secret-value")!,
            credential: .privateURL(URL(string: "https://example.com/feed.xml?anything=secret-value")!)
        )
        XCTAssertEqual(tokenized.profile.kind, .privateURL)
        XCTAssertEqual(tokenized.requestURL.absoluteString, "https://example.com/feed.xml")
        XCTAssertFalse(tokenized.profile.resourceURL?.absoluteString.contains("secret-value") == true)
    }

    // Item 4: Bearer challenge prompts; the token travels only as a header.
    func testBearerChallengeAndTokenUseTheTransientClient() async throws {
        let feedURL = URL(string: "https://example.com/bearer.xml")!
        let challenge = try await PodcastFeedResolver.resolve(
            url: feedURL,
            allowAuthenticationPrompt: true,
            client: PodcastHTTPClient(transport: StatusFixtureTransport(statusCode: 401, wwwAuthenticate: "Bearer realm=\"fixture\""))
        )
        guard case .requiresBearerToken = challenge else {
            return XCTFail("A Bearer challenge must ask for a token")
        }

        let transport = RSSCaptureTransport(body: Self.rss)
        let resolution = try await PodcastFeedResolver.resolve(
            url: feedURL,
            credential: .bearerToken("fixture-bearer"),
            transport: transport
        )
        guard case .podcast(let feed) = resolution else { return XCTFail("Expected a podcast") }
        XCTAssertEqual(feed.accessKind, .bearerToken)
        XCTAssertEqual(feed.url, feedURL)
        XCTAssertEqual(transport.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-bearer")
        XCTAssertFalse(transport.requests.last?.url?.absoluteString.contains("fixture-bearer") == true)
    }

    // Item 5: browse reload and next-page requests authenticate through the
    // transient client; a tokenized feed's next page keeps its token.
    func testBrowsePaginationAuthenticatesThroughTransientClient() async throws {
        let transport = RSSCaptureTransport(body: Self.rss)
        let basic = PodcastTransientAccess(
            url: URL(string: "https://example.com/feed.xml")!,
            credential: .httpBasic(username: "alice", password: "s3cret"),
            transport: transport
        )
        _ = try await PodcastParser.downloadFeed(
            from: URL(string: "https://example.com/feed.xml?page=2")!,
            profile: basic.profile,
            client: basic.client
        )
        XCTAssertEqual(transport.requests.last?.value(forHTTPHeaderField: "Authorization"), "Basic YWxpY2U6czNjcmV0")
        XCTAssertEqual(transport.requests.last?.url?.query, "page=2")

        let tokenURL = URL(string: "https://example.com/feed.xml?key=fixture-token")!
        let tokenized = PodcastTransientAccess(url: tokenURL, credential: .privateURL(tokenURL), transport: transport)
        _ = try await PodcastParser.downloadFeed(
            from: URL(string: "https://example.com/feed.xml?page=2")!,
            profile: tokenized.profile,
            client: tokenized.client
        )
        let query = transport.requests.last?.url?.query ?? ""
        XCTAssertTrue(query.contains("page=2"))
        XCTAssertTrue(query.contains("key=fixture-token"))
    }

    // Item 15: public and tokenized feeds keep working.
    func testPublicAndTokenizedFeedsStillResolve() async throws {
        let publicTransport = RSSCaptureTransport(body: Self.rss)
        let publicURL = URL(string: "https://example.com/public.xml?format=rss")!
        let publicResolution = try await PodcastFeedResolver.resolve(
            url: publicURL,
            allowAuthenticationPrompt: true,
            client: PodcastHTTPClient(transport: publicTransport)
        )
        guard case .podcast(let publicFeed) = publicResolution else { return XCTFail("Expected a podcast") }
        XCTAssertNil(publicFeed.accessCredential)
        XCTAssertNil(publicFeed.transientAccess)
        XCTAssertNil(publicTransport.requests.last?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(publicTransport.requests.last?.url?.query, "format=rss")

        let tokenTransport = RSSCaptureTransport(body: Self.rss)
        let tokenURL = URL(string: "https://example.com/private.xml?token=fixture-token")!
        let tokenResolution = try await PodcastFeedResolver.resolve(
            url: tokenURL,
            credential: .privateURL(tokenURL),
            transport: tokenTransport
        )
        guard case .podcast(let tokenFeed) = tokenResolution else { return XCTFail("Expected a podcast") }
        XCTAssertEqual(tokenFeed.accessKind, .privateURL)
        XCTAssertEqual(tokenFeed.url?.absoluteString, "https://example.com/private.xml")
        XCTAssertEqual(tokenTransport.requests.last?.url?.query, "token=fixture-token")
    }

    // Item 13: protected enclosure downloads and explicit retries.
    func testDownloadRequestAuthenticatesOnlyTheProfileOrigin() throws {
        let store = InMemoryPodcastCredentialStore()
        let resolver = PodcastAccessResolver(credentialStore: store)
        let profile = PodcastAccessProfile(
            id: "download-basic",
            kind: .httpBasic,
            resourceURL: URL(string: "https://example.com/feed.xml")!
        )

        // Missing credential: fail rather than fetch the protected file
        // anonymously.
        XCTAssertThrowsError(try PodcastDownloadRequestBuilder.request(
            for: URL(string: "https://example.com/media/one.mp3")!,
            profile: profile,
            resolver: resolver
        ))

        try store.save(.httpBasic(username: "alice", password: "s3cret"), for: profile)
        let sameOrigin = try PodcastDownloadRequestBuilder.request(
            for: URL(string: "https://example.com/media/one.mp3")!,
            profile: profile,
            resolver: resolver
        )
        XCTAssertEqual(sameOrigin.value(forHTTPHeaderField: "Authorization"), "Basic YWxpY2U6czNjcmV0")

        // A CDN enclosure is downloaded, but never with the credential.
        let cdn = try PodcastDownloadRequestBuilder.request(
            for: URL(string: "https://cdn.example.net/one.mp3")!,
            profile: profile,
            resolver: resolver
        )
        XCTAssertNil(cdn.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(cdn.url?.host, "cdn.example.net")

        // A rotated credential is used by the next (retry) request.
        try store.save(.httpBasic(username: "alice", password: "rotated"), for: profile)
        let retry = try PodcastDownloadRequestBuilder.request(
            for: URL(string: "https://example.com/media/one.mp3")!,
            profile: profile,
            resolver: resolver
        )
        XCTAssertEqual(retry.value(forHTTPHeaderField: "Authorization"), "Basic YWxpY2U6cm90YXRlZA==")
    }

    func testEpisodeDownloadProfileComesFromCommittedPodcastMetadata() throws {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let feedURL = URL(string: "https://example.com/feed.xml")!
        let podcast = Podcast(feed: feedURL)
        context.insert(podcast)
        let episode = Episode(
            guid: "download-profile",
            title: "Episode",
            publishDate: Date(),
            url: URL(string: "https://example.com/media/one.mp3")!,
            podcast: podcast
        )
        context.insert(episode)
        XCTAssertNil(episode.downloadAccessProfile)

        let profile = PodcastAccessProfile.make(for: feedURL, kind: .httpBasic)
        podcast.metaData?.accessProfileID = profile.id
        podcast.metaData?.accessKindRawValue = profile.kind.rawValue
        XCTAssertEqual(episode.downloadAccessProfile?.id, profile.id)
        XCTAssertEqual(episode.downloadAccessProfile?.kind, .httpBasic)
        XCTAssertEqual(episode.downloadAccessProfile?.resourceURL, feedURL)
    }
}
