import SwiftData
import XCTest
@testable import UpNext

/// Liveness of the playlist auto-download scheduler: every committed playlist
/// change is eventually evaluated exactly once more, and never busy-looped.
///
/// Evaluations are counted through the injected throttle clock, which is read
/// exactly once per `applyPolicy` call (`throttle.begin`). Time is fully fake:
/// trailing timers block on a gate the test opens explicitly.
final class PlaylistAutoDownloadLivenessTests: XCTestCase {
    override func tearDown() {
        PlaylistAutoDownloadRuntime.reset()
        super.tearDown()
    }

    // MARK: - Throttle

    func testThrottleCooldownSkipCarriesRetryAfterAndInFlightSkipReportsOnFinish() async {
        let clock = FakeClock()
        let throttle = PlaylistAutoDownloadThrottle(minimumInterval: 60) { clock.now }
        let id = UUID()

        let first = await throttle.begin(playlistID: id, force: false)
        XCTAssertEqual(first, .run)
        // In flight: no timer wanted, finish reports the turned-away request.
        let blocked = await throttle.begin(playlistID: id, force: true)
        XCTAssertEqual(blocked, .skip(reason: "already-in-flight", retryAfter: nil))
        let blockedFlag = await throttle.finish(playlistID: id)
        XCTAssertTrue(blockedFlag)

        clock.advance(20)
        guard case .skip(_, let retryAfter?) = await throttle.begin(playlistID: id, force: false) else {
            return XCTFail("expected cooldown skip with retryAfter")
        }
        XCTAssertEqual(retryAfter, 40, accuracy: 0.001)
        let forced = await throttle.begin(playlistID: id, force: true)
        XCTAssertEqual(forced, .run)
        let cleanFlag = await throttle.finish(playlistID: id)
        XCTAssertFalse(cleanFlag)
    }

    // MARK: - Drain

    /// (1) A cooldown skip arms exactly one trailing evaluation, which fires when
    /// the injected sleep returns, and nothing runs afterwards.
    func testCooldownSkipFiresExactlyOneTrailingEvaluation() async throws {
        let h = try Harness(minimumInterval: 60)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)

        h.store.enqueue(playlistID: fixture.playlist.id)
        await h.drainPlaylist(fixture)
        XCTAssertEqual(h.evaluations, 1)
        XCTAssertNil(h.store.token(for: fixture.playlist.id))

        h.store.enqueue(playlistID: fixture.playlist.id)
        await h.drainPlaylist(fixture)
        XCTAssertEqual(h.evaluations, 2, "cooldown-skipped attempt still counted by begin")
        XCTAssertNotNil(h.store.token(for: fixture.playlist.id), "skipped pass must not acknowledge")
        try await h.waitForSleepers(1)
        XCTAssertEqual(h.sleeper.delays.first ?? 0, 60, accuracy: 0.001)

        h.clock.advance(61)
        h.sleeper.openGate()
        try await h.waitUntilIdle()

        XCTAssertEqual(h.evaluations, 3, "exactly one trailing evaluation")
        XCTAssertNil(h.store.token(for: fixture.playlist.id))
        XCTAssertEqual(h.sleeper.delays.count, 1, "no further timers armed")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(h.evaluations, 3)
    }

    /// (2) An add that lands after the pass took its token snapshot is not
    /// acknowledged by that pass; a second pass evaluates it, then acks it.
    func testAddDuringInFlightPassIsEvaluatedAndOnlyNewestGenerationAcknowledged() async throws {
        let h = try Harness(minimumInterval: 0)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)
        let playlistID = fixture.playlist.id

        let firstToken = h.store.enqueue(playlistID: playlistID)
        nonisolated(unsafe) var secondToken: String?
        nonisolated(unsafe) var tokenSeenAtSecondPassStart: String?
        h.onBegin = { [store = h.store] call in
            if call == 1 {
                // Mid-pass: after the drain snapshotted `firstToken`.
                secondToken = store.enqueue(playlistID: playlistID)
            } else if call == 2 {
                tokenSeenAtSecondPassStart = store.token(for: playlistID)
            }
        }

        await h.drainPlaylist(fixture)

        XCTAssertNotEqual(firstToken, secondToken)
        XCTAssertEqual(tokenSeenAtSecondPassStart, secondToken, "first pass must not ack the newer generation")
        XCTAssertEqual(h.evaluations, 2)
        XCTAssertNil(h.store.token(for: playlistID))
        XCTAssertTrue(h.sleeper.delays.isEmpty)
    }

    /// (2b) A request turned away by the in-flight guard is replayed by the
    /// trailing edge once the pass reports back.
    func testRequestBlockedInFlightRunsOneTrailingPassAfterFinish() async throws {
        let h = try Harness(minimumInterval: 0)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)
        let id = fixture.playlist.id

        let begin = await h.throttle.begin(playlistID: id, force: false)
        XCTAssertEqual(begin, .run)
        let blocked = await h.throttle.begin(playlistID: id, force: false)
        XCTAssertEqual(blocked, .skip(reason: "already-in-flight", retryAfter: nil))
        let wasBlocked = await h.throttle.finish(playlistID: id)
        XCTAssertTrue(wasBlocked)
        h.store.enqueue(playlistID: id)
        await h.drain.scheduleTrailing(
            playlistID: id, after: 0, modelContainer: fixture.container, reason: "was-blocked-in-flight"
        )
        try await h.waitForSleepers(1)
        let before = h.evaluations
        h.sleeper.openGate()
        try await h.waitUntilIdle()

        XCTAssertEqual(h.evaluations - before, 1)
        XCTAssertNil(h.store.token(for: id))
    }

    /// (3) Several adds inside the cooldown share one timer and one pass.
    func testMultipleAddsWithinCooldownCoalesceIntoOneTrailingPass() async throws {
        let h = try Harness(minimumInterval: 60)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)
        let id = fixture.playlist.id

        h.store.enqueue(playlistID: id)
        await h.drainPlaylist(fixture)
        XCTAssertEqual(h.evaluations, 1)

        for _ in 0..<4 {
            h.clock.advance(1)
            h.store.enqueue(playlistID: id)
            await h.drainPlaylist(fixture)
        }
        try await h.waitForSleepers(1)
        XCTAssertEqual(h.sleeper.delays.count, 1, "later requests must not re-arm the timer")
        let beforeTrailing = h.evaluations
        XCTAssertNotNil(h.store.token(for: id))

        h.clock.advance(120)
        h.sleeper.openGate()
        try await h.waitUntilIdle()

        XCTAssertEqual(h.evaluations - beforeTrailing, 1, "one coalesced trailing pass")
        XCTAssertNil(h.store.token(for: id))
        XCTAssertEqual(h.sleeper.delays.count, 1)
    }

    /// (4a) A read that cannot be trusted keeps the token and retries with
    /// backoff, then gives up without acknowledging once attempts run out.
    func testTransientResultRetainsTokenRetriesThenAcknowledgesWhenResolved() async throws {
        let h = try Harness(minimumInterval: 0, transientRetryBase: 15, maxTransientAttempts: 3)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)
        try queueUnresolvedEntry(in: fixture)
        let id = fixture.playlist.id

        h.store.enqueue(playlistID: id)
        await h.drainPlaylist(fixture)

        XCTAssertNotNil(h.store.token(for: id), "transient failure must not acknowledge")
        try await h.waitForSleepers(1)
        XCTAssertEqual(h.sleeper.delays.first ?? 0, 15, accuracy: 0.001)

        // Heal the playlist, then let the retry fire.
        for entry in try fixture.context.fetch(FetchDescriptor<PlaylistEntry>()) {
            fixture.context.delete(entry)
        }
        try fixture.context.save()
        h.sleeper.openGate()
        try await h.waitUntilIdle()

        XCTAssertNil(h.store.token(for: id))
        XCTAssertEqual(h.evaluations, 2)
    }

    func testTransientResultStopsRetryingButKeepsIntentWhenAttemptsAreExhausted() async throws {
        let h = try Harness(minimumInterval: 0, transientRetryBase: 15, maxTransientAttempts: 2)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)
        try queueUnresolvedEntry(in: fixture)
        let id = fixture.playlist.id

        h.store.enqueue(playlistID: id)
        h.sleeper.openGate()
        await h.drainPlaylist(fixture)
        try await h.waitUntilIdle()

        XCTAssertNotNil(h.store.token(for: id), "intent retained for launch/foreground drain")
        XCTAssertEqual(h.evaluations, 3, "initial + 2 bounded retries")
        XCTAssertEqual(h.sleeper.delays, [15, 30])
    }

    /// (4b) Permanent answers are acknowledged, not retried.
    func testDisabledMissingAndSmartPlaylistsAreAcknowledgedWithoutRetry() async throws {
        let h = try Harness(minimumInterval: 0)
        let fixture = try makeFixture()   // auto download off => disabled
        let missingID = UUID()

        h.store.enqueue(playlistID: fixture.playlist.id)
        h.store.enqueue(playlistID: missingID)
        await h.drainPlaylist(fixture)
        await h.drain.drain(
            playlistID: missingID, modelContainer: fixture.container, force: false, origin: "test"
        )

        XCTAssertNil(h.store.token(for: fixture.playlist.id))
        XCTAssertNil(h.store.token(for: missingID))
        XCTAssertTrue(h.sleeper.delays.isEmpty)
        let idle = await h.drain.isIdle()
        XCTAssertTrue(idle)
    }

    /// (5) A network-gate deferral is not retried by the scheduler: no timer, no
    /// repeat evaluation. The intent stays for network-recovery / launch drains.
    /// Needs the real gate to report "not on Wi-Fi"; skipped where the machine is.
    func testNetworkGateDeferralDoesNotBusyRetry() async throws {
        if await AutoDownloadNetworkGate.isOnWiFi() {
            throw XCTSkip("Machine is on Wi-Fi/ethernet; the Wi-Fi-only gate cannot be forced closed")
        }
        let h = try Harness(minimumInterval: 0)
        let fixture = try makeFixture()
        try enableAutoDownload(in: fixture)
        try queueEpisodes([0], fixture: fixture)
        let settings = PodcastSettings(defaultSettings: true)
        settings.autoDownloadNetworkModeRawValue = AutoDownloadNetworkMode.wifiOnly.rawValue
        fixture.context.insert(settings)
        try fixture.context.save()
        let id = fixture.playlist.id

        h.store.enqueue(playlistID: id)
        await h.drainPlaylist(fixture)
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertNotNil(h.store.token(for: id))
        XCTAssertEqual(h.evaluations, 1)
        XCTAssertTrue(h.sleeper.delays.isEmpty)
        let idle = await h.drain.isIdle()
        XCTAssertTrue(idle)
    }

    // MARK: - Harness

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        var now: Date { lock.lock(); defer { lock.unlock() }; return date }
        func advance(_ seconds: TimeInterval) {
            lock.lock(); date = date.addingTimeInterval(seconds); lock.unlock()
        }
    }

    /// Records every requested delay and parks the sleeper until the gate opens.
    private final class Sleeper: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [TimeInterval] = []
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var delays: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return recorded }

        func sleep(_ seconds: TimeInterval) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                recorded.append(seconds)
                if open {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func openGate() {
            lock.lock()
            open = true
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    private final class Harness: @unchecked Sendable {
        let defaults: UserDefaults
        let suiteName: String
        let store: PlaylistAutoDownloadIntentStore
        let clock = FakeClock()
        let sleeper = Sleeper()
        let throttle: PlaylistAutoDownloadThrottle
        let drain: PlaylistAutoDownloadDrain
        private final class WeakBox: @unchecked Sendable { weak var harness: Harness? }
        private let box: WeakBox
        private let lock = NSLock()
        private var beginCalls = 0
        private var hook: (@Sendable (Int) -> Void)?

        var evaluations: Int { lock.lock(); defer { lock.unlock() }; return beginCalls }
        var onBegin: (@Sendable (Int) -> Void)? {
            get { lock.lock(); defer { lock.unlock() }; return hook }
            set { lock.lock(); hook = newValue; lock.unlock() }
        }

        init(
            minimumInterval: TimeInterval,
            transientRetryBase: TimeInterval = 15,
            maxTransientAttempts: Int = 5
        ) throws {
            suiteName = "PlaylistAutoDownloadLivenessTests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suiteName)!
            store = PlaylistAutoDownloadIntentStore(defaults: defaults)
            let clock = self.clock
            let sleeper = self.sleeper
            // The throttle clock is read once per applyPolicy call.
            let box = WeakBox()
            self.box = box
            throttle = PlaylistAutoDownloadThrottle(minimumInterval: minimumInterval) {
                box.harness?.recordBegin()
                return clock.now
            }
            drain = PlaylistAutoDownloadDrain(
                store: store,
                transientRetryBase: transientRetryBase,
                maxTransientAttempts: maxTransientAttempts,
                clock: { clock.now },
                sleep: { await sleeper.sleep($0) }
            )
            box.harness = self
            PlaylistAutoDownloadRuntime.install(
                PlaylistAutoDownloadEnvironment(store: store, throttle: throttle, drain: drain)
            )
        }

        deinit { defaults.removePersistentDomain(forName: suiteName) }

        fileprivate func recordBegin() {
            lock.lock()
            beginCalls += 1
            let call = beginCalls
            let callback = hook
            lock.unlock()
            callback?(call)
        }

        func drainPlaylist(_ fixture: Fixture) async {
            await drain.drain(
                playlistID: fixture.playlist.id,
                modelContainer: fixture.container,
                force: false,
                origin: "test"
            )
        }

        func waitForSleepers(_ count: Int) async throws {
            try await poll { self.sleeper.delays.count >= count }
        }

        func waitUntilIdle() async throws {
            for _ in 0..<200 {
                if await drain.isIdle() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("drain never became idle")
        }

        private func poll(_ condition: () -> Bool) async throws {
            for _ in 0..<200 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("condition not reached")
        }
    }

    // MARK: - Fixtures

    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let playlist: Playlist
        let episodes: [Episode]
    }

    private func enableAutoDownload(in fixture: Fixture) throws {
        fixture.playlist.autoDownloadEnabled = true
        fixture.playlist.autoDownloadEpisodeLimit = nil
        try fixture.context.save()
    }

    private func queueEpisodes(_ indexes: [Int], fixture: Fixture) throws {
        for (order, index) in indexes.enumerated() {
            let entry = PlaylistEntry(episode: fixture.episodes[index], order: order)
            fixture.context.insert(entry)
            entry.playlist = fixture.playlist
        }
        try fixture.context.save()
    }

    /// An entry whose episode relationship has not resolved yet.
    private func queueUnresolvedEntry(in fixture: Fixture) throws {
        let entry = PlaylistEntry(episode: fixture.episodes[0], order: 0)
        fixture.context.insert(entry)
        entry.playlist = fixture.playlist
        try fixture.context.save()
        entry.episode = nil
        try fixture.context.save()
    }

    private func makeFixture() throws -> Fixture {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(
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
        let context = ModelContext(container)

        let playlist = Playlist()
        playlist.title = "Commute"
        playlist.deleteable = true
        playlist.hidden = false
        playlist.sortIndex = 1
        playlist.kind = .manual
        context.insert(playlist)

        let episodes = (0..<3).map { index in
            Episode(
                guid: "episode-\(index)",
                title: "Episode \(index)",
                url: URL(string: "https://example.com/episode-\(index).mp3")!,
                duration: 100
            )
        }
        episodes.forEach(context.insert)
        try context.save()
        return Fixture(container: container, context: context, playlist: playlist, episodes: episodes)
    }
}
