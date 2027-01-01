import SwiftData
import SwiftUI

/// How much an episode row shows. Chosen in Settings → Appearance, per device.
enum EpisodeRowStyle: CaseIterable, Identifiable {
    case standard
    /// Cover, text, and play. The first tap opens the other buttons.
    case buttonsOnTap
    case simplified

    var id: Self { self }

    static var available: [EpisodeRowStyle] {
#if os(iOS)
        allCases
#else
        [.standard, .simplified]
#endif
    }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "Standard"
        case .buttonsOnTap: "Buttons on Tap"
        case .simplified: "Simplified"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .standard: "Show all buttons in every episode row."
        case .buttonsOnTap: "Tap an episode for more buttons."
        case .simplified: "Show quieter podcast and episode rows without inline episode controls."
        }
    }
}

/// Simplified Rows came first and keeps its key, so existing choices stay.
struct EpisodeRowStylePreference: DynamicProperty {
    @AppStorage("SimplifiedRows") private var isSimplified = false
    @AppStorage("EpisodeRowButtonsOnTap") private var showsButtonsOnTap = false

    var style: EpisodeRowStyle {
        get {
            if isSimplified { return .simplified }
#if os(iOS)
            if showsButtonsOnTap { return .buttonsOnTap }
#endif
            return .standard
        }
        nonmutating set {
            isSimplified = newValue == .simplified
            showsButtonsOnTap = newValue == .buttonsOnTap
        }
    }

    var binding: Binding<EpisodeRowStyle> {
        Binding { style } set: { style = $0 }
    }
}

#if !os(macOS)
/// The invisible link over an episode row that opens the episode page. With
/// `buttonsOnTap` the tap belongs to the row, which has a Details button.
struct EpisodeRowLink: View {
    let episode: Episode
    private let preference = EpisodeRowStylePreference()

    init(episode: Episode) {
        self.episode = episode
    }

    var body: some View {
        if preference.style != .buttonsOnTap {
            NavigationLink(destination: EpisodeDetailView(episode: episode)) {
                EmptyView()
            }
            .opacity(0)
        }
    }
}
#endif

#if os(iOS)
/// The one episode row that shows its buttons. Opening another closes it.
@Observable
@MainActor
final class EpisodeRowDisclosure {
    struct Row: Equatable {
        let episodeID: PersistentIdentifier
        let context: EpisodeRowActionContext
    }

    static let shared = EpisodeRowDisclosure()

    private(set) var openRow: Row?

    func toggle(_ row: Row) {
        openRow = openRow == row ? nil : row
    }
}

/// The `buttonsOnTap` row: cover, text, and play, with the other buttons below
/// after the first tap.
struct ButtonsOnTapEpisodeRow: View {
    let episode: Episode
    let actionContext: EpisodeRowActionContext
    let podcastTitle: String
    let publishText: String
    let timeDisplay: String
    let isPlayed: Bool
    let isDownloaded: Bool
    let typeBadgeText: String?
    let availability: EpisodeReferenceAvailability

    @Environment(\.editMode) private var editMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.deviceUIStyle) private var deviceStyle
    private let artworkSize: CGFloat = 76

    private var row: EpisodeRowDisclosure.Row {
        .init(episodeID: episode.persistentModelID, context: actionContext)
    }

    /// While a list selects episodes, a tap selects the row.
    private var isSelecting: Bool { editMode?.wrappedValue.isEditing == true }
    private var isOpen: Bool { isSelecting == false && EpisodeRowDisclosure.shared.openRow == row }
    private var isCurrent: Bool { episode.url != nil && Player.shared.currentEpisodeURL == episode.url }

    /// Side by side, or below each other once the text is too large for that.
    private func pairLayout(_ alignment: VerticalAlignment) -> AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: alignment, spacing: 8))
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                CoverImageView(
                    episode: episode,
                    maxPixelSize: 384,
                    loadDelay: EpisodeRowArtworkPolicy.foregroundLoadDelay,
                    cornerRadius: GroupedListRowStyle.artworkCornerRadius
                )
                .frame(width: artworkSize, height: artworkSize)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    texts
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityValue(isOpen ? Text("Expanded") : Text("Collapsed"))
                        .accessibilityHint("Shows or hides more buttons for this episode")
                        .accessibilityAction { toggle() }
                    status
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                EpisodeControlView(episode: episode, actionContext: actionContext, part: .playback)
            }
            .contentShape(.rect)
            .gesture(tap, isEnabled: isSelecting == false)

            if isOpen {
                EpisodeControlView(episode: episode, actionContext: actionContext, part: .more)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, UpNextVisualDesignMetrics.rowHorizontalPadding)
        .padding(.vertical, UpNextVisualDesignMetrics.rowVerticalPadding)
        // Behind the buttons, not around them: the List fires the Details link
        // only for a tap that no gesture of the row has taken.
        .background {
            Color.clear
                .contentShape(.rect)
                .gesture(tap, isEnabled: isSelecting == false)
        }
    }

    /// Not a Button: it would swallow taps on the download control.
    private var tap: some Gesture {
        TapGesture().onEnded { toggle() }
    }

    private var texts: some View {
        let layout = pairLayout(.firstTextBaseline)
        return VStack(alignment: .leading, spacing: 4) {
            layout {
                Text(podcastTitle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isCurrent {
                    Label("Now Playing", systemImage: "waveform")
                        .labelStyle(.iconOnly)
                } else {
                    Text(publishText)
                        .layoutPriority(1)
                }
            }
            .font(.caption)
            .esaForeground(.secondary)
            .lineLimit(1)

            Text(episode.title)
                .font(.headline)
                .lineLimit(isOpen ? 4 : 2)
                .esaForeground(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var status: some View {
        let layout = pairLayout(.center)
        return layout {
            Text(timeDisplay)
                .lineLimit(1)
            HStack(spacing: 8) {
                statusSymbols
                Spacer(minLength: 0)
                if isOpen {
                    DownloadControllView(
                        episode: episode,
                        showDelete: actionContext == .downloads,
                        presentation: .rowInline
                    )
                    .symbolRenderingMode(.hierarchical)
                    .esaForeground(.control)
                    .labelStyle(.iconOnly)
                }
            }
        }
        .font(.caption)
        .esaForeground(.secondary)
    }

    @ViewBuilder
    private var statusSymbols: some View {
        if let typeBadgeText { Text(typeBadgeText) }
        if isPlayed {
            Image("custom.play.circle.badge.checkmark").accessibilityLabel("Played")
        } else if isDownloaded {
            Image(systemName: deviceStyle.sfSymbolName).accessibilityLabel("Downloaded")
        }
        if availability.hasBookmarks {
            Image(systemName: "bookmark.fill").accessibilityLabel("Has bookmarks")
        }
        if availability.hasChapters {
            Image(systemName: "list.bullet").accessibilityLabel("Has chapters")
        }
        if availability.hasTranscript {
            Image(systemName: "quote.bubble").accessibilityLabel("Has transcript")
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .snappy) {
            EpisodeRowDisclosure.shared.toggle(row)
        }
    }
}
#endif
