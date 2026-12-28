import SwiftUI
import SwiftData
import ESADesignKit

@MainActor
final class PodcastBrowseViewModel: ObservableObject {
    @Published var podcastFeed: PodcastFeed
    @Published var episodes: [PodcastEpisodeDraft] = []
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var isSubscribing = false
    @Published var isSubscribed = false
    @Published var playingEpisodeID: String?
    @Published var errorMessage: String?
    @Published var pageLoadFailed = false
    @Published private(set) var subscriptionMatch: PodcastDiscoverySubscriptionMatch?
    @Published var requiresConfirmedReplacement = false

    private let modelContainer: ModelContainer
    private var initialPageLoaded = false
    private var episodePager = PodcastFeedEpisodePager(batchSize: 20)
    private var displayedEpisodeIDs = Set<String>()
    private var requestGeneration = 0
    private var activePageDownload: Task<PodcastFeedDocument, Error>?

    init(
        feed: PodcastFeed,
        modelContainer: ModelContainer,
        subscriptionMatch: PodcastDiscoverySubscriptionMatch? = nil
    ) {
        self.podcastFeed = feed
        self.modelContainer = modelContainer
        self.subscriptionMatch = subscriptionMatch
    }

    func loadInitialPageIfNeeded() async {
        guard initialPageLoaded == false else { return }
        initialPageLoaded = true
        let generation = requestGeneration
        await refreshSubscriptionStatus()
        guard generation == requestGeneration, Task.isCancelled == false else {
            if generation == requestGeneration { initialPageLoaded = false }
            return
        }
        if let seed = podcastFeed.initialImportSeed,
           let url = podcastFeed.url, seed.matches(url) {
            // Endpoint resolution already fetched and decoded this document.
            // Reuse it for both browse and the canonical subscription repair.
            isLoading = true
            defer { if generation == requestGeneration { isLoading = false } }
            await applyPage(seed.page, requestedURL: url, isInitialLoad: true,
                            retainedEpisodes: [], generation: generation)
        } else {
            await loadPage(from: podcastFeed.url, isInitialLoad: true)
        }
    }

    func reload() async {
        requestGeneration &+= 1
        activePageDownload?.cancel()
        activePageDownload = nil
        initialPageLoaded = false
        isLoading = false
        isLoadingMore = false
        episodePager.reset()
        errorMessage = nil
        pageLoadFailed = false
        podcastFeed.initialImportSeed = nil
        await refreshSubscriptionStatus()
        await loadInitialPageIfNeeded()
    }

    /// Resolve only the selected detail's candidates. Search-result rows never
    /// own persistence scans or network requests.
    func refreshSubscriptionStatus() async {
        let generation = requestGeneration
        if subscriptionMatch == nil {
            subscriptionMatch = localSubscriptionMatch()
        }
        let feedURL = subscriptionMatch?.storedFeedURL ?? podcastFeed.url
        guard let feedURL else {
            isSubscribed = false
            return
        }
        let subscribed = await PodcastSubscriptionPersistence.isSubscribed(
            feedURL: feedURL,
            legacyContainer: modelContainer
        )
        guard generation == requestGeneration, Task.isCancelled == false else { return }
        isSubscribed = subscribed && (subscriptionMatch?.evidence.isVerified ?? true)
        if !subscribed { subscriptionMatch = nil }
    }

    private func localSubscriptionMatch() -> PodcastDiscoverySubscriptionMatch? {
        let context = ModelContext(modelContainer)
        var candidates: [Podcast] = []
        var seen = Set<PersistentIdentifier>()
        let feedURLs = [podcastFeed.url].compactMap { $0 } + podcastFeed.alternativeFeeds.map(\.url)
        for url in feedURLs {
            for key in url.podcastFeedComparisonKeys {
                guard let candidateURL = URL(string: key) else { continue }
                var descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.feed == candidateURL })
                descriptor.fetchLimit = 2
                for podcast in (try? context.fetch(descriptor)) ?? [] where podcast.isSubscribed {
                    if seen.insert(podcast.persistentModelID).inserted { candidates.append(podcast) }
                }
            }
        }
        if let title = podcastFeed.title {
            var descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.title == title })
            descriptor.fetchLimit = 2
            for podcast in (try? context.fetch(descriptor)) ?? [] where podcast.isSubscribed {
                if seen.insert(podcast.persistentModelID).inserted { candidates.append(podcast) }
            }
        }
        let lookup = PodcastDiscoverySubscriptionLookup(podcasts: candidates)
        return lookup.existingPodcast(for: podcastFeed, context: context)
            .flatMap { podcastFeed.discoverySubscriptionMatch(for: $0, context: context) }
    }

    func confirmedReplacementDidSave() async {
        requiresConfirmedReplacement = false
        subscriptionMatch = nil
        await refreshSubscriptionStatus()
        await reload()
    }

    func retryPageLoad() async {
        guard pageLoadFailed else { return }
        pageLoadFailed = false
        errorMessage = nil
        if episodes.isEmpty {
            initialPageLoaded = false
            await loadInitialPageIfNeeded()
        } else {
            await loadMoreEpisodesIfNeeded()
        }
    }

    func loadNextPageIfNeeded(for episode: PodcastEpisodeDraft) async {
        guard episode == episodes.last else { return }
        await loadMoreEpisodesIfNeeded()
    }

    var hasMoreEpisodes: Bool {
        episodePager.hasMoreEpisodes
    }

    func queue(_ episode: PodcastEpisodeDraft, to position: Playlist.Position) async -> Bool {
        guard isLoading == false else { return false }
        errorMessage = nil
        guard canonicalFeedAllowsMaterialization else {
            errorMessage = String(localized: "Review the replacement feed before adding its episodes to your library.")
            return false
        }
        do {
            try await SubscriptionManager(modelContainer: modelContainer).queueBrowseEpisode(
                episode,
                from: podcastFeed,
                to: position
            )
            // SubscriptionManager performs the materialization and mutation;
            // confirm the committed local queue before reporting success.
            let queue = try PlaylistModelActor(modelContainer: modelContainer)
            guard try await queue.containsEpisodeURL(episode.episodeURL) else {
                errorMessage = String(localized: "Could not confirm this episode in Up Next.")
                return false
            }
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func play(_ episode: PodcastEpisodeDraft) async -> Bool {
        guard playingEpisodeID == nil else { return false }
        playingEpisodeID = episode.id
        defer { playingEpisodeID = nil }
        errorMessage = nil

        do {
            let episodeURL = try await prepareEpisodeForAction(episode)
            await Player.shared.playEpisode(episodeURL, playDirectly: true)
            guard Player.shared.currentEpisodeURL == episodeURL else {
                errorMessage = String(localized: "Could not start this episode.")
                return false
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func prepareEpisodeForAction(_ episode: PodcastEpisodeDraft) async throws -> URL {
        guard canonicalFeedAllowsMaterialization else {
            throw PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified
        }
        return try await SubscriptionManager(modelContainer: modelContainer)
            .prepareBrowseEpisodeForPlayback(episode, from: podcastFeed)
    }

    func subscribe() async -> Bool {
        guard isSubscribing == false else { return false }
        if subscriptionMatch != nil {
            if isSubscribed { return true }
            requiresConfirmedReplacement = true
            errorMessage = String(localized: "A saved podcast may match this catalogue. Review its feed URL before subscribing again.")
            return false
        }
        guard podcastFeed.url != nil else {
            errorMessage = String(localized: "This podcast does not expose a feed URL.")
            return false
        }
        isSubscribing = true
        defer {
            isSubscribing = false
        }

        do {
            let modelContainer = modelContainer
            let podcastFeed = podcastFeed
            _ = try await Task.detached(priority: .utility) {
                try await SubscriptionManager(modelContainer: modelContainer).addToLibrary(podcastFeed, subscribe: true)
            }.value
            podcastFeed.existing = true
            isSubscribed = true
            errorMessage = if podcastFeed.importNeedsRetry {
                String(localized: "Subscribed — episode import needs retry. You can retry it from Podcast Detail.")
            } else if podcastFeed.isImportingEpisodes {
                String(localized: "Subscribed — importing episodes.")
            } else {
                nil
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func loadAlternativeFeed(_ alternativeFeed: PodcastAlternativeFeed) async {
        guard isSubscribing == false else { return }

        let replacementFeed = PodcastFeed(
            url: alternativeFeed.url,
            title: alternativeFeed.title,
            source: podcastFeed.source,
            accessCredential: sharesCredentialOrigin(alternativeFeed.url, podcastFeed.url) ? podcastFeed.accessCredential : nil,
            accessKind: sharesCredentialOrigin(alternativeFeed.url, podcastFeed.url) ? podcastFeed.accessKind : nil,
            fetchMetadataIfNeeded: false
        )
        podcastFeed = replacementFeed
        episodes.removeAll()
        displayedEpisodeIDs.removeAll()
        await reload()
    }

    private func loadMoreEpisodesIfNeeded() async {
        guard isLoadingMore == false, isLoading == false else { return }
        if episodePager.hasUndeliveredEpisodes {
            appendUnique(episodePager.nextBatch())
            return
        }

        guard let nextPageURL = episodePager.nextPageURL else { return }
        await loadPage(from: nextPageURL, isInitialLoad: false)
    }

    private func loadPage(from url: URL?, isInitialLoad: Bool) async {
        guard let url else {
            errorMessage = String(localized: "This podcast does not expose a feed URL.")
            return
        }

        guard isLoading == false, isLoadingMore == false else { return }
        guard episodePager.hasVisited(url) == false else {
            errorMessage = String(localized: "This feed links to a page that has already been loaded.")
            return
        }
        if isInitialLoad { isLoading = true } else { isLoadingMore = true }
        pageLoadFailed = false
        let generation = requestGeneration
        let retainedEpisodes = isInitialLoad ? episodes : []
        defer {
            if generation == requestGeneration {
                isLoading = false
                isLoadingMore = false
                // Initial-page reconciliation can outlive a later page load.
                // Do not discard that later download's cancellation handle.
                if !isInitialLoad || !isLoadingMore { activePageDownload = nil }
            }
        }
        let downloadSignpostID = PodcastDiscoverySignposts.begin("Browse Feed Download")
        // An uncommitted credential is only reachable through the feed's
        // transient in-memory client; the shared client reads the production
        // store and would fail with missing credentials.
        let transientAccess = podcastFeed.transientAccess
        let profile = transientAccess?.profile ?? storedAccessProfile
        let client = transientAccess?.client ?? .shared
        do {
            let downloadTask = Task {
                try await PodcastParser.downloadFeed(from: url, profile: profile, client: client)
            }
            activePageDownload = downloadTask
            let document = try await withTaskCancellationHandler {
                try await downloadTask.value
            } onCancel: {
                downloadTask.cancel()
            }
            try Task.checkCancellation()
            PodcastDiscoverySignposts.end("Browse Feed Download", id: downloadSignpostID)
            guard generation == requestGeneration else { return }
            await loadPage(
                document: document,
                requestedURL: url,
                isInitialLoad: isInitialLoad,
                retainedEpisodes: retainedEpisodes,
                generation: generation
            )
        } catch {
            PodcastDiscoverySignposts.end("Browse Feed Download", id: downloadSignpostID)
            guard generation == requestGeneration else { return }
            if error is CancellationError || Task.isCancelled {
                if isInitialLoad { initialPageLoaded = false }
                return
            }
            errorMessage = error.localizedDescription
            pageLoadFailed = true
        }
    }

    private func loadPage(
        document: PodcastFeedDocument,
        requestedURL: URL,
        isInitialLoad: Bool,
        retainedEpisodes: [PodcastEpisodeDraft],
        generation: Int
    ) async {
        let parseSignpostID = PodcastDiscoverySignposts.begin("Browse Feed Parse")
        do {
            // Parse each XML document once. Subsequent scroll batches expose
            // already-decoded drafts instead of reparsing from the beginning.
            let page = try await PodcastParser.parsePage(from: document)
            PodcastDiscoverySignposts.end("Browse Feed Parse", id: parseSignpostID, count: page.episodes.count)
            await applyPage(page, requestedURL: requestedURL, isInitialLoad: isInitialLoad,
                            retainedEpisodes: retainedEpisodes, generation: generation)
        } catch {
            PodcastDiscoverySignposts.end("Browse Feed Parse", id: parseSignpostID)
            guard generation == requestGeneration else { return }
            errorMessage = error.localizedDescription
            pageLoadFailed = true
        }
    }

    private func applyPage(
        _ page: PodcastFeedPage,
        requestedURL: URL,
        isInitialLoad: Bool,
        retainedEpisodes: [PodcastEpisodeDraft],
        generation: Int
    ) async {
        guard generation == requestGeneration, Task.isCancelled == false else { return }
        if isInitialLoad {
            let mergedFeed = page.feed
            mergedFeed.apply(parsedFeed: page.parsedFeed, fallbackURL: requestedURL)
            mergedFeed.source = podcastFeed.source ?? mergedFeed.source
            mergedFeed.subtitle = podcastFeed.subtitle ?? mergedFeed.subtitle
            mergedFeed.title = mergedFeed.title ?? podcastFeed.title
            mergedFeed.description = mergedFeed.description ?? podcastFeed.description
            mergedFeed.artist = mergedFeed.artist ?? podcastFeed.artist
            mergedFeed.artworkURL = mergedFeed.artworkURL ?? podcastFeed.artworkURL
            mergedFeed.lastRelease = mergedFeed.lastRelease ?? podcastFeed.lastRelease
            mergedFeed.accessCredential = podcastFeed.accessCredential
            mergedFeed.accessKind = podcastFeed.accessKind
            if podcastFeed.accessCredential != nil, let resolvedURL = podcastFeed.url {
                // Keep the credential-free endpoint whose profile identity was
                // validated; a redirected/authorized response URL must not
                // become the subscription identity or carry a private query.
                mergedFeed.url = resolvedURL
            }
            podcastFeed = mergedFeed
        }
        let refreshedBatch = episodePager.appendPage(
            page.episodes,
            requestedURL: requestedURL,
            nextPageURL: page.nextPageURL
        )
        if isInitialLoad, retainedEpisodes.isEmpty == false {
            var refreshedIDs = Set(refreshedBatch.map(\.id))
            episodes = refreshedBatch + retainedEpisodes.filter { refreshedIDs.insert($0.id).inserted }
            displayedEpisodeIDs = Set(episodes.map(\.id))
        } else {
            appendUnique(refreshedBatch)
        }
        errorMessage = nil
        pageLoadFailed = false
        if isInitialLoad {
            podcastFeed.initialImportSeed = PodcastFeedImportSeed(page: page, sourceURL: podcastFeed.url ?? requestedURL)
            // Browsing and playback remain available while the canonical
            // library repair waits for networking or the shared writer.
            isLoading = false
            activePageDownload = nil
            await refreshSubscriptionStatus()
            guard generation == requestGeneration, Task.isCancelled == false else { return }
            await reconcileSubscription(page: page, requestedURL: requestedURL, generation: generation)
        }
    }

    private func reconcileSubscription(page: PodcastFeedPage, requestedURL: URL, generation: Int) async {
        guard let match = subscriptionMatch else { return }
        let candidateURL = page.feed.url ?? requestedURL
        do {
            let importSeed = PodcastFeedImportSeed(page: page, sourceURL: candidateURL)
            let preparation = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return try PreparedPodcastFeedSeed(importSeed)
            }
            let seed = try await withTaskCancellationHandler {
                try await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            try Task.checkCancellation()
            let container = modelContainer
            // Construct the SwiftData actor off the UI executor as well as
            // running the import there; its context must not bind to main.
            let reconciliation = Task.detached(priority: .utility) {
                try await PodcastModelActor(modelContainer: container).reconcileDiscoveredFeed(
                    podcastID: match.podcastID, candidateURL: candidateURL, initialPage: seed
                )
            }
            _ = try await withTaskCancellationHandler {
                try await reconciliation.value
            } onCancel: {
                reconciliation.cancel()
            }
            guard generation == requestGeneration, Task.isCancelled == false else { return }
            let context = ModelContext(modelContainer)
            if let podcast: Podcast = context.existingModel(for: match.podcastID),
               let storedFeedURL = podcast.feed,
               storedFeedURL.podcastFeedComparisonKeys.isDisjoint(with: candidateURL.podcastFeedComparisonKeys) == false {
                subscriptionMatch = PodcastDiscoverySubscriptionMatch(
                    podcastID: match.podcastID, storedFeedURL: storedFeedURL, evidence: .feedURL
                )
                requiresConfirmedReplacement = false
                await refreshSubscriptionStatus()
            }
        } catch PodcastFeedEndpointRecoveryError.identityCouldNotBeVerified {
            guard generation == requestGeneration, Task.isCancelled == false else { return }
            requiresConfirmedReplacement = true
            isSubscribed = false
            errorMessage = String(localized: "This catalogue may use a different feed. Review the replacement before changing your saved podcast.")
        } catch is CancellationError {
            // Leaving discovery must not produce a warning or alter identity.
        } catch {
            guard generation == requestGeneration, Task.isCancelled == false else { return }
            errorMessage = String(localized: "The catalogue is available, but its episodes could not be added to your saved podcast yet. Try refreshing again.")
        }
    }

    private func appendUnique(_ newEpisodes: [PodcastEpisodeDraft]) {
        episodes.append(contentsOf: newEpisodes.filter { displayedEpisodeIDs.insert($0.id).inserted })
    }

    private var canonicalFeedAllowsMaterialization: Bool {
        guard requiresConfirmedReplacement == false else { return false }
        guard let match = subscriptionMatch else { return true }
        guard let storedURL = match.storedFeedURL, let candidateURL = podcastFeed.url else { return false }
        return storedURL.podcastFeedComparisonKeys.isDisjoint(with: candidateURL.podcastFeedComparisonKeys) == false
    }

    private func sharesCredentialOrigin(_ candidateURL: URL, _ sourceURL: URL?) -> Bool {
        guard let sourceURL else { return false }
        return candidateURL.host?.lowercased() == sourceURL.host?.lowercased()
            && candidateURL.scheme?.lowercased() == sourceURL.scheme?.lowercased()
            && candidateURL.port == sourceURL.port
    }

    /// The stored profile of a matched subscription, for feeds without an
    /// uncommitted credential of their own.
    private var storedAccessProfile: PodcastAccessProfile? {
        guard podcastFeed.accessCredential == nil, let feedURL = podcastFeed.url else { return nil }
        // Reuse a stored access profile only for its own endpoint. The
        // transport applies its existing redirect credential protections.
        guard let match = subscriptionMatch,
              let storedURL = match.storedFeedURL,
              sharesCredentialOrigin(feedURL, storedURL),
              storedURL.podcastFeedComparisonKeys.isDisjoint(with: feedURL.podcastFeedComparisonKeys) == false else {
            return nil
        }
        let context = ModelContext(modelContainer)
        guard let podcast: Podcast = context.existingModel(for: match.podcastID) else { return nil }
        return storedPodcastAccessProfile(for: podcast)
    }
}

private enum PodcastBrowseQueueFeedback: Equatable {
    case idle
    case pending(Playlist.Position)
    case confirmed(Playlist.Position)
    case failed(Playlist.Position)
}

struct PodcastBrowseView: View {
    @StateObject private var viewModel: PodcastBrowseViewModel
    @Query(filter: PodcastSettingsView.defaultSettingsFilter) private var defaultSettings: [PodcastSettings]
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsFeedRepair = false
    private let modelContainer: ModelContainer

    init(
        feed: PodcastFeed,
        modelContainer: ModelContainer,
        subscriptionMatch: PodcastDiscoverySubscriptionMatch? = nil
    ) {
        self.modelContainer = modelContainer
        _viewModel = StateObject(wrappedValue: PodcastBrowseViewModel(
            feed: feed, modelContainer: modelContainer, subscriptionMatch: subscriptionMatch
        ))
    }

    var body: some View {
        List {
            if viewModel.errorMessage != nil || viewModel.requiresConfirmedReplacement {
                VStack(alignment: .leading, spacing: 8) {
                    if let errorMessage = viewModel.errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .esaForeground(.secondary)
                    }
                    if viewModel.requiresConfirmedReplacement {
                        Button("Repair Feed URL", systemImage: "link.badge.plus") {
                            showsFeedRepair = true
                        }
                        .buttonStyle(.bordered)
                    }
                    if viewModel.pageLoadFailed {
                        Button("Retry loading episodes") {
                            Task { await viewModel.retryPageLoad() }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            Section {
                PodcastBrowseHeaderView(
                    feed: viewModel.podcastFeed,
                    isSubscribed: viewModel.isSubscribed,
                    isSubscribing: viewModel.isSubscribing,
                    showsLiveMetadata: defaultSettings.first?.showLivePodcasts != false,
                    subscribeAction: {
                        _ = await viewModel.subscribe()
                    },
                    alternativeFeedAction: { alternativeFeed in
                        await viewModel.loadAlternativeFeed(alternativeFeed)
                    }
                )
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            Section {
                if viewModel.isLoading && viewModel.episodes.isEmpty {
                    ProgressView("Loading episodes…")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                } else if viewModel.episodes.isEmpty {
                    ContentUnavailableView("No Episodes Yet", systemImage: "dot.radiowaves.left.and.right")
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(Array(viewModel.episodes.enumerated()), id: \.element.id) { index, episode in
                        PodcastBrowseEpisodeRowView(
                            episode: episode,
                            podcastFeed: viewModel.podcastFeed,
                            isSubscribed: viewModel.isSubscribed,
                            isPlaying: viewModel.playingEpisodeID == episode.id,
                            groupPosition: EpisodeRowGroupPosition(index: index, count: viewModel.episodes.count),
                            queueAction: { position in
                                await viewModel.queue(episode, to: position)
                            },
                            playAction: {
                                await viewModel.play(episode)
                            },
                            prepareAction: {
                                try await viewModel.prepareEpisodeForAction(episode)
                            },
                            subscribeAction: {
                                await viewModel.subscribe()
                            }
                        )
                        .equatable()
                        .onAppear {
                            Task {
                                await viewModel.loadNextPageIfNeeded(for: episode)
                            }
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .ignoresSafeArea()
                    }

                    if viewModel.isLoadingMore {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                    }

                    if viewModel.hasMoreEpisodes || viewModel.isLoadingMore {
                        Text("More episodes load as you scroll.")
                            .font(.caption)
                            .esaForeground(.secondary)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                    }
                }
            } header: {
                Text("Episodes")
            }
        }
        .listStyle(.plain)
        .padding(.top, 0)
        .navigationTitle(viewModel.podcastFeed.title ?? String(localized: "Browse Episodes"))
        .task {
            await viewModel.loadInitialPageIfNeeded()
        }
        .onAppear {
            Task { await viewModel.refreshSubscriptionStatus() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await viewModel.refreshSubscriptionStatus() }
        }
        .refreshable {
            await viewModel.reload()
        }
        .sheet(isPresented: $showsFeedRepair) {
            if let match = viewModel.subscriptionMatch {
                FeedURLRepairSheet(
                    podcastID: match.podcastID,
                    currentURL: match.storedFeedURL,
                    modelContainer: modelContainer,
                    initialCandidateURL: viewModel.podcastFeed.url,
                    didSave: { Task { await viewModel.confirmedReplacementDidSave() } }
                )
            }
        }
        .ESAFullBackground(image: viewModel.podcastFeed.artworkURL)
    }
}

private struct PodcastBrowseHeaderView: View {
    let feed: PodcastFeed
    let isSubscribed: Bool
    let isSubscribing: Bool
    let showsLiveMetadata: Bool
    let subscribeAction: () async -> Void
    let alternativeFeedAction: (PodcastAlternativeFeed) async -> Void
    @Environment(\.deviceUIStyle) var style
    @State private var isDetailsExpanded = false

    private var availableAlternativeFeeds: [PodcastAlternativeFeed] {
        feed.alternativeFeeds.filter { $0.url != feed.url }
    }

    private var lastUpdatedText: String? {
        feed.lastRelease?.formatted(date: .numeric, time: .shortened)
    }

    private var lastRefreshText: String? {
        feed.importedLastRefresh?.formatted(date: .numeric, time: .shortened)
    }

    private var identityPresentation: PodcastRowPresentation {
        let identity = feed.url.map(PodcastFeedIdentity.normalizedFeedURLString)
            ?? feed.title
            ?? "unsaved-podcast"
        let accessProfile: PodcastAccessProfile? = {
            guard let credential = feed.accessCredential,
                  let feedURL = feed.url else { return nil }
            let kind = feed.accessKind ?? {
                switch credential {
                case .privateURL: return PodcastAccessKind.privateURL
                case .httpBasic: return PodcastAccessKind.httpBasic
                case .bearerToken: return PodcastAccessKind.bearerToken
                }
            }()
            return PodcastAccessProfile.make(for: feedURL, kind: kind)
        }()

        return PodcastRowPresentation(
            identity: identity,
            feedURL: feed.url,
            title: feed.title ?? String(localized: "Untitled Podcast"),
            author: feed.artist,
            summary: feed.description,
            artworkURL: feed.artworkURL,
            artworkAccessProfile: accessProfile,
            status: isSubscribed ? .subscribed : .notSubscribed
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                CoverImageView(
                    imageURL: identityPresentation.artworkURL,
                    accessProfileOverride: identityPresentation.artworkAccessProfile
                )
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(feed.title ?? String(localized: "Untitled Podcast"))
                        .font(.title3.weight(.semibold))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let artist = feed.artist, artist.isEmpty == false {
                        Text(artist)
                            .font(.subheadline)
                            .esaForeground(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let summary = identityPresentation.summary {
                        Text(summary)
                            .font(.caption)
                            .esaForeground(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Button {
                Task {
                    await subscribeAction()
                }
            } label: {
                if isSubscribed {
                    Label("Subscribed", systemImage: "checkmark.circle.fill")
                        .frame(minHeight: 44)
                } else if isSubscribing {
                    ProgressView("Subscribing")
                        .frame(minHeight: 44)
                } else {
                    Label("Subscribe", systemImage: "plus.circle.fill")
                        .frame(minHeight: 44)
                }
            }
            .buttonStyle(.glass(.clear))
            .disabled(feed.url == nil || isSubscribed || isSubscribing)
            .accessibilityHint("Episodes can be played and queued without subscribing")

            Text("You can play and queue episodes without subscribing.")
                .font(.caption)
                .esaForeground(.secondary)

            DisclosureGroup(isExpanded: $isDetailsExpanded) {
                if isDetailsExpanded {
                    VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        if let lastUpdatedText {
                            Text("Last updated: \(lastUpdatedText)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if let lastRefreshText {
                            Text("Last refresh: \(lastRefreshText)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    if feed.funding.isEmpty == false {
                        HStack {
                            ForEach(feed.funding) { fund in
                                Link(destination: fund.url) {
                                    Label(fund.label, systemImage: style.currencySFSymbolName)
                                }
                                .buttonStyle(.glass(.clear))

                                if fund != feed.funding.last {
                                    Spacer()
                                }
                            }
                        }
                    }

                    PodcastValueSplitView(optionalTags: feed.optionalTags, funding: feed.funding)

                    if let copyright = feed.copyright, copyright.isEmpty == false {
                        Text(copyright)
                            .font(.caption)
                    }

                    if feed.social.isEmpty == false {
                        SocialView(socials: feed.social)
                            .padding()
                    }

                    if feed.people.isEmpty == false {
                        PeopleView(people: feed.people, sourceFeedURL: feed.url)
                            .padding()
                    }

                    if let optionalTags = feed.optionalTags {
                        PodcastNamespaceMetadataView(
                            optionalTags: optionalTags,
                            title: String(localized: "Podcast Metadata"),
                            hidesRenderableValueBlocks: true,
                            showsLiveMetadata: showsLiveMetadata
                        )
                        .padding()
                    }

                    if let description = feed.description, description.isEmpty == false {
                        ShownoteContentView(html: description)
                            .padding()
                    }

                    if let link = feed.link {
                        Link(destination: link) {
                            Label("Open in Browser", systemImage: "safari")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.glass(.clear))
                    }
                    }
                }
            } label: {
                Label("Podcast details", systemImage: "info.circle")
            }

            if availableAlternativeFeeds.isEmpty == false {
                Menu {
                    ForEach(availableAlternativeFeeds) { alternativeFeed in
                        Button {
                            Task {
                                await alternativeFeedAction(alternativeFeed)
                            }
                        } label: {
                            Label(alternativeFeed.displayTitle, systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                } label: {
                    Label("Alternative Feeds", systemImage: "arrow.triangle.branch")
                }
                .buttonStyle(.glass(.clear))
                .disabled(isSubscribing)
            }
        }
    }
}

private struct PodcastBrowseEpisodeRowView: View, @preconcurrency Equatable {
    let episode: PodcastEpisodeDraft
    let podcastFeed: PodcastFeed
    let isSubscribed: Bool
    let isPlaying: Bool
    let groupPosition: EpisodeRowGroupPosition
    let queueAction: (Playlist.Position) async -> Bool
    let playAction: () async -> Bool
    let prepareAction: () async throws -> URL
    let subscribeAction: () async -> Bool

    @State private var isQueueing = false
    @State private var isStartingPlayback = false
    @State private var queueFeedback: PodcastBrowseQueueFeedback = .idle
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 210
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 120
    @ScaledMetric(relativeTo: .body) private var controlsHeight: CGFloat = EpisodeCompactActionMetrics.diameter

    static func == (lhs: PodcastBrowseEpisodeRowView, rhs: PodcastBrowseEpisodeRowView) -> Bool {
        lhs.episode.id == rhs.episode.id
            && lhs.episode.title == rhs.episode.title
            && lhs.episode.desc == rhs.episode.desc
            && lhs.episode.content == rhs.episode.content
            && lhs.episode.publishDate == rhs.episode.publishDate
            && lhs.episode.episodeURL == rhs.episode.episodeURL
            && lhs.episode.imageURL == rhs.episode.imageURL
            && lhs.episode.duration == rhs.episode.duration
            && lhs.episode.type == rhs.episode.type
            && lhs.episode.deeplinks == rhs.episode.deeplinks
            && lhs.podcastFeed.previewRefreshID == rhs.podcastFeed.previewRefreshID
            && lhs.isSubscribed == rhs.isSubscribed
            && lhs.isPlaying == rhs.isPlaying
            && lhs.groupPosition == rhs.groupPosition
    }

    private var displayTime: String {
        let duration = episode.duration ?? 0
        return Duration.seconds(duration).formatted(.units(width: .narrow))
    }

    private var publishText: String {
        episode.publishDate?.formatted(date: .abbreviated, time: .omitted) ?? String(localized: "Unknown Date")
    }

    private var episodeTypeBadgeText: String? {
        switch episode.type {
        case .trailer:
            return String(localized: "Trailer")
        case .bonus:
            return String(localized: "Bonus")
        case .full, .unknown, nil:
            return nil
        }
    }

    private func startQueue(_ position: Playlist.Position) {
        guard isQueueing == false, isStartingPlayback == false else { return }
        isQueueing = true
        queueFeedback = .pending(position)
        Task {
            let succeeded = await queueAction(position)
            await MainActor.run {
                isQueueing = false
                queueFeedback = succeeded ? .confirmed(position) : .failed(position)
            }
            try? await Task.sleep(for: .seconds(1.8))
            await MainActor.run {
                clearQueueFeedback(for: position)
            }
        }
    }

    @MainActor
    private func clearQueueFeedback(for position: Playlist.Position) {
        if case .confirmed(let feedbackPosition) = queueFeedback,
           feedbackPosition == position {
            queueFeedback = .idle
        } else if case .failed(let feedbackPosition) = queueFeedback,
                  feedbackPosition == position {
            queueFeedback = .idle
        }
    }

    private func queueSymbol(for position: Playlist.Position, defaultSymbol: String) -> String {
        switch queueFeedback {
        case .pending(let feedbackPosition) where feedbackPosition == position:
            return "hourglass"
        case .confirmed(let feedbackPosition) where feedbackPosition == position:
            return "checkmark.circle.fill"
        case .failed(let feedbackPosition) where feedbackPosition == position:
            return "exclamationmark.circle"
        default:
            return defaultSymbol
        }
    }

    private func queueAccessibilityLabel(for position: Playlist.Position) -> String {
        switch queueFeedback {
        case .pending(let feedbackPosition) where feedbackPosition == position:
            return position == .front ? String(localized: "Adding episode to Up Next") : String(localized: "Adding episode to the end")
        case .confirmed(let feedbackPosition) where feedbackPosition == position:
            return position == .front ? String(localized: "Added to Up Next") : String(localized: "Added to the end")
        case .failed(let feedbackPosition) where feedbackPosition == position:
            return String(localized: "Could not add episode")
        default:
            return position == .front ? String(localized: "Add to Up Next") : String(localized: "Add to End")
        }
    }

    private func startPlayback() {
        guard isQueueing == false, isStartingPlayback == false else { return }
        isStartingPlayback = true
        Task {
            _ = await playAction()
            isStartingPlayback = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    HStack(alignment: .top, spacing: 14) {
                        ZStack {
                            CoverImageView(
                                imageURL: episode.imageURL ?? podcastFeed.artworkURL,
                                maxPixelSize: 384,
                                cornerRadius: GroupedListRowStyle.artworkCornerRadius
                            )
                            .frame(width: artworkSize, height: artworkSize)
                            .accessibilityHidden(true)

                            if let episodeTypeBadgeText {
                                Text(episodeTypeBadgeText)
                                    .font(.caption2.weight(.semibold))
                                    .esaForeground(.primary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .padding(6)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .accessibilityLabel("Episode type: \(episodeTypeBadgeText)")
                            }
                        }
                        .frame(width: artworkSize, height: artworkSize)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top) {
                                Text(podcastFeed.title ?? String(localized: "Untitled Podcast"))
                                    .font(.caption)
                                    .esaForeground(.secondary)
                                    .lineLimit(2)
                                Spacer(minLength: 8)
                                Text(publishText)
                                    .font(.caption)
                                    .esaForeground(.secondary)
                            }

                            Text(episode.title)
                                .font(.headline)
                                .lineLimit(4)
                                .esaForeground(.primary)

                            Spacer(minLength: 0)

                            Text(displayTime)
                                .font(.caption)
                                .esaForeground(.secondary)

                            HStack(spacing: 10) {
                                Image(systemName: "cloud")
                                    .accessibilityLabel("Not downloaded")

                                if episode.content != nil {
                                    Image(systemName: "quote.bubble")
                                        .accessibilityLabel("Has content")
                                }

                                if episode.deeplinks.isEmpty == false {
                                    Image(systemName: "link")
                                        .accessibilityLabel("Has links")
                                }

                                Spacer()
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity, minHeight: artworkSize, alignment: .topLeading)
                    }
                    .contentShape(Rectangle())

                    NavigationLink {
                        PodcastBrowseEpisodeDetailView(
                            episode: episode,
                            podcastFeed: podcastFeed,
                            isSubscribed: isSubscribed,
                            queueAction: queueAction,
                            playAction: playAction,
                            prepareAction: prepareAction,
                            subscribeAction: subscribeAction
                        )
                    } label: {
                        EmptyView()
                    }
                    .opacity(0)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open episode \(episode.title)")
                .accessibilityHint("Opens episode details")

                HStack {
                    Button {
                        startPlayback()
                    } label: {
                        if isPlaying || isStartingPlayback {
                            ProgressView()

                        } else {
                            Label("Play", systemImage: "play.fill")
                                .symbolRenderingMode(.hierarchical)
                                .scaledToFit()
                                .esaForeground(.control)
                                .padding(5)
                                .minimumScaleFactor(0.5)
                                .labelStyle(.iconOnly)
                                .frame(width: 50)
                        }
                    }
                    .buttonStyle(.glass(.clear))
                    .accessibilityLabel("Play Episode")
                    .accessibilityHint("Starts this episode immediately")
                    .disabled(isQueueing || isStartingPlayback)

                    Spacer()

                    GlassEffectContainer(spacing: 20.0) {
                        HStack(spacing: 0.0) {
                            Button {
                                startQueue(.front)
                            } label: {
                                Label(
                                    "Play Next",
                                    systemImage: queueSymbol(
                                        for: .front,
                                        defaultSymbol: "text.line.first.and.arrowtriangle.forward"
                                    )
                                )
                                    .labelStyle(.iconOnly)
                                    .symbolRenderingMode(.hierarchical)
                                    .esaForeground(.control)
                                    .scaledToFit()
                                    .padding(5)
                                    .minimumScaleFactor(0.5)
                                    .frame(width: 50)
                            }
                            .buttonStyle(.glass(.clear))
                            .disabled(isQueueing || isStartingPlayback)
                            .accessibilityLabel(queueAccessibilityLabel(for: .front))

                            Button {
                                startQueue(.end)
                            } label: {
                                Label(
                                    "Play Last",
                                    systemImage: queueSymbol(
                                        for: .end,
                                        defaultSymbol: "text.line.last.and.arrowtriangle.forward"
                                    )
                                )
                                    .labelStyle(.iconOnly)
                                    .symbolRenderingMode(.hierarchical)
                                    .esaForeground(.control)
                                    .scaledToFit()
                                    .padding(5)
                                    .minimumScaleFactor(0.5)
                                    .frame(width: 50)
                            }
                            .buttonStyle(.glass(.clear))
                            .disabled(isQueueing || isStartingPlayback)
                            .accessibilityLabel(queueAccessibilityLabel(for: .end))
                        }
                    }

                    Spacer()
                }
                .frame(minHeight: controlsHeight)
            }
        .ESA_RowView(image: episode.imageURL ?? podcastFeed.artworkURL, minHeight: rowHeight)
        .overlay(alignment: .bottomLeading) {
            Rectangle()
                .fill(Color.accent.opacity(0.18))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(height: 4)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityHidden(true)
        }
        .clipShape(groupPosition.backgroundShape)
        .contentShape(Rectangle())
    }
}

private struct PodcastBrowseEpisodeDetailView: View {
    let episode: PodcastEpisodeDraft
    let podcastFeed: PodcastFeed
    let queueAction: (Playlist.Position) async -> Bool
    let playAction: () async -> Bool
    let prepareAction: () async throws -> URL
    let subscribeAction: () async -> Bool

    @Environment(\.deviceUIStyle) private var style
    @Environment(\.modelContext) private var modelContext
    @State private var isQueueing = false
    @State private var isSubscribing = false
    @State private var isPlaying = false
    @State private var isPreparingDownload = false
    @State private var isSubscribed: Bool
    @State private var actionError: String?
    @State private var materializedEpisode: Episode?
    @State private var queueFeedback: PodcastBrowseQueueFeedback = .idle

    init(
        episode: PodcastEpisodeDraft,
        podcastFeed: PodcastFeed,
        isSubscribed: Bool,
        queueAction: @escaping (Playlist.Position) async -> Bool,
        playAction: @escaping () async -> Bool,
        prepareAction: @escaping () async throws -> URL,
        subscribeAction: @escaping () async -> Bool
    ) {
        self.episode = episode
        self.podcastFeed = podcastFeed
        self.queueAction = queueAction
        self.playAction = playAction
        self.prepareAction = prepareAction
        self.subscribeAction = subscribeAction
        self._isSubscribed = State(initialValue: isSubscribed)
    }

    private var funding: [FundingInfo] {
        (episode.rawEpisodeData["funding"] as? [[String: String]] ?? []).compactMap { item in
            guard let urlText = item["url"],
                  let label = item["label"],
                  let url = URL(string: urlText, relativeTo: podcastFeed.url)?.absoluteURL
            else { return nil }
            return FundingInfo(url: url, label: label)
        }
    }

    private var optionalTags: PodcastNamespaceOptionalTags? {
        episode.rawEpisodeData["optionalTags"] as? PodcastNamespaceOptionalTags
    }

    private var externalFiles: [ExternalFile] {
        (episode.rawEpisodeData["externalFiles"] as? [ExternalFile])
            ?? (episode.rawEpisodeData["transcripts"] as? [ExternalFile])
            ?? []
    }

    private var chapters: [[String: Any]] {
        episode.rawEpisodeData["psc:chapters"] as? [[String: Any]] ?? []
    }

    private var enclosure: [String: Any]? {
        EpisodeMedia.playableEnclosure(from: episode.rawEpisodeData["enclosure"] as? [[String: Any]])
    }

    var body: some View {
        GeometryReader { proxy in
            detailContent(headerArtworkSide: DetailHeaderLayout.artworkSide(in: proxy.size))
        }
        .ESAFullBackground(image: episode.imageURL ?? podcastFeed.artworkURL)
        .navigationTitle(episode.title)
        .platformInlineNavigationTitle()
    }

    /// - Parameter headerArtworkSide: Cover size for wide screens, or `nil` to
    ///   open with the full-width cover hero.
    private func detailContent(headerArtworkSide: CGFloat?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: headerArtworkSide == nil ? 16 : 24) {
                    CoverImageView(imageURL: episode.imageURL ?? podcastFeed.artworkURL)
                        .frame(width: headerArtworkSide ?? 104, height: headerArtworkSide ?? 104)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(podcastFeed.title ?? String(localized: "Untitled Podcast"))
                            .font(.subheadline)
                            .esaForeground(.secondary)
                        Text(episode.title)
                            .font(.title2.weight(.bold))
                        if let date = episode.publishDate {
                            Label(date.formatted(date: .long, time: .omitted), systemImage: "calendar")
                                .font(.caption)
                                .esaForeground(.secondary)
                        }
                        if let duration = episode.duration {
                            Label(Duration.seconds(duration).formatted(.units(width: .abbreviated)), systemImage: "clock")
                                .font(.caption)
                                .esaForeground(.secondary)
                        }
                    }
                }

                HStack {
                    if let materializedEpisode {
                        DownloadControllView(
                            episode: materializedEpisode,
                            showDelete: false,
                            presentation: .browseAction,
                            showsCompletedState: true
                        )
                    } else {
                        Button {
                            prepareDownload()
                        } label: {
                            if isPreparingDownload {
                                ProgressView()
                                    .controlSize(.small)
                                    .episodeActionIconContent()
                            } else {
                                Label("Download", systemImage: "arrow.down.circle")
                                    .labelStyle(.iconOnly)
                                    .symbolRenderingMode(.hierarchical)
                                    .esaForeground(.control)
                                    .episodeActionIconContent()
                            }
                        }
                        .buttonStyle(.glass(.clear))


                        .accessibilityLabel("Download Episode")
                        .accessibilityHint("Downloads this episode for offline playback")
                        .disabled(isPreparingDownload)
                    }

                    Spacer()

                    Button {
                        startPlayback()
                    } label: {
                        if isPlaying {
                            ProgressView()
                                .controlSize(.small)
                                .episodeActionIconContent()
                        } else {
                            Label("Play", systemImage: "play.fill")
                                .symbolRenderingMode(.hierarchical)
                                .esaForeground(.control)
                                .labelStyle(.iconOnly)
                                .episodeActionIconContent()
                        }
                    }
                    .buttonStyle(.glass(.clear))


                    .accessibilityLabel("Play Episode")
                    .accessibilityHint("Starts this episode immediately")
                    .disabled(isQueueing || isPlaying)

                    Spacer()

                    GlassEffectContainer(spacing: 20.0) {
                        HStack(spacing: 0.0) {
                            Button {
                                queue(.front)
                            } label: {
                                Label(
                                    "Play Next",
                                    systemImage: queueSymbol(
                                        for: .front,
                                        defaultSymbol: "text.line.first.and.arrowtriangle.forward"
                                    )
                                )
                                    .labelStyle(.iconOnly)
                                    .symbolRenderingMode(.hierarchical)
                                    .esaForeground(.control)
                                    .episodeActionIconContent()
                            }
                            .buttonStyle(.glass(.clear))


                            .disabled(isQueueing || isPlaying)
                            .accessibilityLabel(queueAccessibilityLabel(for: .front))

                            Button {
                                queue(.end)
                            } label: {
                                Label(
                                    "Play Last",
                                    systemImage: queueSymbol(
                                        for: .end,
                                        defaultSymbol: "text.line.last.and.arrowtriangle.forward"
                                    )
                                )
                                    .labelStyle(.iconOnly)
                                    .symbolRenderingMode(.hierarchical)
                                    .esaForeground(.control)
                                    .episodeActionIconContent()
                            }
                            .buttonStyle(.glass(.clear))


                            .disabled(isQueueing || isPlaying)
                            .accessibilityLabel(queueAccessibilityLabel(for: .end))
                        }
                    }

                }
                .frame(minHeight: 50)

                Button {
                    subscribe()
                } label: {
                    Label(
                        isSubscribed ? "Subscribed" : "Subscribe to Podcast",
                        systemImage: isSubscribed ? "checkmark.circle.fill" : "plus.circle"
                    )
                }
                .buttonStyle(.bordered)
                .disabled(isSubscribed || isSubscribing)

                if let actionError {
                    Text(actionError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if funding.isEmpty == false {
                    HStack {
                        ForEach(funding) { item in
                            Link(destination: item.url) {
                                Label(item.label, systemImage: style.currencySFSymbolName)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                PodcastValueSplitView(
                    optionalTags: optionalTags,
                    funding: funding.isEmpty ? podcastFeed.funding : funding
                )
                PodcastNamespaceMetadataView(
                    optionalTags: optionalTags,
                    title: String(localized: "Episode Metadata"),
                    hidesRenderableValueBlocks: true
                )

                if let showNotes = episode.content ?? episode.desc, showNotes.isEmpty == false {
                    ShownoteContentView(
                        html: showNotes,
                        episodeURL: episode.episodeURL,
                        episodeTitle: episode.title
                    )
                }

                if chapters.isEmpty == false {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Chapters")
                            .font(.headline)
                        ForEach(Array(chapters.enumerated()), id: \.offset) { item in
                            let chapter = item.element
                            HStack(alignment: .firstTextBaseline) {
                                Text(chapterStartText(chapter["start"]))
                                    .font(.caption.monospacedDigit())
                                    .esaForeground(.secondary)
                                Text(chapter["title"] as? String ?? String(localized: "Chapter"))
                            }
                        }
                    }
                }

                if externalFiles.isEmpty == false {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Episode Files")
                            .font(.headline)
                        ForEach(Array(externalFiles.enumerated()), id: \.offset) { item in
                            let file = item.element
                            if let url = URL(string: file.url) {
                                Link(destination: url) {
                                    Label(file.category == .transcript ? "Transcript" : "Episode File", systemImage: "doc.text")
                                }
                            }
                        }
                    }
                }

                if let enclosure {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Media")
                            .font(.headline)
                        if let type = enclosure["type"] as? String {
                            LabeledContent("Format", value: type)
                        }
                        if let length = Int64(enclosure["length"] as? String ?? ""), length > 0 {
                            LabeledContent("File size", value: ByteCountFormatter.string(fromByteCount: length, countStyle: .file))
                        }
                        Link(destination: episode.episodeURL) {
                            Label("Open Episode Media", systemImage: "arrow.up.right.square")
                        }
                    }
                }

                HStack {
                    if let link = episode.link {
                        Link(destination: link) {
                            Label("Episode Website", systemImage: "safari")
                        }
                    }
                    if let link = podcastFeed.link {
                        Link(destination: link) {
                            Label("Podcast Website", systemImage: "globe")
                        }
                    }
                    Spacer()
                    ShareLink(item: episode.link ?? episode.episodeURL) {
                        Label("Share Episode", systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.glass(.clear))
                    .accessibilityLabel("Share Episode")
                }

                ForEach(episode.deeplinks, id: \.self) { link in
                    Link(destination: link) {
                        Label(link.host ?? String(localized: "Open Episode Link"), systemImage: "arrow.up.right.square")
                    }
                }
            }
            .padding()
            .frame(maxWidth: headerArtworkSide == nil ? nil : 960)
            .frame(maxWidth: .infinity)
        }
        .coverHero(
            image: .url(episode.imageURL ?? podcastFeed.artworkURL),
            title: episode.title,
            enabled: headerArtworkSide == nil
        )
    }

    private func queue(_ position: Playlist.Position) {
        guard isQueueing == false else { return }
        isQueueing = true
        queueFeedback = .pending(position)
        Task {
            let succeeded = await queueAction(position)
            if succeeded == false {
                actionError = position == .front
                    ? String(localized: "Could not add this episode to Up Next.")
                    : String(localized: "Could not add this episode to the end of the playlist.")
            } else {
                await refreshMaterializedEpisode()
            }
            queueFeedback = succeeded ? .confirmed(position) : .failed(position)
            isQueueing = false
            try? await Task.sleep(for: .seconds(1.8))
            clearQueueFeedback(for: position)
        }
    }

    @MainActor
    private func clearQueueFeedback(for position: Playlist.Position) {
        if case .confirmed(let feedbackPosition) = queueFeedback,
           feedbackPosition == position {
            queueFeedback = .idle
        } else if case .failed(let feedbackPosition) = queueFeedback,
                  feedbackPosition == position {
            queueFeedback = .idle
        }
    }

    private func queueSymbol(for position: Playlist.Position, defaultSymbol: String) -> String {
        switch queueFeedback {
        case .pending(let feedbackPosition) where feedbackPosition == position:
            return "hourglass"
        case .confirmed(let feedbackPosition) where feedbackPosition == position:
            return "checkmark.circle.fill"
        case .failed(let feedbackPosition) where feedbackPosition == position:
            return "exclamationmark.circle"
        default:
            return defaultSymbol
        }
    }

    private func queueAccessibilityLabel(for position: Playlist.Position) -> String {
        switch queueFeedback {
        case .pending(let feedbackPosition) where feedbackPosition == position:
            return position == .front ? String(localized: "Adding episode to Up Next") : String(localized: "Adding episode to the end")
        case .confirmed(let feedbackPosition) where feedbackPosition == position:
            return position == .front ? String(localized: "Added to Up Next") : String(localized: "Added to the end")
        case .failed(let feedbackPosition) where feedbackPosition == position:
            return String(localized: "Could not add episode")
        default:
            return position == .front ? String(localized: "Add to Up Next") : String(localized: "Add to End")
        }
    }

    private func startPlayback() {
        guard isPlaying == false else { return }
        isPlaying = true
        Task {
            let succeeded = await playAction()
            if succeeded == false {
                actionError = String(localized: "Could not start this episode.")
            } else {
                await refreshMaterializedEpisode()
            }
            isPlaying = false
        }
    }

    private func prepareDownload() {
        guard isPreparingDownload == false else { return }
        isPreparingDownload = true
        Task {
            do {
                let episodeURL = try await prepareAction()
                materializedEpisode = try fetchMaterializedEpisode(at: episodeURL)
            } catch {
                actionError = error.localizedDescription
            }
            isPreparingDownload = false
        }
    }

    private func refreshMaterializedEpisode() async {
        guard let episodeURL = try? await prepareAction() else { return }
        materializedEpisode = try? fetchMaterializedEpisode(at: episodeURL)
    }

    private func fetchMaterializedEpisode(at episodeURL: URL) throws -> Episode {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.url == episodeURL }
        )
        guard let episode = try modelContext.fetch(descriptor).first else {
            throw PodcastBrowseEpisodeActionError.episodeUnavailable
        }
        return episode
    }

    private func subscribe() {
        guard isSubscribing == false else { return }
        isSubscribing = true
        Task {
            let succeeded = await subscribeAction()
            isSubscribing = false
            isSubscribed = succeeded
            if succeeded == false {
                actionError = String(localized: "Could not subscribe to this podcast.")
            }
        }
    }

    private func chapterStartText(_ value: Any?) -> String {
        if let value = value as? String { return value }
        if let value = value as? Double {
            return Duration.seconds(value).formatted(.time(pattern: .minuteSecond))
        }
        return ""
    }
}

private enum PodcastBrowseEpisodeActionError: LocalizedError {
    case episodeUnavailable

    var errorDescription: String? {
        String(localized: "This episode is no longer available.")
    }
}
