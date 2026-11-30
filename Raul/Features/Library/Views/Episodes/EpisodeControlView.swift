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

/// Align the complete native glass controls, not their inner label frames.
/// The middle group is centered in the available content even when the outer
/// controls have different widths or one is absent. On narrow widths the queue
/// can choose its existing compact menu; stack only if even that cannot fit.
private struct EpisodeActionAlignmentLayout: Layout {
    private let spacing: CGFloat = 8

    private struct Arrangement {
        let size: CGSize
        let childSizes: [CGSize]
        let proposals: [ProposedViewSize]
        let stacked: Bool
    }

    private func arrangement(width proposedWidth: CGFloat?, subviews: Subviews) -> Arrangement {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        guard ideal.count == 3 else {
            return Arrangement(size: .zero, childSizes: [], proposals: [], stacked: false)
        }
        let sideWidth = max(ideal[0].width, ideal[2].width)
        let idealWidth = 2 * sideWidth + 2 * spacing + ideal[1].width
        let width = proposedWidth.flatMap { $0.isFinite ? max(0, $0) : nil } ?? idealWidth
        let centerWidth = max(0, width - 2 * (sideWidth + spacing))
        let centerProposal = ProposedViewSize(width: centerWidth, height: nil)
        let center = subviews[1].sizeThatFits(centerProposal)

        if center.width <= centerWidth {
            let sizes = [ideal[0], center, ideal[2]]
            return Arrangement(
                size: CGSize(width: width, height: sizes.map(\.height).max() ?? 0),
                childSizes: sizes,
                proposals: [.unspecified, centerProposal, .unspecified],
                stacked: false
            )
        }

        let proposal = ProposedViewSize(width: width, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(proposal) }
        let visibleCount = sizes.filter { $0.height > 0 }.count
        let height = sizes.reduce(CGFloat.zero) { $0 + $1.height }
            + CGFloat(max(0, visibleCount - 1)) * spacing
        return Arrangement(
            size: CGSize(width: width, height: height),
            childSizes: sizes,
            proposals: Array(repeating: proposal, count: 3),
            stacked: true
        )
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(width: bounds.width, subviews: subviews)
        guard layout.childSizes.count == 3 else { return }
        if layout.stacked {
            var y = bounds.minY
            for index in subviews.indices {
                let height = layout.childSizes[index].height
                subviews[index].place(
                    at: CGPoint(x: bounds.midX, y: y),
                    anchor: .top,
                    proposal: layout.proposals[index]
                )
                if height > 0 { y += height + spacing }
            }
        } else {
            let positions = [
                bounds.minX + layout.childSizes[0].width / 2,
                bounds.midX,
                bounds.maxX - layout.childSizes[2].width / 2
            ]
            for index in subviews.indices {
                subviews[index].place(
                    at: CGPoint(x: positions[index], y: bounds.midY),
                    anchor: .center,
                    proposal: layout.proposals[index]
                )
            }
        }
    }
}

struct EpisodeControlView: View {
    let episode: Episode
    let actionContext: EpisodeRowActionContext
    let showsPlaylistPickerTip: Bool
    let usesDetailLayout: Bool

    @Environment(\.modelContext) private var modelContext
    @Environment(\.episodeControlPlaylists) private var manualPlaylists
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
        usesDetailLayout: Bool = false
    ) {
        self.episode = episode
        self.actionContext = actionContext
        self.showsPlaylistPickerTip = showsPlaylistPickerTip
        self.usesDetailLayout = usesDetailLayout
    }

    private var resolvedPlaylistID: UUID? {
        if let id = UUID(uuidString: preferredPlaylistID),
           manualPlaylists.contains(where: { $0.id == id }) { return id }
        return manualPlaylists.first(where: \.isDefaultQueue)?.id ?? manualPlaylists.first?.id
    }

    private var resolvedPlaylistTitle: String {
        guard let id = resolvedPlaylistID,
              let playlist = manualPlaylists.first(where: { $0.id == id }) else {
            return Playlist.defaultQueueDisplayName
        }
        return playlist.title
    }

    private var isInResolvedPlaylist: Bool {
        isEpisodeInPlaylist(resolvedPlaylistID)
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
        if usesDetailLayout {
            EpisodeActionAlignmentLayout {
                detailPlayButton
                queueControls
                detailDownloadSlot
            }
        } else if Player.shared.currentEpisodeURL != episode.url {
            EpisodeActionAlignmentLayout {
                rowPlayButton
                queueControls
                contextActionSlot
            }
        } else {
            rowPlayButton
                .frame(maxWidth: .infinity, alignment: .leading)
        }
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
        .accessibilityLabel("Play episode")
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
    }

    @ViewBuilder
    private var detailDownloadSlot: some View {
        if episode.source != .sideLoaded {
            DownloadControllView(
                episode: episode,
                showDelete: true,
                presentation: .detailAction,
                showsCompletedState: true
            )
        } else {
            emptyActionSlot
        }
    }

    private var emptyActionSlot: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private var contextActionSlot: some View {
        if contextualAction == nil {
            emptyActionSlot
        } else {
            // Measure the entire native glass button, not its 50pt label.
            contextActionButton
        }
    }

    @ViewBuilder
    private var contextActionButton: some View {
        switch contextualAction {
        case .inbox:
            contextButton("Remove from Inbox", "tray.and.arrow.up.fill") {
                await EpisodeActor(modelContainer: modelContext.container).removeFromInbox(episode.url)
                return "Removed from Inbox"
            }
        case .manualPlaylist(let playlistID):
            contextButton("Remove from Playlist", "minus.circle") {
                guard let episodeURL = episode.url,
                      let actor = try? PlaylistModelActor(
                        modelContainer: modelContext.container,
                        playlistID: playlistID
                      ) else { return "Episode unavailable" }
                do {
                    try await actor.remove(episodeURL: episodeURL)
                    return "Removed from playlist"
                } catch {
                    AppDiagnostics.log("Episode playlist removal failed (\(String(describing: type(of: error))))")
                    return "Could not remove from playlist"
                }
            }
        case .podcastDetail:
            let archived = episode.metaData?.isArchived == true
            contextButton(archived ? "Unarchive" : "Archive", archived ? "archivebox.fill" : "archivebox") {
                let actor = EpisodeActor(modelContainer: modelContext.container)
                let outcome = archived
                    ? await actor.unarchiveEpisode(episode.url)
                    : await actor.archiveEpisode(episode.url)
                switch outcome {
                case .changed:
                    return archived ? "Episode unarchived" : "Episode archived"
                case .alreadyInRequestedState:
                    return archived ? "Episode already unarchived" : "Episode already archived"
                case .missingEpisode, .failed:
                    AppDiagnostics.log("Episode archive action did not complete (\(outcome))")
                    return "Could not update archive state"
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
        .accessibilityLabel(label + " episode")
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

    private func isEpisodeInPlaylist(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return episode.playlist?.contains { $0.playlist?.id == id } == true
    }

    private func playlistTitle(_ id: UUID?) -> String {
        guard let id, let playlist = manualPlaylists.first(where: { $0.id == id }) else {
            return Playlist.defaultQueueDisplayName
        }
        return playlist.title
    }

    private func startQueue(to id: UUID?, position: Playlist.Position) {
        guard !isQueuePending else { return }
        let operation: EpisodeQueueOperation = isEpisodeInPlaylist(id) ? .move : .add
        let title = playlistTitle(id)
        queueFeedback = .pending(position, operation, title)
        Task { @MainActor in
            let success = await addEpisode(to: id, position: position)
            guard case .pending(let p, let op, let t) = queueFeedback, p == position, op == operation, t == title else { return }
            queueFeedback = success ? .confirmed(position, operation, title) : .failed(position, operation, title)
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

    private func addEpisode(to id: UUID?, position: Playlist.Position) async -> Bool {
        guard let url = episode.url else { return false }
        let actor: PlaylistModelActor?
        if let id, let value = try? PlaylistModelActor(modelContainer: modelContext.container, playlistID: id) {
            actor = value
        } else {
            actor = try? PlaylistModelActor(modelContainer: modelContext.container)
        }
        guard let actor else { return false }
        do {
            if position == .front { try await actor.insert(episodeURL: url, after: Player.shared.currentEpisodeURL) }
            else { try await actor.add(episodeURL: url, to: position) }
            return try await actor.containsEpisodeURL(url)
        } catch {
            AppDiagnostics.log("[Playlist] Episode queue action failed (\(String(describing: type(of: error))))")
            return false
        }
    }

    private var isCurrentEpisode: Bool { player.currentEpisodeURL == episode.url }

    private var playbackActionTitle: String {
        guard !isCurrentEpisode else { return player.isPlaying ? "Pause" : "Resume" }
        return episode.hasPlaybackHistory ? "Resume" : "Play"
    }

    private var playbackActionSymbol: String { playbackActionTitle == "Pause" ? "pause.fill" : "play.fill" }

    private var playbackActionHint: String {
        switch playbackActionTitle {
        case "Pause": return "Pauses this episode"
        case "Resume": return "Continues this episode from its saved position"
        default: return "Starts this episode immediately"
        }
    }

    private func playOrToggleEpisode() {
        if isCurrentEpisode {
            if player.isPlaying { player.pause() } else { player.play() }
        } else {
            Task { await player.playEpisode(episode.url) }
        }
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

    var body: some View {
        ViewThatFits(in: .horizontal) {
            GlassEffectContainer(spacing: 20) {
                HStack(spacing: 0) {
                    queueButton(.front)
                    queueButton(.end)
                }
            }
            compactMenu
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
            Button("Cancel", role: .cancel) {}
        }
        .accessibilityLabel(label(position))
        .accessibilityValue(accessibilityValue(position))
        .accessibilityHint("Places this episode in " + resolvedPlaylistTitle)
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
            return isInResolvedPlaylist ? "Move episode to top of " + resolvedPlaylistTitle : "Play episode next in " + resolvedPlaylistTitle
        case .end, .none:
            return isInResolvedPlaylist ? "Move episode to bottom of " + resolvedPlaylistTitle : "Play episode last in " + resolvedPlaylistTitle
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
        case .pending(let p, let op, let title) where p == position: return (op == .add ? "Adding to " : "Moving in ") + title
        case .confirmed(let p, let op, let title) where p == position: return (op == .add ? "Added to " : "Moved in ") + title
        case .failed(let p, let op, let title) where p == position: return (op == .add ? "Could not add to " : "Could not move in ") + title
        default: return "Ready"
        }
    }
}
