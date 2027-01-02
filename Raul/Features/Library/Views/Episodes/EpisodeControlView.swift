//
//  EpisodeControlView.swift
//  Raul
//

import SwiftUI
import SwiftData
import TipKit

struct EpisodeControlPlaylist: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let symbolName: String
    let isDefaultQueue: Bool

    init(playlist: Playlist) {
        id = playlist.id
        title = playlist.displayTitle
        symbolName = playlist.displaySymbolName
        isDefaultQueue = playlist.title == Playlist.defaultQueueTitle
    }
}
private struct EpisodeControlPlaylistsKey: EnvironmentKey {
    static let defaultValue: [EpisodeControlPlaylist] = []
}

extension EnvironmentValues {
    var episodeControlPlaylists: [EpisodeControlPlaylist] {
        get { self[EpisodeControlPlaylistsKey.self] }
        set { self[EpisodeControlPlaylistsKey.self] = newValue }
    }
}
/// The list owner supplies the context for the row's secondary action.
/// .none is intentional and never falls back to Archive.
internal enum EpisodeRowActionContext: Sendable, Equatable {
    case recentlyPlayed
    case allEpisodes
    case inbox
    case manualPlaylist(UUID)
    case smartPlaylist(includeArchived: Bool)
    case downloads
    case imported
    case podcastDetail
    case episodeDetail
    case none
}

private enum EpisodeQueueOperation: Equatable { case add, move }

private enum EpisodeQueueFeedback: Equatable {
    case idle
    case pending(Playlist.Position, EpisodeQueueOperation, String)
    case confirmed(Playlist.Position, EpisodeQueueOperation, String)
    case failed(Playlist.Position, EpisodeQueueOperation, String)
}

extension EnvironmentValues {
    /// Set where rows have no navigation stack to push the episode page onto.
    @Entry var openEpisodeDetails: (@MainActor (Episode) -> Void)?
}

/// A row that opens on tap shows play and the other buttons in two places.
enum EpisodeControlPart {
    case all
    case playback
    case more
}

struct EpisodeControlView: View {
    let episode: Episode
    let actionContext: EpisodeRowActionContext
    let showsPlaylistPickerTip: Bool
    let usesDetailLayout: Bool
    let part: EpisodeControlPart

    @Environment(\.modelContext) private var modelContext
    @Environment(\.episodeControlPlaylists) private var manualPlaylists
    @Environment(\.openEpisodeDetails) private var openEpisodeDetails
    @Bindable private var player = Player.shared
    @AppStorage(PlaylistPreferenceKeys.selectedPlaylistID) private var preferredPlaylistID = ""
    @State private var isSelectingFrontPlaylist = false
    @State private var isSelectingEndPlaylist = false
    @State private var queueFeedback: EpisodeQueueFeedback = .idle
    @State private var contextActionFeedback: String?
    private let choosePlaylistTip = ChoosePlaylistTip()

    init(
        episode: Episode,
        actionContext: EpisodeRowActionContext = .none,
        showsPlaylistPickerTip: Bool = false,
        usesDetailLayout: Bool = false,
        part: EpisodeControlPart = .all
    ) {
        self.episode = episode
        self.actionContext = actionContext
        self.showsPlaylistPickerTip = showsPlaylistPickerTip
        self.usesDetailLayout = usesDetailLayout
        self.part = part
    }

    private var resolvedPlaylistID: UUID? {
        if let id = UUID(uuidString: preferredPlaylistID),
           manualPlaylists.contains(where: { $0.id == id }) { return id }
        return manualPlaylists.first(where: \.isDefaultQueue)?.id ?? manualPlaylists.first?.id
    }

    private var resolvedPlaylistTitle: String {
        guard let id = resolvedPlaylistID,
              let playlist = manualPlaylists.first(where: { $0.id == id }) else {
            return Playlist.localizedQueueName
        }
        return playlist.title
    }

    /// Value-only membership; never faults `PlaylistEntry.playlist` (#552).
    private var membershipIndex: EpisodePlaylistMembershipIndex { .shared }

    private func membership(in playlistID: UUID?) -> EpisodePlaylistMembership {
        membershipIndex.membership(playlistID: playlistID, episodeURL: episode.url)
    }

    /// Unknown shows the neutral add affordance; it is not treated as a
    /// confirmed non-member for feedback (the actor confirms that).
    private var isInResolvedPlaylist: Bool {
        membership(in: resolvedPlaylistID) == .member
    }

    private var contextualAction: EpisodeRowActionContext? {
        switch actionContext {
        case .inbox, .manualPlaylist, .podcastDetail:
            return actionContext
        case .smartPlaylist(let includeArchived):
            return includeArchived ? nil : actionContext
        case .allEpisodes:
            return nil
        default:
            return nil
        }
    }

    @ViewBuilder
    var body: some View {
        if part == .playback {
            detailPlayButton
                .fixedSize()
        } else {
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Group {
                if part == .more {
                    detailsButton
                } else if usesDetailLayout {
                    detailPlayButton
                } else {
                    rowPlayButton
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            if usesDetailLayout || Player.shared.currentEpisodeURL != episode.url {
                queueControls

                Spacer(minLength: 8)

                Group {
                    if usesDetailLayout {
                        detailDownloadSlot
                    } else {
                        contextActionSlot
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var detailsButton: some View {
        // A List drops the button style of a link, so the label carries the
        // glass and the insets the system gives the buttons next to it.
        let label = Text("Details")
            .lineLimit(1)
            .esaForeground(.control)
            .episodeActionIconContent()
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .glassEffect(.clear.interactive())
        return Group {
            if let openEpisodeDetails {
                Button { openEpisodeDetails(episode) } label: { label }
            } else {
                NavigationLink(destination: EpisodeDetailView(episode: episode)) { label }
            }
        }
        .buttonStyle(.plain)
        .navigationLinkIndicatorVisibility(.hidden)
        .accessibilityHint("Opens this episode's page")
    }

    private var rowPlayButton: some View {
        Button { Task { await player.playEpisode(episode.url) } } label: {
            Label("Play", systemImage: "play.fill")
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .labelStyle(.iconOnly)
                .episodeActionIconContent()
        }
        .buttonStyle(.glass(.clear))
        .accessibilityLabel("Play Episode")
        .accessibilityHint("Starts this episode immediately")
    }

    private var detailPlayButton: some View {
        Button(action: playOrToggleEpisode) {
            Label(playbackActionTitle, systemImage: playbackActionSymbol)
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .labelStyle(.iconOnly)
                .episodeActionIconContent()
        }
        .buttonStyle(.glass(.clear))
        .accessibilityLabel(playbackActionTitle)
        .accessibilityHint(playbackActionHint)
    }

    private var queueControls: some View {
        EpisodeQueueControls(
            manualPlaylists: manualPlaylists,
            resolvedPlaylistID: resolvedPlaylistID,
            resolvedPlaylistTitle: resolvedPlaylistTitle,
            isInResolvedPlaylist: isInResolvedPlaylist,
            feedback: queueFeedback,
            showsPlaylistPickerTip: showsPlaylistPickerTip,
            choosePlaylistTip: choosePlaylistTip,
            isSelectingFrontPlaylist: $isSelectingFrontPlaylist,
            isSelectingEndPlaylist: $isSelectingEndPlaylist,
            onQueue: { startQueue(to: $0, position: $1) }
        )
        .task(id: resolvedPlaylistID) {
            guard let resolvedPlaylistID else { return }
            membershipIndex.ensureLoaded(resolvedPlaylistID, in: modelContext.container)
        }
    }

    @ViewBuilder
    private var detailDownloadSlot: some View {
        if episode.source != .sideLoaded, episode.url != nil {
            DownloadControllView(
                episode: episode,
                showDelete: true,
                presentation: .detailAction,
                showsCompletedState: true
            )
        } else {
            // Reserve the same natural width as the leading glass button.
            detailPlayButton
                .hidden()
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var contextActionSlot: some View {
        if contextualAction == nil {
            rowPlayButton
                .hidden()
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        } else {
            contextActionButton
        }
    }

    @ViewBuilder
    private var contextActionButton: some View {
        switch contextualAction {
        case .inbox:
            contextButton(String(localized: "Remove from Inbox"), "tray.and.arrow.up.fill") {
                await EpisodeActor(modelContainer: modelContext.container).removeFromInbox(episode.url)
                return String(localized: "Removed from Inbox")
            }
        case .manualPlaylist(let playlistID):
            contextButton(String(localized: "Remove from Playlist"), "minus.circle") {
                guard let episodeURL = episode.url,
                      let actor = try? PlaylistModelActor(
                        modelContainer: modelContext.container,
                        playlistID: playlistID
                      ) else { return String(localized: "Episode unavailable") }
                do {
                    try await actor.remove(episodeURL: episodeURL)
                    return String(localized: "Removed from playlist")
                } catch {
                    AppDiagnostics.log("Episode playlist removal failed (\(String(describing: type(of: error))))")
                    return String(localized: "Could not remove from playlist")
                }
            }
        case .podcastDetail:
            let archived = episode.metaData?.isArchived == true
            contextButton(archived ? String(localized: "Unarchive") : String(localized: "Archive"), archived ? "archivebox.fill" : "archivebox") {
                let actor = EpisodeActor(modelContainer: modelContext.container)
                let outcome = archived
                    ? await actor.unarchiveEpisode(episode.url)
                    : await actor.archiveEpisode(episode.url)
                switch outcome {
                case .changed:
                    return archived ? String(localized: "Episode unarchived") : String(localized: "Episode archived")
                case .alreadyInRequestedState:
                    return archived ? String(localized: "Episode already unarchived") : String(localized: "Episode already archived")
                case .missingEpisode, .failed:
                    AppDiagnostics.log("Episode archive action did not complete (\(outcome))")
                    return String(localized: "Could not update archive state")
                }
            }
        default:
            EmptyView()
        }
    }

    private func contextButton(_ label: String, _ symbol: String, action: @escaping () async -> String?) -> some View {
        Button {
            Task { @MainActor in
                contextActionFeedback = await action()
                try? await Task.sleep(for: .seconds(1.8))
                contextActionFeedback = nil
            }
        } label: {
            Label(label, systemImage: symbol)
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .labelStyle(.iconOnly)
                .episodeActionIconContent()
        }
        .buttonStyle(.glass(.clear))
        .accessibilityLabel(label)
        .accessibilityValue(contextActionFeedback ?? "")
        .overlay(alignment: .topTrailing) {
            if let contextActionFeedback {
                Text(contextActionFeedback)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .fixedSize()
                    .offset(x: 8, y: -8)
            }
        }
    }

    private var isQueuePending: Bool {
        if case .pending = queueFeedback { return true }
        return false
    }

    private func playlistTitle(_ id: UUID?) -> String {
        guard let id, let playlist = manualPlaylists.first(where: { $0.id == id }) else {
            return Playlist.localizedQueueName
        }
        return playlist.title
    }

    private func startQueue(to id: UUID?, position: Playlist.Position) {
        guard !isQueuePending else { return }
        // Immediate (#521) feedback uses the presentation snapshot as a guess;
        // the actor's own read before the mutation decides add vs move.
        let expected: EpisodeQueueOperation = membership(in: id) == .member ? .move : .add
        let title = playlistTitle(id)
        queueFeedback = .pending(position, expected, title)
        Task { @MainActor in
            let result = await addEpisode(to: id, position: position)
            guard case .pending(let p, let op, let t) = queueFeedback, p == position, op == expected, t == title else { return }
            let operation: EpisodeQueueOperation = result.wasMember.map { $0 ? .move : .add } ?? expected
            queueFeedback = result.success ? .confirmed(position, operation, title) : .failed(position, operation, title)
            membershipIndex.invalidate()
            try? await Task.sleep(for: .seconds(1.8))
            switch queueFeedback {
            case .confirmed(let p, _, let t) where p == position && t == title:
                queueFeedback = .idle
            case .failed(let p, _, let t) where p == position && t == title:
                queueFeedback = .idle
            default:
                break
            }
        }
    }

    private func addEpisode(to id: UUID?, position: Playlist.Position) async -> (success: Bool, wasMember: Bool?) {
        guard let url = episode.url else { return (false, nil) }
        let actor: PlaylistModelActor?
        if let id, let value = try? PlaylistModelActor(modelContainer: modelContext.container, playlistID: id) {
            actor = value
        } else {
            actor = try? PlaylistModelActor(modelContainer: modelContext.container)
        }
        guard let actor else { return (false, nil) }
        var wasMember: Bool?
        do {
            wasMember = try await actor.containsEpisodeURL(url)
            if position == .front { try await actor.insert(episodeURL: url, after: Player.shared.currentEpisodeURL) }
            else { try await actor.add(episodeURL: url, to: position) }
            return (try await actor.containsEpisodeURL(url), wasMember)
        } catch {
            AppDiagnostics.log("[Playlist] Episode queue action failed (\(String(describing: type(of: error))))")
            return (false, wasMember)
        }
    }

    private var isCurrentEpisode: Bool { player.currentEpisodeURL == episode.url }

    private var playbackActionTitle: String {
        guard !isCurrentEpisode else { return player.isPlaying ? String(localized: "Pause") : String(localized: "Resume") }
        return episode.hasPlaybackHistory ? String(localized: "Resume") : String(localized: "Play")
    }

    private var playbackActionSymbol: String { isCurrentEpisode && player.isPlaying ? "pause.fill" : "play.fill" }

    private var playbackActionHint: String {
        if isCurrentEpisode && player.isPlaying {
            return String(localized: "Pauses this episode")
        }
        if isCurrentEpisode || episode.hasPlaybackHistory {
            return String(localized: "Continues this episode from its saved position")
        }
        return String(localized: "Starts this episode immediately")
    }

    private func playOrToggleEpisode() {
        if isCurrentEpisode {
            if player.isPlaying { player.pause() } else { player.play() }
        } else {
            Task { await player.playEpisode(episode.url) }
        }
    }
}

/// A glass `Menu` that `ViewThatFits` did not pick makes the iPhone Duo
/// (iOS 27.1) lay out the window forever, so the app never gets past launch.
/// Only a plain button of the same size waits there; it becomes the menu once
/// it is on screen.
private struct MenuWhenShown<MenuContent: View, StandIn: View>: View {
    @ViewBuilder let menu: MenuContent
    @ViewBuilder let standIn: StandIn
    @State private var isShown = false

    var body: some View {
        ZStack {
            if isShown { menu } else { standIn }
        }
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }
}

private struct EpisodeQueueControls: View {
    let manualPlaylists: [EpisodeControlPlaylist]
    let resolvedPlaylistID: UUID?
    let resolvedPlaylistTitle: String
    let isInResolvedPlaylist: Bool
    let feedback: EpisodeQueueFeedback
    let showsPlaylistPickerTip: Bool
    let choosePlaylistTip: ChoosePlaylistTip
    @Binding var isSelectingFrontPlaylist: Bool
    @Binding var isSelectingEndPlaylist: Bool
    let onQueue: (UUID?, Playlist.Position) -> Void

#if os(visionOS)
    /// Far enough apart to pick either one by looking at it.
    private static let pairSpacing: CGFloat = 16
#else
    private static let pairSpacing: CGFloat = 0
#endif

    var body: some View {
        ViewThatFits(in: .horizontal) {
            GlassEffectContainer(spacing: 20) {
                HStack(spacing: Self.pairSpacing) {
                    queueButton(.front)
                    queueButton(.end)
                }
            }
            MenuWhenShown {
                compactMenu
            } standIn: {
                Button {} label: { compactMenuLabel }
                    .buttonStyle(.glass(.clear))
            }
        }
        .task(id: manualPlaylists.count) {
            guard showsPlaylistPickerTip else { return }
            ChoosePlaylistTip.manualPlaylistCount = manualPlaylists.count
        }
    }

    private var compactMenu: some View {
        Menu {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { onQueue(resolvedPlaylistID, .front) }
            Button("Play Last", systemImage: "text.line.last.and.arrowtriangle.forward") { onQueue(resolvedPlaylistID, .end) }
            if !manualPlaylists.isEmpty {
                Divider()
                Menu("Choose Playlist") {
                    ForEach(manualPlaylists) { playlist in
                        Menu(playlist.title, systemImage: playlist.symbolName) {
                            Button("Play Next") { onQueue(playlist.id, .front) }
                            Button("Play Last") { onQueue(playlist.id, .end) }
                        }
                    }
                }
            }
        } label: {
            compactMenuLabel
        }
        .buttonStyle(.glass(.clear))
        .disabled(isQueuePending)
        .accessibilityLabel("Queue episode")
        .accessibilityValue(accessibilityValue(feedbackPosition))
        .accessibilityHint("Choose where this episode plays next")
        .popoverTip(showsPlaylistPickerTip ? choosePlaylistTip : nil)
    }

    @ViewBuilder
    private func queueButton(_ position: Playlist.Position) -> some View {
        Button { onQueue(resolvedPlaylistID, position) } label: {
            queueButtonLabel(position)
        }
        .buttonStyle(.glass(.clear))
        .disabled(isQueuePending)
        .highPriorityGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
            if position == .front { isSelectingFrontPlaylist = true }
            else { isSelectingEndPlaylist = true }
            choosePlaylistTip.invalidate(reason: .actionPerformed)
        })
        .confirmationDialog(
            position == .front ? "Add to front of playlist" : "Add to end of playlist",
            isPresented: position == .front ? $isSelectingFrontPlaylist : $isSelectingEndPlaylist,
            titleVisibility: .visible
        ) {
            ForEach(manualPlaylists) { playlist in
                Button(playlist.title, systemImage: playlist.symbolName) { onQueue(playlist.id, position) }
            }
            Button(role: .cancel) {}
        }
        .accessibilityLabel(label(position))
        .accessibilityValue(accessibilityValue(position))
        .accessibilityHint(String(localized: "Places this episode in \(resolvedPlaylistTitle)"))
        .popoverTip(position == .front && showsPlaylistPickerTip ? choosePlaylistTip : nil)
    }

    @ViewBuilder
    private var compactMenuLabel: some View {
        Image(systemName: queueSymbol(feedbackPosition))
            .symbolRenderingMode(.hierarchical)
            .episodeActionIconContent()
    }

    private func queueButtonLabel(_ position: Playlist.Position) -> some View {
        Label(label(position), systemImage: queueSymbol(position))
            .symbolRenderingMode(.hierarchical)
            .esaForeground(.control)
            .labelStyle(.iconOnly)
            .episodeActionIconContent()
    }

    private var isQueuePending: Bool {
        if case .pending = feedback { return true }
        return false
    }

    private var feedbackPosition: Playlist.Position {
        switch feedback {
        case .pending(let p, _, _), .confirmed(let p, _, _), .failed(let p, _, _): return p
        case .idle: return .front
        }
    }

    private func label(_ position: Playlist.Position) -> String {
        switch position {
        case .front:
            return isInResolvedPlaylist ? String(localized: "Move episode to top of \(resolvedPlaylistTitle)") : String(localized: "Play episode next in \(resolvedPlaylistTitle)")
        case .end, .none:
            return isInResolvedPlaylist ? String(localized: "Move episode to bottom of \(resolvedPlaylistTitle)") : String(localized: "Play episode last in \(resolvedPlaylistTitle)")
        }
    }

    private func queueSymbol(_ position: Playlist.Position) -> String {
        switch position {
        case .front: return isInResolvedPlaylist ? "arrow.up.to.line" : "text.line.first.and.arrowtriangle.forward"
        case .end, .none: return isInResolvedPlaylist ? "arrow.down.to.line" : "text.line.last.and.arrowtriangle.forward"
        }
    }

    private func accessibilityValue(_ position: Playlist.Position) -> String {
        switch feedback {
        case .pending(let p, let op, let title) where p == position: return op == .add ? String(localized: "Adding to \(title)") : String(localized: "Moving in \(title)")
        case .confirmed(let p, let op, let title) where p == position: return op == .add ? String(localized: "Added to \(title)") : String(localized: "Moved in \(title)")
        case .failed(let p, let op, let title) where p == position: return op == .add ? String(localized: "Could not add to \(title)") : String(localized: "Could not move in \(title)")
        default: return String(localized: "Ready")
        }
    }
}
