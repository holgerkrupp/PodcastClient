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
    static func showsSavedMembers(isRestoring: Bool, localCount: Int?) -> Bool {
        isRestoring || localCount == 0
    }

    static func isCheckingEmptyPlaylist(localCount: Int?, hasCheckedMembers: Bool) -> Bool {
        localCount == 0 && !hasCheckedMembers
    }

    /// Puts each missing member into its saved place between the local rows.
    /// Local rows keep their own order and are never dropped.
    static func merge(localKeys: [String], members: [PlaylistRestoreMember]) -> [QueueRestoreRow] {
        let positionsByKey = Dictionary(
            localKeys.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        var rows: [QueueRestoreRow] = []
        var next = 0
        for member in members {
            // A member can have become local after this list was read.
            if let index = positionsByKey[member.localKey ?? member.id] {
                guard index >= next else { continue }
                rows += (next...index).map(QueueRestoreRow.local)
                next = index + 1
            } else if member.localKey == nil {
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
    let isRestoring: Bool

    var body: some View {
        HStack(spacing: 12) {
            artwork
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if let title = member.episodeTitle, title.isEmpty == false {
                        Text(title)
                    } else if isRestoring {
                        Text("Loading episode…")
                    } else {
                        Text("Saved episode")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)

                if let title = member.podcastTitle, title.isEmpty == false, title != "Loading..." {
                    Text(title)
                        .font(.caption)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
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
}

/// Replaces an empty state while "empty" cannot be trusted yet.
struct LibraryRestoringView: View {
    enum Content {
        case upNext, playlist, inbox, library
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
                case .library: Text("Restoring Your Library")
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

/// The app shell's quiet top strip for the first restore: how far it is and
/// what is being restored. Opening the local library is silent: it happens in
/// the background without any banner.
struct LibraryStatusStrip: View {
    @State private var showsDetails = false

    var body: some View {
        let monitor = LibraryBootstrapMonitor.shared
        if monitor.phase.isRestoring {
            VStack(alignment: .leading, spacing: 14) {
                Button {
                    withAnimation { showsDetails.toggle() }
                } label: {
                    LibraryRestoreSummary(
                        phase: monitor.phase,
                        progress: monitor.progress,
                        fraction: monitor.fraction,
                        showsDetails: showsDetails
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint(showsDetails ? Text("Hides details") : Text("Shows what is being restored"))

                if showsDetails {
                    LibraryRestoreDetails(progress: monitor.progress)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .background(.thinMaterial)
        }
    }
}

/// Stacks the strip above the app shell. As a safe area inset it would cover the
/// navigation title on iPhone and the tab bar on iPad.
struct LibraryStatusStripAbove: ViewModifier {
    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            LibraryStatusStrip()
            content
        }
    }
}

private struct LibraryRestoreSummary: View {
    let phase: LibraryBootstrapPhase
    let progress: LibraryRestoreProgress?
    let fraction: Double?
    let showsDetails: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LibraryRestoreStatusIcon(phase: phase, isMeasurable: fraction != nil)
                headline
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if let fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(showsDetails ? 180 : 0))
                    .accessibilityHidden(true)
            }
            if let fraction {
                ProgressView(value: fraction)
                    .accessibilityHidden(true)
            }
            if showsDetails == false, let current = progress?.current {
                HStack(spacing: 4) {
                    current.kind.title
                    LibraryRestoreCount(category: current)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var headline: Text {
        switch phase {
        case .checkingICloud:
            progress?.categories.contains { $0.received > 0 } == true
                ? Text("Restoring from iCloud")
                : Text("Checking iCloud for your library")
        case .iCloudDelayed:
            Text("iCloud is taking longer than usual. Trying again.")
        case .offline:
            Text("Offline. Restoring continues when you’re back online.")
        case .loadingPodcasts, .settled:
            Text("Loading your podcasts on this device")
        }
    }
}

private struct LibraryRestoreStatusIcon: View {
    let phase: LibraryBootstrapPhase
    let isMeasurable: Bool

    var body: some View {
        Group {
            switch phase {
            case .offline:
                Image(systemName: "wifi.slash")
            case .iCloudDelayed:
                Image(systemName: "exclamationmark.icloud")
            case .checkingICloud, .loadingPodcasts, .settled:
                if isMeasurable {
                    Image(systemName: "icloud.and.arrow.down")
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// One row per kind of data that is being restored.
private struct LibraryRestoreDetails: View {
    let progress: LibraryRestoreProgress?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(progress?.categories ?? []) { category in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        category.kind.title
                        Spacer(minLength: 8)
                        LibraryRestoreCount(category: category)
                            .foregroundStyle(.secondary)
                    }
                    if let fraction = category.fraction {
                        ProgressView(value: fraction)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Text("Keep Up Next open to restore faster. You can already use the app.")
                .foregroundStyle(.secondary)
#if DEBUG
            Text(verbatim: "Debug build: uses the CloudKit Development environment and never receives data saved by TestFlight or App Store builds.")
                .foregroundStyle(.secondary)
#endif
        }
        .font(.caption)
    }
}

private struct LibraryRestoreCount: View {
    let category: LibraryRestoreProgress.Category

    var body: some View {
        if let expected = category.expected {
            Text("\(category.received) of \(expected)")
                .monospacedDigit()
        } else {
            Text(category.received, format: .number)
                .monospacedDigit()
        }
    }
}

private extension LibraryRestoreProgress.Kind {
    var title: Text {
        switch self {
        case .upNext: Text("Up Next")
        case .podcasts: Text("Podcasts")
        case .episodeLists: Text("Episode Lists")
        case .playbackProgress: Text("Playback Progress")
        case .listeningHistory: Text("Listening History")
        }
    }
}
