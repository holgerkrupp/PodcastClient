import Foundation
import SwiftData
import XCTest
@testable import UpNext

// MARK: - Fakes

private final class FakeGPodderTransport: GPodderTransport, @unchecked Sendable {
    // @unchecked: all mutable state is guarded by `lock`.
    struct Reply {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
    }

    private let lock = NSLock()
    private var replies: [String: [Reply]] = [:]
    private(set) var requests: [URLRequest] = []

    /// `key` is "METHOD lastPathComponent", e.g. "GET alice.json".
    func enqueue(_ key: String, status: Int = 200, json: String, headers: [String: String] = [:]) {
        lock.withLock { replies[key, default: []].append(Reply(status: status, body: Data(json.utf8), headers: headers)) }
    }

    func recorded() -> [URLRequest] { lock.withLock { requests } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let key = "\(request.httpMethod ?? "GET") \(request.url?.lastPathComponent ?? "")"
        let reply: Reply = lock.withLock {
            requests.append(request)
            guard var queue = replies[key], queue.isEmpty == false else {
                return Reply(status: 404, body: Data())
            }
            let next = queue.removeFirst()
            replies[key] = queue
            return next
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: reply.headers
        )!
        return (reply.body, response)
    }
}

private actor FakeGPodderLibrary: GPodderLibrary {
    var local: [GPodderLocalSubscription]?
    var subscribed: [URL] = []
    var removed: [String] = []
    var failingSubscribes: Set<String> = []
    var playback: [GPodderLocalPlayback] = []
    var applyOutcomes: [String: GPodderApplyOutcome] = [:]
    var applied: [String] = []

    init(local: [GPodderLocalSubscription]?) {
        self.local = local
    }

    func setPlayback(_ items: [GPodderLocalPlayback]) { playback = items }
    func setApplyOutcome(_ outcome: GPodderApplyOutcome, for episode: String) { applyOutcomes[episode] = outcome }
    func setFailingSubscribe(_ url: String) { failingSubscribes.insert(url) }

    func subscriptions() async -> [GPodderLocalSubscription]? { local }

    func subscribe(feedURL: URL) async throws {
        if failingSubscribes.contains(feedURL.absoluteString) { throw URLError(.badServerResponse) }
        subscribed.append(feedURL)
        local?.append(GPodderLocalSubscription(key: GPodderPrivacy.feedKey(feedURL), url: feedURL.absoluteString, isEligible: true))
    }

    func removePodcast(feedKey: String) async throws { removed.append(feedKey) }

    func playbackChanges(since: Date, limit: Int) async -> GPodderPlaybackScan? {
        let items = playback.filter { $0.lastPlayed > since }
        return GPodderPlaybackScan(items: items, newestScanned: items.map(\.lastPlayed).max())
    }

    func applyRemotePlay(feedURL: URL, episodeURL: URL, position: Double, at date: Date) async -> GPodderApplyOutcome {
        let outcome = applyOutcomes[episodeURL.absoluteString] ?? .applied(date)
        if case .applied = outcome { applied.append(episodeURL.absoluteString) }
        return outcome
    }
}

private func sub(_ url: String, eligible: Bool = true) -> GPodderLocalSubscription {
    GPodderLocalSubscription(key: GPodderPrivacy.feedKey(URL(string: url)!), url: url, isEligible: eligible)
}

// MARK: - Transport

final class GPodderTransportTests: XCTestCase {
    private let server = URL(string: "https://gpodder.example/")!

    func testBasicAuthIsOnlyAddedForTheConfiguredHTTPSOrigin() throws {
        let client = try GPodderClient(serverURL: server, username: "alice", password: "secret", transport: FakeGPodderTransport())

        let same = client.authorized(URLRequest(url: URL(string: "https://gpodder.example/api/2/x.json")!))
        XCTAssertTrue(same.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)

        for other in ["https://evil.example/api/2/x.json", "http://gpodder.example/api/2/x.json", "https://gpodder.example:8443/x"] {
            let request = client.authorized(URLRequest(url: URL(string: other)!))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), other)
        }
    }

    func testRedirectPolicyNeverForwardsCredentialsToAnotherOrigin() {
        var original = URLRequest(url: URL(string: "https://gpodder.example/api/2/a.json")!)
        original.setValue("Basic abc", forHTTPHeaderField: "Authorization")

        var crossOrigin = URLRequest(url: URL(string: "https://other.example/a.json")!)
        crossOrigin.setValue("Basic abc", forHTTPHeaderField: "Authorization")
        XCTAssertNil(GPodderRedirectPolicy.redirectedRequest(original: original, proposed: crossOrigin, serverURL: server))

        let downgrade = URLRequest(url: URL(string: "http://gpodder.example/a.json")!)
        XCTAssertNil(GPodderRedirectPolicy.redirectedRequest(original: original, proposed: downgrade, serverURL: server))

        var sameOrigin = URLRequest(url: URL(string: "https://gpodder.example/api/2/b.json")!)
        sameOrigin.setValue("sessionid=1", forHTTPHeaderField: "Cookie")
        let kept = GPodderRedirectPolicy.redirectedRequest(original: original, proposed: sameOrigin, serverURL: server)
        XCTAssertEqual(kept?.value(forHTTPHeaderField: "Authorization"), "Basic abc")
        XCTAssertNil(kept?.value(forHTTPHeaderField: "Cookie"))
    }

    func testUnfollowedRedirectIsReportedAndServerMustBeHTTPS() async throws {
        XCTAssertThrowsError(try GPodderOrigin.validatedServerURL(from: "http://gpodder.net"))
        XCTAssertEqual(try GPodderOrigin.validatedServerURL(from: "https://GPodder.net").absoluteString, "https://gpodder.net/")

        let transport = FakeGPodderTransport()
        transport.enqueue("GET alice.json", status: 302, json: "")
        let client = try GPodderClient(serverURL: server, username: "alice", password: "secret", transport: transport)
        do {
            _ = try await client.episodeActions(since: 0)
            XCTFail("expected redirectRefused")
        } catch let error as GPodderError {
            XCTAssertEqual(error, .redirectRefused)
        }
    }

    func testRateLimitIsRetriedWithBackoffThenSucceeds() async throws {
        let transport = FakeGPodderTransport()
        transport.enqueue("GET alice.json", status: 429, json: "", headers: ["Retry-After": "3"])
        transport.enqueue("GET alice.json", json: #"{"actions": [], "timestamp": 7}"#)
        var client = try GPodderClient(serverURL: server, username: "alice", password: "secret", transport: transport)
        client.sleep = { _ in }
        let response = try await client.episodeActions(since: 0)
        XCTAssertEqual(response.timestamp, 7)
        XCTAssertEqual(transport.recorded().count, 2)
        XCTAssertEqual(GPodderClient.backoff(attempt: 1, retryAfter: "3"), .seconds(3))
        XCTAssertEqual(GPodderClient.backoff(attempt: 1, retryAfter: "999"), .seconds(30))
    }
}

// MARK: - Sync rules and engine

final class GPodderSyncEngineTests: XCTestCase {
    private var stateFile: GPodderStateFile!
    private let server = URL(string: "https://gpodder.example/")!

    override func setUp() {
        super.setUp()
        stateFile = GPodderStateFile(url: FileManager.default.temporaryDirectory
            .appending(path: "gpodder-tests-\(UUID().uuidString)")
            .appending(path: "state.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: stateFile.url.deletingLastPathComponent())
        super.tearDown()
    }

    private func makeEngine(_ transport: FakeGPodderTransport, _ library: FakeGPodderLibrary) throws -> GPodderSyncEngine {
        var client = try GPodderClient(serverURL: server, username: "alice", password: "secret", transport: transport)
        client.sleep = { _ in }
        client.maxRetries = 0
        return GPodderSyncEngine(client: client, library: { library }, stateFile: stateFile, deviceID: "upnext-test")
    }

    func testFirstSyncMergesWithoutRemovingAnythingLocally() async throws {
        let library = FakeGPodderLibrary(local: [
            sub("https://a.example/feed"),
            sub("https://private.example/feed", eligible: false),
            sub("https://c.example/feed")
        ])
        let transport = FakeGPodderTransport()
        // Server lacks C and reports it as removed; it must not be removed.
        transport.enqueue("GET upnext-test.json", json: #"{"add": ["https://a.example/feed", "https://d.example/feed"], "remove": ["https://c.example/feed"], "timestamp": 10}"#)
        transport.enqueue("POST upnext-test.json", json: #"{"timestamp": 11, "update_urls": []}"#)
        let engine = try makeEngine(transport, library)

        let plan = try await engine.prepareInitialMerge()
        XCTAssertEqual(plan.toAddLocally, ["https://d.example/feed"])
        XCTAssertEqual(plan.toAddRemotely, ["https://c.example/feed"], "private feeds are never offered")

        try await engine.applyInitialMerge(plan)
        let removed = await library.removed
        let subscribed = await library.subscribed
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(subscribed.map(\.absoluteString), ["https://d.example/feed"])

        let upload = try XCTUnwrap(transport.recorded().last?.httpBody)
        let body = try JSONDecoder().decode(GPodderSubscriptionUpload.self, from: upload)
        XCTAssertEqual(body.add, ["https://c.example/feed"])
        XCTAssertTrue(body.remove.isEmpty)
        let state = stateFile.load()
        XCTAssertTrue(state.initialMergeCompleted)
        XCTAssertEqual(state.subscriptionsSince, 10)
    }

    func testFailedLocalAddIsNotLaterPushedAsRemoval() async throws {
        let library = FakeGPodderLibrary(local: [sub("https://a.example/feed")])
        await library.setFailingSubscribe("https://d.example/feed")
        let transport = FakeGPodderTransport()
        transport.enqueue("GET upnext-test.json", json: #"{"add": ["https://a.example/feed", "https://d.example/feed"], "remove": [], "timestamp": 10}"#)
        transport.enqueue("GET upnext-test.json", json: #"{"add": [], "remove": [], "timestamp": 12}"#)
        let engine = try makeEngine(transport, library)
        try await engine.applyInitialMerge(try await engine.prepareInitialMerge())

        try await engine.syncSubscriptions()
        XCTAssertFalse(transport.recorded().contains { $0.httpMethod == "POST" }, "nothing to push")
    }

    func testEmptyOrUnreadableStateNeverRemovesAndCursorWaits() async throws {
        var seeded = GPodderSyncState()
        seeded.initialMergeCompleted = true
        seeded.subscriptionsSince = 5
        seeded.knownFeeds = [GPodderPrivacy.feedKey("https://a.example/feed")!: "https://a.example/feed"]
        try stateFile.save(seeded)

        // Unreadable library: no request, cursor unchanged.
        let unreadable = FakeGPodderLibrary(local: nil)
        let transport = FakeGPodderTransport()
        try await makeEngine(transport, unreadable).syncSubscriptions()
        XCTAssertTrue(transport.recorded().isEmpty)
        XCTAssertEqual(stateFile.load().subscriptionsSince, 5)

        // Empty local library: pull applies, but no removal is pushed.
        let empty = FakeGPodderLibrary(local: [])
        transport.enqueue("GET upnext-test.json", json: #"{"add": [], "remove": [], "timestamp": 6}"#)
        try await makeEngine(transport, empty).syncSubscriptions()
        XCTAssertFalse(transport.recorded().contains { $0.httpMethod == "POST" })
        XCTAssertEqual(stateFile.load().subscriptionsSince, 6)
    }

    func testRemoteRemovalOnlyForKnownPodcastsAndNeedsReview() async throws {
        let keyA = GPodderPrivacy.feedKey("https://a.example/feed")!
        var seeded = GPodderSyncState()
        seeded.initialMergeCompleted = true
        seeded.subscriptionsSince = 5
        seeded.knownFeeds = [keyA: "https://a.example/feed"]
        try stateFile.save(seeded)

        let library = FakeGPodderLibrary(local: [sub("https://a.example/feed"), sub("https://x.example/feed")])
        let transport = FakeGPodderTransport()
        transport.enqueue("GET upnext-test.json", json: #"{"add": [], "remove": ["https://a.example/feed", "https://x.example/feed"], "timestamp": 9}"#)
        transport.enqueue("POST upnext-test.json", json: #"{"timestamp": 10}"#)
        try await makeEngine(transport, library).syncSubscriptions()

        let state = stateFile.load()
        XCTAssertEqual(state.pendingRemoteRemovals, [keyA])
        let removed = await library.removed
        XCTAssertTrue(removed.isEmpty, "never removed without review")
    }

    func testPlaybackCursorAdvancesOnlyAfterApplyAndUnmatchedIsRetained() async throws {
        var seeded = GPodderSyncState()
        seeded.playbackWatermark = Date(timeIntervalSince1970: 0)
        seeded.actionsSince = 3
        try stateFile.save(seeded)

        let library = FakeGPodderLibrary(local: [])
        await library.setApplyOutcome(.unmatched, for: "https://a.example/2.mp3")
        let transport = FakeGPodderTransport()
        transport.enqueue("GET alice.json", json: """
        {"actions": [
          {"podcast": "https://a.example/feed", "episode": "https://a.example/1.mp3", "action": "play", "timestamp": "2026-01-01T10:00:00", "started": 0, "position": 100, "total": 500, "device": "other"},
          {"podcast": "https://a.example/feed", "episode": "https://a.example/1.mp3", "action": "play", "timestamp": "2026-01-01T09:00:00", "started": 0, "position": 50, "total": 500, "device": "other"},
          {"podcast": "https://a.example/feed", "episode": "https://a.example/2.mp3", "action": "play", "timestamp": "2026-01-01T10:00:00", "position": 10, "device": "other"},
          {"podcast": "https://a.example/feed", "episode": "https://a.example/3.mp3", "action": "delete", "timestamp": "2026-01-01T10:00:00"},
          {"podcast": "https://a.example/feed", "episode": "https://a.example/4.mp3", "action": "play", "timestamp": "2026-01-01T10:00:00", "position": 10, "device": "upnext-test"}
        ], "timestamp": 20}
        """)
        try await makeEngine(transport, library).syncPlayback()

        let applied = await library.applied
        XCTAssertEqual(applied, ["https://a.example/1.mp3"], "only newest play per episode; no delete; no own echo")
        let state = stateFile.load()
        XCTAssertEqual(state.actionsSince, 20)
        XCTAssertEqual(state.unmatchedActions.map(\.episode), ["https://a.example/2.mp3"])
        XCTAssertNotNil(state.importedMarkers["https://a.example/1.mp3"])
    }

    func testFailedPullKeepsPlaybackCursor() async throws {
        var seeded = GPodderSyncState()
        seeded.playbackWatermark = Date(timeIntervalSince1970: 0)
        seeded.actionsSince = 3
        try stateFile.save(seeded)
        let transport = FakeGPodderTransport()
        transport.enqueue("GET alice.json", status: 503, json: "")
        do {
            try await makeEngine(transport, FakeGPodderLibrary(local: [])).syncPlayback()
            XCTFail("expected failure")
        } catch {}
        XCTAssertEqual(stateFile.load().actionsSince, 3)
    }

    func testLocalProgressIsUploadedButPrivateAndImportedChangesAreNot() async throws {
        let played = Date(timeIntervalSince1970: 1_800_000_000)
        var seeded = GPodderSyncState()
        seeded.playbackWatermark = Date(timeIntervalSince1970: 1)
        seeded.actionsSince = 1
        seeded.importedMarkers = ["https://a.example/imported.mp3": played]
        try stateFile.save(seeded)

        let library = FakeGPodderLibrary(local: [])
        await library.setPlayback([
            GPodderLocalPlayback(feedURL: URL(string: "https://a.example/feed")!, episodeURL: URL(string: "https://a.example/1.mp3")!, position: 120.4, duration: 600, lastPlayed: played),
            GPodderLocalPlayback(feedURL: URL(string: "https://a.example/feed?token=abc")!, episodeURL: URL(string: "https://a.example/2.mp3")!, position: 30, duration: 600, lastPlayed: played),
            GPodderLocalPlayback(feedURL: URL(string: "https://a.example/feed")!, episodeURL: URL(string: "https://a.example/imported.mp3")!, position: 30, duration: 600, lastPlayed: played)
        ])
        let transport = FakeGPodderTransport()
        transport.enqueue("POST alice.json", json: #"{"timestamp": 2, "update_urls": []}"#)
        transport.enqueue("GET alice.json", json: #"{"actions": [], "timestamp": 3}"#)
        try await makeEngine(transport, library).syncPlayback()

        let post = try XCTUnwrap(transport.recorded().first { $0.httpMethod == "POST" }?.httpBody)
        let actions = try JSONDecoder().decode([GPodderEpisodeAction].self, from: post)
        XCTAssertEqual(actions.map(\.episode), ["https://a.example/1.mp3"])
        XCTAssertEqual(actions.first?.position, 120)
        XCTAssertEqual(actions.first?.total, 600)
        XCTAssertEqual(actions.first?.timestamp, GPodderTimestamp.string(from: played))
        let state = stateFile.load()
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertEqual(state.playbackWatermark, played)
    }

    func testPrivacyClassificationFailsClosed() {
        XCTAssertFalse(GPodderPrivacy.isEligibleFeed(URL(string: "https://a.example/feed?token=1"), accessProfileID: nil, accessKindRawValue: nil))
        XCTAssertFalse(GPodderPrivacy.isEligibleFeed(URL(string: "https://user:pw@a.example/feed"), accessProfileID: nil, accessKindRawValue: nil))
        XCTAssertFalse(GPodderPrivacy.isEligibleFeed(URL(string: "https://a.example/feed"), accessProfileID: "profile", accessKindRawValue: nil))
        XCTAssertFalse(GPodderPrivacy.isEligibleFeed(URL(string: "https://a.example/feed"), accessProfileID: nil, accessKindRawValue: "bearerToken"))
        XCTAssertFalse(GPodderPrivacy.isEligibleFeed(URL(string: "file:///feed.xml"), accessProfileID: nil, accessKindRawValue: nil))
        XCTAssertFalse(GPodderPrivacy.isEligibleFeed(nil, accessProfileID: nil, accessKindRawValue: nil))
        XCTAssertTrue(GPodderPrivacy.isEligibleFeed(URL(string: "https://a.example/feed"), accessProfileID: nil, accessKindRawValue: "publicFeed"))
        XCTAssertFalse(GPodderPrivacy.isEligibleEpisodeURL(URL(string: "https://a.example/1.mp3?key=secret")))
    }

    func testTimestampsRoundTripInUTC() {
        let date = Date(timeIntervalSince1970: 1_260_608_400) // 2009-12-12T09:00:00Z
        XCTAssertEqual(GPodderTimestamp.string(from: date), "2009-12-12T09:00:00")
        XCTAssertEqual(GPodderTimestamp.date(from: "2009-12-12T09:00:00"), date)
        XCTAssertEqual(GPodderTimestamp.date(from: "2009-12-12T09:00:00.123Z"), date)
    }
}

// MARK: - SwiftData bridge

final class GPodderLibraryBridgeTests: XCTestCase {
    func testSubscriptionsMarkPrivateFeedsIneligibleAndApplyIsOnlyIfNewer() async throws {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let publicPodcast = Podcast(feed: URL(string: "https://a.example/feed")!)
        let privatePodcast = Podcast(feed: URL(string: "https://b.example/feed")!)
        privatePodcast.metaData?.accessProfileID = "profile"
        privatePodcast.metaData?.accessKindRawValue = PodcastAccessKind.httpBasic.rawValue
        let episodeURL = URL(string: "https://a.example/1.mp3")!
        let episode = Episode(guid: "1", title: "One", url: episodeURL, podcast: publicPodcast, duration: 600)
        episode.metaData?.lastPlayed = Date(timeIntervalSince1970: 2_000)
        publicPodcast.episodes = [episode]
        context.insert(publicPodcast)
        context.insert(privatePodcast)
        try context.save()

        let library = GPodderSwiftDataLibrary(modelContainer: container)
        let snapshot = await library.subscriptions()
        let subscriptions = try XCTUnwrap(snapshot)
        XCTAssertEqual(Set(subscriptions.filter(\.isEligible).map(\.url)), ["https://a.example/feed"])
        XCTAssertEqual(subscriptions.count, 2)

        let older = await library.applyRemotePlay(
            feedURL: URL(string: "https://a.example/feed")!,
            episodeURL: episodeURL,
            position: 10,
            at: Date(timeIntervalSince1970: 1_000)
        )
        XCTAssertEqual(older, .notNewer)

        let unknown = await library.applyRemotePlay(
            feedURL: URL(string: "https://a.example/feed")!,
            episodeURL: URL(string: "https://a.example/missing.mp3")!,
            position: 10,
            at: Date(timeIntervalSince1970: 3_000)
        )
        XCTAssertEqual(unknown, .unmatched)

        let wrongFeed = await library.applyRemotePlay(
            feedURL: URL(string: "https://other.example/feed")!,
            episodeURL: episodeURL,
            position: 10,
            at: Date(timeIntervalSince1970: 3_000)
        )
        XCTAssertEqual(wrongFeed, .unmatched)
    }
}
