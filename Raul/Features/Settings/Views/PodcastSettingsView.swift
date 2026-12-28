import SwiftUI
import SwiftData
#if canImport(UIKit)
import UIKit
#endif
import ESADesignKit

private enum GlobalSettingsCategory: String, CaseIterable, Hashable, Identifiable {
    case playback
    case podcasts
    case playlists
    case transcriptions
    case appearance
    case integrations
    case privacy
    case dataAndStorage
#if DEBUG
    case refreshHistory
#endif
    case helpAndAbout

    var id: Self { self }

    var title: String {
        switch self {
        case .playback: String(localized: "Playback")
        case .podcasts: String(localized: "Podcasts")
        case .playlists: String(localized: "Playlists")
        case .transcriptions: String(localized: "Transcriptions")
        case .appearance: String(localized: "Appearance")
        case .integrations: String(localized: "Integrations")
        case .privacy: String(localized: "Privacy")
        case .dataAndStorage: String(localized: "Data & Storage")
#if DEBUG
        case .refreshHistory: String(localized: "Refresh History")
#endif
        case .helpAndAbout: String(localized: "Help & About")
        }
    }

    var summary: String {
        switch self {
        case .playback:
            String(localized: "Speed, audio, skip behavior, and player controls")
        case .podcasts:
            String(localized: "Queue defaults, episode handling, overrides, and live episodes")
        case .playlists:
            String(localized: "Create and delete playlists, and set their downloads and icons")
        case .transcriptions:
            String(localized: "On-device transcripts and stored text")
        case .appearance:
            String(localized: "Choose how Up Next looks on this device")
        case .integrations:
            String(localized: "Shortcuts, automations, and external services")
        case .privacy:
            String(localized: "Control tracking protection for network requests")
        case .dataAndStorage:
            String(localized: "iCloud sync, sideloading, downloads, and maintenance")
#if DEBUG
        case .refreshHistory:
            "Latest refreshes, triggers, and feed results"
#endif
        case .helpAndAbout:
            String(localized: "Guides, onboarding, version, and credits")
        }
    }

    var systemImage: String {
        switch self {
        case .playback: "play.circle.fill"
        case .podcasts: "dot.radiowaves.left.and.right"
        case .playlists: "list.bullet.rectangle.portrait.fill"
        case .transcriptions: "captions.bubble.fill"
        case .appearance: "paintbrush.fill"
        case .integrations: "puzzlepiece.extension.fill"
        case .privacy: "hand.raised.fill"
        case .dataAndStorage: "internaldrive.fill"
#if DEBUG
        case .refreshHistory: "clock.arrow.trianglehead.counterclockwise.rotate.90"
#endif
        case .helpAndAbout: "questionmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .playback: .orange
        case .podcasts: .purple
        case .playlists: .red
        case .transcriptions: .blue
        case .appearance: .pink
        case .integrations: .indigo
        case .privacy: .teal
        case .dataAndStorage: .green
#if DEBUG
        case .refreshHistory: .teal
#endif
        case .helpAndAbout: .gray
        }
    }
}

struct PodcastSettingsView: View {
    static let defaultSettingsFilter = #Predicate<PodcastSettings> { $0.title == "de.holgerkrupp.podbay.queue" }
    static let defaultSettingsTitle = "de.holgerkrupp.podbay.queue"

    @Environment(\.modelContext) private var context
    @Environment(\.openURL) private var openURL
    @Environment(\.openPodcastSettings) private var openSettings
    @AppStorage(SideloadingConfiguration.enabledKey) private var sideloadingEnabled = false
    @AppStorage(PodcastNetworkPrivacyPolicy.settingKey, store: UserDefaults(suiteName: PodcastNetworkPrivacyPolicy.appGroupID) ?? .standard)
    private var networkTrackingProtectionEnabled = true
    @AppStorage("localSpotlightIndexingEnabled") private var localSpotlightIndexingEnabled = false
    @AppStorage(LocalPersonAssociationStore.enabledKey) private var onDevicePersonSuggestionsEnabled = false
    @AppStorage(UpNextVisualDesignPreference.storageKey, store: UpNextVisualDesignPreference.appDefaults())
    private var visualStyleRawValue = ESAVisualStyle.artwork.rawValue
    @AppStorage(UpNextVisualDesignPreference.shownoteLinkPreviewsKey, store: UpNextVisualDesignPreference.appDefaults())
    private var shownoteLinkPreviewsEnabled = true
    @AppStorage(UpNextVisualDesignPreference.carPlayEpisodeDurationKey, store: UpNextVisualDesignPreference.appDefaults())
    private var showCarPlayEpisodeDuration = false
    @AppStorage("SimplifiedRows") private var simplifiedRowsEnabled = false
#if os(macOS)
    @AppStorage(MacMenuBarPlayerPreferenceKeys.isEnabled)
    private var isMacMenuBarPlayerEnabled = true
#endif

    let podcastID: PersistentIdentifier?
    let embedInNavigationStack: Bool
    let destination: SettingsDestination
    let chapterRuleSuggestion: ChapterSkipRuleSuggestion?
    let onOpenAllSettings: (() -> Void)?
    /// Shows a Done button on the root page of the embedded stack.
    let onDone: (() -> Void)?

    @Bindable private var player = Player.shared
    @State private var useCustomSettings: Bool
    @State private var isApplyingSideloadingChange = false
    @State private var sideloadingAlertMessage: String?
    @State private var showSideloadingAlert = false
    @State private var hasPendingAutoDownloadReconciliation = false
    @State private var transcriptLineCount: Int = 0
    @State private var advertisementDetectionEnabled = false
    @State private var isDeletingTranscriptLines = false
    @State private var showDeleteTranscriptLinesConfirmation = false
    @State private var showOnboarding = false
    @State private var showPodcastYearDebugUnavailableAlert = false
    @State private var podcastYearDebugUnavailableMessage = "There is no yearly listening history with more than 10 hours yet."
    @State private var showPodcastYearDebugShareGallery = false
    @State private var podcastYearDebugShareGalleryStart = Date()
    @State private var isRebuildingAnalytics = false
    @State private var rebuildAnalyticsStatusMessage: String?
    @State private var selectedAppIconID = AlternateAppIcon.primaryID
    @State private var isChangingAppIcon = false
    @State private var appIconErrorMessage: String?
    @State private var showAppIconError = false
    @State private var preparedGlobalSettings: PodcastSettings?
    @State private var settingsSaveError: String?
    @State private var settingsInitializationFailed = false
    @State private var pendingAutoDownloadPolicyChanged = false
    @State private var selectedGlobalCategory: GlobalSettingsCategory? = .playback
    @AppStorage(DownloadInboxCompletionPolicy.userDefaultsKey) private var removeInboxAfterSuccessfulDownload = false
    @State private var showCreatePlaylistFromSettings = false
    @State private var showDeleteAllDataConfirmation = false
    @State private var isDeletingAllData = false
    @State private var isPreparingBackup = false
    @State private var isExportingBackup = false
    @State private var backupDocument: RestorableLibraryBackupDocument?
    @State private var backupPackageURL: URL?
    @State private var backupExportError: String?
    @State private var showBackupExportError = false
    @State private var isImportingRestore = false
    @State private var isValidatingRestore = false
    @State private var stagedRestoreBackup: RestorableLibraryBackupArchive.StagedBackup?
    @State private var showRestoreConfirmation = false
    @State private var restoreBackupError: String?
    @State private var showRestoreBackupError = false
    @State private var restoreScheduledMessage: String?
    @State private var deleteAllDataResult: DeleteAllDataResult?
    @State private var deleteAllDataError: String?
    @State private var isRetryingDeleteSync = false
    @State private var didSaveSuggestedChapterRule = false
    @StateObject private var podcastYearShareCoordinator = PodcastYearShareCoordinator()

    @Query(filter: defaultSettingsFilter) private var defaultSettings: [PodcastSettings]
    @Query(sort: \Podcast.title) private var podcasts: [Podcast]
    @Query(sort: [SortDescriptor(\Playlist.sortIndex, order: .forward), SortDescriptor(\Playlist.title, order: .forward)]) private var playlists: [Playlist]

    init(
        podcastID: PersistentIdentifier?,
        modelContainer: ModelContainer,
        embedInNavigationStack: Bool = false,
        destination: SettingsDestination = .main,
        chapterRuleSuggestion: ChapterSkipRuleSuggestion? = nil,
        onOpenAllSettings: (() -> Void)? = nil,
        onDone: (() -> Void)? = nil
    ) {
        self.podcastID = podcastID
        self.embedInNavigationStack = embedInNavigationStack
        self.destination = destination
        self.chapterRuleSuggestion = chapterRuleSuggestion
        self.onOpenAllSettings = onOpenAllSettings
        self.onDone = onDone
        _ = modelContainer
        self._useCustomSettings = State(initialValue: false)
    }

    init(
        podcast: Podcast?,
        modelContainer: ModelContainer,
        embedInNavigationStack: Bool = false,
        destination: SettingsDestination = .main,
        chapterRuleSuggestion: ChapterSkipRuleSuggestion? = nil,
        onOpenAllSettings: (() -> Void)? = nil,
        onDone: (() -> Void)? = nil
    ) {
        self.podcastID = podcast?.persistentModelID
        self.embedInNavigationStack = embedInNavigationStack
        self.destination = destination
        self.chapterRuleSuggestion = chapterRuleSuggestion
        self.onOpenAllSettings = onOpenAllSettings
        self.onDone = onDone
        _ = modelContainer
        self._useCustomSettings = State(initialValue: podcast?.settings?.isEnabled == true)
    }

    private var podcast: Podcast? {
        guard let podcastID else { return nil }
        return context.existingModel(for: podcastID)
    }

    private var supportsAlternateAppIcons: Bool {
#if canImport(UIKit)
        UIApplication.shared.supportsAlternateIcons
#else
        false
#endif
    }

    private var globalSettings: PodcastSettings? {
        defaultSettings.first ?? preparedGlobalSettings
    }

    private var activeCustomSettings: PodcastSettings? {
        guard let podcast, podcast.settings?.isEnabled == true else { return nil }
        return podcast.settings
    }

    private var effectiveSettings: PodcastSettings? {
        activeCustomSettings ?? globalSettings
    }

    private var resolvedSettingsSource: SettingsSource {
        if podcast == nil {
            return .global
        }
        return activeCustomSettings == nil ? .global : .podcast
    }

    private var isPodcastCustomSettingsActive: Bool {
        podcast != nil && activeCustomSettings != nil
    }

    private var podcastSupportsLiveItems: Bool {
        podcast?.optionalTags?.liveItem?.isEmpty == false
    }

    private var showLivePodcastsEnabled: Bool {
        globalSettings?.showLivePodcasts != false
    }

    private var podcastsUsingCustomSettings: [Podcast] {
        podcasts.filter { $0.settings?.isEnabled == true }
    }

    private var podcastsUsingGlobalSettings: [Podcast] {
        podcasts.filter { $0.settings?.isEnabled != true }
    }

    private var manualPlaylists: [Playlist] {
        Playlist.manualVisibleSorted(playlists)
    }

    private var globalSettingsCategories: [GlobalSettingsCategory] {
        GlobalSettingsCategory.allCases
    }

    private var currentPlaybackPodcastWithCustomSettings: Podcast? {
        guard podcast == nil,
              destination == .main,
              let currentPodcast = player.currentEpisode?.podcast,
              currentPodcast.settings?.isEnabled == true else {
            return nil
        }
        return currentPodcast
    }

    private var viewIdentity: String {
        let destinationPrefix = destination.rawValue
        if let podcastID {
            return "\(destinationPrefix)-podcast-settings-\(String(describing: podcastID))"
        }
        return "\(destinationPrefix)-global-settings"
    }

    var body: some View {
        Group {
            if embedInNavigationStack {
                if PlatformSupport.usesDesktopLayout && podcast == nil && destination == .main {
                    settingsContent
                        .id(viewIdentity)
                } else {
                    NavigationStack {
                        settingsContent
                            .id(viewIdentity)
                            // Has to sit inside the stack to reach its bar.
                            .toolbar {
                                if let onDone {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("Done", action: onDone)
                                            .keyboardShortcut(.cancelAction)
                                    }
                                }
                            }
                    }
                }
            } else {
                settingsContent
                    .id(viewIdentity)
            }
        }
        .tint(.accent)
        .onChange(of: showCarPlayEpisodeDuration) { _, _ in
            UpNextVisualDesignPreference.notifyCarPlayEpisodeDurationDidChange()
        }
        .task {
            do {
                try await PodcastSettingsModelActor(modelContainer: context.container).ensureStandardSettingsExists()
                preparedGlobalSettings = nil
            } catch {
                settingsInitializationFailed = true
                settingsSaveError = error.localizedDescription
                CrashBreadcrumbs.shared.record("standard_settings_initialization_failed", details: error.localizedDescription)
            }
            useCustomSettings = podcast?.settings?.isEnabled == true
        }
        .task(id: podcastID) {
            guard let feed = podcast?.feed else {
                advertisementDetectionEnabled = false
                return
            }
            advertisementDetectionEnabled = await PodcastSettingsModelActor(
                modelContainer: context.container
            ).getAdvertisementDetectionEnabled(for: feed)
        }
        .alert("Couldn’t Save Settings", isPresented: Binding(
            get: { settingsSaveError != nil },
            set: { if $0 == false { settingsSaveError = nil } }
        )) {
            Button("Retry") { retrySettingsSave() }
            Button(role: .cancel) { settingsSaveError = nil }
        } message: {
            Text(settingsSaveError ?? String(localized: "Please try again."))
        }
        .alert("Unable to Enable Sideloading", isPresented: $showSideloadingAlert) {
        } message: {
            Text(sideloadingAlertMessage ?? String(localized: "Please try again."))
        }
        .onDisappear {
            applyAutomaticDownloadPolicyIfNeededOnClose()
        }
        .task {
            await refreshTranscriptLineCount()
        }
        .confirmationDialog(
            "Delete all transcript lines?",
            isPresented: $showDeleteTranscriptLinesConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All Transcript Lines", role: .destructive) {
                deleteAllTranscriptLines()
            }
            Button(role: .cancel) {}
        } message: {
            Text("This removes stored transcript text from the database. Episode audio files and transcription history records are kept.")
        }
        .sheet(isPresented: $showOnboarding) {
            OnboardingView()
        }
        .sheet(item: $podcastYearShareCoordinator.sheetRequest) { request in
            PodcastYearShareSheet(request: request)
        }
        .sheet(isPresented: $showPodcastYearDebugShareGallery) {
            NavigationStack {
                StatisticsView(
                    initialPeriod: .year,
                    initialPeriodStart: podcastYearDebugShareGalleryStart,
                    presentShareGalleryOnAppear: true
                )
            }
        }
        .alert("No Podcast Year Available", isPresented: $showPodcastYearDebugUnavailableAlert) {
        } message: {
            Text(podcastYearDebugUnavailableMessage)
        }
        .alert("Unable to Change App Icon", isPresented: $showAppIconError) {
        } message: {
            Text(appIconErrorMessage ?? String(localized: "Please try again."))
        }
    }

    @ViewBuilder
    private var settingsContent: some View {
        if destination == .help {
            SettingsHelpView()
        } else if let effectiveSettings, let globalSettings {
            if destination == .suggestedChapterRule {
                suggestedChapterRuleSettings(effectiveSettings: effectiveSettings)
            } else if destination == .playback {
                playbackSettingsList(
                    effectiveSettings: effectiveSettings,
                    globalSettings: globalSettings
                )
            } else if podcast == nil {
                globalSettingsRoot(
                    effectiveSettings: effectiveSettings,
                    globalSettings: globalSettings
                )
            } else {
                podcastSettingsList(settings: effectiveSettings)
            }
        } else {
            List {
                Section {
                    ProgressView("Loading settings…")
                }
            }
            .navigationTitle(podcast == nil ? "Settings" : "Podcast Settings")
        }
    }

    @ViewBuilder
    private func suggestedChapterRuleSettings(effectiveSettings: PodcastSettings) -> some View {
        if let podcast, let feed = podcast.feed,
           let suggestion = chapterRuleSuggestion,
           suggestion.podcastKey == ChapterSkipRecognition.podcastKey(for: feed) {
            if didSaveSuggestedChapterRule {
                ChapterRuleSettingsDetailView(
                    settingsID: (podcast.settings ?? effectiveSettings).persistentModelID,
                    isEditable: podcast.settings?.isEnabled == true,
                    source: resolvedSettingsSource,
                    readOnlyMessage: nil,
                    onChange: saveAndNotify
                )
            } else {
                ChapterSkipRuleSuggestionReviewView(
                    suggestion: suggestion,
                    podcastTitle: podcast.title,
                    customSettingsEnabled: isPodcastCustomSettingsActive,
                    existingRules: effectiveSettings.autoSkipKeywords,
                    onSave: saveSuggestedChapterRule
                )
            }
        } else {
            ContentUnavailableView(
                "Suggestion Unavailable",
                systemImage: "text.badge.xmark",
                description: Text("Open this podcast's settings to manage its chapter skip rules.")
            )
        }
    }

    /// This is the only path from a local observation to CloudKit-synced
    /// settings. Opening the tip or editing its draft never writes a rule.
    private func saveSuggestedChapterRule(keyword: String, matchStyle: Operator) -> Bool {
        guard let podcast, let feed = podcast.feed,
              let suggestion = chapterRuleSuggestion,
              suggestion.podcastKey == ChapterSkipRecognition.podcastKey(for: feed) else {
            return false
        }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return false }

        do {
            try enableCustomSettings(for: podcast, in: context)
            guard let settings = podcast.settings else { return false }
            if settings.autoSkipKeywords.contains(where: {
                $0.keyWord?.caseInsensitiveCompare(trimmed) == .orderedSame
                    && $0.keyOperator == matchStyle
            }) == false {
                settings.autoSkipKeywords.append(skipKey(keyWord: trimmed, keyOperator: matchStyle))
            }
            try context.commitChangesIfNeeded()
            useCustomSettings = true
            settingsSaveError = nil
            publishPortableSettings()
            postSettingsDidChange()
            ChapterSkipRecognition.shared.complete(suggestion)
            didSaveSuggestedChapterRule = true
            return true
        } catch {
            settingsSaveError = error.localizedDescription
            return false
        }
    }

    private func playbackSettingsList(
        effectiveSettings: PodcastSettings,
        globalSettings: PodcastSettings
    ) -> some View {
        Form {
            if podcast != nil {
                contextSection
            }

            focusedPlaybackSection(settings: effectiveSettings)
            appControlsSection(settings: globalSettings)

            Section {
                if let onOpenAllSettings {
                    Button(action: onOpenAllSettings) {
                        Label("All Settings", systemImage: "gearshape")
                    }
                } else {
#if os(iOS)
                    if embedInNavigationStack {
                        Button {
                            openSettings(.global)
                        } label: {
                            Label("All Settings", systemImage: "gearshape")
                        }
                    } else {
                        NavigationLink {
                            GlobalPodcastSettingsScreen()
                        } label: {
                            Label("All Settings", systemImage: "gearshape")
                        }
                    }
#else
                    NavigationLink {
                        GlobalPodcastSettingsScreen()
                    } label: {
                        Label("All Settings", systemImage: "gearshape")
                    }
#endif
                }
            } footer: {
                Text("Open all settings for queue behavior, podcasts, transcriptions, appearance, integrations, and storage.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Playback Settings")
        .platformInlineNavigationTitle()
    }

    private func podcastSpecificSettingsShortcutSection(podcast: Podcast) -> some View {
        Section {
            NavigationLink {
                PodcastSpecificSettingsScreen(podcastID: podcast.persistentModelID)
            } label: {
                PodcastSettingsNavigationRow(podcast: podcast)
            }
        } header: {
            Text("Podcast Settings")
        } footer: {
            Text("This show uses podcast-specific settings. Open them to review the full set of overrides.")
        }
    }

    @ViewBuilder
    private func focusedPlaybackSection(settings: PodcastSettings) -> some View {
        audioSpeedSettingsSection(settings: settings)

        Section("Skip Controls") {
            skipDurationPickers(settings: settings)
        }

        if podcast != nil, isPodcastCustomSettingsActive {
            Section("Automatic Episode Skips") {
                automaticEpisodeSkipRows(settings: settings)
            }
        }

        Section("Episode Handling") {
            NavigationLink {
                ChapterRuleSettingsDetailView(
                    settingsID: settings.persistentModelID,
                    isEditable: podcast == nil || isPodcastCustomSettingsActive,
                    source: resolvedSettingsSource,
                    readOnlyMessage: isPodcastCustomSettingsActive || podcast == nil
                        ? nil
                        : String(localized: "These chapter rules currently come from the global defaults. Open this podcast's full settings to enable custom settings."),
                    onChange: saveAndNotify
                )
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Chapter Skip Rules"),
                    summary: settings.autoSkipKeywords.settingsSummary,
                    detail: String(localized: "Manage rules that automatically skip matching chapters."),
                    systemImage: "text.line.first.and.arrowtriangle.forward",
                    source: podcast == nil ? nil : resolvedSettingsSource
                )
            }
        }

        podcastAdvertisementDetectionSection()

        AutoDownloadEpisodeFilterEditor(settings: settings) {
            saveAndNotify(autoDownloadPolicyChanged: true)
        }
    }

    private func globalSettingsRoot(
        effectiveSettings: PodcastSettings,
        globalSettings: PodcastSettings
    ) -> some View {
        Group {
            if PlatformSupport.usesDesktopLayout {
                NavigationSplitView {
                    List(globalSettingsCategories, selection: $selectedGlobalCategory) { category in
                        Label(category.title, systemImage: category.systemImage)
                            .tag(category)
                    }
                    .listStyle(.sidebar)
                    .navigationTitle("Settings")
                    .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 260)
                } detail: {
                    NavigationStack {
                        globalCategoryList(
                            selectedGlobalCategory ?? .playback,
                            effectiveSettings: effectiveSettings,
                            globalSettings: globalSettings
                        )
                    }
                }
            } else {
                List {
                    if let currentPlaybackPodcastWithCustomSettings {
                        podcastSpecificSettingsShortcutSection(podcast: currentPlaybackPodcastWithCustomSettings)
                    }

                    Section {
                        ForEach(globalSettingsCategories) { category in
                            NavigationLink(value: category) {
                                GlobalSettingsCategoryRow(category: category)
                            }
                        }
                    } footer: {
                        Text("Podcast-specific choices can be managed from Podcasts.")
                    }
                }
                .navigationTitle("Settings")
                .platformInlineNavigationTitle()
                .navigationDestination(for: GlobalSettingsCategory.self) { category in
                    globalCategoryList(
                        category,
                        effectiveSettings: effectiveSettings,
                        globalSettings: globalSettings
                    )
                }
            }
        }
    }

    private func podcastSettingsList(settings: PodcastSettings) -> some View {
        Form {
            contextSection
            scopeSection

            audioSpeedSettingsSection(settings: settings)

            if let podcast,
               (podcast.feed?.isLikelyPrivatePodcastURL == true
                || podcast.metaData?.credentialState == .needsLogin
                || podcast.metaData?.accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)) != nil
                    && podcast.metaData?.accessKindRawValue != PodcastAccessKind.publicFeed.rawValue) {
                PodcastAccessSettingsSection(podcast: podcast)
            }

            if isPodcastCustomSettingsActive {
                Section("Network Tracking Protection") {
                    Toggle(
                        "Reduce tracking in network requests",
                        isOn: Binding(
                            get: { settings.networkTrackingProtectionEnabled ?? networkTrackingProtectionEnabled },
                            set: { settings.networkTrackingProtectionEnabled = $0; saveAndNotify() }
                        )
                    )
                    Text("Removes recognized tracking parameters from new feed refresh and audio download requests for this podcast. Some servers can still identify requests. A few podcasts may need the original link.")
                        .font(.caption)
                    Text("Active playback and downloads may continue using their current request. Resuming or retrying a download uses this setting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                podcastCustomizationSection(settings: settings)
            }
            podcastLiveNotificationsSection(settings: settings)
            globalSettingsShortcutSection
        }
        .formStyle(.grouped)
        .navigationTitle("Podcast Settings")
        .platformInlineNavigationTitle()
    }

    private func globalCategoryList(
        _ category: GlobalSettingsCategory,
        effectiveSettings: PodcastSettings,
        globalSettings: PodcastSettings
    ) -> some View {
        Form {
            if PlatformSupport.usesDesktopLayout,
               let currentPlaybackPodcastWithCustomSettings {
                podcastSpecificSettingsShortcutSection(podcast: currentPlaybackPodcastWithCustomSettings)
            }

            globalCategorySections(
                category,
                effectiveSettings: effectiveSettings,
                globalSettings: globalSettings,
                onCreatePlaylist: { showCreatePlaylistFromSettings = true }
            )
        }
        .formStyle(.grouped)
        .navigationTitle(category.title)
        .platformInlineNavigationTitle()
        // Present from the stable Form. Section modifiers inside a Form can
        // lose their presentation anchor during SwiftUI reconciliation.
        .sheet(isPresented: $showCreatePlaylistFromSettings) {
            NewPlaylistSheet { draft in
                try PlaylistLibrary.create(
                    name: draft.name,
                    symbolName: draft.symbolName,
                    kind: draft.kind,
                    smartFilter: draft.smartFilter,
                    in: context
                )
            }
        }
    }

    @ViewBuilder
    private func globalCategorySections(
        _ category: GlobalSettingsCategory,
        effectiveSettings: PodcastSettings,
        globalSettings: PodcastSettings,
        onCreatePlaylist: @escaping () -> Void = {}
    ) -> some View {
        switch category {
        case .playback:
            globalPlaybackSections(settings: effectiveSettings)
            appControlsSection(settings: globalSettings)
        case .podcasts:
            podcastManagementSection
            globalPodcastBehaviorSections(settings: effectiveSettings)
            liveNotificationsSection(settings: globalSettings, isGlobal: true)
        case .playlists:
            PlaylistsSettingsSections(onCreatePlaylist: onCreatePlaylist)
        case .transcriptions:
            transcriptionSection(settings: globalSettings)
        case .appearance:
            appearanceSection
        case .integrations:
            integrationsSection
            externalIntegrationsSection
        case .privacy:
            networkPrivacySection
        case .dataAndStorage:
            sideloadingSection
            maintenanceSection
            deleteAllDataSection
#if DEBUG
            developmentSection
#endif
#if DEBUG
        case .refreshHistory:
            refreshHistorySection
#endif
        case .helpAndAbout:
            helpSection
#if DEBUG
            debugSection
#endif
            aboutSection
        }
    }

    @ViewBuilder
    private var networkPrivacySection: some View {
        Section("Network Tracking Protection") {
            Toggle(
                "Reduce tracking in network requests",
                isOn: Binding(
                    get: { networkTrackingProtectionEnabled },
                    set: { enabled in
                        networkTrackingProtectionEnabled = enabled
                        WatchSyncCoordinator.refreshSoon(force: true)
                    }
                )
            )
            Text("Removes recognized tracking parameters before connecting. Some servers can still identify requests. A few podcasts may need the original link.")
                .font(.caption)
            Text("Changing this setting affects newly created requests. Active playback and downloads may continue using their current request.")
                .font(.caption)
                .foregroundStyle(.secondary)
            let counts = PodcastNetworkPrivacyPolicy.diagnosticCounts().filter { $0.value > 0 }
            if counts.isEmpty == false {
                Text(counts.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " · "))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Local network privacy request counts")
            }
        }
#if os(iOS) || os(macOS) || os(visionOS)
        Section("Local Search") {
            Toggle("Show my library in Spotlight", isOn: $localSpotlightIndexingEnabled)
            Text("Indexes podcast names and downloaded episode titles on this device. Private feeds and transcript contents are excluded. Spotlight indexing runs only while this setting is enabled.")
                .font(.caption)
        }
#endif
    }

    private var contextSection: some View {
        Section {
            if let podcast {
                HStack(spacing: 14) {
                    CoverImageView(
                        podcast: podcast,
                        cornerRadius: GroupedListRowStyle.artworkCornerRadius
                    )
                        .frame(width: 56, height: 56)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(podcast.title)
                            .font(.headline)
                            .lineLimit(2)

                        Text(isPodcastCustomSettingsActive ? "Using podcast-specific settings" : "Following Global Defaults")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()
                    SettingsSourceBadge(source: resolvedSettingsSource)
                }

                Text("This screen focuses on what is unique to this podcast. App-wide controls stay grouped under Global Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Global Defaults", systemImage: "slider.horizontal.3")
                        .font(.headline)

                    Text("These values apply across the app unless a podcast is switched to custom settings.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var scopeSection: some View {
        Section("Scope") {
            Toggle(
                isOn: Binding(
                    get: { useCustomSettings },
                    set: { newValue in
                        handleCustomSettingsToggle(newValue)
                    }
                )
            ) {
                SettingsControlLabel(
                    title: "Use podcast-specific settings",
                    detail: useCustomSettings
                        ? "Custom settings override the shared defaults for this podcast."
                        : "Keep this podcast synchronized with the shared defaults."
                )
            }
            .disabled(podcast?.feed == nil)
        }
    }

    private var appearanceSection: some View {
#if canImport(UIKit)
        return Section("Appearance") {
            Toggle(isOn: $simplifiedRowsEnabled) {
                SettingsControlLabel(
                    title: "Simplified Rows",
                    detail: "Show quieter podcast and episode rows without inline episode controls."
                )
            }

            NavigationLink {
                VisualDesignSettingsView()
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Design"),
                    summary: UpNextVisualDesignPreference.displayName(for: ESAVisualStyle(rawValue: visualStyleRawValue) ?? .artwork),
                    detail: String(localized: "Choose how podcast artwork and colors appear across Up Next."),
                    systemImage: "circle.lefthalf.filled"
                )
            }

            Toggle(isOn: $shownoteLinkPreviewsEnabled) {
                SettingsControlLabel(
                    title: "Show link previews in shownotes",
                    detail: "Replace supported social, podcast, and episode links with preview cards."
                )
            }

            Toggle(isOn: $showCarPlayEpisodeDuration) {
                SettingsControlLabel(
                    title: "Show episode duration in CarPlay playlists",
                    detail: "Show each episode's total duration in CarPlay playlist rows when it is known."
                )
            }

            NavigationLink {
                AppIconSelectionView(
                    selectedAppIconID: $selectedAppIconID,
                    isChangingAppIcon: isChangingAppIcon,
                    onSelect: changeAppIcon
                )
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "App Icon"),
                    summary: AlternateAppIcon(id: selectedAppIconID)?.title ?? String(localized: "Classic"),
                    detail: supportsAlternateAppIcons
                        ? String(localized: "Choose the Home Screen icon used for Up Next on this device.")
                        : String(localized: "This device does not support alternate app icons."),
                    systemImage: "app"
                )
            }
            .disabled(isChangingAppIcon || supportsAlternateAppIcons == false)
        }
        .task {
            selectedAppIconID = AlternateAppIcon.currentIdentifier
        }
#elseif os(macOS)
        return Group {
            Section("Appearance") {
                Toggle(isOn: $simplifiedRowsEnabled) {
                    SettingsControlLabel(
                        title: "Simplified Rows",
                        detail: "Show quieter podcast and episode rows without inline episode controls."
                    )
                }

                NavigationLink {
                    VisualDesignSettingsView()
                } label: {
                    SettingsNavigationRow(
                        title: String(localized: "Design"),
                        summary: UpNextVisualDesignPreference.displayName(for: ESAVisualStyle(rawValue: visualStyleRawValue) ?? .artwork),
                        detail: String(localized: "Choose how podcast artwork and colors appear across Up Next."),
                        systemImage: "circle.lefthalf.filled"
                    )
                }

                Toggle(isOn: $shownoteLinkPreviewsEnabled) {
                    SettingsControlLabel(
                        title: "Show link previews in shownotes",
                        detail: "Replace supported social, podcast, and episode links with preview cards."
                    )
                }
            }

            if MacMenuBarPlayerSupport.isAvailable {
                Section("Menu Bar Player") {
                    Toggle(
                        isOn: $isMacMenuBarPlayerEnabled
                    ) {
                        SettingsControlLabel(
                            title: "Show menu bar player",
                            detail: "Keep playback controls and the selected playlist available from the macOS menu bar."
                        )
                    }

                    Text("The menu bar player includes play and pause, skipping, chapter navigation, bookmarks, playback speed, and shortcuts to the player and app windows.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                SettingsControlLabel(
                    title: "Menu bar player unavailable",
                    detail: "The menu bar player is temporarily disabled on this macOS version to prevent a launch loop."
                )
            }
        }
#elseif targetEnvironment(macCatalyst)
        return Section("Desktop Controls") {
            Text("On Mac Catalyst, Up Next exposes the desktop command menus and separate player/settings windows, but Apple doesn’t provide the macOS-only menu bar extra scene API here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
#else
        return EmptyView()
#endif
    }

    private func appliedBehaviorSection(effectiveSettings: PodcastSettings, globalSettings: PodcastSettings) -> some View {
        Section("Applied Right Now") {
            SettingsBehaviorRow(
                title: "Queue placement for new episodes",
                value: effectiveSettings.newEpisodeDestination.settingsLabel,
                detail: "Used when new episodes are processed after refresh.",
                source: resolvedSettingsSource
            )

            SettingsBehaviorRow(
                title: "Playback speed",
                value: effectiveSettings.playbackSpeed.formattedPlaybackSpeed,
                detail: "Loaded when playback starts. Changing speed in the player saves back to this active scope.",
                source: resolvedSettingsSource
            )

            SettingsBehaviorRow(
                title: "Chapter skip rules",
                value: effectiveSettings.autoSkipKeywords.settingsSummary,
                detail: "Applied when chapter data is loaded for an episode. Existing manual chapter choices are not reset automatically.",
                source: resolvedSettingsSource
            )

            SettingsBehaviorRow(
                title: "Continuous playback",
                value: globalSettings.getContinuousPlay.enabledLabel,
                detail: "Checked when an episode finishes to decide whether the next queue item should start.",
                source: .global
            )

            SettingsBehaviorRow(
                title: "In-app scrubbing",
                value: globalSettings.enableInAppSlider.enabledLabel,
                detail: "Controls whether the Now Playing progress slider can be dragged inside the app.",
                source: .global
            )

            SettingsBehaviorRow(
                title: "Skip protection",
                value: globalSettings.enableSkipProtection.enabledLabel,
                detail: "Offers a one-minute undo after a large seek or an episode change.",
                source: .global
            )

#if canImport(UIKit)
            SettingsBehaviorRow(
                title: "Lock screen scrubbing",
                value: globalSettings.enableLockscreenSlider.enabledLabel,
                detail: "Controls the system playback-position command used by the lock screen and remote controls.",
                source: .global
            )
#endif
        }
    }

    @ViewBuilder
    private func globalPlaybackSections(settings: PodcastSettings) -> some View {
        audioSpeedSettingsSection(settings: settings)

        Section("Skip Controls") {
            skipDurationPickers(settings: settings)
        }
    }

    @ViewBuilder
    private func globalPodcastBehaviorSections(settings: PodcastSettings) -> some View {
        Section("Queue") {
            Picker(
                selection: Binding(
                    get: { settings.newEpisodeDestination },
                    set: {
                        settings.newEpisodeDestination = $0
                        saveAndNotify(autoDownloadPolicyChanged: true)
                    }
                )
            ) {
                ForEach(NewEpisodeDestination.allCases, id: \.self) { destination in
                    Text(destination.settingsLabel).tag(destination)
                }
            } label: {
                SettingsControlLabel(
                    title: "New episodes go to",
                    detail: "Inbox keeps episodes out of Up Next. Top and Bottom add them to the selected playlist. Do Nothing leaves them only in the podcast, without notifications or automatic downloads."
                )
            }

            Picker(
                "Default playlist for auto-add",
                selection: playlistSelectionBinding(for: settings)
            ) {
                if manualPlaylists.isEmpty {
                    Text(Playlist.localizedQueueName).tag("")
                }
                ForEach(manualPlaylists) { playlist in
                    Text(playlist.displayTitle).tag(playlist.id.uuidString)
                }
                unresolvedPlaylistTargetOption(for: settings)
            }
            .disabled(settings.playnextPosition == .none)
            unresolvedPlaylistTargetFootnote(for: settings)

            if settings.playnextPosition != .none {
                AutomaticRoutesEditor(
                    settings: settings,
                    playlists: manualPlaylists,
                    onSave: { saveAndNotify(autoDownloadPolicyChanged: true) }
                )
            }
        }

        Section("Inbox") {
            Toggle(
                "Remove downloaded episodes from Inbox",
                isOn: $removeInboxAfterSuccessfulDownload
            )
            Text("When enabled, a fully downloaded and verified episode is dismissed from Inbox. It remains in your library, playlists, and Downloads. This setting applies only on this device and is off by default.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Episode Handling") {
            archiveRetentionRow(settings: settings)

            NavigationLink {
                ChapterRuleSettingsDetailView(
                    settingsID: settings.persistentModelID,
                    isEditable: true,
                    source: .global,
                    readOnlyMessage: nil,
                    onChange: saveAndNotify
                )
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Chapter Skip Rules"),
                    summary: settings.autoSkipKeywords.settingsSummary,
                    detail: String(localized: "Manage the app-wide rules that automatically skip matching chapters."),
                    systemImage: "text.line.first.and.arrowtriangle.forward"
                )
            }
        }
    }

    private func appControlsSection(settings: PodcastSettings) -> some View {
        Section("Player Controls") {
            Toggle(
                isOn: Binding(
                    get: { settings.getContinuousPlay },
                    set: {
                        settings.getContinuousPlay = $0
                        saveAndNotify()
                    }
                )
            ) {
                SettingsControlLabel(
                    title: "Continuous playback",
                    detail: "Automatically start the next queue item when an episode finishes."
                )
            }

            Toggle(
                isOn: Binding(
                    get: { settings.enableInAppSlider },
                    set: {
                        settings.enableInAppSlider = $0
                        saveAndNotify()
                    }
                )
            ) {
                SettingsControlLabel(
                    title: "Now Playing slider",
                    detail: "Allow playback-position scrubbing in the app."
                )
            }

            Toggle(
                isOn: Binding(
                    get: { settings.enableSkipProtection },
                    set: {
                        settings.enableSkipProtection = $0
                        if $0 == false {
                            settings.enableSkipProtectionNotifications = false
                        }
                        saveAndNotify()
                    }
                )
            ) {
                SettingsControlLabel(
                    title: "Skip protection",
                    detail: "Show Undo for one minute after a seek of 90 seconds or more, or after changing episodes."
                )
            }

#if canImport(UIKit)
            if settings.enableSkipProtection {
                Toggle(
                    isOn: Binding(
                        get: { settings.enableSkipProtectionNotifications },
                        set: {
                            settings.enableSkipProtectionNotifications = $0
                            saveAndNotify()
                            if $0 {
                                Task {
                                    await NotificationManager.shared.requestAuthorizationIfUndetermined()
                                }
                            }
                        }
                    )
                ) {
                    SettingsControlLabel(
                        title: "Undo notification",
                        detail: "Also send a local notification with an Undo action. It is removed after one minute."
                    )
                }
            }
#endif

#if canImport(UIKit)
            Toggle(
                isOn: Binding(
                    get: { settings.enableLockscreenSlider },
                    set: {
                        settings.enableLockscreenSlider = $0
                        saveAndNotify()
                    }
                )
            ) {
                SettingsControlLabel(
                    title: "Lock screen slider",
                    detail: "Allow scrubbing through system playback controls."
                )
            }
#endif
        }
    }

    private func transcriptionSection(settings: PodcastSettings) -> some View {
        Section("Transcriptions") {
            if podcast == nil {
                Toggle("Suggest people from episode text", isOn: $onDevicePersonSuggestionsEnabled)
                Text("Manually suggest hosts and guests from show notes or saved transcripts using an on-device language model. You review every suggestion; audio is never analyzed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(
                "Save episode transcriptions",
                isOn: Binding(
                    get: { settings.enableTranscriptions },
                    set: {
                        settings.enableTranscriptions = $0
                        saveAndNotify()
#if canImport(UIKit)
                        // Switching transcriptions on or off decides whether the
                        // background pass stays armed at all.
                        Task {
                            await AppDelegate.scheduleAutomaticTranscriptionProcessingIfNeeded()
                        }
#endif
                    }
                )
            )
        
            if settings.enableTranscriptions == false {
                Button(role: .destructive) {
                    showDeleteTranscriptLinesConfirmation = true
                } label: {
                    Label("Delete Transcript Data", systemImage: "trash")
                }
                .disabled(transcriptLineCount == 0 || isDeletingTranscriptLines)
            }


            NavigationLink {
                DeferredView {
                    TranscriptionSettingsView()
                }
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "On-Device Transcriptions"),
                    summary: settings.transcriptionSummary,
                    detail: String(localized: "Manage automatic on-device transcription, installed speech models, and recent transcription history."),
                    systemImage: "waveform.and.mic"
                )
            }

            Text("When this is off, the app skips feed-linked transcript downloads and automatic on-device transcript creation for every podcast.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func liveNotificationsSection(settings: PodcastSettings, isGlobal: Bool) -> some View {
        Section("Live Notifications") {
            if isGlobal {
                Toggle(
                    "Show Live Podcasts",
                    isOn: Binding(
                        get: { settings.showLivePodcasts },
                        set: { newValue in
                            settings.showLivePodcasts = newValue
                            saveAndNotify()
                            if newValue == false {
                                removePendingLiveNotifications()
                            }
                        }
                    )
                )

                Text("When this is off, live and upcoming broadcasts, companion actions, reminders, and live-specific refresh work are disabled. Normal podcast refresh continues.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(
                isGlobal ? "Allow live event notifications" : "Live event notifications",
                isOn: Binding(
                    get: { settings.enableLiveItemNotifications },
                    set: { newValue in
                        settings.enableLiveItemNotifications = newValue
                        saveAndNotify()

                        if newValue == false {
                            removePendingLiveNotifications()
                        }
                    }
                )
            )

            Text(isGlobal
                 ? "When this is off, no podcast can schedule notifications for podcast:liveItem events."
                 : "When this is off, this podcast will not show the live event notification scheduling button. The global setting can still disable live notifications for every podcast.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func podcastLiveNotificationsSection(settings: PodcastSettings) -> some View {
        Section("Live Notifications") {
            if showLivePodcastsEnabled {
                if podcastSupportsLiveItems {
                    if isPodcastCustomSettingsActive {
                        Toggle(
                            "Live event notifications",
                            isOn: Binding(
                                get: { settings.enableLiveItemNotifications },
                                set: { newValue in
                                    settings.enableLiveItemNotifications = newValue
                                    saveAndNotify()

                                    if newValue == false {
                                        removePendingLiveNotifications()
                                    }
                                }
                            )
                        )

                        Text("When this is off, this podcast will not show the live event notification scheduling button. The global setting can still disable live notifications for every podcast.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Label("Live event information supported", systemImage: "dot.radiowaves.left.and.right")

                        Text("This podcast supports live event information. Enable podcast-specific settings to override the global live notification setting.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Label("Live event information unavailable", systemImage: "info.circle")

                    Text("This podcast currently does not advertise live event information.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Label("Live event information unavailable", systemImage: "info.circle")

                Text("Live podcast discovery is disabled in the global settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func podcastCustomizationSection(settings: PodcastSettings) -> some View {
        Section("Skip Controls") {
            skipDurationPickers(settings: settings)
        }

        Section("Automatic Episode Skips") {
            automaticEpisodeSkipRows(settings: settings)
        }

        Section("Episode Files") {
            archiveRetentionRow(settings: settings)
        }

        Section("Queue") {
            Picker(
                selection: Binding(
                    get: { settings.newEpisodeDestination },
                    set: {
                        settings.newEpisodeDestination = $0
                        saveAndNotify(autoDownloadPolicyChanged: true)
                    }
                )
            ) {
                ForEach(NewEpisodeDestination.allCases, id: \.self) { destination in
                    Text(destination.settingsLabel).tag(destination)
                }
            } label: {
                SettingsControlLabel(
                    title: "New episodes go to",
                    detail: "Inbox keeps episodes out of Up Next. Top and Bottom add them to the selected playlist. Do Nothing leaves them only in the podcast, without notifications or automatic downloads."
                )
            }

            Picker(
                "Default playlist for auto-add",
                selection: playlistSelectionBinding(for: settings)
            ) {
                if manualPlaylists.isEmpty {
                    Text(Playlist.localizedQueueName).tag("")
                }
                ForEach(manualPlaylists) { playlist in
                    Text(playlist.displayTitle).tag(playlist.id.uuidString)
                }
                unresolvedPlaylistTargetOption(for: settings)
            }
            .disabled(settings.playnextPosition == .none)
            unresolvedPlaylistTargetFootnote(for: settings)

            if settings.playnextPosition != .none {
                AutomaticRoutesEditor(
                    settings: settings,
                    playlists: manualPlaylists,
                    onSave: { saveAndNotify(autoDownloadPolicyChanged: true) }
                )
            }
        }

        Section("Automatic Downloads") {
            Toggle(
                "Auto-download unplayed episodes",
                isOn: Binding(
                    get: { settings.autoDownload },
                    set: {
                        settings.autoDownload = $0
                        if $0 {
                            if settings.autoDownloadEpisodeCount < 1 {
                                settings.autoDownloadEpisodeCount = 1
                            }
                            if settings.autoDownloadIncludesArchivedEpisodes == false {
                                settings.autoDownloadIncludesArchivedEpisodes = true
                            }
                            if settings.playnextPosition == .none {
                                settings.newEpisodeDestination = .bottom
                            }
                            if PodcastPlaylistTargetResolver.hasOwnTarget(settings) == false {
                                settings.chooseDefaultPlaylist(
                                    resolvedPlaylistID(for: settings).flatMap { id in
                                        manualPlaylists.first { $0.id == id }
                                    }
                                )
                            }
                        }
                        saveAndNotify(autoDownloadPolicyChanged: true)
                    }
                )
            )

            if settings.autoDownload {
                Stepper(
                    value: Binding(
                        get: { max(settings.autoDownloadEpisodeCount, 1) },
                        set: {
                            settings.autoDownloadEpisodeCount = max($0, 1)
                            saveAndNotify(autoDownloadPolicyChanged: true)
                        }
                    ),
                    in: 1...50,
                    step: 1
                ) {
                    LabeledContent("Keep available") {
                        Text("\(max(settings.autoDownloadEpisodeCount, 1))")
                            .monospacedDigit()
                    }
                }

                Picker(
                    "Selection",
                    selection: Binding(
                        get: { settings.autoDownloadSelection },
                        set: {
                            settings.autoDownloadSelection = $0
                            saveAndNotify(autoDownloadPolicyChanged: true)
                        }
                    )
                ) {
                    ForEach(AutoDownloadSelection.allCases, id: \.self) { selection in
                        Text(selection.settingsLabel).tag(selection)
                    }
                }

                Picker(
                    "Network",
                    selection: Binding(
                        get: { settings.autoDownloadNetworkMode },
                        set: {
                            settings.autoDownloadNetworkMode = $0
                            saveAndNotify(autoDownloadPolicyChanged: true)
                        }
                    )
                ) {
                    ForEach(AutoDownloadNetworkMode.allCases, id: \.self) { mode in
                        Text(mode.settingsLabel).tag(mode)
                    }
                }

                Toggle(
                    "Include back catalog episodes",
                    isOn: Binding(
                        get: { settings.autoDownloadIncludesArchivedEpisodes },
                        set: {
                            settings.autoDownloadIncludesArchivedEpisodes = $0
                            saveAndNotify(autoDownloadPolicyChanged: true)
                        }
                    )
                )

                AutoDownloadEpisodeFilterEditor(settings: settings) {
                    saveAndNotify(autoDownloadPolicyChanged: true)
                }
            }

            Text("Keeps only the selected oldest or newest unplayed episodes for this podcast downloaded on device. Optionally includes back catalog episodes from initial imports.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Chapter Rules") {
            NavigationLink {
                ChapterRuleSettingsDetailView(
                    settingsID: settings.persistentModelID,
                    isEditable: isPodcastCustomSettingsActive,
                    source: resolvedSettingsSource,
                    readOnlyMessage: isPodcastCustomSettingsActive ? nil : String(localized: "These chapter rules currently come from the global defaults. Switch this podcast to Custom to edit them just for this show."),
                    onChange: saveAndNotify
                )
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Chapter Skip Rules"),
                    summary: settings.autoSkipKeywords.settingsSummary,
                    detail: isPodcastCustomSettingsActive
                        ? String(localized: "Manage the chapter rules for this podcast.")
                        : String(localized: "Showing the global chapter rules currently applied to this podcast."),
                    systemImage: "text.line.first.and.arrowtriangle.forward",
                    source: resolvedSettingsSource
                )
            }
        }

        podcastAdvertisementDetectionSection()
    }

    @ViewBuilder
    private func podcastAdvertisementDetectionSection() -> some View {
        if podcast != nil {
            Section("Advertisement Detection") {
                Toggle(
                    "Detect advertisements",
                    isOn: Binding(
                        get: { advertisementDetectionEnabled },
                        set: { setPodcastAdvertisementDetectionEnabled($0) }
                    )
                )
                Text("When enabled, Up Next listens through downloaded episodes of this podcast on this device and adds the ad breaks it finds as chapters. Needs Apple Intelligence, can make mistakes, and doesn't skip anything by itself.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func setPodcastAdvertisementDetectionEnabled(_ enabled: Bool) {
        guard let feed = podcast?.feed else { return }
        let previous = advertisementDetectionEnabled
        advertisementDetectionEnabled = enabled
        Task {
            let saved = await PodcastSettingsModelActor(modelContainer: context.container)
                .setAdvertisementDetectionEnabled(for: feed, to: enabled)
            await MainActor.run {
                if saved == false {
                    advertisementDetectionEnabled = previous
                } else {
                    postSettingsDidChange()
                }
            }
        }
    }

    private func audioSpeedSettingsSection(settings: PodcastSettings) -> some View {
        AudioSpeedSettingsSection(
            settings: settings,
            inheritedSettings: podcast == nil ? nil : globalSettings,
            scope: audioSpeedSettingsScope,
            isEditable: podcast == nil || isPodcastCustomSettingsActive,
            onChange: saveAndNotify,
            onResetToDefault: podcast == nil ? nil : {
                resetAudioSpeedSettings(settings: settings)
            },
            onEnableOverride: podcast == nil ? nil : {
                handleCustomSettingsToggle(true)
            }
        )
    }

    private var audioSpeedSettingsScope: AudioSpeedSettingsScope {
        guard podcast != nil else { return .appDefaults }
        return isPodcastCustomSettingsActive ? .podcastOverride : .podcastInherited
    }

    private func resetAudioSpeedSettings(settings: PodcastSettings) {
        guard let globalSettings else { return }
        AudioSpeedSettingsSnapshot(settings: globalSettings).applying(to: settings)
        saveAndNotify()
    }

    private var sideloadingSection: some View {
        Section("Sideloading") {
            Toggle(isOn: Binding(
                get: { sideloadingEnabled },
                set: { newValue in
                    handleSideloadingToggleChange(newValue)
                }
            )) {
                Label("Enable Sideloading", systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(isApplyingSideloadingChange)

            Text("When enabled, the app watches the iCloud Drive > Up Next root and imports audio files from there when you open the iCloud Drive view. Turning it off stops discovery, but keeps existing sideloaded items in the database.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Text("Supported formats include MP3, AAC, M4A, M4B, WAV, CAF, AIFF, and any other audio type AVFoundation can open.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if isApplyingSideloadingChange {
                ProgressView("Setting up the iCloud folder...")
            }
        }
    }

    @ViewBuilder
    private func automaticEpisodeSkipRows(settings: PodcastSettings) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(settings.introSkipSummary)
                    .monospacedDigit()

                Stepper(
                    "",
                    value: Binding(
                        get: { settings.introSkipSecondsClamped },
                        set: {
                            settings.cutFront = Float($0)
                            saveAndNotify()
                        }
                    ),
                    in: 0...3_600,
                    step: 1
                )
                .labelsHidden()
            }
        } label: {
            SettingsControlLabel(
                title: "Skip at beginning",
                detail: "Start new episodes after this many seconds to bypass recurring intros."
            )
        }

        LabeledContent {
            HStack(spacing: 8) {
                Text(settings.outroSkipSummary)
                    .monospacedDigit()

                Stepper(
                    "",
                    value: Binding(
                        get: { settings.outroSkipSecondsClamped },
                        set: {
                            settings.cutEnd = Float($0)
                            saveAndNotify()
                        }
                    ),
                    in: 0...3_600,
                    step: 1
                )
                .labelsHidden()
            }
        } label: {
            SettingsControlLabel(
                title: "Skip at end",
                detail: "Finish episodes this many seconds early to bypass recurring outros."
            )
        }

        Text("Each value is saved separately for this podcast. Set either value to 0 to disable that skip.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func archiveRetentionRow(settings: PodcastSettings) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(settings.archiveRetentionSummary)

                Stepper(
                    "",
                    value: Binding(
                        get: { settings.archiveFileRetentionDaysClamped },
                        set: {
                            settings.archiveFileRetentionDays = $0
                            saveAndNotify()
                        }
                    ),
                    in: 0...180,
                    step: 1
                )
                .labelsHidden()
            }
        } label: {
            SettingsControlLabel(
                title: "Archive file retention",
                detail: "Choose how long downloaded files remain after an episode is archived."
            )
        }
    }

    @ViewBuilder
    private func skipDurationPickers(settings: PodcastSettings) -> some View {
        Picker(
            "Skip back seconds",
            selection: Binding(
                get: { settings.skipBack },
                set: {
                    settings.skipBack = $0
                    saveAndNotify()
                }
            )
        ) {
            ForEach(SkipSteps.allCases, id: \.self) { step in
                Label(step.settingsLabel, systemImage: step.triangleBackString).tag(step)
            }
        }

        Picker(
            "Skip forward seconds",
            selection: Binding(
                get: { settings.skipForward },
                set: {
                    settings.skipForward = $0
                    saveAndNotify()
                }
            )
        ) {
            ForEach(SkipSteps.allCases, id: \.self) { step in
                Label(step.settingsLabel, systemImage: step.triangleForwardString).tag(step)
            }
        }

        Text("These durations are used by the app player, shortcuts, and any external controls set to seconds.")
            .font(.caption)
            .foregroundStyle(.secondary)

#if canImport(UIKit)
        Divider()

        Text("Lock Screen, Control Center & CarPlay")
            .font(.subheadline.weight(.semibold))

        Picker(
            "Back button",
            selection: Binding(
                get: { settings.skipBackBehavior },
                set: {
                    settings.skipBackBehavior = $0
                    saveAndNotify()
                }
            )
        ) {
            ForEach(SkipButtonBehavior.allCases, id: \.self) { behavior in
                Text(behavior.settingsLabel).tag(behavior)
            }
        }

        Picker(
            "Forward button",
            selection: Binding(
                get: { settings.skipForwardBehavior },
                set: {
                    settings.skipForwardBehavior = $0
                    saveAndNotify()
                }
            )
        ) {
            ForEach(SkipButtonBehavior.allCases, id: \.self) { behavior in
                Text(behavior.settingsLabel).tag(behavior)
            }
        }

        Text("Forward and Back are independent. Chapter mode advertises the matching previous/next chapter command only when the playing episode has chapters; otherwise that command safely falls back to the selected seconds. These choices apply to Lock Screen, Control Center, CarPlay, media keys, and compatible headphone commands, while the in-app buttons remain time skips.")
            .font(.caption)
            .foregroundStyle(.secondary)
#endif
    }

    private var globalSettingsShortcutSection: some View {
        Section("Global Settings") {
#if os(iOS)
            if embedInNavigationStack {
                Button {
                    openSettings(.global)
                } label: {
                    SettingsNavigationRow(
                        title: String(localized: "Open Global Settings"),
                        summary: String(localized: "App controls, transcriptions, notifications, storage, and podcast override management."),
                        detail: String(localized: "Use the global settings screen for anything that should affect the whole app instead of just this one podcast."),
                        systemImage: "globe"
                    )
                }
            } else {
                NavigationLink {
                    GlobalPodcastSettingsScreen()
                } label: {
                    globalSettingsShortcutRow
                }
            }
#else
            NavigationLink {
                GlobalPodcastSettingsScreen()
            } label: {
                globalSettingsShortcutRow
            }
#endif
        }
    }

    private var globalSettingsShortcutRow: some View {
        SettingsNavigationRow(
            title: String(localized: "Open Global Settings"),
            summary: String(localized: "App controls, transcriptions, notifications, storage, and podcast override management."),
            detail: String(localized: "Use the global settings screen for anything that should affect the whole app instead of just this one podcast."),
            systemImage: "globe"
        )
    }

    private var podcastManagementSection: some View {
        Section("Podcasts") {
            NavigationLink {
                PodcastOverridesManagementView(modelContainer: context.container)
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Podcast Overrides"),
                    summary: String(localized: "\(podcastsUsingCustomSettings.count) custom, \(podcastsUsingGlobalSettings.count) following global defaults"),
                    detail: String(localized: "See which podcasts have their own settings and enable custom settings for more shows."),
                    systemImage: "music.note.list"
                )
            }
        }
    }

    /// Optional connections to services outside Apple's ecosystem (#551).
    private var externalIntegrationsSection: some View {
        Section {
            NavigationLink {
                GPodderSettingsView()
            } label: {
                SettingsNavigationRow(
                    title: "gpodder.net Sync",
                    summary: String(localized: "Optional sync with other podcast apps"),
                    detail: String(localized: "Share public subscriptions and playback progress with a gpodder.net-compatible server."),
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
        } header: {
            Text("External Services")
        } footer: {
            Text("Optional connections to services outside Up Next. Nothing is shared until you turn a service on.")
        }
    }

    private var integrationsSection: some View {
        Section("Integrations") {
#if os(macOS)
            NavigationLink {
                IPodSyncView()
            } label: {
                SettingsControlLabel(
                    title: "iPod Sync",
                    detail: "Copy episodes to an iPod connected with a cable."
                )
            }
#endif
#if os(iOS)
            Toggle(isOn: Binding(
                get: { CarPlayArtworkSettings.showArtwork },
                set: { CarPlayArtworkSettings.setShowArtwork($0) }
            )) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Show artwork in CarPlay")
                    Text("Turn off artwork if it causes instability. Playback and navigation remain available. The change applies when CarPlay refreshes or reconnects.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
#endif
            Button {
#if canImport(UIKit)
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
#else
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                    openURL(url)
                }
#endif
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Notifications"),
                    summary: String(localized: "Open iOS Settings"),
                    detail: String(localized: "Jump straight to the system Settings app to manage notification permissions and delivery."),
                    systemImage: "bell.badge"
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SiriShortcutsGuideView()
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Siri & Shortcuts"),
                    summary: String(localized: "Voice commands and automation actions"),
                    detail: String(localized: "See the podcast controls and automation actions currently available in Up Next."),
                    systemImage: "waveform.and.mic"
                )
            }

            NavigationLink {
                PremiumPodcastAccountsView()
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Premium Podcasts"),
                    summary: String(localized: "Private RSS and connected accounts"),
                    detail: String(localized: "Manage private-feed access and see which providers support account linking."),
                    systemImage: "lock.shield"
                )
            }
        }
    }

    private var maintenanceSection: some View {
        Section("Maintenance") {
            NavigationLink {
                CloudSyncStatusDetailView(modelContainer: context.container)
            } label: {
                SettingsNavigationRow(
                    title: "iCloud Sync",
                    summary: StoreSplitLaunchHealth.shouldOfferLegacyRecovery
                        && StoreDevelopmentConfiguration.legacyCloudSyncEnabled
                        && StoreDevelopmentConfiguration.userStateCloudSyncEnabled
                        && StoreDevelopmentConfiguration.legacyCloudMirrorQuarantined == false
                        ? String(localized: "Legacy sync recovery available")
                        : String(localized: "Database status and progress"),
                    detail: String(localized: "Review per-store sync status and capture a local support report."),
                    systemImage: "icloud"
                )
            }

            NavigationLink {
                StorageManagementView(modelContainer: context.container)
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Storage Management"),
                    summary: String(localized: "Downloaded files and local cache"),
                    detail: String(localized: "Review what is stored on device and clean up space when needed."),
                    systemImage: "externaldrive"
                )
            }


            Button {
                rebuildAnalytics()
            } label: {
                SettingsNavigationRow(
                    title: isRebuildingAnalytics ? String(localized: "Rebuilding Analytics") : String(localized: "Rebuild Analytics"),
                    summary: String(localized: "Listening history summaries"),
                    detail: String(localized: "Recalculate hourly listening stats and period summaries from recorded play sessions."),
                    systemImage: "arrow.clockwise.circle"
                )
            }
            .buttonStyle(.plain)
            .disabled(isRebuildingAnalytics)

            if isRebuildingAnalytics {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Rebuilding analytics… You can keep using Up Next.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let rebuildAnalyticsStatusMessage {
                Text(rebuildAnalyticsStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var deleteAllDataSection: some View {
        Section {
            if isDeletingAllData || isPreparingBackup || isRetryingDeleteSync || isValidatingRestore {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(isDeletingAllData ? "Deleting Up Next data…" : isPreparingBackup ? "Preparing backup…" : isRetryingDeleteSync ? "Retrying iCloud reset…" : "Checking backup…")
                        .foregroundStyle(.secondary)
                }
            }

            if let deleteAllDataResult {
                Text(deleteAllDataResult.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if DeleteAllDataService.hasPendingCloudReset {
                if DeleteAllDataService.canRetryPendingCloudReset {
                    Text("The local library is clear. The iCloud reset is still pending and will retry when the original account is available.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("The local library is clear. No iCloud account was available to scope the reset; sign into the original account and run Delete All Up Next Data again.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if shouldShowDeleteAllDataRetry {
                Button("Retry iCloud Reset") {
                    retryDeleteAllDataSync()
                }
                .disabled(isRetryingDeleteSync)
            }

            if let restoreScheduledMessage {
                Text(restoreScheduledMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button("Restore from Backup…") {
                isImportingRestore = true
            }
            .disabled(isDeletingAllData || isPreparingBackup || isExportingBackup || isValidatingRestore)

            Button(role: .destructive) {
                showDeleteAllDataConfirmation = true
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Delete All Up Next Data…"),
                    summary: String(localized: "Clear this device and synced data"),
                    detail: String(localized: "Optionally save a restorable backup first."),
                    systemImage: "trash"
                )
            }
            .disabled(isDeletingAllData || isPreparingBackup || isExportingBackup)
        } header: {
            Text("Delete All Data")
        } footer: {
            Text("Downloaded files, local transcripts, private-feed credentials, and app preferences are removed. Sources stored outside Up Next, such as files in iCloud Drive, stay where they are. A full backup restores database records; downloaded media, credentials, and app preferences are not included.")
        }
        .confirmationDialog(
            "Delete All Up Next Data?",
            isPresented: $showDeleteAllDataConfirmation,
            titleVisibility: .visible
        ) {
            Button("Create Backup…") { prepareFullBackup() }
            Button("Delete All Data", role: .destructive) { deleteAllUpNextData() }
            Button(role: .cancel) { }
        } message: {
            Text("This clears Up Next on this device and requests deletion of its synced data from iCloud. Other devices on this iCloud account will apply the reset when they reconnect. It removes subscriptions, playlists and queue order, playback progress, listening history, bookmarks, downloads, transcripts, chapter edits and app preferences. An exported backup stays at the location you choose. Downloaded media and private-feed credentials are not included in backups.")
        }
        .fileExporter(
            isPresented: $isExportingBackup,
            document: backupDocument,
            contentType: RestorableLibraryBackupDocument.contentType,
            defaultFilename: "Up Next Backup"
        ) { result in
            finishBackupExport(result)
        }
        .fileImporter(
            isPresented: $isImportingRestore,
            allowedContentTypes: [RestorableLibraryBackupDocument.contentType]
        ) { result in
            validateRestoreSelection(result)
        }
        .alert("Backup Couldn’t Be Created", isPresented: $showBackupExportError) {
            Button("Retry") { prepareFullBackup() }
            Button("Delete Without a Backup", role: .destructive) { deleteAllUpNextData() }
            Button(role: .cancel) { }
        } message: {
            Text(backupExportError ?? String(localized: "Choose another location or try again."))
        }
        .alert("Delete All Data", isPresented: Binding(
            get: { deleteAllDataError != nil },
            set: { if $0 == false { deleteAllDataError = nil } }
        )) {
            Button("Retry", role: .destructive) { deleteAllUpNextData() }
            Button("OK", role: .cancel) { deleteAllDataError = nil }
        } message: {
            Text(deleteAllDataError ?? String(localized: "Try again when storage is available."))
        }
        .alert("Restore Up Next Backup?", isPresented: $showRestoreConfirmation) {
            Button("Restore Backup", role: .destructive) { scheduleRestoreBackup() }
            Button(role: .cancel) { discardStagedRestore() }
        } message: {
            Text(restoreConfirmationMessage)
        }
        .alert("Backup Couldn’t Be Restored", isPresented: $showRestoreBackupError) {
            Button("Choose Another Backup", role: .cancel) { isImportingRestore = true }
            Button("OK", role: .cancel) { }
        } message: {
            Text(restoreBackupError ?? String(localized: "No data was changed."))
        }
    }

    private var restoreConfirmationMessage: String {
        guard let stagedRestoreBackup else { return String(localized: "Choose a valid Up Next backup.") }
        let date = stagedRestoreBackup.manifest.createdAt.formatted(date: .abbreviated, time: .shortened)
        let includes = stagedRestoreBackup.manifest.includes.joined(separator: ", ")
        let excludes = stagedRestoreBackup.manifest.excludes.joined(separator: ", ")
        return String(localized: "Backup created \(date). It includes \(includes). It excludes \(excludes). Up Next will preserve a rollback copy, then replace the two database stores the next time the app starts. Close and reopen Up Next after confirming.")
    }

    private var shouldShowDeleteAllDataRetry: Bool {
        guard DeleteAllDataService.canRetryPendingCloudReset else { return false }
        return deleteAllDataResult?.iCloudDeletionPending == true
            || DeleteAllDataService.hasPendingCloudReset
    }

    private func validateRestoreSelection(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            guard let groupURL = ModelContainerManager.sharedContainerURL else {
                restoreBackupError = String(localized: "Up Next couldn’t access the backup or its local storage. No data was changed.")
                showRestoreBackupError = true
                return
            }
            let didAccess = url.startAccessingSecurityScopedResource()
            isValidatingRestore = true
            Task {
                do {
                    let stagingParent = groupURL
                        .appendingPathComponent("Library", isDirectory: true)
                        .appendingPathComponent("ValidatedBackups", isDirectory: true)
                    let staged = try await Task.detached(priority: .utility) {
                        try RestorableLibraryBackupArchive.validateAndStage(
                            selectedPackageURL: url,
                            stagingParentURL: stagingParent
                        )
                    }.value
                    stagedRestoreBackup = staged
                    isValidatingRestore = false
                    showRestoreConfirmation = true
                } catch {
                    isValidatingRestore = false
                    restoreBackupError = (error as? RestorableLibraryBackupError)?.localizedDescription
                        ?? String(localized: "The backup could not be read or checked. No data was changed.")
                    showRestoreBackupError = true
                }
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {
                restoreBackupError = String(localized: "The selected backup could not be opened. No data was changed.")
                showRestoreBackupError = true
            }
        }
    }

    private func scheduleRestoreBackup() {
        guard let stagedRestoreBackup else { return }
        RestorableLibraryBackupArchive.scheduleRestore(stagedRestoreBackup)
        restoreScheduledMessage = String(localized: "Backup validated and scheduled. Close and reopen Up Next to restore it. A safety copy of the current databases will be kept in the App Group container.")
        self.stagedRestoreBackup = nil
    }

    private func discardStagedRestore() {
        if let stagedRestoreBackup {
            try? FileManager.default.removeItem(at: stagedRestoreBackup.directoryURL)
        }
        stagedRestoreBackup = nil
    }

    private func prepareFullBackup() {
        guard let sharedURL = ModelContainerManager.sharedStoreURL,
              let userStateURL = ModelContainerManager.userStateStoreURL else {
            backupExportError = String(localized: "Up Next could not access its database stores. Nothing was deleted.")
            showBackupExportError = true
            return
        }
        isPreparingBackup = true
        Task {
            do {
                let packageURL = try await Task.detached(priority: .utility) {
                    try RestorableLibraryBackupArchive.create(
                        sharedDatabaseURL: sharedURL,
                        userStateDatabaseURL: userStateURL
                    )
                }.value
                backupPackageURL = packageURL
                backupDocument = try RestorableLibraryBackupDocument(packageURL: packageURL)
                isPreparingBackup = false
                isExportingBackup = true
            } catch {
                isPreparingBackup = false
                backupExportError = (error as? RestorableLibraryBackupError)?.localizedDescription
                    ?? String(localized: "The backup could not be prepared. No data was changed.")
                showBackupExportError = true
            }
        }
    }

    private func finishBackupExport(_ result: Result<URL, Error>) {
        isExportingBackup = false
        switch result {
        case .success:
            deleteAllDataResult = nil
            showDeleteAllDataConfirmation = true
        case .failure(let error):
            if (error as? CocoaError)?.code == .userCancelled {
                showDeleteAllDataConfirmation = true
            } else {
                backupExportError = String(localized: "The backup could not be saved. Choose another location or try again.")
                showBackupExportError = true
            }
        }
        if let backupPackageURL {
            try? FileManager.default.removeItem(at: backupPackageURL)
            self.backupPackageURL = nil
        }
        backupDocument = nil
    }

    private func deleteAllUpNextData() {
        guard isDeletingAllData == false else { return }
        isDeletingAllData = true
        deleteAllDataError = nil
        Task {
            do {
                deleteAllDataResult = try await ModelContainerManager.shared.deleteAllUpNextData()
            } catch {
                deleteAllDataError = error.localizedDescription
            }
            isDeletingAllData = false
        }
    }

    private func retryDeleteAllDataSync() {
        guard isRetryingDeleteSync == false else { return }
        isRetryingDeleteSync = true
        Task {
            let completed = await ModelContainerManager.shared.retryPendingDeleteAllDataSync()
            if completed {
                deleteAllDataResult = DeleteAllDataResult(
                    localDataCleared: true,
                    iCloudDeletionPending: false,
                    message: String(localized: "The iCloud reset has been exported. Other devices will apply it when they reconnect.")
                )
            }
            isRetryingDeleteSync = false
        }
    }

#if DEBUG
    private var developmentSection: some View {
        Section("Development") {
            NavigationLink {
                DevelopmentSettingsView()
            } label: {
                SettingsNavigationRow(
                    title: "Database Development",
                    summary: "Store selection and CloudKit routing",
                    detail: "Choose legacy-only or split-store development and configure CloudKit independently for each synchronized store.",
                    systemImage: "wrench.and.screwdriver"
                )
            }
            .tint(.blue)
        }
    }
#endif

#if DEBUG
    private var refreshHistorySection: some View {
        Section("Development") {
            NavigationLink {
                RefreshHistorySettingsView()
            } label: {
                SettingsNavigationRow(
                    title: "Refresh History",
                    summary: "Latest refreshes and outcomes",
                    detail: "Inspect recent refresh runs, what triggered them, which podcasts were checked, and how each feed finished.",
                    systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90"
                )
            }
            .tint(.blue)
            
            NavigationLink {
                PredictedRefreshQueueSettingsView()
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "calendar.badge.clock")
                        .foregroundStyle(.accent)
                        .frame(width: 24, height: 24)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Next Predicted Refreshes")
                            .foregroundStyle(.primary)

                        Text("Next \(BackgroundTaskConfiguration.predictedReleaseRefreshPodcastLimit) podcasts")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)

                        Text("Sorted by predicted release time, with the submitted background task marked.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                .padding(.vertical, 2)
            }
            .tint(.blue)
        }
    }
#endif

    private var helpSection: some View {
        Section("Help") {
            Button {
                showOnboarding = true
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Onboarding"),
                    summary: String(localized: "Subscriptions, Inbox, and playlists"),
                    detail: String(localized: "Replay the first-run guide for the app's main listening workflow."),
                    systemImage: "sparkles"
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SettingsHelpView()
            } label: {
                SettingsNavigationRow(
                    title: String(localized: "Using Up Next"),
                    summary: String(localized: "Search practical guides to playback, podcasts, transcripts, and more"),
                    detail: String(localized: "Browse the offline guide to app workflows, controls, settings, and troubleshooting."),
                    systemImage: "questionmark.circle"
                )
            }
        }
    }

    @ViewBuilder
    private var debugSection: some View {
      /*
        Section("Debug") {
            NavigationLink {
                AppDebugMetadataView()
            } label: {
                SettingsNavigationRow(
                    title: "App Debug Metadata",
                    summary: "Refresh dates, counts, playback, settings, and storage paths",
                    detail: "Open an app-wide diagnostics view with live SwiftData and runtime metadata.",
                    systemImage: "ladybug"
                )
            }

            NavigationLink {
                LogView()
            } label: {
                SettingsNavigationRow(
                    title: "Logs",
                    summary: "Refresh timings and runtime diagnostics",
                    detail: "Search the persistent on-device log, including PodcastRefresh timing entries.",
                    systemImage: "doc.text.magnifyingglass"
                )
            }

            Button {
                let didPresent = podcastYearShareCoordinator.presentDebugSheetNow(modelContext: context)
                if didPresent == false {
                    podcastYearDebugUnavailableMessage = podcastYearShareCoordinator.debugAvailabilityReport(modelContext: context)
                    podcastYearDebugShareGalleryStart = podcastYearShareGalleryStart()
                    showPodcastYearDebugShareGallery = true
                }
            } label: {
                SettingsNavigationRow(
                    title: "Show Podcast Year Sheet",
                    summary: "Share preview",
                    detail: "Open the yearly share prompt now using the latest significant listening history.",
                    systemImage: "calendar.badge.clock"
                )
            }
            .buttonStyle(.plain)

            Button("Remove Duplicate Podcasts") {
                Task {
                    await SubscriptionActor(modelContainer: context.container).cleanupDuplicates()
                }
            }
        }
   */
       }

    private func podcastYearShareGalleryStart() -> Date {
        let calendar = Calendar.autoupdatingCurrent
        let currentYear = calendar.component(.year, from: Date())
        return calendar.date(from: DateComponents(year: currentYear - 1, month: 1, day: 1)) ?? Date()
    }

    private var aboutSection: some View {
        Section {
            ESADesignKit.CreatedByView(
                gitURL: URL(string: "https://github.com/holgerkrupp/PodcastClient")
            )
            .frame(maxWidth: .infinity)
        }
    }

    /// Picker tag for a stored choice that cannot be used on this device
    /// right now. Selecting it changes nothing.
    private static let unresolvedPlaylistTargetTag = "unresolved-playlist-target"

    private func playlistTargetStatus(for settings: PodcastSettings) -> PodcastPlaylistTargetStatus {
        PodcastPlaylistTargetResolver.status(for: settings, playlists: playlists)
    }

    private func playlistSelectionBinding(for settings: PodcastSettings) -> Binding<String> {
        Binding(
            get: {
                if playlistTargetStatus(for: settings).isUnresolvedChoice {
                    return Self.unresolvedPlaylistTargetTag
                }
                if let playlistID = resolvedPlaylistID(for: settings) {
                    return playlistID.uuidString
                }

                return manualPlaylists.first?.id.uuidString ?? ""
            },
            set: { newValue in
                guard newValue != Self.unresolvedPlaylistTargetTag else { return }
                let chosen = UUID(uuidString: newValue).flatMap { id in
                    manualPlaylists.first { $0.id == id }
                }
                // Choosing the legacy picker explicitly returns to the
                // established single-destination behavior.
                settings.automaticRoutesJSON = nil
                settings.chooseDefaultPlaylist(chosen)
                saveAndNotify(autoDownloadPolicyChanged: true)
            }
        )
    }

    /// The playlist the picker shows when the row has a usable choice or
    /// inherits one; mirrors where new episodes are actually routed.
    private func resolvedPlaylistID(for settings: PodcastSettings) -> UUID? {
        if case .available(let playlistID) = playlistTargetStatus(for: settings),
           manualPlaylists.contains(where: { $0.id == playlistID }) {
            return playlistID
        }

        if settings !== globalSettings,
           PodcastPlaylistTargetResolver.hasOwnTarget(settings) == false,
           let globalSettings,
           case .available(let playlistID) = playlistTargetStatus(for: globalSettings),
           manualPlaylists.contains(where: { $0.id == playlistID }) {
            return playlistID
        }

        if let defaultPlaylist = manualPlaylists.first(where: { $0.title == Playlist.defaultQueueTitle }) {
            return defaultPlaylist.id
        }

        return manualPlaylists.first?.id
    }

    /// An honest entry for a chosen playlist this device cannot use yet, so
    /// the picker never silently looks like Up Next.
    @ViewBuilder
    private func unresolvedPlaylistTargetOption(for settings: PodcastSettings) -> some View {
        switch playlistTargetStatus(for: settings) {
        case .pending:
            Text("Playlist not on this device yet")
                .tag(Self.unresolvedPlaylistTargetTag)
        case .unavailable(_, let title?):
            Text("\(title) (unavailable)")
                .tag(Self.unresolvedPlaylistTargetTag)
        case .unavailable(_, nil):
            Text("Unavailable playlist")
                .tag(Self.unresolvedPlaylistTargetTag)
        case .notSet, .available:
            EmptyView()
        }
    }

    @ViewBuilder
    private func unresolvedPlaylistTargetFootnote(for settings: PodcastSettings) -> some View {
        switch playlistTargetStatus(for: settings) {
        case .pending:
            Text("This playlist was chosen on another device and hasn’t synced here yet. New episodes go to Up Next until it arrives.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .unavailable:
            Text("The chosen playlist is hidden, deleted or a smart playlist. New episodes go to Up Next until you choose another playlist.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .notSet, .available:
            EmptyView()
        }
    }

    private func handleSideloadingToggleChange(_ newValue: Bool) {
        guard newValue != sideloadingEnabled else { return }
        guard isApplyingSideloadingChange == false else { return }

        isApplyingSideloadingChange = true
        sideloadingEnabled = newValue

        Task {
            do {
                try await SideloadingCoordinator.shared.syncEnabledState(newValue)
                await MainActor.run {
                    isApplyingSideloadingChange = false
                }
            } catch {
                await MainActor.run {
                    sideloadingEnabled = false
                    sideloadingAlertMessage = error.localizedDescription
                    showSideloadingAlert = true
                    isApplyingSideloadingChange = false
                }
            }
        }
    }

    private func handleCustomSettingsToggle(_ newValue: Bool) {
        guard let podcast else { return }
        do {
            if newValue {
                try enableCustomSettings(for: podcast, in: context)
            } else {
                try disableCustomSettings(for: podcast, in: context)
            }
            useCustomSettings = newValue
            saveAndNotify(autoDownloadPolicyChanged: true)
        } catch {
            useCustomSettings = podcast.settings?.isEnabled == true
            settingsSaveError = error.localizedDescription
            CrashBreadcrumbs.shared.record("custom_settings_change_failed", details: error.localizedDescription)
        }
    }

    private func saveAndNotify() {
        saveAndNotify(autoDownloadPolicyChanged: false)
    }

    private func saveAndNotify(autoDownloadPolicyChanged: Bool) {
        updatePodcastOverrideMaskIfNeeded()
        do {
            try context.commitChangesIfNeeded()
            settingsSaveError = nil
        } catch {
            settingsSaveError = error.localizedDescription
            pendingAutoDownloadPolicyChanged = autoDownloadPolicyChanged
            CrashBreadcrumbs.shared.record("settings_commit_failed", details: error.localizedDescription)
            return
        }
        pendingAutoDownloadPolicyChanged = false
        publishPortableSettings()
        if let podcastFeed = podcast?.feed {
            AppDiagnostics.log("[AutoDL] trigger/settings-changed scope=podcast feed=\(podcastFeed.redactedPodcastURLString)")
        } else {
            AppDiagnostics.log("[AutoDL] trigger/settings-changed scope=global")
        }
        postSettingsDidChange()
        if autoDownloadPolicyChanged {
            markAutoDownloadPolicyReconciliationPending(trigger: "settings-change")
        }
    }

    /// Keeps the portable field mask aligned with edits made by the existing
    /// form controls. Existing explicit keys are preserved even when their
    /// value equals the current global default; newly changed fields are added
    /// without copying unrelated settings.
    private func updatePodcastOverrideMaskIfNeeded() {
        guard let podcast,
              podcast.settings?.isEnabled == true,
              let settings = podcast.settings,
              let globalSettings,
              settings !== globalSettings else { return }

        var payload = PodcastSettingsOverridePayload(encodedString: settings.fieldOverridesJSON)
        func update(_ field: PodcastSettingsOverrideField, _ value: String, differsFromGlobal: Bool) {
            if differsFromGlobal || payload.values.keys.contains(field.rawValue) {
                payload[field] = value
            }
        }

        update(.playbackSpeed, settings.playbackSpeed.map { String(describing: $0) } ?? "", differsFromGlobal: settings.playbackSpeed != globalSettings.playbackSpeed)
        update(.reduceSilenceGapsEnabled, String(settings.reduceSilenceGapsEnabled), differsFromGlobal: settings.reduceSilenceGapsEnabled != globalSettings.reduceSilenceGapsEnabled)
        update(.silenceGapReductionLevel, settings.silenceGapReductionLevel.rawValue, differsFromGlobal: settings.silenceGapReductionLevel != globalSettings.silenceGapReductionLevel)
        update(.voiceEnhancementEnabled, String(settings.voiceEnhancementEnabled), differsFromGlobal: settings.voiceEnhancementEnabled != globalSettings.voiceEnhancementEnabled)
        update(.equalizerPreset, settings.equalizerPreset.rawValue, differsFromGlobal: settings.equalizerPreset != globalSettings.equalizerPreset)
        update(.cutFront, String(settings.cutFront ?? 0), differsFromGlobal: settings.cutFront != globalSettings.cutFront)
        update(.cutEnd, String(settings.cutEnd ?? 0), differsFromGlobal: settings.cutEnd != globalSettings.cutEnd)
        update(.skipForward, String(settings.skipForward.rawValue), differsFromGlobal: settings.skipForward != globalSettings.skipForward)
        update(.skipBack, String(settings.skipBack.rawValue), differsFromGlobal: settings.skipBack != globalSettings.skipBack)
        update(.skipForwardBehavior, settings.skipForwardBehavior.rawValue, differsFromGlobal: settings.skipForwardBehavior != globalSettings.skipForwardBehavior)
        update(.skipBackBehavior, settings.skipBackBehavior.rawValue, differsFromGlobal: settings.skipBackBehavior != globalSettings.skipBackBehavior)
        update(.autoDownload, String(settings.autoDownload), differsFromGlobal: settings.autoDownload != globalSettings.autoDownload)
        update(.autoDownloadEpisodeCount, String(settings.autoDownloadEpisodeCount), differsFromGlobal: settings.autoDownloadEpisodeCount != globalSettings.autoDownloadEpisodeCount)
        update(.autoDownloadSelection, settings.autoDownloadSelection.rawValue, differsFromGlobal: settings.autoDownloadSelection != globalSettings.autoDownloadSelection)
        update(.autoDownloadNetworkMode, settings.autoDownloadNetworkMode.rawValue, differsFromGlobal: settings.autoDownloadNetworkMode != globalSettings.autoDownloadNetworkMode)
        update(.autoDownloadIncludesArchivedEpisodes, String(settings.autoDownloadIncludesArchivedEpisodes), differsFromGlobal: settings.autoDownloadIncludesArchivedEpisodes != globalSettings.autoDownloadIncludesArchivedEpisodes)
        update(.autoDownloadFilterJSON, settings.autoDownloadFilterJSON ?? "", differsFromGlobal: settings.autoDownloadFilterJSON != globalSettings.autoDownloadFilterJSON)
        update(.archiveFileRetentionDays, String(settings.archiveFileRetentionDays), differsFromGlobal: settings.archiveFileRetentionDays != globalSettings.archiveFileRetentionDays)
        update(.playnextPosition, (try? String(decoding: JSONEncoder().encode(settings.playnextPosition), as: UTF8.self)) ?? "", differsFromGlobal: settings.playnextPosition != globalSettings.playnextPosition)
        update(.defaultPlaylistSyncID, settings.defaultPlaylistSyncID ?? "", differsFromGlobal: settings.defaultPlaylistSyncID != globalSettings.defaultPlaylistSyncID)
        let settingsRulesJSON = (try? String(decoding: JSONEncoder().encode(settings.autoSkipKeywords), as: UTF8.self)) ?? "[]"
        let globalRulesJSON = (try? String(decoding: JSONEncoder().encode(globalSettings.autoSkipKeywords), as: UTF8.self)) ?? "[]"
        update(.autoSkipKeywords, settingsRulesJSON, differsFromGlobal: settingsRulesJSON != globalRulesJSON)
        update(.networkTrackingProtectionEnabled, settings.networkTrackingProtectionEnabled.map { String(describing: $0) } ?? "", differsFromGlobal: settings.networkTrackingProtectionEnabled != globalSettings.networkTrackingProtectionEnabled)
        settings.fieldOverridesJSON = payload.encodedString
    }

    private func retrySettingsSave() {
        if settingsInitializationFailed {
            Task {
                do {
                    try await PodcastSettingsModelActor(modelContainer: context.container).ensureStandardSettingsExists()
                    settingsInitializationFailed = false
                    settingsSaveError = nil
                } catch {
                    settingsSaveError = error.localizedDescription
                }
            }
            return
        }
        let autoDownloadPolicyChanged = pendingAutoDownloadPolicyChanged
        saveAndNotify(autoDownloadPolicyChanged: autoDownloadPolicyChanged)
    }

    private func publishPortableSettings() {
        let settings = podcast?.settings ?? globalSettings
        guard let settings else { return }
        guard let userStateContainer = ModelContainerManager.shared.preparedUserStateContainer else {
            AppDiagnostics.log("Portable settings sync is pending because the UserState store is unavailable")
            return
        }
        let snapshot = PortablePodcastPreferenceSnapshot.make(
            settings: settings,
            feedURL: podcast?.feed,
            defaultPlaylistSyncID: StoreSplitPlaylistSnapshotBuilder.syncID(
                for: settings.defaultPlaylistID,
                in: context
            )
        )
        let publicationDate = Date.now
        Task {
            let saved = await StoreSplitPreferenceSyncWriter(
                modelContainer: userStateContainer
            ).upsert(snapshot, at: publicationDate)
            if saved == false {
                AppDiagnostics.log("Portable settings sync remains pending after local settings commit")
            }
        }
    }

    private func removePendingLiveNotifications() {
        let feed = podcast?.feed
        Task {
            await NotificationManager().removePendingLiveNotifications(podcastFeed: feed)
        }
    }

    private func postSettingsDidChange() {
        NotificationCenter.default.post(name: .podcastSettingsDidChange, object: nil)
        WatchSyncCoordinator.refreshSoon(force: true)
    }

    private func refreshTranscriptLineCount() async {
        transcriptLineCount = await EpisodeActor(modelContainer: context.container).transcriptLineCount()
    }

    private func deleteAllTranscriptLines() {
        isDeletingTranscriptLines = true
        let modelContainer = context.container
        Task {
            await EpisodeActor(modelContainer: modelContainer).deleteAllTranscriptLines()
            await MainActor.run {
                transcriptLineCount = 0
                isDeletingTranscriptLines = false
            }
        }
    }

    private func rebuildAnalytics() {
        guard !isRebuildingAnalytics else { return }
        isRebuildingAnalytics = true
        rebuildAnalyticsStatusMessage = nil

        Task {
            await ModelContainerManager.shared.rebuildAllAnalytics()
            isRebuildingAnalytics = false
            rebuildAnalyticsStatusMessage = String(localized: "Analytics rebuilt.")
        }
    }

    @MainActor // 1. Guarantees the entire function and subsequent Task run on the Main Thread
    private func changeAppIcon(to identifier: String) {
#if canImport(UIKit)
        // 2. Protect against rapid/double taps causing concurrent SpringBoard requests
        guard !isChangingAppIcon else { return }
        guard UIApplication.shared.supportsAlternateIcons else { return }
        
        guard let icon = AlternateAppIcon(id: identifier) else {
            selectedAppIconID = AlternateAppIcon.currentIdentifier
            return
        }

        isChangingAppIcon = true

        Task {
            do {
                // 3. Ensure resetting to the default icon passes nil to the system API
                let targetIconName = (identifier == AlternateAppIcon.primaryID) ? nil : icon.iconName
                
                try await UIApplication.shared.setAlternateIconName(targetIconName)
                
                // 4. State updates flow safely without MainActor.run wrappers
                selectedAppIconID = AlternateAppIcon.currentIdentifier
            } catch {
                // Keep this diagnostic out of the UI state path.
            
                AppDiagnostics.log("Failed to change app icon: \(error.localizedDescription)")
                appIconErrorMessage = error.localizedDescription
                showAppIconError = true
                selectedAppIconID = AlternateAppIcon.currentIdentifier
            }
            
            // Always reset the loading flag at the very end of the cycle
            isChangingAppIcon = false
        }
#else
        selectedAppIconID = AlternateAppIcon.primaryID
#endif
    }

    private func markAutoDownloadPolicyReconciliationPending(trigger: String) {
        hasPendingAutoDownloadReconciliation = true
        if let podcastFeed = podcast?.feed {
            AppDiagnostics.log("[AutoDL] trigger/\(trigger) scope=podcast feed=\(podcastFeed.redactedPodcastURLString) action=mark-pending-reconciliation")
        } else {
            AppDiagnostics.log("[AutoDL] trigger/\(trigger) scope=global action=mark-pending-reconciliation")
        }
    }

    private func applyAutomaticDownloadPolicyIfNeededOnClose() {
        guard hasPendingAutoDownloadReconciliation else {
            if let podcastFeed = podcast?.feed {
                AppDiagnostics.log("[AutoDL] trigger/settings-closed scope=podcast feed=\(podcastFeed.redactedPodcastURLString) action=no-pending-reconciliation")
            } else {
                AppDiagnostics.log("[AutoDL] trigger/settings-closed scope=global action=no-pending-reconciliation")
            }
            return
        }

        hasPendingAutoDownloadReconciliation = false

        if let podcastFeed = podcast?.feed {
                AppDiagnostics.log("[AutoDL] trigger/settings-closed apply-policy scope=podcast feed=\(podcastFeed.redactedPodcastURLString)")
            Task {
                await EpisodeActor(modelContainer: context.container).applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
            }
            return
        }

        Task {
            let settingsActor = PodcastSettingsModelActor(modelContainer: context.container)
            let feeds = await settingsActor.podcastFeedsRequiringAutoDownloadReconciliation()
            guard feeds.isEmpty == false else { return }
            await MainActor.run {
                AppDiagnostics.log("[AutoDL] trigger/settings-closed apply-policy scope=global feeds=\(feeds.count)")
            }
            let episodeActor = EpisodeActor(modelContainer: context.container)
            for feed in feeds {
                await MainActor.run {
                    AppDiagnostics.log("[AutoDL] trigger/settings-closed apply-policy feed=\(feed.redactedPodcastURLString)")
                }
                await episodeActor.applyAutomaticDownloadPolicy(for: feed, force: true)
            }
        }
    }
}

private struct PodcastAccessSettingsSection: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var podcast: Podcast
    @State private var showingEditor = false
    @State private var showingRemovalConfirmation = false
    @State private var refreshID = UUID()

    private var profile: PodcastAccessProfile? {
        guard let metadata = podcast.metaData,
              let rawKind = metadata.accessKindRawValue,
              let kind = PodcastAccessKind(rawValue: rawKind),
              let profileID = metadata.accessProfileID,
              let feed = podcast.feed else { return nil }
        return PodcastAccessProfile(
            id: profileID,
            kind: kind,
            resourceURL: feed,
            providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        )
    }

    private var credentialState: PodcastCredentialState {
        if podcast.metaData?.credentialState == .needsLogin { return .needsLogin }
        guard let profile else { return .missing }
        return PodcastAccessResolver().credentialState(for: profile)
    }

    private var descriptor: PremiumPodcastProviderDescriptor? {
        if let providerID = profile?.providerID {
            return PremiumPodcastProviderRegistry.descriptor(for: providerID)
        }
        return podcast.feed.map(PremiumPodcastProviderRegistry.descriptor(for:))
    }

    var body: some View {
        Section("Premium access") {
            HStack {
                Label(descriptor?.displayName ?? String(localized: "Private podcast"), systemImage: "lock.shield.fill")
                Spacer()
                Text(stateLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(stateColor)
            }

            if let descriptor {
                Text(descriptor.onboardingText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button(credentialState == .missing || credentialState == .needsLogin ? "Add credentials" : "Update credentials") {
                showingEditor = true
            }
            .accessibilityHint("Credentials are stored in the device Keychain and are not synchronized with podcast metadata.")

            if credentialState == .available {
                Button("Remove Credentials", role: .destructive) {
                    showingRemovalConfirmation = true
                }
            }
        }
        .id(refreshID)
        .sheet(isPresented: $showingEditor) {
            PodcastAccessEditorView(podcast: podcast) {
                refreshID = UUID()
            }
        }
        .confirmationDialog(
            "Remove podcast credentials?",
            isPresented: $showingRemovalConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Credentials", role: .destructive) {
                removeCredentials()
            }
            Button(role: .cancel) {}
        } message: {
            Text("The podcast and its listening history remain in your library. Only the secure credential is removed.")
        }
    }

    private var stateLabel: String {
        switch credentialState {
        case .available: String(localized: "Ready")
        case .missing: String(localized: "Login required")
        case .storageUnavailable: String(localized: "Credentials unavailable on this device")
        case .expired: String(localized: "Expired")
        case .revoked: String(localized: "Access revoked")
        case .needsLogin: String(localized: "Login required")
        case .unsupported: String(localized: "Unsupported")
        }
    }

    private var stateColor: Color {
        credentialState == .available ? .green : .orange
    }

    private func removeCredentials() {
        guard let profile else { return }
        try? PodcastAccessResolver().removeCredential(for: profile)
        podcast.metaData?.credentialState = .missing
        podcast.metaData?.authenticationRetryAfter = nil
        modelContext.saveIfNeeded()
        refreshID = UUID()
        Task {
            await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: modelContext.container)
        }
    }
}

struct PodcastAccessEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var podcast: Podcast
    let onSave: () -> Void

    @State private var privateURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var bearerToken = ""
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var selectedKind: PodcastAccessKind = .httpBasic

    private var kind: PodcastAccessKind {
        if podcast.metaData?.credentialState == .needsLogin {
            return selectedKind
        }
        guard let storedKind = podcast.metaData?.accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)),
              storedKind != .publicFeed else {
            return selectedKind
        }
        return storedKind
    }

    private var hasKnownAccessKind: Bool {
        guard podcast.metaData?.credentialState != .needsLogin else { return false }
        guard let storedKind = podcast.metaData?.accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)) else {
            return false
        }
        return storedKind != .publicFeed
    }

    var body: some View {
        NavigationStack {
            Form {
                if hasKnownAccessKind == false {
                    Section("Authentication method") {
                        Picker("Method", selection: $selectedKind) {
                            Text("Username and Password").tag(PodcastAccessKind.httpBasic)
                            Text("Private RSS URL").tag(PodcastAccessKind.privateURL)
                            Text("Bearer token").tag(PodcastAccessKind.bearerToken)
                        }
                        .pickerStyle(.menu)
                    }
                }
                Section {
                    switch kind {
                    case .privateURL:
                        TextField("Private RSS URL", text: $privateURL)
                    case .httpBasic:
                        TextField("Username", text: $username)
                            .textContentType(.username)
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                    case .bearerToken:
                        SecureField("Bearer token", text: $bearerToken)
                            .textContentType(.password)
                    case .publicFeed:
                        Text("This podcast does not require credentials.")
                    }
                } header: {
                    Text("Credentials")
                } footer: {
                    Text("Credentials stay in the device Keychain. They are not written to SwiftData, iCloud sync, logs, or exports.")
                }

                if podcast.metaData?.credentialState == .storageUnavailable {
                    Section {
                        Label(
                            "Secure credential storage is unavailable on this device. Unlock the device and try again.",
                            systemImage: "lock.slash"
                        )
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Podcast Access")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(isSaving || !canSave)
                }
            }
            .task {
                if let storedKind = podcast.metaData?.accessKindRawValue.flatMap(PodcastAccessKind.init(rawValue:)),
                   storedKind != .publicFeed {
                    selectedKind = storedKind
                }
                loadExistingCredential()
            }
        }
    }

    private var canSave: Bool {
        switch kind {
        case .privateURL: return URL(string: privateURL.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
        case .httpBasic: return username.isEmpty == false && password.isEmpty == false
        case .bearerToken: return bearerToken.isEmpty == false
        case .publicFeed: return false
        }
    }

    private func loadExistingCredential() {
        guard let metadata = podcast.metaData,
              let rawKind = metadata.accessKindRawValue,
              let kind = PodcastAccessKind(rawValue: rawKind),
              let profileID = metadata.accessProfileID,
              let feed = podcast.feed else { return }
        let profile = PodcastAccessProfile(
            id: profileID,
            kind: kind,
            resourceURL: feed,
            providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        )
        guard let credential = PodcastAccessResolver().credential(for: profile) else {
            if kind == .privateURL { privateURL = feed.absoluteString }
            return
        }
        switch credential {
        case .privateURL(let url): privateURL = url.absoluteString
        case .httpBasic(let username, let password):
            self.username = username
            self.password = password
        case .bearerToken(let token): bearerToken = token
        }
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        let sourceURL: URL
        let credential: PodcastCredential
        switch kind {
        case .privateURL:
            guard let url = URL(string: privateURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  url.isLikelyPrivatePodcastURL else {
                errorMessage = String(localized: "Enter a valid private RSS URL.")
                isSaving = false
                return
            }
            sourceURL = url
            credential = .privateURL(url)
        case .httpBasic:
            guard let feed = podcast.feed else { isSaving = false; return }
            sourceURL = feed
            credential = .httpBasic(username: username, password: password)
        case .bearerToken:
            guard let feed = podcast.feed else { isSaving = false; return }
            sourceURL = feed
            credential = .bearerToken(bearerToken)
        case .publicFeed:
            isSaving = false
            return
        }

        let madeProfile = PodcastAccessProfile.make(for: sourceURL, kind: kind)
        // Keep the podcast's profile ID when a replaced private URL changes the
        // feed identity. Synced records under the old and new URL then share
        // it, and other devices keep one podcast instead of adding a second.
        let profile = podcast.metaData?.accessProfileID.map {
            PodcastAccessProfile(
                id: $0,
                kind: madeProfile.kind,
                resourceURL: madeProfile.resourceURL,
                providerID: madeProfile.providerID
            )
        } ?? madeProfile
        let previousFeed = podcast.feed
        // Basic/Bearer keep ordinary query parameters (for example
        // `?format=rss`) in the stored identity, matching onboarding; a
        // tokenized private URL never stores its query.
        let storedFeed = PodcastTransientAccess.requestURL(for: sourceURL, kind: kind)
        Task {
            do {
                let validated = try await PodcastFeedResolver.resolve(url: sourceURL, credential: credential)
                guard case .podcast(let resolvedFeed) = validated else {
                    throw PodcastFeedResolverError.notAPodcastFeed
                }
                if let resolvedTitle = resolvedFeed.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let currentTitle = Optional(podcast.title.trimmingCharacters(in: .whitespacesAndNewlines)),
                   currentTitle.isEmpty == false,
                   resolvedTitle.isEmpty == false,
                   resolvedTitle.podcastTitleComparisonKey != currentTitle.podcastTitleComparisonKey {
                    throw PodcastFeedResolverError.notAPodcastFeed
                }

                let resolver = PodcastAccessResolver()
                let previousCredential = resolver.credential(for: profile)
                try resolver.save(credential, for: profile)
                do {
                    if podcast.isSubscribed {
                        _ = try await PodcastSubscriptionPersistence.upsertAccessProfile(
                            for: storedFeed,
                            profile: profile
                        )
                        if let previousFeed,
                           let newFeed = Optional(storedFeed),
                           previousFeed.podcastFeedComparisonKeys
                               .isDisjoint(with: newFeed.podcastFeedComparisonKeys) {
                            // Best effort: the new URL's record is already saved.
                            try? await PodcastSubscriptionPersistence.linkPreviousFeedURL(
                                previousFeed,
                                to: profile
                            )
                        }
                    }
                    podcast.feed = storedFeed
                    podcast.metaData?.accessProfileID = profile.id
                    podcast.metaData?.accessKindRawValue = kind.rawValue
                    podcast.metaData?.accessProviderID = profile.providerID?.rawValue
                    podcast.metaData?.credentialState = .available
                    podcast.metaData?.authenticationRetryAfter = nil
                    podcast.metaData?.lastFeedFailureStatusCode = nil
                    podcast.metaData?.lastFeedFailureMessage = nil
                    modelContext.saveIfNeeded()
                    let container = modelContext.container
                    Task {
                        await SubscriptionManifestSync.publishCurrentSubscriptions(modelContainer: container)
                    }
                    onSave()
                    dismiss()
                    if podcast.isSubscribed {
                        // Re-fetch the complete catalogue with the validated
                        // credential so episodes missed while access was broken
                        // are imported. This unstructured task outlives the
                        // dismissed sheet; onSave runs again once it finishes.
                        let repairFeed = storedFeed
                        _ = try? await PodcastModelActor(modelContainer: container)
                            .completeCredentialRepair(feedURL: repairFeed)
                        onSave()
                    }
                } catch {
                    if let previousCredential {
                        try? resolver.save(previousCredential, for: profile)
                    } else {
                        try? resolver.removeCredential(for: profile)
                    }
                    throw error
                }
            } catch {
                if case PodcastFeedResolverError.notAPodcastFeed = error {
                    errorMessage = String(localized: "This feed does not match the subscribed podcast.")
                } else if case PodcastFeedResolverError.authenticationRequired = error {
                    errorMessage = String(localized: "The saved credentials were rejected. Check the username and password.")
                } else if case PodcastFeedResolverError.bearerAuthenticationRequired = error {
                    errorMessage = String(localized: "The access token was rejected. Enter a current token.")
                } else if case PodcastFeedResolverError.httpStatus(_, let status, _) = error, status == 401 || status == 403 {
                    errorMessage = String(localized: "The saved credentials were rejected. Check the username and password.")
                } else if error is URLError {
                    errorMessage = String(localized: "The podcast server could not be reached. Check your connection and try again. Your credentials were not changed.")
                } else if case PodcastParserError.couldNotLoad(_, let status, _) = error, status == 401 {
                    errorMessage = String(localized: "The saved credentials were rejected. Check the username and password.")
                } else if case PodcastCredentialStoreError.unavailable = error {
                    errorMessage = String(localized: "Secure credential storage is unavailable on this device. Unlock the device and try again.")
                } else if case PodcastCredentialStoreError.keychain = error {
                    errorMessage = String(localized: "Secure credential storage could not be accessed. Try again when the device is unlocked.")
                } else {
                    errorMessage = String(localized: "Could not validate this podcast feed. Check your connection and try again.")
                }
                isSaving = false
            }
        }
    }
}

private struct PremiumPodcastAccountsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Podcast.title) private var podcasts: [Podcast]

    private var privatePodcasts: [Podcast] {
        podcasts.filter { podcast in
            guard let rawKind = podcast.metaData?.accessKindRawValue,
                  let kind = PodcastAccessKind(rawValue: rawKind) else {
                return false
            }
            return kind != .publicFeed
        }
    }

    private func podcasts(for provider: PremiumPodcastProviderDescriptor) -> [Podcast] {
        podcasts.filter { podcast in
            guard let feed = podcast.feed else { return false }
            return PremiumPodcastProviderRegistry.descriptor(for: feed).id == provider.id
        }
    }

    var body: some View {
        List {
            Section {
                Text("Up Next supports subscriber-specific RSS links and standards-based HTTP authentication. Provider websites are never scraped, and a provider password is never requested unless an official account adapter is added.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Section("Connected accounts") {
                let accountProviders = PremiumPodcastProviderRegistry.descriptors.filter(\.supportsAccountAuthentication)
                if accountProviders.isEmpty {
                    Label("No provider account adapters are connected", systemImage: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.secondary)
                    Text("The currently supported providers use private RSS handoff. Add or update credentials from an individual podcast's settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(accountProviders) { provider in
                        HStack {
                            Label(provider.displayName, systemImage: "person.crop.circle")
                            Spacer()
                            Text("Not connected")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Re-authenticate on this device") {
                if privatePodcasts.isEmpty {
                    Text("Private podcasts will appear here after you add one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(privatePodcasts) { podcast in
                        NavigationLink {
                            PodcastSettingsView(
                                podcastID: podcast.persistentModelID,
                                modelContainer: modelContext.container
                            )
                        } label: {
                            HStack {
                                Image(systemName: "lock.shield")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(podcast.title)
                                    Text("Open access settings")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            Section("Private RSS providers") {
                ForEach(PremiumPodcastProviderRegistry.descriptors.filter { $0.id != .genericPrivateFeed }) { provider in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(provider.displayName, systemImage: "lock.fill")
                                .font(.headline)
                            Spacer()
                            Text("\(podcasts(for: provider).count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(provider.onboardingText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let helpURL = provider.helpURL {
                            Link("How to get your private feed", destination: helpURL)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("Premium Podcasts")
        .platformInlineNavigationTitle()
    }
}

private enum AppIconPreviewAppearance: String, CaseIterable, Identifiable {
    case automatic
    case light
    case dark

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }
}

private struct AppIconSelectionView: View {
    @Binding var selectedAppIconID: String

    let isChangingAppIcon: Bool
    let onSelect: (String) -> Void

    @AppStorage(AlternateAppIcon.favoritesStorageKey) private var favoriteIDsRaw = ""
    @State private var searchText = ""
    @State private var previewAppearance: AppIconPreviewAppearance = .automatic

    private var favoriteIDs: Set<String> {
        Set(favoriteIDsRaw.split(separator: ",").map(String.init))
    }

    private var favoriteIcons: [AlternateAppIcon] {
        AlternateAppIcon.allCases.filter { favoriteIDs.contains($0.id) }
    }

    private var searchResults: [AlternateAppIcon] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty == false else { return [] }
        return AlternateAppIcon.allCases.filter {
            $0.searchableText.localizedCaseInsensitiveContains(query)
        }
    }

    private var selectedIcon: AlternateAppIcon? {
        AlternateAppIcon(id: selectedAppIconID)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                if let selectedIcon {
                    HStack(spacing: 14) {
                        AppIconPreview(icon: selectedIcon, appearance: previewAppearance)
                            .frame(width: 92, height: 92)

                        VStack(alignment: .leading, spacing: 4) {
                            Label("Current app icon", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundStyle(Color.accentColor)
                            Text(selectedIcon.title)
                                .font(.title3.weight(.semibold))
                            Text("Selected on this device")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Current app icon, \(selectedIcon.title)")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Preview appearance")
                        .font(.headline)

                    Picker("Preview appearance", selection: $previewAppearance) {
                        ForEach(AppIconPreviewAppearance.allCases) { appearance in
                            Text(appearance.title).tag(appearance)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityHint("Changes only the icon previews, not the selected app icon or system appearance.")
                }
                .frame(maxWidth: 420, alignment: .leading)

                if searchText.isEmpty == false {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Search Results", systemImage: "magnifyingglass")
                            .font(.title3.weight(.semibold))

                        if searchResults.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                        } else {
                            AppIconSelectionGrid(
                                icons: searchResults,
                                selectedAppIconID: $selectedAppIconID,
                                previewAppearance: previewAppearance,
                                isChangingAppIcon: isChangingAppIcon,
                                favoriteIDs: favoriteIDs,
                                onSelect: onSelect,
                                onToggleFavorite: toggleFavorite
                            )
                        }
                    }
                } else {
                    if favoriteIcons.isEmpty == false {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Favorites", systemImage: "star.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Color.accentColor)

                            AppIconSelectionGrid(
                                icons: favoriteIcons,
                                selectedAppIconID: $selectedAppIconID,
                                previewAppearance: previewAppearance,
                                isChangingAppIcon: isChangingAppIcon,
                                favoriteIDs: favoriteIDs,
                                onSelect: onSelect,
                                onToggleFavorite: toggleFavorite
                            )
                        }
                    }

                    ForEach(AppIconCategory.allCases) { category in
                        AppIconCategorySection(
                            category: category,
                            selectedAppIconID: $selectedAppIconID,
                            previewAppearance: previewAppearance,
                            isChangingAppIcon: isChangingAppIcon,
                            favoriteIDs: favoriteIDs,
                            onSelect: onSelect,
                            onToggleFavorite: toggleFavorite
                        )
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .navigationTitle("App Icon")
        .platformInlineNavigationTitle()
        .searchable(text: $searchText, prompt: "Search app icons")
        .task {
            selectedAppIconID = AlternateAppIcon.currentIdentifier
        }
    }

    private func toggleFavorite(_ iconID: String) {
        var ids = favoriteIDs
        if ids.insert(iconID).inserted == false {
            ids.remove(iconID)
        }
        favoriteIDsRaw = ids.sorted().joined(separator: ",")
    }
}

private struct AppIconCategorySection: View {
    let category: AppIconCategory
    @Binding var selectedAppIconID: String
    let previewAppearance: AppIconPreviewAppearance
    let isChangingAppIcon: Bool
    let favoriteIDs: Set<String>
    let onSelect: (String) -> Void
    let onToggleFavorite: (String) -> Void

    @State private var collapsedSubcategoryIDs: Set<String> = []

    private var icons: [AlternateAppIcon] {
        AlternateAppIcon.allCases.filter { $0.category == category }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(category.title, systemImage: category.systemImage)
                .font(.title3.weight(.semibold))

            if category == .seasons || category == .neonRetro || category == .retroComputing || category == .neonTubes {
                ForEach(AppIconSubcategory.allCases.filter { $0.category == category }) { subcategory in
                    let subcategoryIcons = icons.filter { $0.subcategory == subcategory }
                    if subcategoryIcons.isEmpty == false {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { collapsedSubcategoryIDs.contains(subcategory.id) == false },
                                set: { isExpanded in
                                    if isExpanded {
                                        collapsedSubcategoryIDs.remove(subcategory.id)
                                    } else {
                                        collapsedSubcategoryIDs.insert(subcategory.id)
                                    }
                                }
                            )
                        ) {
                            AppIconSelectionGrid(
                                icons: subcategoryIcons,
                                selectedAppIconID: $selectedAppIconID,
                                previewAppearance: previewAppearance,
                                isChangingAppIcon: isChangingAppIcon,
                                favoriteIDs: favoriteIDs,
                                onSelect: onSelect,
                                onToggleFavorite: onToggleFavorite
                            )
                            .padding(.top, 8)
                        } label: {
                            Label(subcategory.title, systemImage: subcategory.systemImage)
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else if icons.isEmpty == false {
                AppIconSelectionGrid(
                    icons: icons,
                    selectedAppIconID: $selectedAppIconID,
                    previewAppearance: previewAppearance,
                    isChangingAppIcon: isChangingAppIcon,
                    favoriteIDs: favoriteIDs,
                    onSelect: onSelect,
                    onToggleFavorite: onToggleFavorite
                )
            }
        }
    }
}

private struct AppIconSelectionGrid: View {
    let icons: [AlternateAppIcon]
    @Binding var selectedAppIconID: String
    let previewAppearance: AppIconPreviewAppearance
    let isChangingAppIcon: Bool
    let favoriteIDs: Set<String>
    let onSelect: (String) -> Void
    let onToggleFavorite: (String) -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 112, maximum: 170), spacing: 16)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
            ForEach(icons) { icon in
                AppIconSelectionTile(
                    icon: icon,
                    isSelected: icon.id == selectedAppIconID,
                    isChanging: isChangingAppIcon && icon.id == selectedAppIconID,
                    previewAppearance: previewAppearance,
                    isFavorite: favoriteIDs.contains(icon.id),
                    onToggleFavorite: { onToggleFavorite(icon.id) }
                ) {
                    guard icon.id != selectedAppIconID else { return }
                    selectedAppIconID = icon.id
                    onSelect(icon.id)
                }
            }
        }
    }
}

private struct AppIconSelectionTile: View {
    let icon: AlternateAppIcon
    let isSelected: Bool
    let isChanging: Bool
    let previewAppearance: AppIconPreviewAppearance
    let isFavorite: Bool
    let onToggleFavorite: () -> Void
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            Button(action: action) {
                VStack(spacing: 8) {
                    ZStack(alignment: .topTrailing) {
                        AppIconPreview(icon: icon, appearance: previewAppearance)
                            .frame(width: 82, height: 82)

                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                                .background(Circle().fill(Color.primary.opacity(0.12)))
                                .offset(x: 5, y: -5)
                        }

                        if isChanging {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(.black.opacity(0.25))
                            ProgressView()
                                .tint(.white)
                        }
                    }
                    .frame(width: 82, height: 82)

                    Text(icon.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(icon.title)
            .accessibilityValue(isSelected ? String(localized: "Selected") : String(localized: "Not selected"))
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])

            Button(action: onToggleFavorite) {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .foregroundStyle(isFavorite ? Color.accentColor : .secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isFavorite ? String(localized: "Remove \(icon.title) from Favorites") : String(localized: "Add \(icon.title) to Favorites"))
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct AppIconPreview: View {
    let icon: AlternateAppIcon
    let appearance: AppIconPreviewAppearance

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        previewImage
            .resizable()
            .scaledToFill()
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)
    }

    @ViewBuilder
    private var previewImage: some View {
#if canImport(UIKit)
        if let image = UIImage(
            named: icon.previewAssetName,
            in: .main,
            compatibleWith: previewTraitCollection
        ) {
            Image(uiImage: image)
        } else {
            Image(icon.previewAssetName)
        }
#else
        Image(icon.previewAssetName)
#endif
    }

#if canImport(UIKit)
    private var previewTraitCollection: UITraitCollection? {
        switch appearance {
        case .automatic:
            UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        case .light:
            UITraitCollection(userInterfaceStyle: .light)
        case .dark:
            UITraitCollection(userInterfaceStyle: .dark)
        }
    }
#endif
}

#if canImport(UIKit)
private extension UIApplication {
    func setAlternateIconName(_ alternateIconName: String?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            setAlternateIconName(alternateIconName) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
#endif

private enum SettingsSource {
    case global
    case podcast

    var title: String {
        switch self {
        case .global:
            String(localized: "Global")
        case .podcast:
            String(localized: "Podcast")
        }
    }

    var tint: Color {
        switch self {
        case .global:
            .secondary
        case .podcast:
            .accentColor
        }
    }
}

private struct AutomaticRoutesEditor: View {
    @Bindable var settings: PodcastSettings

    let playlists: [Playlist]
    let onSave: () -> Void

    @State private var selectedSyncIDs: Set<String> = []
    @State private var isExpanded = false

    private var existingDocument: PodcastAutomaticRoutesDocument {
        PodcastAutomaticRoutesDocument(encodedString: settings.automaticRoutesJSON)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(playlists) { playlist in
                let syncID = stableID(for: playlist)
                Toggle(playlist.displayTitle, isOn: Binding(
                    get: { selectedSyncIDs.contains(syncID) },
                    set: { isSelected in
                        if isSelected {
                            selectedSyncIDs.insert(syncID)
                        } else {
                            selectedSyncIDs.remove(syncID)
                        }
                    }
                ))
            }

            if existingDocument.routes.contains(where: { route in
                playlists.contains { stableID(for: $0) == route.playlistSyncID } == false
            }) {
                Text("Some saved destinations are pending on this device or unavailable. They are kept by Save and will resolve when their manual playlist arrives; smart playlists are never routing targets.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button("Save destinations") {
                let localIDs = Set(playlists.map { stableID(for: $0) })
                let unresolvedRoutes = existingDocument.routes.filter {
                    localIDs.contains($0.playlistSyncID) == false
                }
                let localRoutes = playlists
                    .filter { selectedSyncIDs.contains(stableID(for: $0)) }
                    .map {
                        PodcastAutomaticRoute(
                            playlistSyncID: stableID(for: $0),
                            position: settings.playnextPosition
                        )
                    }
                let routes = unresolvedRoutes + localRoutes
                settings.automaticRoutesJSON = routes.isEmpty
                    ? nil
                    : PodcastAutomaticRoutesDocument(routes: routes).encodedString
                onSave()
            }
            .disabled(playlists.isEmpty && existingDocument.routes.isEmpty)

            Text("Choose one or more manual playlists. New episodes are inserted once in each available destination, in the selected order. Removing an episode later does not cause historical backfill.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } label: {
            Label("Additional destinations", systemImage: "arrow.triangle.branch")
        }
        .task {
            selectedSyncIDs = Set(existingDocument.routes.map(\.playlistSyncID))
                .intersection(Set(playlists.map { stableID(for: $0) }))
        }
    }

    private func stableID(for playlist: Playlist) -> String {
        playlist.storeSplitSyncID
    }
}

private struct SettingsSourceBadge: View {
    let source: SettingsSource

    var body: some View {
        Text(source.title)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(source.tint)
            .background(source.tint.opacity(0.12))
            .clipShape(Capsule())
    }
}

private struct SettingsControlLabel: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?

    init(title: LocalizedStringKey, detail: LocalizedStringKey? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .foregroundStyle(.primary)

            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

private struct SettingsNavigationRow: View {
    let title: String
    let summary: String
    let detail: String
    let systemImage: String
    var source: SettingsSource? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(.accent)
                .frame(width: 24, height: 24)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(LocalizedStringKey(title))
                        .foregroundStyle(.primary)

                    if let source {
                        SettingsSourceBadge(source: source)
                    }
                }

                Text(LocalizedStringKey(summary))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)

                Text(LocalizedStringKey(detail))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct PodcastSettingsNavigationRow: View {
    let podcast: Podcast

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            CoverImageView(
                podcast: podcast,
                cornerRadius: GroupedListRowStyle.artworkCornerRadius
            )
                .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Podcast-Specific Settings")
                        .foregroundStyle(.primary)

                    SettingsSourceBadge(source: .podcast)
                }

                Text(podcast.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)

                Text("Open this podcast's full settings for queue, downloads, episode handling, and chapter rules.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct GlobalSettingsCategoryRow: View {
    let category: GlobalSettingsCategory

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: category.systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(category.tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                    .foregroundStyle(.primary)

                Text(category.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct SettingsShortcutsIntegrationView: View {
    private let shortcutsURL = URL(string: "shortcuts://")!

    var body: some View {
        List {
            Section {
                Text("Up Next actions are available in Apple Shortcuts. Search for “Up Next” when adding an action to a shortcut or personal automation.")

                Link(destination: shortcutsURL) {
                    Label("Open Shortcuts", systemImage: "arrow.up.forward.app")
                }
            } header: {
                Text("Apple Shortcuts")
            }

            AutomationRecipeView(
                title: String(localized: "Refresh Podcasts When an Alarm Stops"),
                systemImage: "alarm",
                summary: String(localized: "Use this when you want fresh episodes waiting after your morning alarm."),
                steps: [
                    String(localized: "Open Shortcuts and switch to Automation."),
                    String(localized: "Create a new Personal Automation."),
                    String(localized: "Choose Alarm, then select Goes Off and the alarm you use."),
                    String(localized: "Add the Up Next action Refresh podcasts."),
                    String(localized: "Turn off Ask Before Running if you want this to happen quietly.")
                ]
            )

            AutomationRecipeView(
                title: String(localized: "Create Last Month’s Share Image"),
                systemImage: "calendar.badge.plus",
                summary: String(localized: "Run this on the first day of each month to create an image for the previous month."),
                steps: [
                    String(localized: "Open Shortcuts and switch to Automation."),
                    String(localized: "Create a new Personal Automation."),
                    String(localized: "Choose Time of Day, set it to monthly, and select day 1."),
                    String(localized: "Add the Up Next action Generate Podcast Share Image."),
                    String(localized: "Set Period to Month and When to Previous Period."),
                    String(localized: "Set Background to Automatic for Period."),
                    String(localized: "Choose the design and aspect ratio you want, then add Save File, Save to Photo Album, or Share.")
                ]
            )

            Section("Automatic Backgrounds") {
                Text("Automatic for Period picks the background from the data period, not from the day the shortcut runs. A shortcut running on 1 June with Previous Period uses May’s background.")
                Text("For yearly images, Automatic for Period uses the New Year background. For day, week, and month images, it uses the month containing the listening history.")
            }

            Section("Useful Outputs") {
                Text("Generate Podcast Share Image returns a PNG file. Shortcuts can pass that file to Save File, Save to Photo Album, Messages, Mail, or Share Sheet.")
                Text("To create multiple designs, add the Generate Podcast Share Image action more than once with different design values.")
            }
        }
        .listStyle(.inset)
        .navigationTitle("Shortcuts")
        .platformInlineNavigationTitle()
    }
}

private struct AutomationRecipeView: View {
    let title: String
    let systemImage: String
    let summary: String
    let steps: [String]

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(LocalizedStringKey(title))
                            .font(.headline)
                        Text(LocalizedStringKey(summary))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: systemImage)
                        .foregroundStyle(.accent)
                }

                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        AutomationStepRow(number: index + 1, text: step)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct AutomationStepRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))

            Text(LocalizedStringKey(text))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsBehaviorRow: View {
    let title: LocalizedStringKey
    let value: String
    let detail: LocalizedStringKey
    let source: SettingsSource

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                Text(title)
                Spacer()

                VStack(alignment: .trailing, spacing: 4) {
                    Text(value)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.trailing)

                    SettingsSourceBadge(source: source)
                }
            }

            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct SettingsReadOnlyNotice: View {
    let message: String
    let source: SettingsSource

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(source.tint)
                Text(source == .global ? "Following Global Defaults" : "Using Podcast Defaults")
                    .font(.subheadline.weight(.semibold))
            }

            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

/// Unlike the ordinary rule editor, these fields are a draft. Saving is the
/// explicit consent point for a per-podcast rule to enter synced settings.
private struct ChapterSkipRuleSuggestionReviewView: View {
    let suggestion: ChapterSkipRuleSuggestion
    let podcastTitle: String
    let customSettingsEnabled: Bool
    let existingRules: [skipKey]
    let onSave: (String, Operator) -> Bool

    @State private var keyword: String
    @State private var matchStyle: Operator = .Contains

    init(
        suggestion: ChapterSkipRuleSuggestion,
        podcastTitle: String,
        customSettingsEnabled: Bool,
        existingRules: [skipKey],
        onSave: @escaping (String, Operator) -> Bool
    ) {
        self.suggestion = suggestion
        self.podcastTitle = podcastTitle
        self.customSettingsEnabled = customSettingsEnabled
        self.existingRules = existingRules
        self.onSave = onSave
        _keyword = State(initialValue: suggestion.keyword)
    }

    var body: some View {
        Form {
            Section {
                Label(
                    "You skipped matching chapters in \(suggestion.skipCount) different episodes.",
                    systemImage: "lightbulb"
                )

                TextField("Keyword or phrase", text: $keyword)

                Picker("Match style", selection: $matchStyle) {
                    ForEach(Operator.allCases, id: \.self) { style in
                        Text(style.settingsLabel).tag(style)
                    }
                }

                Text("Preview: Skip chapters whose title contains “\(keyword)”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    _ = onSave(keyword, matchStyle)
                } label: {
                    Label("Save Chapter Skip Rule", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("Suggested for \(podcastTitle)")
            } footer: {
                Text(customSettingsEnabled
                     ? "Nothing changes until you save. This podcast-specific rule will sync through iCloud."
                     : "Saving enables podcast-specific settings. Existing custom preferences may become active again; new settings inherit your global defaults. The rule will sync through iCloud.")
            }

            if existingRules.isEmpty == false {
                Section("Currently Applied Rules") {
                    ForEach(Array(existingRules.enumerated()), id: \.offset) { _, rule in
                        Text(rule.previewDescription)
                    }
                }
            }

            Section {
                Text("Only the rules you save are synced. The listening patterns used to suggest this rule remain on this device.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Chapter Skip Rules")
        .platformInlineNavigationTitle()
    }
}

private struct ChapterRuleSettingsDetailView: View {
    @Environment(\.modelContext) private var context

    let settingsID: PersistentIdentifier

    let isEditable: Bool
    let source: SettingsSource
    let readOnlyMessage: String?
    let onChange: () -> Void

    private var settings: PodcastSettings? {
        context.existingModel(for: settingsID)
    }

    var body: some View {
        if let settings {
            ChapterRuleSettingsLoadedView(
                settings: settings,
                isEditable: isEditable,
                source: source,
                readOnlyMessage: readOnlyMessage,
                onChange: onChange
            )
        } else {
            List {
                Section {
                    Text("These chapter rules could not be loaded.")
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.inset)
            .navigationTitle("Chapter Rules")
            .platformInlineNavigationTitle()
        }
    }
}

private struct ChapterRuleSettingsLoadedView: View {
    @Bindable var settings: PodcastSettings

    let isEditable: Bool
    let source: SettingsSource
    let readOnlyMessage: String?
    let onChange: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let readOnlyMessage, isEditable == false {
                    SettingsReadOnlyNotice(message: readOnlyMessage, source: source)
                        .padding(.horizontal, 16)
                        .padding(.top, 16)
                }

                Text("How It Works")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 24)
                    .padding(.bottom, 8)

                ChapterRuleOverview(source: source)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                Divider()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)

                HStack {
                    Text("Rules")
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(settings.autoSkipKeywords.settingsSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.thinMaterial)
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

                if settings.autoSkipKeywords.isEmpty {
                    ChapterRuleEmptyState(isEditable: isEditable)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                } else if isEditable {
                    editableRuleCards
                } else {
                    readOnlyRuleCards
                }

                Text("Rules compare against chapter titles and mark matching chapters to be skipped.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                if isEditable {
                    Button {
                        settings.autoSkipKeywords.append(skipKey())
                        onChange()
                    } label: {
                        Label("Add Rule", systemImage: "plus.circle.fill")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                }
            }
            .padding(.bottom, 24)
        }
        .scrollIndicators(.visible)
        .navigationTitle("Chapter Rules")
        .platformInlineNavigationTitle()
    }

    @ViewBuilder
    private var editableRuleCards: some View {
        ForEach(Array(settings.autoSkipKeywords.enumerated()), id: \.offset) { index, rule in
            ChapterRuleEditorCard(
                ruleNumber: index + 1,
                rule: rule,
                keyword: Binding(
                    get: { rule.keyWord ?? "" },
                    set: {
                        settings.autoSkipKeywords[index].keyWord = $0
                        onChange()
                    }
                ),
                keyOperator: Binding(
                    get: { rule.keyOperator },
                    set: {
                        settings.autoSkipKeywords[index].keyOperator = $0
                        onChange()
                    }
                ),
                onRemove: {
                    settings.autoSkipKeywords.remove(at: index)
                    onChange()
                }
            )
            .listRowInsets(.init(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private var readOnlyRuleCards: some View {
        ForEach(Array(settings.autoSkipKeywords.enumerated()), id: \.offset) { index, rule in
            ChapterRuleReadOnlyCard(ruleNumber: index + 1, rule: rule, source: source)
                .listRowInsets(.init(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
        }
    }
}

private struct ChapterRuleOverview: View {
    let source: SettingsSource

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .foregroundStyle(source.tint)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Automatic Chapter Filtering")
                        .font(.subheadline.weight(.semibold))

                    Text("Matching chapter titles will be marked to skip as soon as chapter data is loaded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Use rules for repeated segments like ads, intros, and credits. Each rule checks the chapter title with a match style such as contains or starts with.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct ChapterRuleEmptyState: View {
    let isEditable: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                .font(.title2)
                .foregroundStyle(.secondary)

            VStack(spacing: 4) {
                Text(isEditable ? "No rules yet" : "No rules applied")
                    .font(.subheadline.weight(.semibold))

                Text(
                    isEditable
                    ? "Add a rule to skip recurring chapters like ads, intros, or credits."
                    : "This settings scope does not currently skip any chapters automatically."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

private struct ChapterRuleEditorCard: View {
    let ruleNumber: Int
    let rule: skipKey
    let keyword: Binding<String>
    let keyOperator: Binding<Operator>
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Label("Rule \(ruleNumber)", systemImage: "line.3.horizontal.decrease.circle")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                if rule.hasKeyword == false {
                    Text("Needs keyword")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.14))
                        .clipShape(Capsule())
                }

                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove rule \(ruleNumber)")
                .accessibilityHint("Deletes this chapter skip rule")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Match style")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker("Match style", selection: keyOperator) {
                    ForEach(Operator.allCases, id: \.self) { op in
                        Text(op.settingsLabel).tag(op)
                    }
                }
                .pickerStyle(.menu)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Keyword or phrase")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                TextField("e.g. ad break, intro, credits", text: keyword)
                    .textFieldStyle(.roundedBorder)
            }

            Text(rule.previewDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

private struct ChapterRuleReadOnlyCard: View {
    let ruleNumber: Int
    let rule: skipKey
    let source: SettingsSource

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Rule \(ruleNumber)", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(source.tint)

                Spacer()
                SettingsSourceBadge(source: source)
            }

            Text(rule.previewDescription)
                .font(.body)
                .foregroundStyle(.primary)

            if rule.hasKeyword == false {
                Text("This rule has no keyword yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

private struct AppControlsSettingsDetailView: View {
    @Bindable var settings: PodcastSettings

    let onChange: () -> Void

    var body: some View {
        Form {
            Section("Playback Continuation") {
                Toggle(
                    isOn: Binding(
                        get: { settings.getContinuousPlay },
                        set: {
                            settings.getContinuousPlay = $0
                            onChange()
                        }
                    )
                ) {
                    SettingsControlLabel(
                        title: "Continuous playback",
                        detail: "Automatically start the next queue item when an episode finishes."
                    )
                }
            }

            Section("Player Controls") {
                Toggle(
                    isOn: Binding(
                        get: { settings.enableInAppSlider },
                        set: {
                            settings.enableInAppSlider = $0
                            onChange()
                        }
                    )
                ) {
                    SettingsControlLabel(
                        title: "Now Playing slider",
                        detail: "Allow playback-position scrubbing in the app."
                    )
                }

                Toggle(
                    isOn: Binding(
                        get: { settings.enableSkipProtection },
                        set: {
                            settings.enableSkipProtection = $0
                            if $0 == false {
                                settings.enableSkipProtectionNotifications = false
                            }
                            onChange()
                        }
                    )
                ) {
                    SettingsControlLabel(
                        title: "Skip protection",
                        detail: "Show Undo for one minute after a seek of 90 seconds or more, or after changing episodes."
                    )
                }

#if canImport(UIKit)
                if settings.enableSkipProtection {
                    Toggle(
                        isOn: Binding(
                            get: { settings.enableSkipProtectionNotifications },
                            set: {
                                settings.enableSkipProtectionNotifications = $0
                                onChange()
                                if $0 {
                                    Task {
                                        await NotificationManager.shared.requestAuthorizationIfUndetermined()
                                    }
                                }
                            }
                        )
                    ) {
                        SettingsControlLabel(
                            title: "Undo notification",
                            detail: "Also send a local notification with an Undo action. It is removed after one minute."
                        )
                    }
                }
#endif

#if canImport(UIKit)
                Toggle(
                    isOn: Binding(
                        get: { settings.enableLockscreenSlider },
                        set: {
                            settings.enableLockscreenSlider = $0
                            onChange()
                        }
                    )
                ) {
                    SettingsControlLabel(
                        title: "Lock screen slider",
                        detail: "Allow scrubbing through system playback controls."
                    )
                }
#endif
            }
        }
        .formStyle(.grouped)
        .navigationTitle("App Controls")
        .platformInlineNavigationTitle()
    }
}

private struct PodcastOverridesManagementView: View {
    @Environment(\.modelContext) private var context
    @State private var settingsSaveError: String?
    @State private var pendingPodcast: Podcast?

    @Query(sort: \Podcast.title) private var podcasts: [Podcast]

    init(modelContainer: ModelContainer) {
        _ = modelContainer
    }

    private var podcastsUsingCustomSettings: [Podcast] {
        podcasts.filter { $0.settings?.isEnabled == true }
    }

    private var podcastsUsingGlobalSettings: [Podcast] {
        podcasts.filter { $0.settings?.isEnabled != true }
    }

    var body: some View {
        List {
            Section("Custom Settings") {
                if podcastsUsingCustomSettings.isEmpty {
                    Text("No podcasts are using custom settings yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(podcastsUsingCustomSettings) { podcast in
                        NavigationLink {
                            PodcastSpecificSettingsScreen(podcastID: podcast.persistentModelID)
                        } label: {
                            PodcastSettingsPodcastRow(
                                podcast: podcast,
                                detail: String(localized: "Open podcast-specific settings")
                            )
                        }
                    }
                }
            }

            Section("Using Global Defaults") {
                if podcastsUsingGlobalSettings.isEmpty {
                    Text("All podcasts already use custom settings.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(podcastsUsingGlobalSettings) { podcast in
                        HStack(spacing: 12) {
                            PodcastSettingsPodcastRow(
                                podcast: podcast,
                                detail: podcast.settings == nil
                                    ? "Currently following global defaults"
                                    : "Saved custom settings are inactive"
                            )

                            Spacer()

                            Button(podcast.settings == nil ? "Use Custom" : "Restore Custom") {
                                enableCustomSettingsFromList(for: podcast)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(podcast.feed == nil)
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .navigationTitle("Podcast Overrides")
        .platformInlineNavigationTitle()
        .alert("Couldn’t Save Settings", isPresented: Binding(
            get: { settingsSaveError != nil },
            set: { if $0 == false { settingsSaveError = nil } }
        )) {
            Button("Retry") { retryPendingSettingsSave() }
            Button(role: .cancel) { settingsSaveError = nil }
        } message: {
            Text(settingsSaveError ?? "Please try again.")
        }
    }

    private func enableCustomSettingsFromList(for podcast: Podcast) {
        do {
            try enableCustomSettings(for: podcast, in: context)
            try context.commitChangesIfNeeded()
            NotificationCenter.default.post(name: .podcastSettingsDidChange, object: nil)
            if let settings = podcast.settings, let feed = podcast.feed,
               let userStateContainer = ModelContainerManager.shared.preparedUserStateContainer {
                let snapshot = PortablePodcastPreferenceSnapshot.make(
                    settings: settings,
                    feedURL: feed,
                    defaultPlaylistSyncID: StoreSplitPlaylistSnapshotBuilder.syncID(
                        for: settings.defaultPlaylistID,
                        in: context
                    )
                )
                let publicationDate = Date.now
                Task {
                    let saved = await StoreSplitPreferenceSyncWriter(modelContainer: userStateContainer)
                        .upsert(snapshot, at: publicationDate)
                    if saved == false {
                        AppDiagnostics.log("Portable podcast settings sync failed for \(feed.redactedPodcastURLString)")
                    }
                }
            }
        } catch {
            pendingPodcast = podcast
            settingsSaveError = error.localizedDescription
            CrashBreadcrumbs.shared.record("custom_settings_change_failed", details: error.localizedDescription)
            return
        }
        guard let podcastFeed = podcast.feed else { return }
        Task {
            await EpisodeActor(modelContainer: context.container).applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
        }
    }

    private func retryPendingSettingsSave() {
        do {
            try context.commitChangesIfNeeded()
            guard let podcast = pendingPodcast else { return }
            pendingPodcast = nil
            settingsSaveError = nil
            NotificationCenter.default.post(name: .podcastSettingsDidChange, object: nil)
            if let settings = podcast.settings, let feed = podcast.feed,
               let userStateContainer = ModelContainerManager.shared.preparedUserStateContainer {
                let snapshot = PortablePodcastPreferenceSnapshot.make(
                    settings: settings,
                    feedURL: feed,
                    defaultPlaylistSyncID: StoreSplitPlaylistSnapshotBuilder.syncID(
                        for: settings.defaultPlaylistID,
                        in: context
                    )
                )
                let publicationDate = Date.now
                Task {
                    _ = await StoreSplitPreferenceSyncWriter(modelContainer: userStateContainer)
                        .upsert(snapshot, at: publicationDate)
                }
            }
            if let feed = podcast.feed {
                Task {
                    await EpisodeActor(modelContainer: context.container)
                        .applyAutomaticDownloadPolicy(for: feed, force: true)
                }
            }
        } catch {
            settingsSaveError = error.localizedDescription
        }
    }
}

@MainActor
private func ensureStandardSettings(in context: ModelContext) throws -> PodcastSettings {
    // A failed settings fetch is not evidence that the row is absent. Fetch it
    // before creating or repairing the default queue.
    let defaultSettingsTitle = "de.holgerkrupp.podbay.queue"
    var descriptor = FetchDescriptor<PodcastSettings>(
        predicate: #Predicate { $0.title == defaultSettingsTitle }
    )
    descriptor.fetchLimit = 1
    let existingSettings = try context.fetch(descriptor).first
    let defaultPlaylist = Playlist.ensureDefaultQueue(in: context)
    if let result = existingSettings {
        if result.defaultPlaylistID == nil {
            result.defaultPlaylistID = defaultPlaylist.id
            try context.commitChangesIfNeeded()
        }
        return result
    }

    let settings = PodcastSettings()
    settings.title = defaultSettingsTitle
    settings.defaultPlaylistID = defaultPlaylist.id
    context.insert(settings)
    try context.commitChangesIfNeeded()
    return settings
}

@MainActor
private func enableCustomSettings(for podcast: Podcast, in context: ModelContext) throws {
    let globalSettings = try ensureStandardSettings(in: context)

    if let settings = podcast.settings {
        settings.isEnabled = true
        if settings.fieldOverridesJSON == nil {
            settings.fieldOverridesJSON = PodcastSettingsOverridePayload
                .allCustomizableFields(from: settings)
                .encodedString
        }
        settings.podcast = podcast
        if settings.title == nil || settings.title?.isEmpty == true {
            settings.title = podcast.title
        }
    } else {
        let settings = PodcastSettings.makeCustomSettings(for: podcast, inheriting: globalSettings)
        context.insert(settings)
        podcast.settings = settings
    }

}

@MainActor
private func disableCustomSettings(for podcast: Podcast, in context: ModelContext) throws {
    podcast.settings?.isEnabled = false
}

private struct PodcastSettingsPodcastRow: View {
    let podcast: Podcast
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            CoverImageView(
                podcast: podcast,
                cornerRadius: GroupedListRowStyle.artworkCornerRadius
            )
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 2) {
                Text(podcast.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

private struct DeferredView<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

private struct GlobalPodcastSettingsScreen: View {
    @Environment(\.modelContext) private var context

    var body: some View {
        PodcastSettingsView(podcastID: nil, modelContainer: context.container)
    }
}

private struct PodcastSpecificSettingsScreen: View {
    @Environment(\.modelContext) private var context

    let podcastID: PersistentIdentifier

    var body: some View {
        PodcastSettingsView(podcastID: podcastID, modelContainer: context.container)
    }
}

private extension PodcastSettings {
    var queueAndPlaybackSummary: String {
        "\(newEpisodeDestination.settingsLabel) • \(playbackSpeed.formattedPlaybackSpeed) • \(archiveRetentionSummary) • \(autoDownloadSummary)"
    }

    var autoDownloadSummary: String {
        guard autoDownload else { return String(localized: "Auto-download off") }

        let count = max(autoDownloadEpisodeCount, 1)
        let episodes = String(localized: "\(count) episodes")
        let scope = autoDownloadIncludesArchivedEpisodes
            ? String(localized: "incl. back catalog")
            : String(localized: "inbox/history only")
        return [autoDownloadSelection.settingsLabel, episodes, autoDownloadNetworkMode.settingsLabel, scope]
            .joined(separator: ", ")
    }

    var appControlsSummary: String {
        let playback = getContinuousPlay ? String(localized: "Continuous play on") : String(localized: "Continuous play off")
        let sliders = enableInAppSlider || enableLockscreenSlider ? String(localized: "scrubbing available") : String(localized: "scrubbing off")
        let protection = enableSkipProtection ? String(localized: "skip protection on") : String(localized: "skip protection off")
        return "\(playback) • \(sliders) • \(protection)"
    }

    var transcriptionSummary: String {
        guard enableTranscriptions else {
            return String(localized: "Transcriptions off")
        }

        guard enableAutomaticOnDeviceTranscriptions else {
            return String(localized: "Automatic local fallback off")
        }

        if limitAutomaticOnDeviceTranscriptionsToCharging {
            return String(localized: "Automatic fallback only while charging")
        }

        return String(localized: "Automatic local fallback on")
    }

    var archiveFileRetentionDaysClamped: Int {
        max(archiveFileRetentionDays, 0)
    }

    var archiveRetentionSummary: String {
        return String(localized: "\(archiveFileRetentionDaysClamped) days")
    }

    var introSkipSecondsClamped: Int {
        max(Int((cutFront ?? 0).rounded()), 0)
    }

    var outroSkipSecondsClamped: Int {
        max(Int((cutEnd ?? 0).rounded()), 0)
    }

    var introSkipSummary: String {
        introSkipSecondsClamped == 1 ? "1 second" : "\(introSkipSecondsClamped) seconds"
    }

    var outroSkipSummary: String {
        outroSkipSecondsClamped == 1 ? "1 second" : "\(outroSkipSecondsClamped) seconds"
    }
}

private extension AutoDownloadSelection {
    var settingsLabel: String {
        switch self {
        case .newestUnplayed:
            String(localized: "Newest unplayed")
        case .oldestUnplayed:
            String(localized: "Oldest unplayed")
        }
    }
}

private extension AutoDownloadNetworkMode {
    var settingsLabel: String {
        switch self {
        case .wifiAndCellular:
            String(localized: "Wi-Fi + Cellular")
        case .wifiOnly:
            String(localized: "Wi-Fi only")
        }
    }
}

private extension NewEpisodeDestination {
    var settingsLabel: String {
        switch self {
        case .inbox:
            String(localized: "Inbox")
        case .top:
            String(localized: "Top of Playlist")
        case .bottom:
            String(localized: "Bottom of Playlist")
        case .nothing:
            String(localized: "Do Nothing")
        }
    }
}

private extension Operator {
    var settingsLabel: String {
        switch self {
        case .Is:
            String(localized: "Is exactly")
        case .Contains:
            String(localized: "Contains")
        case .StartsWith:
            String(localized: "Starts with")
        case .EndsWith:
            String(localized: "Ends with")
        }
    }

    var matchPreviewLabel: String {
        switch self {
        case .Is:
            String(localized: "is exactly")
        case .Contains:
            String(localized: "contains")
        case .StartsWith:
            String(localized: "starts with")
        case .EndsWith:
            String(localized: "ends with")
        }
    }
}

private extension skipKey {
    var trimmedKeyword: String {
        keyWord?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var hasKeyword: Bool {
        trimmedKeyword.isEmpty == false
    }

    var previewDescription: String {
        let visibleKeyword = hasKeyword ? "\"\(trimmedKeyword)\"" : String(localized: "a keyword")
        return String(localized: "Skip chapters when the title \(keyOperator.matchPreviewLabel) \(visibleKeyword).")
    }

    var ruleDescription: String {
        let visibleKeyword = hasKeyword ? trimmedKeyword : String(localized: "Empty keyword")
        return "\(keyOperator.settingsLabel): \(visibleKeyword)"
    }
}

private extension Optional where Wrapped == Float {
    var formattedPlaybackSpeed: String {
        String(format: "%.1fx", self ?? 1.0)
    }
}

private extension Bool {
    var enabledLabel: String {
        self ? String(localized: "On") : String(localized: "Off")
    }
}

private extension Array where Element == skipKey {
    var settingsSummary: String {
        let validRuleCount = self.reduce(into: 0) { count, rule in
            let keyword = rule.keyWord?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if keyword.isEmpty == false {
                count += 1
            }
        }

        switch validRuleCount {
        case 0:
            return String(localized: "No rules")
        default:
            return String(localized: "\(validRuleCount) rules")
        }
    }
}

#if DEBUG
struct PodcastSettingsView_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            let podcastWithCustomSettings = Podcast(feed: URL(string: "https://www.apple.com/podcasts/feed/id1491111222")!)
            PodcastSettingsView(podcast: podcastWithCustomSettings, modelContainer: ModelContainerManager.shared.container)
                .previewDisplayName("Podcast with Custom Settings")

            let podcastWithoutCustomSettings = Podcast(feed: URL(string: "https://www.apple.com/podcasts/feed/id1491111222")!)
            PodcastSettingsView(podcast: podcastWithoutCustomSettings, modelContainer: ModelContainerManager.shared.container)
                .previewDisplayName("Podcast with Global Settings")
        }
    }
}
#endif
