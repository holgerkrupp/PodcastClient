#if canImport(CarPlay)
import Foundation
import CarPlay
import SwiftData
import os

private final class CarPlayPlayNextNotificationObserver: @unchecked Sendable {
    private let token: NSObjectProtocol
    init(token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}

@MainActor
class CarPlayPlayNext {
    /// Rows past this keep text only; a long queue otherwise hands the
    /// CarPlay host dozens of images at once.
    static let artworkRowLimit = 24
    /// Library notifications arrive in bursts; one template update covers them.
    static let notificationCoalescingDelay: Duration = .milliseconds(500)
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "UpNext", category: "CarPlayScene")
    var playlistActor: PlaylistModelActor
    let interfaceController: CPInterfaceController
    var template: CPListTemplate
    private var episodes: [EpisodeSummary] = []
    private var notificationObserver: CarPlayPlayNextNotificationObserver?
    private var artworkSettingsObserver: CarPlayPlayNextNotificationObserver?
    private var appearanceSettingsObserver: CarPlayPlayNextNotificationObserver?
    private var refreshTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var inbox: CarPlayInbox?
    private var collectionSelection: CarPlayCollectionSelection?
    private var textChapterList: CarPlayChapterMarkList?
    private var generation = 0
    private var selectedPlaylistID: UUID?
    private var selectedPlaylistTitle: String = Playlist.localizedQueueName
    /// What the template shows now, so an identical refresh leaves the host alone.
    private var publishedSignature: [String]?
    private var artworkHandoffCount = 0

    init(playlistActor: PlaylistModelActor, interfaceController: CPInterfaceController) {
        self.playlistActor = playlistActor
        self.interfaceController = interfaceController
        self.selectedPlaylistID = Playlist.resolvePlaylistID(
            from: UserDefaults.standard.string(forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        )
        self.template = CPListTemplate(title: Playlist.localizedQueueName, sections: [])
        observeChanges()
        scheduleRefresh()
    }

    deinit {
        refreshTask?.cancel()
        artworkTask?.cancel()
    }

    func invalidate() {
        generation &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        inbox?.invalidate()
        inbox = nil
        collectionSelection = nil
        textChapterList?.invalidate()
        textChapterList = nil
        notificationObserver = nil
        artworkSettingsObserver = nil
        appearanceSettingsObserver = nil
    }

    func refreshForArtworkPreferenceChange() { scheduleRefresh() }

    private func observeChanges() {
        let token = NotificationCenter.default.addObserver(
            forName: .inboxDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh(after: Self.notificationCoalescingDelay) }
        }
        notificationObserver = CarPlayPlayNextNotificationObserver(token: token)
        let artworkToken = NotificationCenter.default.addObserver(
            forName: CarPlayArtworkSettings.didChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        artworkSettingsObserver = CarPlayPlayNextNotificationObserver(token: artworkToken)
        let appearanceToken = NotificationCenter.default.addObserver(
            forName: UpNextVisualDesignPreference.carPlayEpisodeDurationDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        appearanceSettingsObserver = CarPlayPlayNextNotificationObserver(token: appearanceToken)
    }

    private func scheduleRefresh(after delay: Duration? = nil) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            if let delay {
                try? await Task.sleep(for: delay)
                guard Task.isCancelled == false else { return }
            }
            await self?.setupTemplate()
        }
    }

    private func setupTemplate() async {
        let startedAt = ContinuousClock.now
        generation &+= 1
        let requestGeneration = generation
        await refreshEpisodeList()
        guard Task.isCancelled == false, requestGeneration == generation else { return }

        let current = Player.shared.currentEpisode
        let currentEpisodeURL = Player.shared.currentEpisodeURL
        let showsEpisodeDuration = UpNextVisualDesignPreference.showCarPlayEpisodeDuration()
        let queueEpisodes = episodes.filter { episode in
            guard let currentEpisodeURL else { return true }
            return episode.url != currentEpisodeURL
        }
        let totalLimit = max(1, CPListTemplate.maximumItemCount)
        let currentCount = current == nil ? 0 : 1
        let playbackActionsCount = current != nil && CarPlayArtworkSettings.showArtwork == false ? 1 : 0
        let needsMoreRow = currentCount + playbackActionsCount + queueEpisodes.count > totalLimit
        let availableQueueCount = max(0, totalLimit - currentCount - playbackActionsCount - (needsMoreRow ? 1 : 0))
        let displayedEpisodes = Array(queueEpisodes.prefix(availableQueueCount))
        let signature = [
            "\(CarPlayArtworkSettings.showArtwork)|\(showsEpisodeDuration)|\(needsMoreRow)|\(ObjectIdentifier(template).hashValue)",
            "current|\(currentEpisodeURL?.absoluteString ?? "")|\(current?.title ?? "")|\(current?.duration ?? 0)"
        ] + displayedEpisodes.map { episode in
            "\(episode.url?.absoluteString ?? "")|\(episode.title ?? "")|\(episode.desc ?? "")|\(episode.duration ?? 0)|\(episode.cover?.absoluteString ?? episode.podcastCover?.absoluteString ?? "")"
        }
        guard signature != publishedSignature else {
            logger.debug("Queue template unchanged; update skipped")
            return
        }
        artworkTask?.cancel()
        publishedSignature = signature
        var sections: [CPListSection] = []
        var imageTargets: [(item: CPListItem, url: URL)] = []

        if let current {
            let currentItem = CPListItem(
                text: carPlayText(current.title),
                detailText: episodeDetailText(
                    current.summary,
                    showsDuration: showsEpisodeDuration
                ),
                image: nil
            )
            currentItem.userInfo = current
            currentItem.isPlaying = true
            currentItem.accessoryType = .disclosureIndicator
            currentItem.handler = { [weak self] _, completion in
                completion()
                guard let self else { return }
                let controller = self.interfaceController
                Task { await Player.shared.playEpisode(current.url) }
                controller.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: CarPlayDiagnostics.navigationResult)
            }
            if let url = current.summary.cover ?? current.summary.podcastCover {
                imageTargets.append((currentItem, url))
            }
            var currentItems = [currentItem]
            if CarPlayArtworkSettings.showArtwork == false {
                let actionsItem = CPListItem(text: String(localized: "Playback actions"), detailText: String(localized: "Chapters and bookmark"), image: nil)
                actionsItem.accessoryType = .disclosureIndicator
                actionsItem.handler = { [weak self] _, completion in
                    completion()
                    self?.showTextPlaybackActions()
                }
                currentItems.append(actionsItem)
            }
            sections.append(CPListSection(items: currentItems))
        }

        let queueItems = displayedEpisodes.map { episode in
            let item = CPListItem(
                text: carPlayText(episode.title),
                detailText: episodeDetailText(
                    episode,
                    showsDuration: showsEpisodeDuration
                ),
                image: nil
            )
            item.userInfo = episode
            item.accessoryType = .disclosureIndicator
            item.isPlaying = episode.url == currentEpisodeURL
            item.handler = { [weak self] _, completion in
                completion()
                guard let self else { return }
                let controller = self.interfaceController
                controller.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: CarPlayDiagnostics.navigationResult)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if episode.url == Player.shared.currentEpisodeURL {
                        Player.shared.play()
                    } else {
                        await Player.shared.playEpisode(episode.url)
                    }
                    self.scheduleRefresh()
                }
            }
            if let url = episode.cover ?? episode.podcastCover {
                imageTargets.append((item, url))
            }
            return item
        }
        if queueItems.isEmpty == false {
            sections.append(CPListSection(items: queueItems))
        }

        if needsMoreRow, totalLimit > 0 {
            let moreItem = CPListItem(
                text: String(localized: "Open Up Next on iPhone to see more"),
                detailText: nil,
                image: nil
            )
            if sections.isEmpty {
                sections.append(CPListSection(items: [moreItem]))
            } else if let lastSection = sections.last {
                sections[sections.count - 1] = CPListSection(
                    items: lastSection.items + [moreItem]
                )
            }
        }

        template.updateSections(sections)
        configureNavigationButtons()
        let rowCount = sections.reduce(0) { $0 + $1.items.count }
        logger.info("Queue template published; rows=\(rowCount) elapsedMs=\(Self.milliseconds(since: startedAt))")

        guard CarPlayArtworkSettings.showArtwork else { return }
        let displayScale = interfaceController.carTraitCollection.displayScale
        let maxPixelSize = CarPlayArtworkProvider.pixelBudget(displayScale: displayScale)
        let targets = Array(imageTargets.prefix(Self.artworkRowLimit))
        let activeTemplate = template
        let logger = logger
        artworkTask = Task { [weak self] in
            let artworkStartedAt = ContinuousClock.now
            self?.artworkHandoffCount = 0
            await CarPlayArtworkProvider.loadBounded(
                requests: targets.enumerated().map { (index: $0.offset, url: $0.element.url) },
                maxPixelSize: maxPixelSize
            ) { index, image in
                guard let self,
                      self.generation == requestGeneration,
                      self.template === activeTemplate,
                      Task.isCancelled == false else { return }
                targets[index].item.setImage(image)
                self.artworkHandoffCount += 1
            }
            let handedOff = self?.artworkHandoffCount ?? 0
            logger.info("Queue artwork handed off; images=\(handedOff) requested=\(targets.count) cancelled=\(Task.isCancelled, privacy: .public) elapsedMs=\(Self.milliseconds(since: artworkStartedAt))")
        }
    }

    nonisolated static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func showTextPlaybackActions() {
        var actions: [CPListItem] = []
        if Player.shared.currentEpisode?.preferredChapters.isEmpty == false {
            let chaptersItem = CPListItem(text: String(localized: "Chapters"), detailText: nil, image: nil)
            chaptersItem.accessoryType = .disclosureIndicator
            chaptersItem.handler = { [weak self] _, completion in
                completion()
                guard let self else { return }
                let chapterList = CarPlayChapterMarkList(interfaceController: self.interfaceController)
                self.textChapterList?.invalidate()
                self.textChapterList = chapterList
                self.interfaceController.pushTemplate(chapterList.template, animated: true, completion: CarPlayDiagnostics.navigationResult)
            }
            actions.append(chaptersItem)
        }
        let bookmarkItem = CPListItem(text: String(localized: "Bookmark current position"), detailText: nil, image: nil)
        bookmarkItem.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            Task {
                do {
                    try await Player.shared.createBookmark()
                    self.interfaceController.popTemplate(animated: true, completion: CarPlayDiagnostics.navigationResult)
                } catch {
                    self.showBookmarkError(error.localizedDescription)
                }
                completion()
            }
        }
        actions.append(bookmarkItem)
        let actionTemplate = CPListTemplate(title: String(localized: "Playback actions"), sections: [CPListSection(items: actions)])
        interfaceController.pushTemplate(actionTemplate, animated: true, completion: CarPlayDiagnostics.navigationResult)
    }

    private func showBookmarkError(_ message: String) {
        let ok = CPAlertAction(title: String(localized: "OK"), style: .default) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: CarPlayDiagnostics.navigationResult)
        }
        let alert = CPAlertTemplate(titleVariants: [message], actions: [ok])
        interfaceController.presentTemplate(alert, animated: true, completion: CarPlayDiagnostics.navigationResult)
    }

    private func configureNavigationButtons() {
        let inboxButton = CPBarButton(title: String(localized: "Inbox")) { [weak self] _ in
            guard let self else { return }
            let inbox = CarPlayInbox(
                playlistActor: self.playlistActor,
                interfaceController: self.interfaceController
            )
            self.inbox?.invalidate()
            self.inbox = inbox
            self.interfaceController.pushTemplate(inbox.template, animated: true, completion: CarPlayDiagnostics.navigationResult)
        }
        let playlistsButton = CPBarButton(title: String(localized: "Playlists")) { [weak self] _ in
            self?.presentPlaylistSelection()
        }
        let collectionsButton = CPBarButton(title: String(localized: "Collections")) { [weak self] _ in
            self?.presentCollectionSelection()
        }
        template.leadingNavigationBarButtons = [playlistsButton, collectionsButton]
        template.trailingNavigationBarButtons = [inboxButton]
    }

    private func refreshEpisodeList() async {
        episodes = (try? await playlistActor.orderedEpisodeSummaries(
            limit: max(1, CPListTemplate.maximumItemCount) + 1
        )) ?? []
    }

    private func carPlayText(_ text: String?) -> String {
        guard let text else { return "" }
        return (text.plainTextFromHTML() ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func episodeDetailText(
        _ episode: EpisodeSummary,
        showsDuration: Bool
    ) -> String {
        CarPlayEpisodeRowText.secondaryText(
            baseText: carPlayText(episode.desc ?? episode.title),
            duration: episode.duration,
            showsDuration: showsDuration
        )
    }

    private func presentPlaylistSelection() {
        let selector = CarPlayPlaylistSelection(
            modelContainer: playlistActor.modelContainer,
            selectedPlaylistID: selectedPlaylistID
        ) { [weak self] selectedID, selectedTitle in
            guard let self else { return }
            self.applyPlaylistSelection(id: selectedID, title: selectedTitle)
        }
        interfaceController.pushTemplate(selector.template, animated: true, completion: CarPlayDiagnostics.navigationResult)
    }

    private func presentCollectionSelection() {
        let selector = CarPlayCollectionSelection(
            modelContainer: playlistActor.modelContainer,
            interfaceController: interfaceController
        )
        collectionSelection = selector
        interfaceController.pushTemplate(selector.template, animated: true, completion: CarPlayDiagnostics.navigationResult)
    }

    private func applyPlaylistSelection(id: UUID, title: String) {
        guard let newPlaylistActor = try? PlaylistModelActor(
            modelContainer: playlistActor.modelContainer,
            playlistID: id
        ) else { return }

        playlistActor = newPlaylistActor
        selectedPlaylistID = id
        selectedPlaylistTitle = title
        UserDefaults.standard.set(id.uuidString, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        artworkTask?.cancel()
        publishedSignature = nil
        template = CPListTemplate(title: selectedPlaylistTitle, sections: [])
        interfaceController.setRootTemplate(template, animated: true, completion: CarPlayDiagnostics.navigationResult)
        scheduleRefresh()
    }
}
#endif
