//
//  ContentView.swift
//  Raul
//
//  Created by Holger Krupp on 02.04.25.
//

import SwiftUI
import SwiftData
import StoreKit
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS) || os(visionOS))
import CoreSpotlight
#endif
import ESADesignKit



struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var phase
    @StateObject private var modelContainerManager = ModelContainerManager.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.requestReview) private var requestReview
    @Query(sort: [SortDescriptor(\Playlist.sortIndex, order: .forward), SortDescriptor(\Playlist.title, order: .forward)])
    private var playlists: [Playlist]

    @AppStorage("goingToBackgroundDate") var goingToBackgroundDate: Date?
    @AppStorage(OnboardingPreferenceKeys.didCompleteOnboarding) private var didCompleteOnboarding: Bool = false
    @AppStorage("localSpotlightIndexingEnabled") private var localSpotlightIndexingEnabled = false
    @AppStorage(UpNextVisualDesignPreference.whatsNewAcknowledgementKey) private var didAcknowledgeVisualDesignWhatsNew = false
    @AppStorage(PlaylistPreferenceKeys.selectedPlaylistID) private var selectedPlaylistID: String = ""
    @SceneStorage("mainWindow.selectedSection") private var restoredSelection = AppSection.queue.rawValue
    @State private var inboxCount: Int = 0
    @State private var subscribedPodcastCount: Int?
    @State private var navigation = AppNavigationModel()
    @State private var didRestoreSelection = false
    @State private var showOnboarding: Bool = false
    @State private var firstPodcastSource: FirstPodcastSource?
    @State private var showVisualDesignWhatsNew = false
#if os(iOS) || os(macOS) || os(visionOS)
    @Environment(\.playbackHandoffSceneState) private var playbackHandoffSceneState
    @State private var opensHandoffAfterSetupDismisses = false
#if os(macOS) || os(visionOS)
    @Environment(\.openWindow) private var openHandoffWindow
#endif
#endif
    @State private var didEvaluateOnboardingLaunch = false
    @State private var didCompleteInitialContentLoad = false
    @State private var sharedEpisodeRecovery: SharedEpisodeRecovery?
    @State private var sharedSubscriptionError: String?
    @StateObject private var podcastYearShareCoordinator = PodcastYearShareCoordinator()
    
    @State private var search:String = ""
    @StateObject private var incomingPodcastSubscription = IncomingPodcastSubscriptionController()
    private var SETTINGgoingBackToPlayerafterBackground: Bool = true

    
    @AppStorage("lastPlayedEpisodeID") var lastPlayedEpisode:Int?

    private func playlistTabMetadata(
        from visiblePlaylists: [Playlist]
    ) -> (title: String, symbolName: String) {
        if let selectedID = UUID(uuidString: selectedPlaylistID),
           let selectedPlaylist = visiblePlaylists.first(where: { $0.id == selectedID }) {
            return (selectedPlaylist.displayTitle, selectedPlaylist.displaySymbolName)
        }

        if let defaultPlaylist = visiblePlaylists.first(where: { $0.title == Playlist.defaultQueueTitle }) {
            return (defaultPlaylist.displayTitle, defaultPlaylist.displaySymbolName)
        }

        return (Playlist.localizedQueueName, Playlist.defaultQueueSymbolName)
    }
    
    var body: some View {
        let visiblePlaylists = Playlist.manualVisibleSorted(playlists)
        let currentPlaylistTabMetadata = playlistTabMetadata(from: visiblePlaylists)
        let episodeControlPlaylists = visiblePlaylists.map {
            EpisodeControlPlaylist(playlist: $0)
        }

        GeometryReader { proxy in
            let layout = AdaptiveAppLayout.resolve(
                width: proxy.size.width,
                horizontalSizeClass: horizontalSizeClass,
                isDesktop: PlatformSupport.usesDesktopLayout,
                isPhone: PlatformSupport.isPhone
            )

            Group {
#if os(macOS)
                MacAppShell(
                    navigation: navigation,
                    inboxCount: inboxCount,
                    search: $search
                )
#else
                if layout.usesSidebar {
                    SidebarAppShell(
                        navigation: navigation,
                        inboxCount: inboxCount,
                        search: $search
                    )
                } else {
                    CompactAppShell(
                        navigation: navigation,
                        inboxCount: inboxCount,
                        playlistTitle: currentPlaylistTabMetadata.title,
                        playlistSymbolName: currentPlaylistTabMetadata.symbolName,
                        search: $search
                    )
                }
#endif
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .environment(\.episodeControlPlaylists, episodeControlPlaylists)
        .environment(\.userGuideNavigation, navigation)
        .hostsPlayerPresentation(navigation: navigation)
        .modifier(LibraryStatusStripAbove())
#if os(macOS) || os(iOS) || targetEnvironment(macCatalyst)
        .focusedSceneValue(\.appNavigationModel, navigation)
#endif
        .task {
            CrashBreadcrumbs.shared.record("content_view_task_started")
            guard await loadLaunchCounts() else { return }
            schedulePendingEpisodeImportRetries()
            await importPendingSharedEpisodeIfNeeded()
            didCompleteInitialContentLoad = true
#if SCREENSHOT_MODE
            // No time-dependent sheets over a screenshot.
            if ScreenshotMode.isRequested { return }
#endif
            try? await Task.sleep(for: .seconds(4))
            guard Task.isCancelled == false else { return }
            await podcastYearShareCoordinator.evaluateAppLaunch(modelContext: modelContext)
            CrashBreadcrumbs.shared.record("content_view_task_completed")
        }
        .task(id: phase) {
#if SCREENSHOT_MODE
            if ScreenshotMode.isRequested { return }
#endif
            await considerRequestingAppReview()
        }
#if SCREENSHOT_MODE
        .task {
            await ScreenshotSession.shared.route(navigation)
        }
#endif
        .task(id: visualDesignPresentationSignature) {
            evaluateVisualDesignWhatsNewIfNeeded()
        }
        .onChange(of: phase, {
            SystemPressureGate.shared.setSceneActive(phase == .active)
            if phase == .active, didCompleteInitialContentLoad {
                Task { await importPendingSharedEpisodeIfNeeded() }
                schedulePendingEpisodeImportRetries()
            }
            if SETTINGgoingBackToPlayerafterBackground{
                switch phase {
                case .background:
                    CrashBreadcrumbs.shared.record("scene_phase_background")
                    setGoingToBackgroundDate()
                   
                case .active:
                    CrashBreadcrumbs.shared.record("scene_phase_active")
                    guard didCompleteInitialContentLoad else { break }
                    // Refresh the badge when app becomes active
                    Task { await loadInboxCount() }
                    Task { await podcastYearShareCoordinator.evaluateAppBecameActive(modelContext: modelContext) }
                    if let goingToBackgroundDate = goingToBackgroundDate, goingToBackgroundDate < Date().addingTimeInterval(-5*60) {
                       
                        //    selectedTab = .timeline
                       
                    }
                    
                default: break
                }
            }
        })
        // React to inbox change notifications anywhere in the app
        .onReceive(NotificationCenter.default.publisher(for: .inboxDidChange)) { _ in
            print("inbox Changed")
            CrashBreadcrumbs.shared.record("inbox_did_change_notification")
            Task { await loadInboxCount() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .podcastYearShareNotificationTapped)) { _ in
            Task {
                await podcastYearShareCoordinator.handleNotificationTap(modelContext: modelContext)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .spotlightLibraryDidChange)) { _ in
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS) || os(visionOS))
            Task { await LocalSpotlightIndexer.refresh(container: modelContext.container) }
#endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .episodeDownloadFinished)) { _ in
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS) || os(visionOS))
            Task { await LocalSpotlightIndexer.refresh(container: modelContext.container) }
#endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .podcastCollectionOpenRequested)) { _ in
            navigation.select(.library)
        }
        .onChange(of: selectedPlaylistID) { _, newValue in
            refreshWidgetForSelectedPlaylist(newValue)
        }
        .task(id: sharedPlaylistSnapshotSignature) {
            PendingSharedEpisodeImportStore.publish(
                playlists: playlists,
                preferredPlaylistID: selectedPlaylistID
            )
        }
        .onChange(of: navigation.selectedSection) { _, newValue in
            restoredSelection = newValue.rawValue
        }
        .onOpenURL { url in
            openAppLink(url)
        }
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS) || os(visionOS))
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return }
            Task {
                guard let url = await LocalSpotlightIndexer.destination(
                    forItemIdentifier: identifier,
                    container: modelContext.container
                ) else { return }
                openAppLink(url)
            }
        }
#endif
        .task(id: modelContainerManager.preparedUserStateContainer != nil) {
            if let userStateContainer = modelContainerManager.preparedUserStateContainer {
                await PodcastCollectionWorkspace.shared.configure(userStateContainer: userStateContainer)
            }
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS) || os(visionOS))
            await LocalSpotlightIndexer.refresh(container: modelContext.container)
#endif
        }
        .onChange(of: localSpotlightIndexingEnabled) { _, _ in
#if canImport(CoreSpotlight) && (os(iOS) || os(macOS) || os(visionOS))
            Task { await LocalSpotlightIndexer.refresh(container: modelContext.container, force: true) }
#endif
        }
        .sheet(isPresented: $incomingPodcastSubscription.isPresented, onDismiss: {
            incomingPodcastSubscription.dismiss()
        }) {
            IncomingPodcastSubscriptionView(controller: incomingPodcastSubscription)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $podcastYearShareCoordinator.sheetRequest) { request in
            PodcastYearShareSheet(request: request)
        }
        .sheet(item: $sharedEpisodeRecovery) { recovery in
            SharedEpisodeRecoveryView(recovery: recovery) { action in
                handleRecovery(action, for: recovery)
            }
        }
        .alert("Couldn’t Subscribe", isPresented: Binding(
            get: { sharedSubscriptionError != nil },
            set: { if $0 == false { sharedSubscriptionError = nil } }
        )) {
        } message: {
            Text(sharedSubscriptionError ?? "")
        }
        .sheet(isPresented: $showOnboarding, onDismiss: {
            didCompleteOnboarding = true
            didAcknowledgeVisualDesignWhatsNew = true
#if os(iOS) || os(macOS) || os(visionOS)
            openHandoffAfterSetupIfNeeded()
#endif
            evaluateVisualDesignWhatsNewIfNeeded()
            if let firstPodcastSource {
                self.firstPodcastSource = nil
                navigation.addFirstPodcasts(from: firstPodcastSource)
            }
        }) {
            OnboardingView(
                requiresInitialCloudImport: ModelContainerManager.shared.requiresInitialCloudImport,
                onAddPodcasts: { firstPodcastSource = $0 }
            )
                .interactiveDismissDisabled()
        }
        .sheet(isPresented: $showVisualDesignWhatsNew, onDismiss: {
#if os(iOS) || os(macOS) || os(visionOS)
            openHandoffAfterSetupIfNeeded()
#endif
            evaluateVisualDesignWhatsNewIfNeeded()
        }) {
            VisualDesignWhatsNewSheet {
                didAcknowledgeVisualDesignWhatsNew = true
                showVisualDesignWhatsNew = false
            }
            .interactiveDismissDisabled()
        }
#if os(iOS) || os(macOS) || os(visionOS)
        .onChange(of: playbackHandoffSceneState, initial: true) { _, state in
            switch state {
            case .ready:
                opensHandoffAfterSetupDismisses = true
                if showOnboarding || showVisualDesignWhatsNew {
                    showOnboarding = false
                    showVisualDesignWhatsNew = false
                } else {
                    openHandoffAfterSetupIfNeeded()
                }
            case nil:
                evaluateOnboardingLaunchIfNeeded()
                evaluateVisualDesignWhatsNewIfNeeded()
            case .resolving:
                break
            }
        }
#endif
        .onChange(of: subscribedPodcastCount) { _, _ in
            evaluateOnboardingLaunchIfNeeded()
            evaluateVisualDesignWhatsNewIfNeeded()
        }
        .onAppear {
            if didRestoreSelection == false {
                navigation.selectedSection = AppNavigationModel.restoredSection(from: restoredSelection)
                didRestoreSelection = true
            }
            evaluateOnboardingLaunchIfNeeded()
            evaluateVisualDesignWhatsNewIfNeeded()
        }
        

    }

    private func openAppLink(_ url: URL) {
        CrashBreadcrumbs.shared.record("on_open_url", details: url.redactedPodcastURLString)
        guard let appLink = AppLink.parse(url) else { return }

        switch appLink {
        case .showPodcast(let feedURL):
            navigation.select(.library)
            navigation.pathBinding(for: .library).wrappedValue.append(AppRoute.podcast(feedURL))
        case .podcastYear(let url):
            navigation.select(.library)
            Task {
                _ = await podcastYearShareCoordinator.handleOpenURL(url, modelContext: modelContext)
            }
        case .playEpisode(let episodeURL):
            Task {
                await Player.shared.playEpisode(episodeURL, playDirectly: true)
            }
        case .showEpisode(let episodeURL, let playlistID):
            if let playlistID {
                selectedPlaylistID = playlistID
            }
            navigation.openPlaylistEpisode(episodeURL, playlistID: playlistID)
        case .importSharedEpisode(let sharedEpisodeURL):
            Task {
                await importSharedEpisode(from: sharedEpisodeURL)
            }
        case .selectQueue(let playlistID):
            if let playlistID {
                selectedPlaylistID = playlistID
            }
            navigation.selectQueue(playlistID: playlistID)
        case .listeningHistory:
            navigation.select(.history)
        case .incomingSubscription(let url):
            navigation.select(.search)
            incomingPodcastSubscription.handleIncomingURL(url)
        }
    }

    func setGoingToBackgroundDate() {
        goingToBackgroundDate = Date()
    }

    private func schedulePendingEpisodeImportRetries() {
        let container = modelContext.container
        Task.detached(priority: .utility) {
            await PodcastEpisodeImportRetryQueue.shared.processDue(modelContainer: container)
        }
    }

    @MainActor
    private func considerRequestingAppReview() async {
        guard phase == .active else { return }

        let foregroundStartedAt = Date()
        do {
            try await Task.sleep(for: .seconds(AppReviewPromptPolicy.minimumForegroundDuration))
        } catch {
            return
        }

        guard Task.isCancelled == false, phase == .active else { return }
        let manager = ModelContainerManager.shared
        let loader = AppReviewLifetimeListeningLoader(
            legacyContainer: modelContext.container,
            userStateContainer: manager.preparedUserStateContainer,
            useSyncedStore: StoreDevelopmentConfiguration.newStoreReadsEnabled
        )
        let listeningSeconds = await loader.totalSeconds()
        guard Task.isCancelled == false, phase == .active else { return }

        let now = Date()
        let hasBlockingPresentation = showOnboarding
            || incomingPodcastSubscription.isPresented
            || podcastYearShareCoordinator.sheetRequest != nil
            || navigation.isPlayerPresented
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
        let store = AppReviewPromptStore()
        guard AppReviewPromptPolicy.shouldRequestReview(
            listeningSeconds: listeningSeconds,
            foregroundDuration: now.timeIntervalSince(foregroundStartedAt),
            isSceneActive: phase == .active,
            hasBlockingPresentation: hasBlockingPresentation,
            currentVersion: version,
            state: store.state,
            now: now
        ) else {
            return
        }

        // StoreKit doesn't report whether its system-controlled prompt was
        // displayed, so record the attempt before handing control to it.
        store.recordRequest(version: version, at: now)
        CrashBreadcrumbs.shared.record(
            "app_review_requested",
            details: "version=\(version),listening_hours=\(Int(listeningSeconds / 3_600))"
        )
        requestReview()
    }
    
    // MARK: - Manual count loader
    @MainActor
    private func loadLaunchCounts() async -> Bool {
        // Keep relationship-heavy badge queries out of the first scene
        // transition and behind the runtime-store readiness barrier.
        guard await ModelContainerManager.shared.waitUntilApplicationQueriesReady() else {
            return false
        }
        try? await Task.sleep(for: .milliseconds(250))
        guard Task.isCancelled == false else { return false }
        let loader = AppLaunchCountLoader(modelContainer: modelContext.container)
        do {
            let counts = try await loader.counts()
            inboxCount = counts.inbox
            subscribedPodcastCount = counts.subscribedPodcasts
            evaluateOnboardingLaunchIfNeeded()
            CrashBreadcrumbs.shared.record(
                "launch_counts_loaded",
                details: "inbox=\(counts.inbox),subscriptions=\(counts.subscribedPodcasts)"
            )
            return true
        } catch {
            AppDiagnostics.log("Failed to load launch counts: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    private func loadInboxCount() async {
        guard await ModelContainerManager.shared.waitUntilApplicationQueriesReady() else { return }
        guard Task.isCancelled == false else { return }
        CrashBreadcrumbs.shared.record("load_inbox_count_started")
        let counter = InboxCountLoader.shared

        do {
            inboxCount = try await counter.count(in: modelContext.container)
            CrashBreadcrumbs.shared.record("load_inbox_count_success", details: "count=\(inboxCount)")
        } catch {
            AppDiagnostics.log("Failed to load inbox count: \(error.localizedDescription) | breadcrumbs: \(CrashBreadcrumbs.shared.recentSummary())")
            CrashBreadcrumbs.shared.record("load_inbox_count_failed", details: error.localizedDescription)
            inboxCount = 0
        }
    }

    @MainActor
    private func importPendingSharedEpisodeIfNeeded() async {
        // Every iPad window becomes active on its own; the pending actions are
        // shared, so only one window may work through them.
        guard SharedImportGate.isImporting == false else { return }
        let actions = PendingSharedEpisodeImportStore.pendingActions()
        guard actions.isEmpty == false else { return }

        SharedImportGate.isImporting = true
        defer { SharedImportGate.isImporting = false }

        for action in actions {
            await handlePendingSharedEpisodeAction(action)
        }
    }

    @MainActor
    private func handlePendingSharedEpisodeAction(_ action: PendingSharedEpisodeAction) async {
        switch action.kind {
        case .search:
            PendingSharedEpisodeImportStore.remove(id: action.id)
            navigation.select(.search)
            search = action.query ?? action.url.host() ?? action.url.absoluteString

        case .subscribe:
            guard let feedURL = action.feedURL else {
                PendingSharedEpisodeImportStore.remove(id: action.id)
                sharedSubscriptionError = String(localized: "The podcast feed was not available.")
                return
            }
            do {
                let resolution = try await PodcastFeedResolver.resolve(url: feedURL)
                let podcastFeed: PodcastFeed
                switch resolution {
                case .podcast(let feed):
                    podcastFeed = feed
                case .requiresBasicAuth:
                    throw PodcastFeedResolverError.authenticationRequired(feedURL)
                case .requiresBearerToken:
                    throw PodcastFeedResolverError.bearerAuthenticationRequired(feedURL)
                }
                _ = try await SubscriptionManager(modelContainer: modelContext.container)
                    .addToLibrary(podcastFeed, subscribe: true, feedWasValidated: true)
                PendingSharedEpisodeImportStore.remove(id: action.id)
                CrashBreadcrumbs.shared.record("shared_podcast_subscribed", details: feedURL.redactedPodcastURLString)
                AppDiagnostics.log("Subscribed to shared podcast: \(feedURL.redactedPodcastURLString)")
            } catch {
                PendingSharedEpisodeImportStore.remove(id: action.id)
                CrashBreadcrumbs.shared.record("shared_podcast_subscription_failed", details: error.localizedDescription)
                sharedSubscriptionError = error.localizedDescription
            }

        case .importEpisode:
            await importSharedEpisode(
                PendingSharedEpisodeImportRequest(
                    id: action.id,
                    url: action.url,
                    playlistID: action.playlistID,
                    queuePosition: action.queuePosition
                )
            )
        }
    }

    @MainActor
    private func importSharedEpisode(from sharedEpisodeURL: URL) async {
        navigation.select(.inbox)
        do {
            let importedURL = try await PodcastEpisodeShareImporter().importEpisode(
                from: sharedEpisodeURL,
                modelContext: modelContext
            )
            CrashBreadcrumbs.shared.record("shared_episode_imported", details: importedURL.redactedPodcastURLString)
            AppDiagnostics.log("Imported shared episode: \(importedURL.redactedPodcastURLString)")
            await loadInboxCount()
        } catch {
            AppDiagnostics.log("Failed to import shared episode \(sharedEpisodeURL.redactedPodcastURLString): \(error.localizedDescription)")
            CrashBreadcrumbs.shared.record("shared_episode_import_failed", details: error.localizedDescription)
            presentSharedEpisodeRecovery(for: sharedEpisodeURL, message: error.localizedDescription)
        }
    }

    @MainActor
    private func importSharedEpisode(_ request: PendingSharedEpisodeImportRequest) async {
        let destination: SharedEpisodeImportDestination
        if let playlistID = request.playlistID,
           Playlist.manualVisibleSorted(playlists).contains(where: {
               $0.id == playlistID
           }) {
            let position: Playlist.Position = request.queuePosition == .front ? .front : .end
            destination = .playlist(playlistID, position: position)
            selectedPlaylistID = playlistID.uuidString
            navigation.select(.queue)
        } else {
            destination = .inbox
            navigation.select(.inbox)
        }

        do {
            let importedURL = try await PodcastEpisodeShareImporter().importEpisode(
                from: request.url,
                destination: destination,
                modelContext: modelContext
            )
            PendingSharedEpisodeImportStore.remove(id: request.id)
            CrashBreadcrumbs.shared.record(
                "shared_episode_imported",
                details: importedURL.redactedPodcastURLString
            )
            AppDiagnostics.log(
                "Imported shared episode: \(importedURL.redactedPodcastURLString)"
            )
            await loadInboxCount()
        } catch {
            // Consume a failed action before presenting recovery. A broken URL
            // must not run again on every scene activation.
            PendingSharedEpisodeImportStore.remove(id: request.id)
            AppDiagnostics.log(
                "Failed to import shared episode \(request.url.redactedPodcastURLString): \(error.localizedDescription)"
            )
            CrashBreadcrumbs.shared.record(
                "shared_episode_import_failed",
                details: error.localizedDescription
            )
            presentSharedEpisodeRecovery(for: request.url, message: error.localizedDescription)
        }
    }

    private func presentSharedEpisodeRecovery(for url: URL, message: String) {
        sharedEpisodeRecovery = SharedEpisodeRecovery(
            url: url,
            message: message,
            suggestedSearch: PodcastEpisodeShareImporter().fallbackSearchQueryForRecovery(url)
        )
    }

    @MainActor
    private func handleRecovery(_ action: SharedEpisodeRecoveryAction, for recovery: SharedEpisodeRecovery) {
        switch action {
        case .search:
            sharedEpisodeRecovery = nil
            navigation.select(.search)
            search = recovery.suggestedSearch ?? recovery.url.host() ?? recovery.url.absoluteString
        case .retry:
            sharedEpisodeRecovery = nil
            Task { await importSharedEpisode(from: recovery.url) }
        case .openBrowser, .dismiss:
            sharedEpisodeRecovery = nil
        }
    }

    private var sharedPlaylistSnapshotSignature: String {
        Playlist.manualVisibleSorted(playlists).map {
            [
                $0.id.uuidString,
                $0.displayTitle,
                $0.displaySymbolName,
                String($0.sortIndex),
                $0.id.uuidString == selectedPlaylistID ? "preferred" : ""
            ].joined(separator: "|")
        }.joined(separator: "||")
    }

    private func refreshWidgetForSelectedPlaylist(_ playlistID: String) {
        guard let selectedID = Playlist.resolvePlaylistID(from: playlistID) else {
            Task {
                await PlayNextWidgetSync.refresh(using: modelContext.container)
            }
            return
        }

        Task {
            await PlayNextWidgetSync.refresh(
                using: modelContext.container,
                playlistIDs: Set([selectedID])
            )
        }
    }

    private func evaluateOnboardingLaunchIfNeeded() {
#if os(iOS) || os(macOS) || os(visionOS)
        guard playbackHandoffSceneState == nil else { return }
#endif
        guard didEvaluateOnboardingLaunch == false else { return }
        guard let subscribedPodcastCount else { return }
        didEvaluateOnboardingLaunch = true

        if subscribedPodcastCount > 0 {
            didCompleteOnboarding = true
            return
        }

        if didCompleteOnboarding == false {
            showOnboarding = true
        }
    }

    private func evaluateVisualDesignWhatsNewIfNeeded() {
#if os(iOS) || os(macOS) || os(visionOS)
        guard playbackHandoffSceneState == nil else { return }
#endif
        guard didCompleteOnboarding,
              didAcknowledgeVisualDesignWhatsNew == false,
              showOnboarding == false,
              incomingPodcastSubscription.isPresented == false,
              podcastYearShareCoordinator.sheetRequest == nil,
              sharedEpisodeRecovery == nil,
              navigation.isPlayerPresented == false else { return }
        showVisualDesignWhatsNew = true
    }

#if os(iOS) || os(macOS) || os(visionOS)
    private func openHandoffAfterSetupIfNeeded() {
        guard opensHandoffAfterSetupDismisses else { return }
        opensHandoffAfterSetupDismisses = false
#if os(macOS) || os(visionOS)
        openHandoffWindow(id: AppWindowID.player)
#else
        PlayerOpeningPerformance.beginOpen()
        navigation.isPlayerPresented = true
#endif
    }
#endif

    private var visualDesignPresentationSignature: String {
        [
            String(didCompleteOnboarding),
            String(didAcknowledgeVisualDesignWhatsNew),
            String(showOnboarding),
            String(incomingPodcastSubscription.isPresented),
            String(podcastYearShareCoordinator.sheetRequest != nil),
            String(sharedEpisodeRecovery != nil),
            String(navigation.isPlayerPresented),
            String(phase == .active)
        ].joined(separator: ":")
    }

}

@MainActor
private enum SharedImportGate {
    static var isImporting = false
}

private struct AppLaunchCounts: Sendable {
    let inbox: Int
    let subscribedPodcasts: Int
}

@ModelActor
private actor AppLaunchCountLoader {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "AppLaunchCountLoader")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func counts() throws -> AppLaunchCounts {
        let inboxPredicate = #Predicate<EpisodeMetaData> { $0.isInbox == true }
        // Count the scalar metadata row instead of traversing Podcast.metaData
        // for every object while SwiftData/CloudKit is settling.
        let subscriptionPredicate = #Predicate<PodcastMetaData> {
            $0.isSubscribed == true
        }
        return AppLaunchCounts(
            inbox: try modelContext.fetchCount(
                FetchDescriptor<EpisodeMetaData>(predicate: inboxPredicate)
            ),
            subscribedPodcasts: try modelContext.fetchCount(
                FetchDescriptor<PodcastMetaData>(predicate: subscriptionPredicate)
            )
        )
    }
}

private actor InboxCountLoader {
    static let shared = InboxCountLoader()
    private var inFlight: Task<Int, Error>?

    func count(in container: ModelContainer) async throws -> Int {
        if let inFlight {
            return try await inFlight.value
        }

        let task = Task.detached(priority: .utility) {
            let context = ModelContext(container)
            let predicate = #Predicate<EpisodeMetaData> { $0.isInbox == true }
            return try context.fetchCount(
                FetchDescriptor<EpisodeMetaData>(predicate: predicate)
            )
        }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }
}

#Preview {
    ContentView()
        .modelContainer(for: Podcast.self, inMemory: true, isAutosaveEnabled: true)
}
