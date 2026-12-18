import Foundation
import AVFoundation
import SwiftData
#if canImport(UIKit)
import UIKit
#endif
#if canImport(WatchConnectivity)
import WatchConnectivity

@MainActor
final class PhoneWatchSyncController: NSObject {
    static let shared = PhoneWatchSyncController()

    private let session: WCSession? = WCSession.isSupported() ? WCSession.default : nil
    private let defaults = UserDefaults.standard
    private let maximumOutstandingFileTransfers = 2
    private let refreshDebounceNanoseconds: UInt64 = 750_000_000
    private let stallCheckInterval: Duration = .seconds(60)
    private static let cachedSnapshotDefaultsKey = "watch.sync.lastPushedSnapshot"

    private var lastStorageReport: WatchStorageReport?
    private var pendingTransferEpisodeIDs: Set<String> = []
    private var requestedFileTransferEpisodeIDs: Set<String> = []
    private var transferProgressByEpisodeID: [String: Double] = [:]
    /// KVO observations keyed by transfer identity (episode + queue time), so
    /// a restarted transfer for the same episode gets its own observer and the
    /// obsolete one is dropped.
    private var transferProgressObservers: [String: NSKeyValueObservation] = [:]
    private var stallTracker = WatchTransferStallTracker()
    private var progressThrottle = WatchProgressPushThrottle()
    private var pendingProgressFlushTask: Task<Void, Never>?
    private var stallCheckTask: Task<Void, Never>?
    private var refreshDeferredUntilActivation = false
    private var lastPushedSnapshot: WatchSyncSnapshot?
    private var lastPushedSnapshotSignature: String?
    private var lastPushedContentSignature: String?
    private var lastPersistedContentSignature: String?
    private var pendingRefreshTask: Task<Void, Never>?
    private var isRefreshing = false
    private var needsAnotherRefresh = false
    private var pendingForcePush = false
    private var handledCommandIDs: Set<UUID> = []
    private var handledCommandIDOrder: [UUID] = []
    private let maximumHandledCommandIDs = 100

    private override init() {
        lastPushedSnapshot = Self.loadCachedSnapshot()
        super.init()
        if let lastPushedSnapshot {
            let content = contentSignature(lastPushedSnapshot)
            lastPushedContentSignature = content
            lastPersistedContentSignature = content
            lastPushedSnapshotSignature = snapshotSignature(lastPushedSnapshot, contentSignature: content)
        }
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    // Force only explicit recovery/initial handshake requests. Ordinary
    // queue changes are signature-checked to avoid redundant WCSession work.
    func refreshSnapshotAndTransfers(forcePush: Bool = false) async {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        await performRefreshSnapshotAndTransfers(forcePush: forcePush)
    }

    private func refreshSnapshotAndTransfersFromDebounce() async {
        pendingRefreshTask = nil
        await performRefreshSnapshotAndTransfers(forcePush: false)
    }

    private func performRefreshSnapshotAndTransfers(forcePush: Bool) async {
        guard let session else { return }
        // Pairing/install state and every transport call are only valid once
        // the session is activated. Remember one refresh for the activation
        // callback instead of touching an inactive session.
        guard session.activationState == .activated else {
            refreshDeferredUntilActivation = true
            #if DEBUG
            print("Watch sync deferred refresh until WCSession activation")
            #endif
            return
        }
        guard session.isPaired, session.isWatchAppInstalled else { return }
        // WatchConnectivity may wake the phone while its scene is backgrounded.
        // Rebuilding SwiftData state then has only a ten-second watchdog
        // allowance. Re-deliver the durable last snapshot instead of opening
        // the database and risking a scene-update watchdog termination.
        guard isBackgrounded == false else {
            pushCachedSnapshot(via: session)
            return
        }
        guard Task.isCancelled == false else { return }
        guard let container = await ModelContainerManager.shared
            .prepareContainerForExternalEntryPoint() else {
            return
        }
        guard Task.isCancelled == false, isBackgrounded == false else { return }

        // Building the snapshot now hands the main actor back, so a second
        // refresh can start while this one waits. Coalesce them: two runs
        // interleaving would queue the same file transfers twice.
        guard isRefreshing == false else {
            needsAnotherRefresh = true
            pendingForcePush = pendingForcePush || forcePush
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        var force = forcePush
        repeat {
            guard Task.isCancelled == false, isBackgrounded == false else { break }
            needsAnotherRefresh = false
            await pushRefreshedSnapshot(forcePush: force, via: session, container: container)
            force = pendingForcePush
            pendingForcePush = false
        } while needsAnotherRefresh
    }

    private func pushRefreshedSnapshot(
        forcePush: Bool,
        via session: WCSession,
        container: ModelContainer
    ) async {
        reconcileOutstandingFileTransfers(via: session)
        let bundle = await makeSnapshotBundle(container: container)
        guard Task.isCancelled == false, isBackgrounded == false else { return }
        pushSnapshot(bundle.snapshot, via: session, force: forcePush)
        let didQueueTransfers = syncPlaylistFilesIfPossible(bundle, via: session)
        if didQueueTransfers {
            // Transfer state is the only part that changed. Reusing this
            // bundle avoids a second full SwiftData snapshot build.
            pushSnapshot(snapshotWithCurrentTransferState(from: bundle.snapshot), via: session, force: true)
        }
        scheduleStallCheckIfNeeded()
    }

    func refreshSnapshotAndTransfersSoon() {
        pendingRefreshTask?.cancel()
        let delay = refreshDebounceNanoseconds
        pendingRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.refreshSnapshotAndTransfersFromDebounce()
        }
    }

    /// Builds the snapshot on a background model actor.
    ///
    /// Everything below this call touches the store: the playlist, the inbox,
    /// every chapter of every queued episode. Running it here on the main actor
    /// blocked the main thread until the store was free, which the scene-update
    /// watchdog answers by killing the app.
    private func playlistSelectionSummary(container: ModelContainer) async -> WatchPlaylistSelectionSummary {
        await PhoneWatchSnapshotBuilder(
            modelContainer: container
        ).playlistSelectionSummary()
    }

    private func makeSnapshotBundle(container: ModelContainer) async -> WatchSnapshotBundle {
        let input = WatchSnapshotInput(
            phoneTransferEpisodeIDs: Array(pendingTransferEpisodeIDs).sorted(),
            phoneTransferProgressByEpisodeID: filteredTransferProgress(),
            phonePlaybackState: makePhonePlaybackState()
        )

        return await PhoneWatchSnapshotBuilder(
            modelContainer: container
        ).makeBundle(input: input)
    }


    private func makePhonePlaybackState() -> WatchPhonePlaybackState {
        let player = Player.shared
        return WatchPhonePlaybackState(
            generatedAt: .now,
            currentEpisodeURL: player.currentEpisodeURL?.absoluteString,
            playPosition: max(player.playPosition, 0),
            duration: player.currentEpisode?.duration,
            isPlaying: player.isPlaying,
            isBuffering: false,
            playbackRate: player.playbackRate,
            outputName: AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName
        )
    }

    /// `knownContentSignature` lets progress-only pushes, which reuse the
    /// last pushed playlist/inbox unchanged, skip re-hashing the library.
    private func pushSnapshot(
        _ snapshot: WatchSyncSnapshot,
        via session: WCSession,
        force: Bool = false,
        knownContentSignature: String? = nil
    ) {
        guard session.activationState == .activated else {
            refreshDeferredUntilActivation = true
            return
        }
        let content = knownContentSignature ?? contentSignature(snapshot)
        let signature = snapshotSignature(snapshot, contentSignature: content)
        guard force || signature != lastPushedSnapshotSignature else {
            #if DEBUG
            print("Watch sync skipped unchanged snapshot")
            #endif
            return
        }

        // Encode once; the same bytes go to the context, the live message and
        // (when the library content changed) the durable cache.
        guard let data = WatchSyncTransport.encode(snapshot) else { return }

        do {
            try session.updateApplicationContext([
                WatchSyncTransport.snapshotContextKey: data
            ])
            if session.isReachable {
                session.sendMessage(
                    [WatchSyncTransport.snapshotContextKey: data],
                    replyHandler: nil,
                    errorHandler: nil
                )
            }
            lastPushedSnapshot = snapshot
            lastPushedSnapshotSignature = signature
            lastPushedContentSignature = content
            progressThrottle.recordPush(at: .now)
            // Transfer progress and phone playback state are rebuilt from live
            // state whenever the cache is re-delivered, so only library
            // content changes need a durable write.
            if content != lastPersistedContentSignature {
                defaults.set(data, forKey: Self.cachedSnapshotDefaultsKey)
                lastPersistedContentSignature = content
            }
            #if DEBUG
            print("Watch sync pushed snapshot: playlist=\(snapshot.playlist.count), inbox=\(snapshot.inbox.count), transfers=\(snapshot.phoneTransferEpisodeIDs.count)")
            #endif
        } catch {
            #if DEBUG
            print("Failed to push watch snapshot: \(WatchSyncLogRedaction.describe(error))")
            #endif
        }
    }

    private func snapshotSignature(_ snapshot: WatchSyncSnapshot, contentSignature content: String) -> String {
        let transferSignature = snapshot.phoneTransferEpisodeIDs.sorted().joined(separator: ",")
        let progressSignature = snapshot.phoneTransferProgressByEpisodeID
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\(Int(($0.value * 100).rounded()))" }
            .joined(separator: ",")
        let phoneStateSignature = snapshot.phonePlaybackState.map { state in
            return [
                state.currentEpisodeURL ?? "",
                "\(state.duration ?? 0)",
                "\(state.isPlaying)",
                "\(state.isBuffering)",
                "\(state.playbackRate)",
                state.outputName ?? ""
            ].joined(separator: "|")
        } ?? ""

        return [content, transferSignature, progressSignature, phoneStateSignature]
            .joined(separator: "\u{1F}")
    }

    /// Library content only: everything except transfer progress and live
    /// phone playback state.
    private func contentSignature(_ snapshot: WatchSyncSnapshot) -> String {
        let playlistSignature = snapshot.playlist.map(syncEpisodeSignature).joined(separator: "\n")
        let inboxSignature = snapshot.inbox.map(syncEpisodeSignature).joined(separator: "\n")
        let playlistsSignature = snapshot.playlists.map {
            "\($0.id)|\($0.title)|\($0.symbolName)|\($0.isSelected)|\($0.isDefault)"
        }.joined(separator: "\n")
        return [
            playlistSignature,
            inboxSignature,
            playlistsSignature,
            snapshot.selectedPlaylistID ?? "",
            snapshot.selectedPlaylistTitle,
            "\(snapshot.skipBackSeconds)",
            "\(snapshot.skipForwardSeconds)",
            "\(snapshot.playbackSettings)",
            "\(snapshot.networkTrackingProtectionEnabled)"
        ].joined(separator: "\u{1F}")
    }

    private var isBackgrounded: Bool {
        #if canImport(UIKit)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    private func pushCachedSnapshot(via session: WCSession) {
        guard let lastPushedSnapshot else { return }
        pushSnapshot(
            snapshotWithCurrentTransferState(from: lastPushedSnapshot),
            via: session,
            force: true,
            knownContentSignature: lastPushedContentSignature
        )
    }

    private static func loadCachedSnapshot() -> WatchSyncSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: cachedSnapshotDefaultsKey) else {
            return nil
        }
        return WatchSyncTransport.decode(WatchSyncSnapshot.self, from: data)
    }

    private func syncEpisodeSignature(_ episode: WatchSyncEpisode) -> String {
        let chapterSignature = episode.chapters.map {
            "\($0.id)|\($0.title)|\($0.start)|\($0.duration ?? 0)|\($0.imageURL ?? "")|\($0.shouldPlay)"
        }.joined(separator: ";")
        return [
            episode.episodeURL,
            episode.audioURL,
            episode.podcastFeedURL ?? "",
            episode.title,
            episode.subtitle ?? "",
            episode.podcastTitle ?? "",
            "\(episode.publishDate?.timeIntervalSince1970 ?? 0)",
            "\(episode.duration ?? 0)",
            episode.imageURL ?? "",
            "\(episode.phoneHasLocalFile)",
            "\(episode.fileSize ?? 0)",
            chapterSignature,
            "\(String(describing: episode.playbackSettings))",
            "\(String(describing: episode.networkTrackingProtectionEnabled))"
        ].joined(separator: "|")
    }

    @discardableResult
    private func syncPlaylistFilesIfPossible(_ bundle: WatchSnapshotBundle, via session: WCSession) -> Bool {
        let storageReport: WatchStorageReport
        if let lastStorageReport {
            storageReport = lastStorageReport
        } else {
            storageReport = provisionalStorageReport()
            #if DEBUG
            print("Watch sync using provisional storage report while waiting for watch")
            #endif
        }

        var remainingBudget = max(storageReport.maxStorageBytes - storageReport.usedBytes, 0)
        let downloadedEpisodeIDs = Set(storageReport.downloadedEpisodeIDs)
        var didQueueTransfers = false

        let requestedEpisodeIDs = requestedFileTransferEpisodeIDs
        guard requestedEpisodeIDs.isEmpty == false else { return false }

        for episode in bundle.snapshot.playlist where requestedEpisodeIDs.contains(episode.episodeURL) {
            #if DEBUG
            let diagnosticID = WatchSyncLogRedaction.diagnosticID(for: episode.episodeURL)
            #endif
            guard pendingTransferEpisodeIDs.count < maximumOutstandingFileTransfers else {
                #if DEBUG
                print("Watch sync paused file transfer queue: \(pendingTransferEpisodeIDs.count) transfer(s) already outstanding")
                #endif
                break
            }

            guard let candidate = bundle.transferCandidates[episode.episodeURL] else {
                requestedFileTransferEpisodeIDs.remove(episode.episodeURL)
                #if DEBUG
                print("Watch sync cannot fall back to phone transfer for \(diagnosticID): no local phone file candidate")
                #endif
                continue
            }
            guard !downloadedEpisodeIDs.contains(episode.episodeURL) else {
                requestedFileTransferEpisodeIDs.remove(episode.episodeURL)
                #if DEBUG
                print("Watch sync skipped \(diagnosticID): already on watch")
                #endif
                continue
            }
            guard !pendingTransferEpisodeIDs.contains(episode.episodeURL) else {
                #if DEBUG
                print("Watch sync skipped \(diagnosticID): transfer already pending")
                #endif
                continue
            }
            guard candidate.size <= remainingBudget else {
                #if DEBUG
                print("Watch sync skipped \(diagnosticID): file \(candidate.size) exceeds remaining watch budget \(remainingBudget)")
                #endif
                continue
            }

            pendingTransferEpisodeIDs.insert(episode.episodeURL)
            requestedFileTransferEpisodeIDs.remove(episode.episodeURL)
            transferProgressByEpisodeID[episode.episodeURL] = 0
            let queuedAt = Date().timeIntervalSince1970
            let transfer = session.transferFile(candidate.fileURL, metadata: [
                WatchSyncTransport.transferEpisodeIDKey: episode.episodeURL,
                WatchSyncTransport.transferEpisodeURLKey: episode.episodeURL,
                WatchSyncTransport.transferQueuedAtKey: queuedAt
            ])
            stallTracker.observe(
                transferKey: WatchTransferIdentity.key(episodeID: episode.episodeURL, queuedAt: queuedAt),
                progress: 0,
                queuedAt: queuedAt,
                now: .now
            )
            installProgressObserver(for: transfer, episodeID: episode.episodeURL, queuedAt: queuedAt)
            #if DEBUG
            print("Watch sync queued requested phone fallback transfer: \(diagnosticID), bytes=\(candidate.size)")
            #endif
            didQueueTransfers = true
            remainingBudget -= candidate.size
        }

        return didQueueTransfers
    }

    private func provisionalStorageReport() -> WatchStorageReport {
        let settings = WatchStorageSettings()
        return WatchStorageReport(
            generatedAt: .now,
            usedBytes: 0,
            maxStorageBytes: settings.maxStorageBytes,
            allowCellularDownloads: settings.allowCellularDownloads,
            downloadedEpisodeIDs: []
        )
    }

    /// Re-reads WatchConnectivity's outstanding transfers and applies the
    /// pure reconcile plan: one transfer per episode, at most
    /// `maximumOutstandingFileTransfers`, and cancellation only of legacy or
    /// genuinely stalled transfers. Only `WCSessionFileTransfer.cancel()` is
    /// used; WatchConnectivity's own storage is never touched.
    @discardableResult
    private func reconcileOutstandingFileTransfers(via session: WCSession) -> Bool {
        let transfers = session.outstandingFileTransfers
        guard transfers.isEmpty == false else {
            if pendingTransferEpisodeIDs.isEmpty == false || transferProgressObservers.isEmpty == false {
                pendingTransferEpisodeIDs.removeAll()
                transferProgressByEpisodeID.removeAll()
                transferProgressObservers.removeAll()
            }
            stallTracker.prune(keeping: [])
            return false
        }

        let infos = transfers.map { transfer in
            WatchOutstandingTransferInfo(
                episodeID: transfer.file.metadata?[WatchSyncTransport.transferEpisodeIDKey] as? String,
                queuedAt: transfer.file.metadata?[WatchSyncTransport.transferQueuedAtKey] as? TimeInterval,
                fractionCompleted: transfer.progress.fractionCompleted
            )
        }
        let plan = WatchTransferReconciler.plan(
            transfers: infos,
            tracker: &stallTracker,
            maximumOutstanding: maximumOutstandingFileTransfers,
            now: .now
        )

        var didCancelStalled = false
        for (index, reason) in plan.cancel {
            let info = infos[index]
            transfers[index].cancel()
            if let key = info.transferKey {
                transferProgressObservers.removeValue(forKey: key)
                stallTracker.forget(transferKey: key)
            }
            if reason == .stalled, let episodeID = info.episodeID {
                didCancelStalled = true
                // Bounded recovery: re-queue the stalled episode. After the
                // last allowed recovery the next transfer is left alone.
                stallTracker.recordRecovery(episodeID: episodeID)
                requestedFileTransferEpisodeIDs.insert(episodeID)
            }
            #if DEBUG
            print("Watch sync cancelled \(reason.rawValue) transfer for \(WatchSyncLogRedaction.diagnosticID(for: info.episodeID)), progress=\(info.fractionCompleted)")
            #endif
        }

        var keptEpisodeIDs: Set<String> = []
        var keptKeys: Set<String> = []
        for index in plan.keep {
            let info = infos[index]
            guard let episodeID = info.episodeID, let key = info.transferKey else { continue }
            keptEpisodeIDs.insert(episodeID)
            keptKeys.insert(key)
            transferProgressByEpisodeID[episodeID] = info.fractionCompleted
            installProgressObserver(for: transfers[index], episodeID: episodeID, queuedAt: info.queuedAt)
            #if DEBUG
            print("Watch sync kept outstanding transfer for \(WatchSyncLogRedaction.diagnosticID(for: episodeID)), progress=\(info.fractionCompleted)")
            #endif
        }

        pendingTransferEpisodeIDs = keptEpisodeIDs
        transferProgressByEpisodeID = transferProgressByEpisodeID.filter { keptEpisodeIDs.contains($0.key) }
        transferProgressObservers = transferProgressObservers.filter { keptKeys.contains($0.key) }
        stallTracker.prune(keeping: keptKeys)
        return didCancelStalled
    }

    private func installProgressObserver(
        for transfer: WCSessionFileTransfer,
        episodeID: String,
        queuedAt: TimeInterval?
    ) {
        let key = WatchTransferIdentity.key(episodeID: episodeID, queuedAt: queuedAt)
        guard transferProgressObservers[key] == nil else { return }

        transferProgressObservers[key] = transfer.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] _, change in
            guard let fractionCompleted = change.newValue else { return }
            Task { @MainActor in
                self?.handleTransferProgress(fractionCompleted, episodeID: episodeID, transferKey: key, queuedAt: queuedAt)
            }
        }
    }

    private func handleTransferProgress(
        _ fractionCompleted: Double,
        episodeID: String,
        transferKey: String,
        queuedAt: TimeInterval?
    ) {
        // Ignore late callbacks from an observer that was already dropped.
        guard transferProgressObservers[transferKey] != nil,
              pendingTransferEpisodeIDs.contains(episodeID) else { return }
        let progress = min(max(fractionCompleted, 0), 1)
        stallTracker.observe(transferKey: transferKey, progress: progress, queuedAt: queuedAt, now: .now)
        let previousProgress = transferProgressByEpisodeID[episodeID] ?? 0
        guard abs(progress - previousProgress) >= 0.01 || progress >= 1 else { return }

        transferProgressByEpisodeID[episodeID] = progress
        #if DEBUG
        let percentage = Int((progress * 100).rounded())
        print("Watch sync transfer progress \(percentage)% for \(WatchSyncLogRedaction.diagnosticID(for: episodeID))")
        #endif

        scheduleTransferProgressPush(force: progress >= 1)
    }

    /// Progress-only changes are coalesced to one push per throttle interval;
    /// completion forces an immediate push. Nothing here rebuilds the library.
    private func scheduleTransferProgressPush(force: Bool) {
        switch progressThrottle.decide(now: .now, force: force) {
        case .pushNow:
            pendingProgressFlushTask?.cancel()
            pendingProgressFlushTask = nil
            pushTransferProgressSnapshot()
        case .deferUntil(let due):
            guard pendingProgressFlushTask == nil else { return }
            let delay = max(due.timeIntervalSinceNow, 0)
            pendingProgressFlushTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard Task.isCancelled == false else { return }
                self?.pendingProgressFlushTask = nil
                self?.pushTransferProgressSnapshot()
            }
        }
    }

    private func pushTransferProgressSnapshot() {
        guard let session,
              let lastPushedSnapshot,
              session.activationState == .activated
        else {
            return
        }

        pushSnapshot(
            snapshotWithCurrentTransferState(from: lastPushedSnapshot),
            via: session,
            knownContentSignature: lastPushedContentSignature
        )
    }

    /// While transfers are outstanding in the foreground, re-check them
    /// periodically so a stalled transfer is noticed even when nothing else
    /// triggers a refresh. Stops on its own when no transfer is pending.
    private func scheduleStallCheckIfNeeded() {
        guard stallCheckTask == nil, pendingTransferEpisodeIDs.isEmpty == false else { return }
        let interval = stallCheckInterval
        stallCheckTask = Task { [weak self] in
            while Task.isCancelled == false {
                try? await Task.sleep(for: interval)
                guard let self, Task.isCancelled == false else { return }
                guard self.pendingTransferEpisodeIDs.isEmpty == false,
                      let session = self.session,
                      session.activationState == .activated else {
                    self.stallCheckTask = nil
                    return
                }
                guard self.isBackgrounded == false else { continue }
                if self.reconcileOutstandingFileTransfers(via: session) {
                    self.stallCheckTask = nil
                    await self.refreshSnapshotAndTransfers()
                    return
                }
            }
        }
    }

    private func snapshotWithCurrentTransferState(from snapshot: WatchSyncSnapshot) -> WatchSyncSnapshot {
        WatchSyncSnapshot(
            generatedAt: snapshot.generatedAt,
            playlist: snapshot.playlist,
            inbox: snapshot.inbox,
            playlists: snapshot.playlists,
            selectedPlaylistID: snapshot.selectedPlaylistID,
            selectedPlaylistTitle: snapshot.selectedPlaylistTitle,
            skipBackSeconds: snapshot.skipBackSeconds,
            skipForwardSeconds: snapshot.skipForwardSeconds,
            playbackSettings: snapshot.playbackSettings,
            networkTrackingProtectionEnabled: snapshot.networkTrackingProtectionEnabled,
            phoneTransferEpisodeIDs: Array(pendingTransferEpisodeIDs).sorted(),
            phoneTransferProgressByEpisodeID: filteredTransferProgress(),
            phonePlaybackState: makePhonePlaybackState()
        )
    }

    private func filteredTransferProgress() -> [String: Double] {
        transferProgressByEpisodeID.filter { pendingTransferEpisodeIDs.contains($0.key) }
    }

    private func handleIncomingPayload(storageData: Data?, commandData: Data?) async {
        if let data = storageData,
           let report = WatchSyncTransport.decode(WatchStorageReport.self, from: data) {
            let shouldRefresh = storageReportDidChange(report)
            lastStorageReport = report
            if shouldRefresh {
                #if DEBUG
                print("Watch sync storage changed: used=\(report.usedBytes), max=\(report.maxStorageBytes), downloads=\(report.downloadedEpisodeIDs.count)")
                #endif
                await refreshSnapshotAndTransfers()
            }
        }

        if let data = commandData,
           let command = WatchSyncTransport.decode(WatchCommand.self, from: data) {
            await handle(command: command)
        }
    }

    private func storageReportDidChange(_ report: WatchStorageReport) -> Bool {
        guard let lastStorageReport else { return true }

        return lastStorageReport.usedBytes != report.usedBytes
            || lastStorageReport.maxStorageBytes != report.maxStorageBytes
            || lastStorageReport.allowCellularDownloads != report.allowCellularDownloads
            || Set(lastStorageReport.downloadedEpisodeIDs) != Set(report.downloadedEpisodeIDs)
    }

    private func handle(command: WatchCommand) async {
        guard register(commandID: command.id) else { return }
        guard let container = await ModelContainerManager.shared
            .prepareContainerForExternalEntryPoint() else {
            return
        }

        switch command.kind {
        case .requestSnapshot:
            await refreshSnapshotAndTransfers(forcePush: true)

        case .refreshInbox:
            let subscriptionManager = SubscriptionManager(modelContainer: container)
            await subscriptionManager.bgupdateFeeds()
            await refreshSnapshotAndTransfers()

        case .queueEpisodeAtFront:
            guard let episodeURLString = command.episodeURL,
                  let episodeURL = URL(string: episodeURLString)
            else {
                return
            }

            let selection = await playlistSelectionSummary(container: container)
            let resolvedPlaylistID = selection.resolvedPlaylistID(
                preferring: Playlist.resolvePlaylistID(from: command.playlistID)
            )

            guard let playlistActor = try? PlaylistModelActor(
                modelContainer: container,
                playlistID: resolvedPlaylistID
            ) else {
                return
            }

            switch command.position ?? .front {
            case .front:
                try? await playlistActor.insert(episodeURL: episodeURL, after: Player.shared.currentEpisodeURL)
            case .end:
                try? await playlistActor.add(episodeURL: episodeURL, to: .end)
            }
            await refreshSnapshotAndTransfers()

        case .selectPlaylist:
            guard let playlistID = Playlist.resolvePlaylistID(from: command.playlistID) else {
                await refreshSnapshotAndTransfers()
                return
            }

            let selection = await playlistSelectionSummary(container: container)
            guard selection.manualPlaylistIDs.contains(playlistID) else {
                await refreshSnapshotAndTransfers()
                return
            }

            defaults.set(playlistID.uuidString, forKey: PlaylistPreferenceKeys.selectedPlaylistID)
            await PlayNextWidgetSync.refresh(
                using: container,
                playlistIDs: Set([playlistID])
            )
            await refreshSnapshotAndTransfers()

        case .syncPlaybackProgress:
            guard let episodeURLString = command.episodeURL,
                  let episodeURL = URL(string: episodeURLString),
                  let playPosition = command.playPosition
            else {
                return
            }

            let episodeActor = EpisodeActor(modelContainer: container)
            await episodeActor.setLastPlayed(episodeURL: episodeURL)
            await episodeActor.setPlayPosition(episodeURL: episodeURL, position: playPosition, force: true)

        case .setChapterShouldPlay:
            guard let chapterIDString = command.chapterID,
                  let shouldPlay = command.shouldPlay
            else {
                return
            }

            if let chapterID = UUID(uuidString: chapterIDString) {
                let chapterActor = ChapterModelActor(modelContainer: container)
                await chapterActor.setShouldPlay(shouldPlay, for: chapterID)
            } else if let episodeURLString = command.episodeURL,
                      let episodeURL = URL(string: episodeURLString) {
                setChapterShouldPlay(
                    shouldPlay,
                    chapterSyncID: chapterIDString,
                    episodeURL: episodeURL
                )
            }
            await refreshSnapshotAndTransfers()

        case .setPlaybackSettings:
            guard let playbackSettings = command.playbackSettings else { return }

            let settingsActor = PodcastSettingsModelActor(modelContainer: container)
            let podcastFeed = command.podcastFeedURL.flatMap(URL.init(string:))
            await settingsActor.setPlaybackSpeed(for: podcastFeed, to: playbackSettings.playbackSpeed)
            await refreshSnapshotAndTransfers()

        case .requestFileTransfer:
            guard let episodeURLString = command.episodeURL else { return }
            #if DEBUG
            let diagnosticID = WatchSyncLogRedaction.diagnosticID(for: episodeURLString)
            #endif
            // A repeated request for a transfer that is already queued or
            // pending must not trigger another full snapshot rebuild.
            guard pendingTransferEpisodeIDs.contains(episodeURLString) == false,
                  requestedFileTransferEpisodeIDs.contains(episodeURLString) == false else {
                #if DEBUG
                print("Watch sync ignored duplicate phone fallback transfer request for \(diagnosticID)")
                #endif
                return
            }
            // An explicit new Watch request re-arms the bounded stall recovery.
            stallTracker.resetRecoveries(episodeID: episodeURLString)
            requestedFileTransferEpisodeIDs.insert(episodeURLString)
            #if DEBUG
            print("Watch sync received phone fallback transfer request for \(diagnosticID)")
            #endif
            await refreshSnapshotAndTransfers()

        case .remotePlayEpisode:
            guard let episodeURLString = command.episodeURL,
                  let episodeURL = URL(string: episodeURLString)
            else {
                return
            }
            await Player.shared.playEpisode(
                episodeURL,
                playDirectly: true,
                startingAt: command.playPosition
            )
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remotePause:
            Player.shared.pause()
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteResume:
            Player.shared.play()
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteSeek:
            // The signature omits rapid play-position changes, so remote
            // seeks/skips must force the Watch to receive the new position.
            guard let playPosition = command.playPosition else { return }
            await Player.shared.jumpTo(time: playPosition)
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteSkipBackward:
            Player.shared.remoteSkipBack()
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteSkipForward:
            Player.shared.remoteSkipForward()
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteSkipToChapterStart:
            await Player.shared.skipToChapterStart(protectLargeSeek: false)
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteSkipToNextChapter:
            await Player.shared.skipToNextChapter(protectLargeSeek: false)
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteSetPlaybackRate:
            guard let playbackRate = command.playbackRate else { return }
            Player.shared.playbackRate = playbackRate
            await refreshSnapshotAndTransfers(forcePush: true)

        case .remoteRemovePlaylistEpisode:
            guard let episodeURLString = command.episodeURL,
                  let episodeURL = URL(string: episodeURLString)
            else {
                return
            }
            let selection = await playlistSelectionSummary(container: container)
            let resolvedPlaylistID = selection.resolvedPlaylistID(
                preferring: Playlist.resolvePlaylistID(from: command.playlistID)
            )

            if let playlistActor = try? PlaylistModelActor(
                modelContainer: container,
                playlistID: resolvedPlaylistID
            ) {
                try? await playlistActor.remove(episodeURL: episodeURL)
            }
            await refreshSnapshotAndTransfers()

        case .remoteMovePlaylistEpisode:
            guard let sourceIndex = command.sourceIndex,
                  let destinationIndex = command.destinationIndex
            else {
                return
            }
            let selection = await playlistSelectionSummary(container: container)
            let resolvedPlaylistID = selection.resolvedPlaylistID(
                preferring: Playlist.resolvePlaylistID(from: command.playlistID)
            )

            if let playlistActor = try? PlaylistModelActor(
                modelContainer: container,
                playlistID: resolvedPlaylistID
            ) {
                let actorDestinationIndex = sourceIndex < destinationIndex ? destinationIndex + 1 : destinationIndex
                try? await playlistActor.moveEntry(from: sourceIndex, to: actorDestinationIndex)
            }
            await refreshSnapshotAndTransfers()
        }
    }

    private func register(commandID: UUID) -> Bool {
        guard handledCommandIDs.insert(commandID).inserted else { return false }

        handledCommandIDOrder.append(commandID)
        if handledCommandIDOrder.count > maximumHandledCommandIDs {
            let expiredCommandID = handledCommandIDOrder.removeFirst()
            handledCommandIDs.remove(expiredCommandID)
        }
        return true
    }

    private func setChapterShouldPlay(_ shouldPlay: Bool, chapterSyncID: String, episodeURL: URL) {
        guard let container = ModelContainerManager.shared.preparedContainer else { return }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { episode in
                episode.url == episodeURL
            }
        )

        guard let episode = try? context.fetch(descriptor).first,
              let chapter = episode.preferredChapters.first(where: { WatchSyncChapterIdentity.syncID(for: $0) == chapterSyncID })
        else {
            return
        }

        chapter.shouldPlay = shouldPlay
        context.saveIfNeeded()
    }

    private func handleFinishedTransfer(episodeID: String?, queuedAt: TimeInterval?, error: Error?) {
        if let episodeID {
            let key = WatchTransferIdentity.key(episodeID: episodeID, queuedAt: queuedAt)
            transferProgressObservers.removeValue(forKey: key)
            stallTracker.forget(transferKey: key)
            // A cancelled duplicate must not clear the state of the transfer
            // that is still running for the same episode.
            let hasOtherObserver = transferProgressObservers.keys.contains {
                $0.hasPrefix(episodeID + "|")
            }
            if hasOtherObserver == false {
                pendingTransferEpisodeIDs.remove(episodeID)
                transferProgressByEpisodeID.removeValue(forKey: episodeID)
            }
            if error == nil {
                stallTracker.resetRecoveries(episodeID: episodeID)
            }
        }
        #if DEBUG
        let diagnosticID = WatchSyncLogRedaction.diagnosticID(for: episodeID)
        if let error {
            print("Watch sync file transfer failed for \(diagnosticID): \(WatchSyncLogRedaction.describe(error))")
        } else {
            print("Watch sync file transfer finished for \(diagnosticID)")
        }
        #endif

        // Terminal state: flush transfer state to the Watch immediately, then
        // refresh so the next requested transfer can be queued.
        pendingProgressFlushTask?.cancel()
        pendingProgressFlushTask = nil
        pushTransferProgressSnapshot()
        Task {
            await refreshSnapshotAndTransfers()
        }
    }
}

extension PhoneWatchSyncController: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            guard error == nil, activationState == .activated else { return }
            // Exactly one refresh: the handshake push also satisfies any
            // refresh that was deferred while the session was activating.
            #if DEBUG
            if refreshDeferredUntilActivation {
                print("Watch sync running refresh deferred until activation")
            }
            #endif
            refreshDeferredUntilActivation = false
            await refreshSnapshotAndTransfers(forcePush: true)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in
            WCSession.default.activate()
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            await refreshSnapshotAndTransfers(forcePush: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String : Any]) {
        let storageData = applicationContext[WatchSyncTransport.storageContextKey] as? Data
        let commandData = applicationContext[WatchSyncTransport.commandMessageKey] as? Data
        Task { @MainActor in
            await handleIncomingPayload(storageData: storageData, commandData: commandData)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String : Any]) {
        let storageData = userInfo[WatchSyncTransport.storageContextKey] as? Data
        let commandData = userInfo[WatchSyncTransport.commandMessageKey] as? Data
        Task { @MainActor in
            await handleIncomingPayload(storageData: storageData, commandData: commandData)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String : Any]) {
        let storageData = message[WatchSyncTransport.storageContextKey] as? Data
        let commandData = message[WatchSyncTransport.commandMessageKey] as? Data
        Task { @MainActor in
            await handleIncomingPayload(storageData: storageData, commandData: commandData)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String : Any],
        replyHandler: @escaping ([String : Any]) -> Void
    ) {
        let storageData = message[WatchSyncTransport.storageContextKey] as? Data
        let commandData = message[WatchSyncTransport.commandMessageKey] as? Data
        replyHandler([:])
        Task { @MainActor in
            await handleIncomingPayload(storageData: storageData, commandData: commandData)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didFinish fileTransfer: WCSessionFileTransfer,
        error: (any Error)?
    ) {
        let episodeID = fileTransfer.file.metadata?[WatchSyncTransport.transferEpisodeIDKey] as? String
        let queuedAt = fileTransfer.file.metadata?[WatchSyncTransport.transferQueuedAtKey] as? TimeInterval
        Task { @MainActor in
            handleFinishedTransfer(episodeID: episodeID, queuedAt: queuedAt, error: error)
        }
    }
}

/// Keeps filtering and ordering inside the persistent-store fetch. Sorting a
/// relationship array in memory can read a model after a CloudKit import has
/// invalidated it, which makes SwiftData trap in the generated property getter.
enum WatchSyncPlaylistEntryQuery {
    static func fetchOrdered(
        playlistID: UUID,
        in context: ModelContext,
        limit: Int? = nil
    ) throws -> [PlaylistEntry] {
        var descriptor = FetchDescriptor<PlaylistEntry>(
            predicate: #Predicate<PlaylistEntry> { entry in
                entry.playlist?.id == playlistID
            },
            sortBy: [SortDescriptor(\PlaylistEntry.order, order: .forward)]
        )
        descriptor.fetchLimit = limit ?? 0
        return try context.fetch(descriptor)
    }
}

enum WatchSyncCoordinator {
    static func activate() {
        Task { @MainActor in
            PhoneWatchSyncController.shared.activate()
        }
    }

    static func refreshSoon(force: Bool = false) {
        Task { @MainActor in
            if force {
                await PhoneWatchSyncController.shared.refreshSnapshotAndTransfers(forcePush: true)
            } else {
                PhoneWatchSyncController.shared.refreshSnapshotAndTransfersSoon()
            }
        }
    }
}
#else
enum WatchSyncCoordinator {
    static func activate() {}
    static func refreshSoon(force: Bool = false) {}
}
#endif
