#if canImport(CarPlay)
import Foundation
import CarPlay
import Combine
import SwiftData

private final class CarPlayInboxNotificationObserver: @unchecked Sendable {
    private let token: NSObjectProtocol
    init(token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}

@MainActor
class CarPlayInbox {
    let interfaceController: CPInterfaceController
    let playlistActor: PlaylistModelActor
    private let episodeActor: EpisodeActor
    private let modelContext: ModelContext
    var template: CPListTemplate
    private var notificationObserver: CarPlayInboxNotificationObserver?
    private var artworkSettingsObserver: CarPlayInboxNotificationObserver?
    private var refreshProgressCancellable: AnyCancellable?
    private var refreshTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private lazy var refreshButton: CPBarButton = CPBarButton(title: String(localized: "Refresh")) { [weak self] _ in
        Task { @MainActor [weak self] in
            await self?.requestRefresh()
        }
    }
    private var refreshProgress = PodcastRefreshCoordinator.shared.progress
    private var isInvalidated = false
    private var generation = 0

    init(playlistActor: PlaylistModelActor, interfaceController: CPInterfaceController) {
        self.playlistActor = playlistActor
        self.interfaceController = interfaceController
        let container = playlistActor.modelContainer
        self.episodeActor = EpisodeActor(modelContainer: container)
        self.modelContext = ModelContext(container)
        self.template = CPListTemplate(title: String(localized: "Inbox"), sections: [])
        self.template.emptyViewTitleVariants = [String(localized: "Your Inbox is empty")]
        self.template.emptyViewSubtitleVariants = [String(localized: "New episodes will appear here.")]
        self.template.trailingNavigationBarButtons = [refreshButton]
        observeChanges()
        observeRefreshProgress()
        updateRefreshButton()
        scheduleRefresh()
    }

    deinit { refreshTask?.cancel(); artworkTask?.cancel() }

    func invalidate() {
        isInvalidated = true
        generation &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        notificationObserver = nil
        artworkSettingsObserver = nil
        refreshProgressCancellable = nil
    }

    func refreshForArtworkPreferenceChange() { scheduleRefresh() }

    private func observeChanges() {
        let token = NotificationCenter.default.addObserver(
            forName: .inboxDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        notificationObserver = CarPlayInboxNotificationObserver(token: token)
        let artworkToken = NotificationCenter.default.addObserver(
            forName: CarPlayArtworkSettings.didChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        artworkSettingsObserver = CarPlayInboxNotificationObserver(token: artworkToken)
    }

    private func observeRefreshProgress() {
        refreshProgressCancellable = PodcastRefreshCoordinator.shared.progressPublisher.sink { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshProgress = progress
                self.updateRefreshButton()
            }
        }
    }

    private func updateRefreshButton() {
        refreshButton.isEnabled = refreshProgress.isRefreshing == false
        refreshButton.title = refreshProgress.isRefreshing ? String(localized: "Refreshing…") : String(localized: "Refresh")
    }

    private func requestRefresh() async {
        guard isInvalidated == false, refreshProgress.isRefreshing == false else { return }

        await PodcastRefreshCoordinator.shared.refreshAllPodcasts(
            modelContainer: modelContext.container
        )
        guard isInvalidated == false else { return }

        let completedProgress = PodcastRefreshCoordinator.shared.progress
        scheduleRefresh()
        if completedProgress.errorMessage != nil {
            presentRefreshError()
        }
    }

    private func presentRefreshError() {
        guard isInvalidated == false else { return }
        let retry = CPAlertAction(title: String(localized: "Retry"), style: .default) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.requestRefresh()
            }
        }
        let cancel = CPAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in }
        let alert = CPAlertTemplate(
            titleVariants: [String(localized: "Refresh unavailable")],
            actions: [retry, cancel]
        )
        interfaceController.presentTemplate(alert, animated: true, completion: CarPlayDiagnostics.navigationResult)
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in await self?.setupTemplate() }
    }

    private func setupTemplate() async {
        artworkTask?.cancel()
        generation &+= 1
        let requestGeneration = generation
        let itemLimit = max(1, CPListTemplate.maximumItemCount)
        let fetchedEpisodes = loadInboxEpisodes(limit: itemLimit + 1)
        let needsMoreRow = fetchedEpisodes.count > itemLimit
        let visibleLimit = max(0, itemLimit - (needsMoreRow ? 1 : 0))
        let episodes = Array(fetchedEpisodes.prefix(visibleLimit))
        guard Task.isCancelled == false else { return }

        var imageTargets: [(item: CPListItem, url: URL)] = []
        let items = episodes.map { episode in
            let item = CPListItem(
                text: carPlayText(episode.title),
                detailText: carPlayText(episode.subtitle ?? episode.desc ?? episode.displayPodcastTitle),
                image: nil
            )
            item.userInfo = episode.summary
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                completion()
                self?.presentActions(episode)
            }
            if let url = episode.summary.cover ?? episode.summary.podcastCover {
                imageTargets.append((item, url))
            }
            return item
        }
        var visibleItems = items
        if needsMoreRow {
            visibleItems.append(CPListItem(
                text: String(localized: "Open Inbox on iPhone to see more"),
                detailText: nil,
                image: nil
            ))
        }
        template.updateSections(visibleItems.isEmpty ? [] : [CPListSection(items: visibleItems)])

        let targets = imageTargets
        let activeTemplate = template
        let maxPixelSize = CarPlayArtworkProvider.pixelBudget(
            displayScale: interfaceController.carTraitCollection.displayScale
        )
        artworkTask = Task { [weak self] in
            await CarPlayArtworkProvider.loadBounded(
                requests: targets.enumerated().map { (index: $0.offset, url: $0.element.url) },
                maxPixelSize: maxPixelSize
            ) { index, image in
                guard let self,
                      self.generation == requestGeneration,
                      self.template === activeTemplate,
                      Task.isCancelled == false else { return }
                targets[index].item.setImage(image)
            }
        }
    }

    private func loadInboxEpisodes(limit: Int) -> [Episode] {
        let predicate = #Predicate<Episode> { $0.metaData?.isInbox == true }
        let sortDescriptor = SortDescriptor<Episode>(\.publishDate, order: .reverse)
        var descriptor = FetchDescriptor<Episode>(predicate: predicate, sortBy: [sortDescriptor])
        descriptor.fetchLimit = limit
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    private func presentActions(_ episode: Episode) {
        let playlistActor = self.playlistActor
        let episodeActor = self.episodeActor
        let interfaceController = self.interfaceController
        let refreshTemplate = self.scheduleRefresh

        let playNext = CPAlertAction(title: String(localized: "Play Next"), style: .default) { _ in
            Task {
                if let url = episode.url {
                    try? await playlistActor.insert(episodeURL: url, after: Player.shared.currentEpisodeURL)
                    refreshTemplate()
                }
                interfaceController.dismissTemplate(animated: true, completion: CarPlayDiagnostics.navigationResult)
            }
        }
        let playLast = CPAlertAction(title: String(localized: "Play Last"), style: .default) { _ in
            Task {
                if let url = episode.url {
                    try? await playlistActor.add(episodeURL: url, to: .end)
                    refreshTemplate()
                }
                interfaceController.dismissTemplate(animated: true, completion: CarPlayDiagnostics.navigationResult)
            }
        }
        let removeFromInbox = CPAlertAction(title: String(localized: "Remove from Inbox"), style: .destructive) { _ in
            Task {
                await episodeActor.removeFromInbox(episode.url)
                refreshTemplate()
                interfaceController.dismissTemplate(animated: true, completion: CarPlayDiagnostics.navigationResult)
            }
        }
        let cancel = CPAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
            interfaceController.dismissTemplate(animated: true, completion: CarPlayDiagnostics.navigationResult)
        }
        let sheet = CPActionSheetTemplate(
            title: episode.title,
            message: episode.displayPodcastTitle,
            actions: [playNext, playLast, removeFromInbox, cancel]
        )
        interfaceController.presentTemplate(sheet, animated: true, completion: CarPlayDiagnostics.navigationResult)
    }

    private func carPlayText(_ text: String?) -> String {
        guard let text else { return "" }
        return (text.plainTextFromHTML() ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
