import SwiftUI

// First-device restore presentation (#562). Everything here is read-only and
// non-blocking: it never changes membership and never creates episodes.

/// One row of a manual playlist while some saved members are missing.
enum QueueRestoreRow: Equatable {
    /// Index into the local rows, in their local order.
    case local(Int)
    case placeholder(PlaylistRestoreMember)
}

enum QueueRestoreRows {
    /// Puts each missing member into its saved place between the local rows.
    /// Local rows keep their own order and are never dropped.
    static func merge(localKeys: [String], members: [PlaylistRestoreMember]) -> [QueueRestoreRow] {
        let shown = Set(localKeys)
        var rows: [QueueRestoreRow] = []
        var next = 0
        for member in members {
            if let localKey = member.localKey {
                guard let index = localKeys.firstIndex(of: localKey), index >= next else { continue }
                rows += (next...index).map(QueueRestoreRow.local)
                next = index + 1
            } else if shown.contains(member.id) == false {
                rows.append(.placeholder(member))
            }
        }
        rows += (next..<localKeys.count).map(QueueRestoreRow.local)
        return rows
    }

    /// Translates a list move (`onMove` offsets over the merged rows) into
    /// offsets over the local rows only. Placeholders cannot be moved.
    static func localMove(
        _ rows: [QueueRestoreRow],
        from source: Int,
        to destination: Int
    ) -> (source: Int, destination: Int)? {
        guard rows.indices.contains(source), case .local(let localSource) = rows[source] else {
            return nil
        }
        var localCount = 0
        var localDestination: Int?
        for (offset, row) in rows.enumerated() {
            guard case .local(let index) = row else { continue }
            localCount += 1
            if offset >= destination, localDestination == nil { localDestination = index }
        }
        return (localSource, localDestination ?? localCount)
    }
}

/// A saved entry whose episode is not on this device yet. Not playable,
/// removable or movable.
struct QueuePlaceholderRow: View {
    let member: PlaylistRestoreMember
    let isRetrying: Bool
    let onRetry: () -> Void

    private enum DisplayState {
        case loading, waiting, offline, needsLogin, unavailable, adding
    }

    private var displayState: DisplayState {
        let monitor = LibraryRestoreMonitor.shared
        switch member.status {
        case .notShownYet: return .adding
        case .needsLogin: return .needsLogin
        case .pending, .waiting, .unavailable: break
        }
        if monitor.isOffline { return .offline }
        if let key = member.feedKey, monitor.inFlightFeedKeys.contains(key) { return .loading }
        if member.status == .pending, monitor.isHydrating { return .loading }
        // Feeds not reached yet must not look failed during the first restore.
        if member.status != .unavailable || LibraryBootstrapMonitor.shared.phase.isRestoring {
            return .waiting
        }
        return .unavailable
    }

    var body: some View {
        let state = displayState
        HStack(spacing: 12) {
            artwork
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 4) {
                    Group {
                        if let title = member.episodeTitle, title.isEmpty == false {
                            Text(title)
                        } else {
                            Text("Episode not loaded yet")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)

                    Group {
                        if let title = member.podcastTitle, title.isEmpty == false, title != "Loading..." {
                            Text(title)
                        } else {
                            Text("Podcast not loaded yet")
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)

                    status(state)
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)

                actions(state)
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var artwork: some View {
        if let url = member.artworkURL {
            CoverImageView(
                imageURL: url,
                maxPixelSize: CoverImageView.episodeRowMaxPixelSize,
                cornerRadius: 8
            )
        } else {
            Image(systemName: "waveform")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary, in: .rect(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private func status(_ state: DisplayState) -> some View {
        switch state {
        case .loading:
            Label("Loading episode…", systemImage: "arrow.down.circle")
        case .waiting:
            Label("Waiting to load", systemImage: "clock")
        case .offline:
            Label("Waiting for a connection", systemImage: "wifi.slash")
        case .needsLogin:
            Label("Sign-in needed", systemImage: "lock")
        case .unavailable:
            Label("Not available from its feed yet", systemImage: "exclamationmark.circle")
        case .adding:
            Label("Adding to this list…", systemImage: "arrow.triangle.2.circlepath")
        }
    }

    @ViewBuilder
    private func actions(_ state: DisplayState) -> some View {
        HStack(spacing: 16) {
            if state == .needsLogin, let feed = member.feed {
                NavigationLink {
                    RestoreSignInDestination(feed: feed)
                } label: {
                    Text("Sign In")
                }
                .fixedSize()
            }
            if state == .waiting || state == .unavailable || state == .needsLogin {
                Button(action: onRetry) {
                    if isRetrying {
                        Text("Retrying…")
                    } else {
                        Text("Retry")
                    }
                }
                .disabled(isRetrying)
                .accessibilityHint(Text("Loads the missing podcast feeds again"))
            }
        }
    }
}

/// Replaces an empty state while "empty" cannot be trusted yet.
struct LibraryRestoringView: View {
    enum Content {
        case upNext, playlist, inbox
    }

    let content: Content

    var body: some View {
        let phase = LibraryBootstrapMonitor.shared.phase
        ContentUnavailableView {
            Label {
                switch content {
                case .upNext: Text("Restoring Your Up Next")
                case .playlist: Text("Restoring Your Playlist")
                case .inbox: Text("Restoring Your Inbox")
                }
            } icon: {
                Image(systemName: "icloud.and.arrow.down")
            }
        } description: {
            switch phase {
            case .checkingICloud:
                Text("Checking iCloud for saved episodes. You can keep using the app.")
            case .iCloudDelayed:
                Text("iCloud hasn’t delivered your data yet. Up Next tries again automatically.")
            case .offline:
                Text("This device is offline. Restoring continues when it’s back online.")
            case .loadingPodcasts, .settled:
                Text("Your podcasts are loading on this device. Episodes appear as they arrive.")
            }
        }
    }
}

/// The app shell's quiet top strip: opening the library, then the first
/// restore. It never blocks navigation.
struct LibraryStatusStrip: View {
    let isOpeningLibrary: Bool

    var body: some View {
        let phase = LibraryBootstrapMonitor.shared.phase
        if isOpeningLibrary || phase.isRestoring {
            HStack(spacing: 8) {
                if isOpeningLibrary {
                    ProgressView()
                        .controlSize(.small)
                    Text("Opening your library…")
                } else {
                    restoreContent(phase)
                }
            }
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.thinMaterial)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    @ViewBuilder
    private func restoreContent(_ phase: LibraryBootstrapPhase) -> some View {
        switch phase {
        case .checkingICloud:
            ProgressView()
                .controlSize(.small)
            Text("Checking iCloud for your Up Next")
        case .iCloudDelayed:
            Image(systemName: "exclamationmark.icloud")
                .accessibilityHidden(true)
            Text("iCloud is taking longer than usual. Trying again.")
        case .offline:
            Image(systemName: "wifi.slash")
                .accessibilityHidden(true)
            Text("Offline. Restoring continues when you’re back online.")
        case .loadingPodcasts(let completed, let total):
            ProgressView()
                .controlSize(.small)
            if total > 0 {
                Text("Loading your podcasts on this device: \(completed) of \(total)")
            } else {
                Text("Loading your podcasts on this device")
            }
        case .settled:
            EmptyView()
        }
    }
}
