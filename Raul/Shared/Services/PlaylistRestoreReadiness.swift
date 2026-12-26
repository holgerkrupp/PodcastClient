import Foundation
import Network
import Observation
import os
import SwiftData

// MARK: - Readiness value (#443, #483)

/// Why some saved playlist entries are not on this device yet, when nothing is
/// actively restoring them.
enum PlaylistRestoreBlocker: Sendable, Equatable {
    case offline
    case needsLogin
    /// The feeds may be fetched but are not right now (never fetched yet,
    /// or in their retry backoff).
    case waiting
    case unavailable
    /// The episodes are already in this library but the playlist does not
    /// show them yet: the membership import has not projected them (#542).
    /// Not feed work, so never shown as a download/restore progress.
    case notShownYet
}

/// What a Queue or manual playlist can honestly say about its synced members.
///
/// Derived from existing state only: canonical effective membership in
/// UserState (`PlaylistEntrySync` for this playlist's sync ID, resolved by
/// `PlaylistMembershipResolver`), the local playlist, library feed facts and
/// this playlist's own feeds in the hydration monitor. It never decides or
/// changes membership; unresolved members stay authoritative in UserState.
enum PlaylistRestoreReadiness: Sendable, Equatable {
    /// No saved entries anywhere: show the ordinary empty state.
    case empty
    /// The saved references could not be read; say nothing rather than
    /// claim the playlist is empty or restoring.
    case unknown
    /// Another device reported entries, but none have arrived here yet.
    case waitingForICloud
    /// Feeds for this playlist's missing members are being fetched. The only
    /// state with a progress bar.
    case restoring(resolved: Int, total: Int)
    /// Nothing is fetching them right now and some members are still missing.
    case partial(resolved: Int, total: Int, blocker: PlaylistRestoreBlocker)
    case complete

    struct Inputs: Sendable, Equatable {
        /// Canonical effective members (the authority).
        var referenceCount = 0
        /// Canonical members shown in the local playlist.
        var resolvedCount = 0
        /// Missing members whose episode is already in this library: import
        /// projection work, not feed work (#542).
        var unprojectedCount = 0
        /// Up Next member count another device published, if known.
        var cloudReferenceCount: Int?
        var awaitingInitialImport = false
        /// Missing members' feeds never fetched here and allowed to fetch now.
        var pendingFeedCount = 0
        /// Missing members' feeds that may fetch later (backoff).
        var waitingFeedCount = 0
        /// Missing members' feeds waiting for a sign-in on this device.
        var loginFeedCount = 0
        /// Missing members' feeds whose fetch failed or did not include them.
        var failedFeedCount = 0
        /// Missing members' feeds being fetched right now.
        var inFlightFeedCount = 0
        /// A hydration run is active (it fetches pending feeds).
        var isHydrating = false
        var isOffline = false
        var readFailed = false
    }

    static func derive(_ inputs: Inputs) -> PlaylistRestoreReadiness {
        if inputs.readFailed {
            return inputs.awaitingInitialImport || (inputs.cloudReferenceCount ?? 0) > 0
                ? .waitingForICloud
                : .unknown
        }
        // Resolved members are a subset of the canonical members, so the
        // total is never lowered to the shown count to look complete. Shown
        // rows with no canonical member (a local add not committed yet) are
        // simply shown, never reported as missing.
        let total = max(inputs.referenceCount, inputs.resolvedCount)
        let resolved = inputs.resolvedCount
        if total == 0 {
            if inputs.awaitingInitialImport || (inputs.cloudReferenceCount ?? 0) > 0 {
                return .waitingForICloud
            }
            return .empty
        }
        guard resolved < total else { return .complete }
        let networkFeeds = inputs.pendingFeedCount + inputs.waitingFeedCount
            + inputs.failedFeedCount + inputs.inFlightFeedCount
        if inputs.isOffline, networkFeeds > 0 {
            return .partial(resolved: resolved, total: total, blocker: .offline)
        }
        // Only this playlist's own feeds count: other feeds loading, or a run
        // with nothing due for these members, says nothing about them.
        if inputs.inFlightFeedCount > 0 || (inputs.isHydrating && inputs.pendingFeedCount > 0) {
            return .restoring(resolved: resolved, total: total)
        }
        if inputs.loginFeedCount > 0 {
            return .partial(resolved: resolved, total: total, blocker: .needsLogin)
        }
        if inputs.pendingFeedCount + inputs.waitingFeedCount > 0 {
            return .partial(resolved: resolved, total: total, blocker: .waiting)
        }
        if inputs.failedFeedCount > 0 {
            return .partial(resolved: resolved, total: total, blocker: .unavailable)
        }
        if inputs.unprojectedCount > 0 {
            return .partial(resolved: resolved, total: total, blocker: .notShownYet)
        }
        return .partial(resolved: resolved, total: total, blocker: .unavailable)
    }

    /// Whether the status deserves space in the list or empty state.
    var isVisible: Bool {
        switch self {
        case .empty, .unknown, .complete: false
        case .waitingForICloud, .restoring, .partial: true
        }
    }

    /// Determinate progress, only while this playlist's feeds are actually
    /// being restored.
    var progress: (resolved: Int, total: Int)? {
        if case .restoring(let resolved, let total) = self { return (resolved, total) }
        return nil
    }
}

/// One canonical playlist member in the saved order. Members with a
/// `localKey` are shown by the local row with that identity; the others can
/// only be shown as non-playable placeholders. Display data only (#562).
struct PlaylistRestoreMember: Identifiable, Sendable, Equatable {
    enum Status: Sendable, Equatable {
        /// Its feed has not been fetched here and may be fetched now.
        case pending
        /// Its feed is in retry backoff.
        case waiting
        case needsLogin
        case unavailable
        /// The episode is in this library but not yet projected.
        case notShownYet
    }

    /// Canonical identity key (`PlaylistMembershipResolver.Reference`).
    let id: String
    /// Identity key of the local row showing this member, if there is one.
    var localKey: String? = nil
    var status: Status = .pending
    var episodeTitle: String? = nil
    var podcastTitle: String? = nil
    var artworkURL: URL? = nil
    var feed: URL? = nil
    /// Normalized feed key, matched against hydration's in-flight feeds.
    var feedKey: String? = nil
}

/// Facts about one playlist's canonical membership, read off the main actor.
struct PlaylistRestoreFacts: Sendable, Equatable {
    /// The UserState references could not be read (store missing or fetch
    /// failed). Distinct from "no references".
    var readFailed = false
    /// Canonical effective members of this playlist.
    var referenceCount = 0
    /// Canonical members the local playlist shows.
    var resolvedCount = 0
    /// Canonical members whose episode is already in this library but not in
    /// the playlist: the importer has not projected them yet (#542).
    var unprojectedCount = 0
    /// Local playlist rows with no canonical member (a removal another device
    /// made that has not been applied, or a local add not committed yet).
    /// Diagnostic only; never counted toward the total.
    var localOnlyCount = 0
    var pendingFeedCount = 0
    var waitingFeedCount = 0
    var loginFeedCount = 0
    var failedFeedCount = 0
    /// Normalized keys (`PodcastFeedIdentity`) of feeds the missing members
    /// need; matched against hydration's in-flight feeds.
    var unresolvedFeedKeys: Set<String> = []
    /// First referenced feed that needs a sign-in, for the repair link.
    var loginFeed: URL?
    /// Referenced feeds a targeted Retry should fetch again.
    var retryFeeds: [URL] = []
    /// Canonical members in saved order, filled only while some member has no
    /// local row, so a complete playlist costs nothing extra.
    var members: [PlaylistRestoreMember] = []

    /// Bounded reads: this playlist's canonical `PlaylistEntrySync` records,
    /// its local entries, and the library podcasts that missing members name
    /// (one episode-count probe per distinct feed). Legacy queue records and
    /// retired Up Next IDs are never read (#542).
    static func read(
        playlistSyncID: String,
        library: ModelContainer,
        userState: ModelContainer?,
        now: Date = .now
    ) -> PlaylistRestoreFacts {
        var facts = PlaylistRestoreFacts()
        guard let userState else {
            facts.readFailed = true
            return facts
        }
        let stateContext = ModelContext(userState)
        let libraryContext = ModelContext(library)

        // Up Next has exactly one canonical ID, whichever spelling a caller
        // passes; any other playlist is matched by its own sync ID.
        let isUpNext = playlistSyncID == Playlist.upNextMembershipID
            || playlistSyncID == Playlist.defaultQueueSyncID
        let playlists = (try? libraryContext.fetch(FetchDescriptor<Playlist>())) ?? []
        let candidates = playlists.filter {
            isUpNext ? $0.title == Playlist.defaultQueueTitle : $0.storeSplitSyncID == playlistSyncID
        }
        let localPlaylist = candidates.first { $0.hidden == false } ?? candidates.first
        let aliasIDs: Set<String> = isUpNext
            ? [Playlist.upNextMembershipID]
            : localPlaylist.map(PlaylistMembershipResolver.aliasIDs(for:)) ?? [playlistSyncID]

        var localIdentities = Set<String>()
        if let localPlaylist {
            let playlistID = localPlaylist.id
            let entries: [PlaylistEntry]
            do {
                entries = try libraryContext.fetch(FetchDescriptor<PlaylistEntry>(
                    predicate: #Predicate<PlaylistEntry> { $0.playlist?.id == playlistID }
                ))
            } catch {
                facts.readFailed = true
                return facts
            }
            for entry in entries {
                guard let episode = entry.episode, episode.url != nil else { continue }
                let key = PlaylistMembershipResolver.identityKey(for: episode)
                localIdentities.insert(key)
            }
        }

        let effective: [String: PlaylistMembershipResolver.Reference]
        do {
            let aliases = Array(aliasIDs)
            // Tombstones included: they carry the removal.
            let playlistEntries = try stateContext.fetch(FetchDescriptor<PlaylistEntrySync>(
                predicate: #Predicate<PlaylistEntrySync> { aliases.contains($0.playlistID) },
                sortBy: PlaylistMembershipResolver.playlistEntryOrder
            ))
            effective = PlaylistMembershipResolver.effectiveMembership(
                playlistEntries: playlistEntries,
                aliasIDs: aliasIDs
            )
        } catch {
            facts.readFailed = true
            return facts
        }

        // Set intersection by feed-scoped identity, never row counts (#542).
        // Only canonical members count: local-only rows neither inflate the
        // total nor hide a missing member.
        var matchedLocal = Set<String>()
        var localKeyByReference: [String: String] = [:]
        var unresolved: [PlaylistMembershipResolver.Reference] = []
        for reference in effective.values {
            if localIdentities.contains(reference.identityKey) {
                matchedLocal.insert(reference.identityKey)
                localKeyByReference[reference.identityKey] = reference.identityKey
            } else {
                unresolved.append(reference)
            }
        }
        facts.resolvedCount = matchedLocal.count
        facts.localOnlyCount = localIdentities.subtracting(matchedLocal).count
        var referenceCount = effective.count

        var placeholders: [String: PlaylistRestoreMember] = [:]

        // Episodes already in this library need no feed, only projection. A
        // member the importer deliberately does not project (a completion
        // newer than its add, while the pruner is on) is on its way out, not
        // missing: it is not counted at all.
        if unresolved.isEmpty == false {
            let local = locallyAvailableReferences(for: unresolved, in: libraryContext)
            unresolved.removeAll { reference in
                switch local[reference.identityKey] {
                case nil:
                    return false
                case .staleCompletion?:
                    referenceCount -= 1
                case .available(let episodeTitle, let podcastTitle, let artworkURL)?:
                    facts.unprojectedCount += 1
                    placeholders[reference.identityKey] = PlaylistRestoreMember(
                        id: reference.identityKey,
                        status: .notShownYet,
                        episodeTitle: episodeTitle,
                        podcastTitle: podcastTitle,
                        artworkURL: artworkURL
                    )
                }
                return true
            }
        }
        facts.referenceCount = referenceCount

        // Canonical order; a stale completion has neither a local row nor a
        // placeholder and drops out here.
        func orderedMembers() -> [PlaylistRestoreMember] {
            PlaylistMembershipResolver.ordered(effective).compactMap { reference in
                if let localKey = localKeyByReference[reference.identityKey] {
                    return PlaylistRestoreMember(id: reference.identityKey, localKey: localKey)
                }
                return placeholders[reference.identityKey]
            }
        }
        guard unresolved.isEmpty == false else {
            if placeholders.isEmpty == false { facts.members = orderedMembers() }
            return facts
        }

        var feedStrings: [String] = []
        var seenFeeds = Set<String>()
        for reference in PlaylistMembershipResolver.ordered(
            Dictionary(unresolved.map { ($0.identityKey, $0) }, uniquingKeysWith: { first, _ in first })
        ) where seenFeeds.insert(reference.feedURL).inserted {
            feedStrings.append(reference.feedURL)
        }

        var podcastByKey: [String: Podcast] = [:]
        for podcast in (try? libraryContext.fetch(FetchDescriptor<Podcast>())) ?? [] {
            guard let feed = podcast.feed else { continue }
            for key in feed.podcastFeedComparisonKeys where podcastByKey[key] == nil {
                podcastByKey[key] = podcast
            }
        }
        var statusByPodcast: [PersistentIdentifier: PlaylistRestoreMember.Status] = [:]
        var statusByFeed: [String: PlaylistRestoreMember.Status] = [:]
        var podcastByFeed: [String: Podcast] = [:]
        for feedString in feedStrings {
            guard let feed = URL(string: feedString) else { continue }
            facts.unresolvedFeedKeys.insert(PodcastFeedIdentity.normalizedFeedURLString(feed))
            guard let podcast = feed.podcastFeedComparisonKeys.lazy
                .compactMap({ podcastByKey[$0] }).first else {
                // No local podcast: a subscribed feed gets its stub from the
                // importer, so this is usually an unsubscribed feed that only a
                // playlist references. The hydration scheduler fetches it
                // independently of the placeholder view.
                facts.failedFeedCount += 1
                facts.retryFeeds.append(feed)
                statusByFeed[feedString] = .unavailable
                continue
            }
            let podcastID = podcast.persistentModelID
            podcastByFeed[feedString] = podcast
            if let status = statusByPodcast[podcastID] {
                statusByFeed[feedString] = status
                continue
            }
            let podcastFeed = podcast.feed ?? feed
            facts.unresolvedFeedKeys.insert(PodcastFeedIdentity.normalizedFeedURLString(podcastFeed))
            var count = FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { $0.podcast != nil && $0.podcast!.persistentModelID == podcastID }
            )
            count.fetchLimit = 1
            let hasEpisodes = ((try? libraryContext.fetchCount(count)) ?? 0) > 0
            let metadata = podcast.metaData
            let credential = metadata?.credentialState ?? .available
            let status: PlaylistRestoreMember.Status
            if hasEpisodes {
                // A fetched feed might not list this saved episode anymore.
                facts.failedFeedCount += 1
                facts.retryFeeds.append(podcastFeed)
                status = .unavailable
            } else if credential != .available, credential != .unsupported {
                facts.loginFeedCount += 1
                if facts.loginFeed == nil { facts.loginFeed = podcastFeed }
                status = .needsLogin
            } else if metadata?.lastFeedFailureDate == nil, metadata?.feedUpdateCheckDate != nil {
                // Fetched successfully but still empty.
                facts.failedFeedCount += 1
                facts.retryFeeds.append(podcastFeed)
                status = .unavailable
            } else if metadata?.lastFeedFailureDate != nil {
                let candidate = SubscriptionHydrationScheduler.Candidate(
                    feed: podcastFeed,
                    isSubscribed: true,
                    credentialState: credential,
                    authenticationRetryAfter: metadata?.authenticationRetryAfter,
                    lastLocalCheck: nil,
                    lastFailure: metadata?.lastFeedFailureDate,
                    consecutiveFailures: metadata?.consecutiveFeedFailureCount ?? 0
                )
                if SubscriptionHydrationScheduler.mayAttempt(candidate, now: now) {
                    // Due again: the next hydration pass picks it up.
                    facts.pendingFeedCount += 1
                    status = .pending
                } else {
                    facts.waitingFeedCount += 1
                    status = .waiting
                }
                facts.retryFeeds.append(podcastFeed)
            } else {
                facts.pendingFeedCount += 1
                facts.retryFeeds.append(podcastFeed)
                status = .pending
            }
            statusByPodcast[podcastID] = status
            statusByFeed[feedString] = status
        }
        for reference in unresolved {
            let podcast = podcastByFeed[reference.feedURL]
            let feed = podcast?.feed ?? URL(string: reference.feedURL)
            placeholders[reference.identityKey] = PlaylistRestoreMember(
                id: reference.identityKey,
                status: statusByFeed[reference.feedURL] ?? .unavailable,
                podcastTitle: podcast?.title,
                artworkURL: podcast?.imageURL,
                feed: feed,
                feedKey: feed.map(PodcastFeedIdentity.normalizedFeedURLString)
            )
        }
        facts.members = orderedMembers()
        return facts
    }

    enum LocalAvailability {
        case available(episodeTitle: String?, podcastTitle: String?, artworkURL: URL?)
        case staleCompletion
    }

    /// The unresolved references whose episode already exists in this
    /// library, keyed by feed-scoped identity. A bare GUID from an unrelated
    /// feed can never prove that this episode is already here.
    static func locallyAvailableReferences(
        for references: [PlaylistMembershipResolver.Reference],
        in context: ModelContext
    ) -> [String: LocalAvailability] {
        var guids: [String] = []
        var urls: [URL] = []
        var links: [URL] = []
        for reference in references {
            guard let episodeID = PlaylistMembershipResolver.episodeID(ofIdentityKey: reference.identityKey) else {
                continue
            }
            if episodeID.hasPrefix("guid:") {
                guids.append(String(episodeID.dropFirst(5)))
            } else if episodeID.hasPrefix("enclosure:") || episodeID.hasPrefix("episode:") {
                let prefix = episodeID.hasPrefix("enclosure:") ? 10 : 8
                if let url = URL(string: String(episodeID.dropFirst(prefix))) { urls.append(url) }
            } else if episodeID.hasPrefix("link:"), let url = URL(string: String(episodeID.dropFirst(5))) {
                links.append(url)
            }
        }
        var episodes: [Episode] = []
        if guids.isEmpty == false {
            episodes += (try? context.fetch(FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { $0.guid != nil && guids.contains($0.guid!) }
            ))) ?? []
        }
        if urls.isEmpty == false {
            episodes += (try? context.fetch(FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { $0.url != nil && urls.contains($0.url!) }
            ))) ?? []
        }
        if links.isEmpty == false {
            episodes += (try? context.fetch(FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { $0.link != nil && links.contains($0.link!) }
            ))) ?? []
        }
        let episodeByKey = Dictionary(
            episodes.filter { $0.url != nil }.map { (PlaylistMembershipResolver.identityKey(for: $0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var found: [String: LocalAvailability] = [:]
        for reference in references {
            guard let episode = episodeByKey[reference.identityKey] else { continue }
            found[reference.identityKey] = PlaylistMembershipResolver.isStaleCompletion(
                for: episode, addedAt: reference.addedAt
            ) ? .staleCompletion : .available(
                episodeTitle: episode.title,
                podcastTitle: episode.podcast?.title,
                artworkURL: episode.imageURL ?? episode.podcast?.imageURL
            )
        }
        return found
    }
}

/// Library-wide counts for Settings → iCloud Sync: how far this device's local
/// podcast library has filled from the synced subscription list.
struct LibraryFillSnapshot: Sendable, Equatable {
    var subscribed = 0
    var waitingForFirstFetch = 0
    var needsLogin = 0
    var failed = 0

    var filled: Int { max(0, subscribed - waitingForFirstFetch - needsLogin - failed) }
    var isComplete: Bool { waitingForFirstFetch + needsLogin + failed == 0 }

    /// Reads metadata only; the episode-count probe runs just for podcasts
    /// whose metadata does not already show a successful fetch.
    static func read(library: ModelContainer) -> LibraryFillSnapshot {
        let context = ModelContext(library)
        let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
        var snapshot = LibraryFillSnapshot()
        for podcast in podcasts {
            guard let metadata = podcast.metaData, metadata.isSubscribed else { continue }
            snapshot.subscribed += 1
            if metadata.feedUpdateCheckDate != nil, metadata.lastFeedFailureDate == nil { continue }
            let podcastID = podcast.persistentModelID
            var count = FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { $0.podcast != nil && $0.podcast!.persistentModelID == podcastID }
            )
            count.fetchLimit = 1
            guard ((try? context.fetchCount(count)) ?? 0) == 0 else { continue }
            let credential = metadata.credentialState
            if credential != .available, credential != .unsupported {
                snapshot.needsLogin += 1
            } else if metadata.lastFeedFailureDate != nil {
                snapshot.failed += 1
            } else {
                snapshot.waitingForFirstFetch += 1
            }
        }
        return snapshot
    }
}

// MARK: - Monitor

/// Live, observation-scoped hydration status. Kept apart from
/// `ModelContainerManager`'s `@Published` state so per-feed progress only
/// re-renders the views that show restore status.
@MainActor
@Observable
final class LibraryRestoreMonitor {
    static let shared = LibraryRestoreMonitor()

    private(set) var isHydrating = false
    private(set) var inFlightFeeds = 0
    /// Normalized feed keys being fetched right now, so a playlist reports
    /// "restoring" only for its own feeds (#519).
    private(set) var inFlightFeedKeys: Set<String> = []
    private(set) var completedFeeds = 0
    /// Bumped after each relevant feed commit and incremental publish, so
    /// status views re-read their counts without polling.
    private(set) var revision = 0
    private(set) var membershipRevision = 0
    private(set) var isOffline = false

    private init() {}

    func hydrationStarted() {
        isHydrating = true
        completedFeeds = 0
        revision &+= 1
    }

    func feedStarted(key: String? = nil) {
        inFlightFeeds += 1
        if let key, inFlightFeedKeys.insert(key).inserted { revision &+= 1 }
    }

    func feedFinished(key: String? = nil) {
        inFlightFeeds = max(0, inFlightFeeds - 1)
        completedFeeds += 1
        if let key, inFlightFeedKeys.remove(key) != nil { revision &+= 1 }
    }

    func hydrationFinished() {
        isHydrating = false
        inFlightFeeds = 0
        inFlightFeedKeys.removeAll()
        revision &+= 1
    }

    func membershipPublished() {
        revision &+= 1
        membershipRevision &+= 1
    }

    func connectivityChanged(isOffline: Bool) {
        guard self.isOffline != isOffline else { return }
        self.isOffline = isOffline
        revision &+= 1
    }
}

/// One process-wide path monitor. Reports transitions to the main actor so
/// offline status shows honestly and hydration resumes when the device is
/// back online.
final class LibraryConnectivityMonitor: @unchecked Sendable {
    static let shared = LibraryConnectivityMonitor()
    private let queue = DispatchQueue(label: "LibraryConnectivityMonitor")
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var started = false
    private var lastAvailable: Bool?

    func startIfNeeded(onRecovered: @escaping @MainActor @Sendable () -> Void) {
        lock.lock()
        guard started == false else { lock.unlock(); return }
        started = true
        lock.unlock()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let available = path.status == .satisfied
            self.lock.lock()
            let previous = self.lastAvailable
            self.lastAvailable = available
            self.lock.unlock()
            guard previous != available else { return }
            Task { @MainActor in
                LibraryRestoreMonitor.shared.connectivityChanged(isOffline: available == false)
                ModelContainerManager.shared.refreshLibraryBootstrap()
                if available, previous == false { onRecovered() }
            }
        }
        monitor.start(queue: queue)
    }
}

// MARK: - First-device bootstrap (#562)

/// What a new installation is still doing before "empty" can be trusted.
/// Anything other than `.settled` means Queue and Inbox must not claim to be
/// empty. It never blocks navigation and never implies deletion.
enum LibraryBootstrapPhase: Equatable, Sendable {
    /// Normal operation: empty states mean what they say.
    case settled
    /// No successful iCloud import yet; we don't know whether there is data.
    case checkingICloud
    /// The import failed for now and will be retried.
    case iCloudDelayed
    /// Offline with restore work outstanding.
    case offline
    /// Portable state arrived; this device is still reading podcast feeds.
    case loadingPodcasts(completed: Int, total: Int)

    var isRestoring: Bool { self != .settled }

    struct Inputs: Equatable, Sendable {
        var isInitialRestorePending = false
        var isICloudAvailable = true
        var hasImportedUserState = false
        /// Read directly from iCloud and applied, while Core Data's import may
        /// still run for a long time.
        var hasRestoredCloudState = false
        var didImportFail = false
        var isOffline = false
        /// True only once subscriptions have been reconciled locally and no
        /// first fetch is running or due. Failed and login-required feeds count
        /// as finished; they have their own status.
        var hasFinishedLoadingFeeds = false
        var completedFeeds = 0
        var totalFeeds = 0
    }

    static func derive(_ inputs: Inputs) -> LibraryBootstrapPhase {
        guard inputs.isInitialRestorePending, inputs.isICloudAvailable else { return .settled }
        let hasUserState = inputs.hasImportedUserState || inputs.hasRestoredCloudState
        if hasUserState, inputs.hasFinishedLoadingFeeds { return .settled }
        if inputs.isOffline { return .offline }
        if hasUserState == false {
            return inputs.didImportFail ? .iCloudDelayed : .checkingICloud
        }
        return .loadingPodcasts(completed: inputs.completedFeeds, total: inputs.totalFeeds)
    }
}

/// Observable bootstrap phase for the app shell and empty states. The store
/// layer feeds it; views only read `phase`.
@MainActor
@Observable
final class LibraryBootstrapMonitor {
    static let shared = LibraryBootstrapMonitor()

    /// Persisted so a relaunch in the middle of the first restore keeps the state.
    static let pendingDefaultsKey = "LibraryBootstrap.initialRestorePending"

    /// A relaunch mid-restore starts restoring, so empty states never flash
    /// before the store layer's first update.
    private(set) var phase: LibraryBootstrapPhase = UserDefaults.standard.bool(
        forKey: LibraryBootstrapMonitor.pendingDefaultsKey
    ) ? .checkingICloud : .settled

    var isInitialRestorePending: Bool {
        UserDefaults.standard.bool(forKey: Self.pendingDefaultsKey)
    }

    /// What has arrived so far. Nil until the first count.
    private(set) var progress: LibraryRestoreProgress?
    /// Never moves backwards while totals become known. Nil: not measurable yet.
    private(set) var fraction: Double?
    /// Another device's published Up Next, for display only.
    private(set) var savedUpNext: [PlaylistRestoreMember] = []
    private var isImportComplete = false

    func show(savedUpNext members: [PlaylistRestoreMember]) {
        if savedUpNext != members { savedUpNext = members }
        if members.isEmpty == false { LibraryRestoreTimings.reached(.previewShown) }
    }

    func update(progress next: LibraryRestoreProgress, isImportComplete: Bool) {
        if progress != next { progress = next }
        if self.isImportComplete != isImportComplete { self.isImportComplete = isImportComplete }
        if let value = next.fraction, value > (fraction ?? -1) { fraction = value }
    }

    /// Saved members to show for a playlist, with the published preview filling
    /// in what iCloud has not delivered yet.
    func displayedMembers(
        _ delivered: [PlaylistRestoreMember],
        playlistSyncID: String
    ) -> [PlaylistRestoreMember] {
        guard phase.isRestoring,
              playlistSyncID == Playlist.defaultQueueSyncID
                || playlistSyncID == Playlist.upNextMembershipID else { return delivered }
        return SavedUpNextPreview.merge(
            delivered: delivered, preview: savedUpNext, isImportComplete: isImportComplete
        )
    }

    private init() {}

    func beginInitialRestore() {
        if isInitialRestorePending == false { LibraryRestoreTimings.begin() }
        UserDefaults.standard.set(true, forKey: Self.pendingDefaultsKey)
        if phase == .settled { phase = .checkingICloud }
    }

    func update(_ inputs: LibraryBootstrapPhase.Inputs) {
        var inputs = inputs
        inputs.isInitialRestorePending = isInitialRestorePending
        let next = LibraryBootstrapPhase.derive(inputs)
        if inputs.isInitialRestorePending, inputs.hasImportedUserState, inputs.hasFinishedLoadingFeeds {
            UserDefaults.standard.set(false, forKey: Self.pendingDefaultsKey)
        }
        if next != phase { phase = next }
        if next == .settled {
            if inputs.hasFinishedLoadingFeeds { LibraryRestoreTimings.reached(.restoreFinished) }
            savedUpNext = []
            progress = nil
            fraction = nil
        }
    }
}

// MARK: - Milestones

/// Privacy-safe milestones for second-device restore: counts, priorities and
/// durations only. No feed URLs, titles, identifiers or listening details.
enum LibraryRestoreSignposts {
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "UpNext",
        category: .pointsOfInterest
    )

    static func referencesReceived(queue: Int, playlists: Int, current: Int) {
        os_signpost(.event, log: log, name: "Restore refs received",
                    "queue_feeds=%{public}d playlist_feeds=%{public}d current_feeds=%{public}d",
                    queue, playlists, current)
    }

    static func runStarted(requested: Int, priorityBacklog: Int, concurrency: Int) {
        os_signpost(.event, log: log, name: "Restore hydration started",
                    "requested=%{public}d priority_backlog=%{public}d concurrency=%{public}d",
                    requested, priorityBacklog, concurrency)
    }

    static func feedFinished(priority: Int, succeeded: Bool, milliseconds: Int64) {
        os_signpost(.event, log: log, name: "Restore feed finished",
                    "priority=%{public}d succeeded=%{public}d duration_ms=%{public}lld",
                    priority, succeeded ? 1 : 0, milliseconds)
    }

    static func membershipPublished(applied: Int, unresolvedFeeds: Int, milliseconds: Int64) {
        os_signpost(.event, log: log, name: "Restore membership published",
                    "entries_applied=%{public}d unresolved_feeds=%{public}d duration_ms=%{public}lld",
                    applied, unresolvedFeeds, milliseconds)
    }

    static func firstPlayable(millisecondsSinceRunStart: Int64) {
        os_signpost(.event, log: log, name: "Restore first playable entry",
                    "since_run_start_ms=%{public}lld", millisecondsSinceRunStart)
    }

    static func runFinished(attempted: Int, succeeded: Int, failed: Int, milliseconds: Int64) {
        os_signpost(.event, log: log, name: "Restore hydration finished",
                    "attempted=%{public}d succeeded=%{public}d failed=%{public}d duration_ms=%{public}lld",
                    attempted, succeeded, failed, milliseconds)
    }

    static func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000 + Int64(components.attoseconds / 1_000_000_000_000_000)
    }
}
