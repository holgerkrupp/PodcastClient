import Foundation
import Network
import SwiftData

actor AutoDownloadNetworkCoordinator {
    static let shared = AutoDownloadNetworkCoordinator()

    private let monitorQueue = DispatchQueue(label: "AutoDownloadNetworkCoordinator")
    private let minimumResumeInterval: TimeInterval = 60 * 10
    private var monitor: NWPathMonitor?
    private var modelContainer: ModelContainer?
    private var lastCanScheduleWiFiOnlyDownloads: Bool?
    private var lastResumeAttemptAt: Date?

    private func logAutoDownload(_ message: String) async {
        await MainActor.run {
            AppDiagnostics.log("[AutoDL] \(message)")
        }
    }

    func startMonitoringIfNeeded(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer

        guard monitor == nil else {
            return
        }

        Task {
            await logAutoDownload("network-monitor/start")
        }

        let monitor = NWPathMonitor()
        self.monitor = monitor

        monitor.pathUpdateHandler = { [weak self] path in
            let isConnected = path.status == .satisfied
            let isWiFiLikeConnection = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let canScheduleWiFiOnlyDownloads = isConnected && isWiFiLikeConnection

            Task {
                await self?.handleNetworkUpdate(
                    isConnected: isConnected,
                    isWiFiLikeConnection: isWiFiLikeConnection,
                    canScheduleWiFiOnlyDownloads: canScheduleWiFiOnlyDownloads
                )
            }
        }

        monitor.start(queue: monitorQueue)
    }

    private func handleNetworkUpdate(
        isConnected: Bool,
        isWiFiLikeConnection: Bool,
        canScheduleWiFiOnlyDownloads: Bool
    ) async {
        guard lastCanScheduleWiFiOnlyDownloads != canScheduleWiFiOnlyDownloads else {
            return
        }

        defer {
            lastCanScheduleWiFiOnlyDownloads = canScheduleWiFiOnlyDownloads
        }

        await logAutoDownload(
            "network-monitor/update connected=\(isConnected) wifiLike=\(isWiFiLikeConnection) canScheduleWiFiOnly=\(canScheduleWiFiOnlyDownloads)"
        )

        guard canScheduleWiFiOnlyDownloads else {
            await logAutoDownload("network-monitor/skip reason=wifi-not-available")
            return
        }

        await logAutoDownload("network-monitor/resume-waiting-downloads")
        await resumeWaitingAutoDownloads()
    }

    private func resumeWaitingAutoDownloads() async {
        guard let modelContainer else {
            await logAutoDownload("network-monitor/skip reason=no-model-container")
            return
        }

        let now = Date()
        if let lastResumeAttemptAt,
           now.timeIntervalSince(lastResumeAttemptAt) < minimumResumeInterval {
            // A prior path update may have arrived while playlist policy was in
            // its cooldown. Durable intents are a trailing edge, so drain them
            // even when the network monitor's broader resume throttle is active.
            if PlaylistAutoDownloadIntentStore.shared.pendingPlaylistIDs().isEmpty == false {
                await logAutoDownload("network-monitor/resume-pending-playlists despite-throttle")
                PlaylistAutoDownloadCoordinator.scheduleAll(
                    modelContainer: modelContainer,
                    force: true
                )
            }
            await logAutoDownload("network-monitor/skip reason=recently-ran")
            return
        }
        lastResumeAttemptAt = now

        // Playlist downloads share the global network preference, so a playlist
        // that deferred on cellular has to be retried from here too.
        // Route through the scheduler so pending add intents are drained and
        // acknowledged, not just swept.
        let playlistService = PlaylistAutoDownloadService(modelContainer: modelContainer)
        if await playlistService.hasPlaylistsWithAutoDownload()
            || PlaylistAutoDownloadIntentStore.shared.pendingPlaylistIDs().isEmpty == false {
            await logAutoDownload("network-monitor/resume-playlist-downloads")
            PlaylistAutoDownloadCoordinator.scheduleAll(
                modelContainer: modelContainer,
                force: true
            )
        }

        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        let podcastFeeds = await settingsActor.podcastFeedsRequiringAutoDownloadReconciliationOnWiFi()
        guard podcastFeeds.isEmpty == false else {
            await logAutoDownload("network-monitor/skip reason=no-wifi-only-podcasts")
            return
        }

        await logAutoDownload("network-monitor/apply count=\(podcastFeeds.count)")

        let episodeActor = EpisodeActor(modelContainer: modelContainer)
        for podcastFeed in podcastFeeds {
            await logAutoDownload("network-monitor/apply feed=\(podcastFeed.redactedPodcastURLString)")
            await episodeActor.applyAutomaticDownloadPolicy(for: podcastFeed, force: true)
        }
    }
}
