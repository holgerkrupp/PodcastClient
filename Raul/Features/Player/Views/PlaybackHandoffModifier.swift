#if os(iOS) || os(macOS) || os(visionOS)
import SwiftData
import SwiftUI

enum PlaybackHandoffSceneState: Equatable {
    case resolving
    case ready(UUID)
}

private struct PlaybackHandoffSceneStateKey: EnvironmentKey {
    static let defaultValue: PlaybackHandoffSceneState? = nil
}

extension EnvironmentValues {
    var playbackHandoffSceneState: PlaybackHandoffSceneState? {
        get { self[PlaybackHandoffSceneStateKey.self] }
        set { self[PlaybackHandoffSceneStateKey.self] = newValue }
    }
}

/// Kept on the main window even while its library opens so a cold launch
/// retains the system continuation until the player and library are available.
struct PlaybackHandoffModifier: ViewModifier {
    let library: ModelContainer?
    @Environment(\.scenePhase) private var scenePhase
    @State private var advertised: PlaybackHandoff?
    @State private var pending: PlaybackHandoff?
    @State private var acceptedAt: ContinuousClock.Instant?
    @State private var preparedID: UUID?
    @State private var continuation: Player.PlaybackContinuationRequest?
    @State private var requestedFeed = false
    @State private var finishedFeed = false
    @State private var preparingPlayer = false
    @State private var feedRevision = 0
    @State private var notice: Notice?

    private enum Notice: Equatable {
        case loading, unavailable, busy

        var title: LocalizedStringKey {
            switch self {
            case .loading: "Opening episode from Handoff…"
            case .unavailable: "This episode couldn’t be opened. Find it in your library."
            case .busy: "Handoff paused because playback changed on this device."
            }
        }
    }

    private struct PublicationKey: Equatable {
        let isActive: Bool
        let episodeURL: URL?
        let isPlaying: Bool
        let action: UInt64
    }

    private struct LookupKey: Equatable {
        let id: UUID?
        let isReady: Bool
        let feedRevision: Int
    }

    func body(content: Content) -> some View {
        let player = Player.shared
        let isReady = scenePhase == .active && library != nil
        content
            .environment(\.playbackHandoffSceneState, pending != nil ? .resolving : preparedID.map(PlaybackHandoffSceneState.ready))
            .userActivity(PlaybackHandoff.activityType, element: advertised) { payload, activity in
                payload.configure(activity)
            }
            .task(id: PublicationKey(
                isActive: isReady,
                episodeURL: player.currentEpisodeURL,
                isPlaying: player.isPlaying,
                action: player.playbackHandoffRevision
            )) {
                advertised = isReady ? player.makePlaybackHandoff() : nil
                while advertised != nil, player.isPlaying {
                    do { try await Task.sleep(for: .seconds(15)) } catch { break }
                    advertised = player.makePlaybackHandoff()
                }
            }
            .onContinueUserActivity(PlaybackHandoff.activityType) { activity in
                guard let payload = PlaybackHandoff(activity: activity),
                      !player.hasAcceptedPlaybackHandoff(id: payload.id) else { return }
                guard let request = player.beginPlaybackHandoff(id: payload.id) else {
                    notice = .busy
                    return
                }
                continuation = request
                requestedFeed = false
                finishedFeed = false
                preparedID = nil
                pending = payload
                acceptedAt = .now
                notice = .loading
            }
            .task(id: pending?.id) {
                guard let pending else { return }
                let commits = NotificationCenter.default.notifications(named: .podcastFeedImportDidCommit)
                    .compactMap { $0.object as? URL }
                for await feed in commits {
                    guard requestedFeed, !preparingPlayer, isCurrent(pending),
                          pending.matches(feedURL: feed) else { continue }
                    feedRevision &+= 1
                }
            }
            .task(id: pending?.id) {
                guard let pending else { return }
                // Once the subscription stub is projected, the receiver can
                // prioritize its feed without competing to create it.
                let imports = NotificationCenter.default.notifications(named: .userStateSubscriptionsDidProject)
                    .map { _ in true }
                for await _ in imports where !requestedFeed && !preparingPlayer && isCurrent(pending) {
                    feedRevision &+= 1
                }
            }
            .task(id: pending?.id) {
                guard let pending else { return }
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                if isCurrent(pending) { finish(pending, notice: .unavailable) }
            }
            .task(id: LookupKey(id: pending?.id, isReady: isReady, feedRevision: feedRevision)) {
                guard isReady, let library, let pending else { return }
                await resolve(pending, in: library)
            }
            .onDisappear {
                if let pending { finish(pending, notice: nil) }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let notice {
                    Label(notice.title, systemImage: "arrow.right.square")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .task(id: notice) {
                guard let notice, notice != .loading else { return }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self.notice = nil
            }
    }

    private func resolve(_ payload: PlaybackHandoff, in library: ModelContainer) async {
        let publicationAllowed = await DeleteAllDataService.awaitPortableStatePublicationAllowed()
        guard isCurrent(payload) else { return }
        guard publicationAllowed else { return finish(payload, notice: .unavailable) }
        guard payload.isFresh() else { return finish(payload, notice: .unavailable) }
        guard let request = continuation, Player.shared.isPlaybackHandoffCurrent(request) else {
            return finish(payload, notice: .busy)
        }
        let userState = ModelContainerManager.shared.preparedUserStateContainer
        let lookup = Task.detached(priority: .userInitiated) { () -> PlaybackHandoff.Target in
            (try? payload.resolve(in: library, userState: userState)) ?? .waitingForSubscription
        }
        let target = await withTaskCancellationHandler {
            await lookup.value
        } onCancel: {
            lookup.cancel()
        }
        guard isCurrent(payload) else { return }
        guard payload.isFresh() else { return finish(payload, notice: .unavailable) }
        guard Player.shared.isPlaybackHandoffCurrent(request) else {
            return finish(payload, notice: .busy)
        }
        switch target {
        case .episode(let local):
            preparingPlayer = true
            let prepared = await Player.shared.preparePlaybackContinuation(
                episodeID: local, position: payload.position, request: request
            )
            preparingPlayer = false
            guard isCurrent(payload) else { return }
            let failure: Notice = Player.shared.isPlaybackHandoffCurrent(request) ? .unavailable : .busy
            finish(payload, notice: prepared ? nil : failure, prepared: prepared)
        case .unavailable:
            finish(payload, notice: .unavailable)
        case .feed(let feed):
            if finishedFeed { return finish(payload, notice: .unavailable) }
            guard requestedFeed == false else { return }
            requestedFeed = true
            // The common pool deduplicates this request. A matching feed commit
            // retries the lookup without waiting for unrelated feeds to finish.
            Task {
                guard isCurrent(payload), payload.isFresh(), Player.shared.isPlaybackHandoffCurrent(request) else { return }
                await ModelContainerManager.shared.hydratePendingSubscriptions(
                    requestedFeeds: [feed], requestedPriority: .currentEpisode, reason: "handoff_playback"
                )
                guard isCurrent(payload) else { return }
                finishedFeed = true
                if !preparingPlayer { feedRevision &+= 1 }
            }
        case .waitingForSubscription:
            if finishedFeed { finish(payload, notice: .unavailable) }
        }
    }

    private func isCurrent(_ payload: PlaybackHandoff) -> Bool {
        !Task.isCancelled && pending?.id == payload.id
    }

    private func finish(_ payload: PlaybackHandoff, notice: Notice?, prepared: Bool = false) {
        Player.shared.endPlaybackHandoff(id: payload.id, prepared: prepared)
        if prepared { preparedID = payload.id }
        if let acceptedAt {
            let elapsed = LibraryRestoreSignposts.milliseconds(acceptedAt.duration(to: .now))
            let outcome = prepared ? "ready" : notice == .busy ? "superseded" : "unavailable"
            CrashBreadcrumbs.shared.record("playback_handoff_finished", details: "outcome=\(outcome),elapsed_ms=\(elapsed)")
        }
        pending = nil
        acceptedAt = nil
        continuation = nil
        requestedFeed = false
        self.notice = notice
    }
}
#endif
