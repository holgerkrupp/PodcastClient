import ESADesignKit
import SwiftData
import SwiftUI

/// Which podcast groups are open and how far each one has been revealed,
/// keyed by stable ids so it survives streaming updates.
struct SearchGroupDisclosure {
    static let episodePage = 10
    static let passagePreview = 2
    static let passagePage = 10

    private var expanded: [String: Bool] = [:]
    private var episodeLimits: [String: Int] = [:]
    private var passageLimits: [String: Int] = [:]
    private var autoExpanded = 0
    private var userHasToggled = false

    func isExpanded(_ groupID: String) -> Bool { expanded[groupID] == true }

    func episodeLimit(_ groupID: String) -> Int { episodeLimits[groupID] ?? Self.episodePage }

    func passageLimit(_ rowID: String) -> Int { passageLimits[rowID] ?? Self.passagePreview }

    mutating func toggle(_ groupID: String) {
        userHasToggled = true
        expanded[groupID] = isExpanded(groupID) == false
    }

    mutating func showMoreEpisodes(_ groupID: String) {
        episodeLimits[groupID] = episodeLimit(groupID) + Self.episodePage
    }

    mutating func showMorePassages(_ rowID: String) {
        passageLimits[rowID] = passageLimit(rowID) + Self.passagePage
    }

    /// Opens small groups at the top, or the only group, until the user takes
    /// over. Never closes anything while results are still arriving.
    mutating func seed(_ groups: [LibrarySearchGroup], isSearching: Bool) {
        guard userHasToggled == false else { return }
        for group in groups.prefix(2) where autoExpanded < 2 && expanded[group.id] == nil {
            let isSmall = group.episodes.count <= 3
            let isOnly = groups.count == 1 && isSearching == false
            guard group.episodes.isEmpty == false, isSmall || isOnly else { continue }
            expanded[group.id] = true
            autoExpanded += 1
        }
    }
}

/// Flat podcast → episode → passage list shared by Library Search and
/// Transcript Search. Only visible rows are built.
struct SearchResultsList: View {
    enum CountStyle {
        case episodes
        case passages
    }

    let groups: [LibrarySearchGroup]
    let query: String
    let countStyle: CountStyle
    /// More results exist, so counts describe what is shown, not all matches.
    let isPartial: Bool
    let isSearching: Bool
    let hasMore: Bool
    @Binding var disclosure: SearchGroupDisclosure
    let loadMore: () -> Void

    var body: some View {
        List {
            ForEach(rows) { row in
                SearchResultRow(row: row, query: query, disclosure: $disclosure)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            if isSearching {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Searching for more results…")
                        .font(.footnote)
                        .esaForeground(.secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else if hasMore {
                Button("Load More", action: loadMore)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
#if !os(visionOS)
        .scrollDismissesKeyboard(.interactively)
#endif
        .onChange(of: groups, initial: true) {
            disclosure.seed(groups, isSearching: isSearching)
        }
        .onChange(of: isSearching) {
            disclosure.seed(groups, isSearching: isSearching)
        }
    }

    private var rows: [SearchListRow] {
        var rows: [SearchListRow] = []
        for group in groups {
            var content: [(id: String, kind: SearchListRow.Kind)] = [
                ("g/\(group.id)", .header(
                    group,
                    count: countLabel(group),
                    isExpanded: disclosure.isExpanded(group.id)
                ))
            ]
            if disclosure.isExpanded(group.id) {
                let limit = disclosure.episodeLimit(group.id)
                for result in group.episodes.prefix(limit) {
                    let rowID = "e/\(group.id)/\(result.id)"
                    let title = result.evidence.first { $0.field == .episodeTitle }
                    let detail = result.evidence.first { $0.field != .episodeTitle }
                    content.append((rowID, .episode(group.podcast, result.episode, title: title, detail: detail)))

                    let passages = result.evidence.filter {
                        ($0.field == .chapter || $0.field == .transcript) && $0.id != detail?.id
                    }
                    let passageLimit = disclosure.passageLimit(rowID)
                    for passage in passages.prefix(passageLimit) {
                        content.append(("\(rowID)/\(passage.id)", .passage(group.podcast, result.episode, passage)))
                    }
                    if passages.count > passageLimit {
                        content.append(("\(rowID)/more", .morePassages(
                            rowID: rowID,
                            count: min(passages.count - passageLimit, SearchGroupDisclosure.passagePage)
                        )))
                    }
                }
                if group.episodes.count > limit {
                    content.append(("m/\(group.id)", .moreEpisodes(
                        groupID: group.id,
                        count: min(group.episodes.count - limit, SearchGroupDisclosure.episodePage)
                    )))
                }
            }
            rows += content.enumerated().map { index, item in
                SearchListRow(
                    id: item.id,
                    position: GroupedListRowPosition(index: index, count: content.count),
                    kind: item.kind
                )
            }
        }
        return rows
    }

    private func countLabel(_ group: LibrarySearchGroup) -> String? {
        switch countStyle {
        case .episodes:
            let count = group.episodes.count
            guard count > 0 else { return nil }
            if isPartial {
                return String(localized: "Showing \(count) matching episodes")
            }
            return count == 1
                ? String(localized: "1 matching episode")
                : String(localized: "\(count) matching episodes")
        case .passages:
            let count = group.episodes.reduce(0) { $0 + $1.evidence.count }
            if isPartial {
                return String(localized: "Showing \(count) matching passages")
            }
            return count == 1
                ? String(localized: "1 matching passage")
                : String(localized: "\(count) matching passages")
        }
    }
}

private struct SearchListRow: Identifiable {
    enum Kind {
        case header(LibrarySearchGroup, count: String?, isExpanded: Bool)
        case episode(SearchPodcastSummary, SearchEpisodeSummary, title: SearchEvidence?, detail: SearchEvidence?)
        case passage(SearchPodcastSummary, SearchEpisodeSummary, SearchEvidence)
        case morePassages(rowID: String, count: Int)
        case moreEpisodes(groupID: String, count: Int)
    }

    let id: String
    let position: GroupedListRowPosition
    let kind: Kind
}

private struct SearchResultRow: View {
    let row: SearchListRow
    let query: String
    @Binding var disclosure: SearchGroupDisclosure

    @AppStorage("SimplifiedRows") private var simplifiedRowsEnabled = false
    @ScaledMetric(relativeTo: .body) private var scaledArtworkSize: CGFloat = 56
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = 72

    private var artworkSize: CGFloat { min(scaledArtworkSize, 88) }

    var body: some View {
        switch row.kind {
        case let .header(group, count, isExpanded):
            ZStack {
                header(group, count: count, isExpanded: isExpanded)
                NavigationLink(destination: SearchPodcastDestination(podcastID: group.podcast.persistentID)) {
                    EmptyView()
                }
                .opacity(0)
            }
            .buttonStyle(.plain)

        case let .episode(podcast, episode, title, detail):
            ZStack {
                episodeContent(podcast, episode, title: title, detail: detail)
                NavigationLink(destination: destination(episode, evidence: detail)) {
                    EmptyView()
                }
                .opacity(0)
            }
            .buttonStyle(.plain)

        case let .passage(podcast, episode, evidence):
            ZStack {
                passageContent(podcast, episode, evidence)
                NavigationLink(destination: destination(episode, evidence: evidence)) {
                    EmptyView()
                }
                .opacity(0)
            }
            .buttonStyle(.plain)

        case let .morePassages(rowID, count):
            moreButton(String(localized: "Show \(count) more matches")) {
                disclosure.showMorePassages(rowID)
            }

        case let .moreEpisodes(groupID, count):
            moreButton(String(localized: "Show \(count) more episodes")) {
                disclosure.showMoreEpisodes(groupID)
            }
        }
    }

    private func header(_ group: LibrarySearchGroup, count: String?, isExpanded: Bool) -> some View {
        // Reuses the Library row's title/privacy sanitizing.
        let presentation = PodcastRowPresentation(
            identity: group.podcast.key,
            title: group.podcast.title,
            author: group.podcast.author
        )
        let title = group.podcastEvidence.first { $0.field == .podcastTitle }
        let author = group.podcastEvidence.first { $0.field == .podcastAuthor }
        let detail = group.podcastEvidence.first { $0.field == .podcastDescription } ?? title ?? author

        return HStack(spacing: 12) {
            artwork(group.podcast.imageURL)

            VStack(alignment: .leading, spacing: 3) {
                highlightedTitle(title, fallback: presentation.title)

                if let authorText = author.map({ Text(searchSnippet: $0.snippet) })
                    ?? presentation.author.map({ Text($0) }) {
                    authorText
                        .font(.subheadline)
                        .lineLimit(1)
                        .esaForeground(.secondary)
                }

                if let detail {
                    provenance(detail)
                    if detail.field == .podcastDescription {
                        snippet(detail)
                    }
                }

                if let count {
                    Text(count)
                        .font(.caption.weight(.semibold))
                        .esaForeground(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if group.episodes.isEmpty == false {
                Button {
                    disclosure.toggle(group.id)
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.body.weight(.semibold))
                        .esaForeground(.control)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isExpanded
                        ? Text("Hide results for \(presentation.title)")
                        : Text("Show results for \(presentation.title)")
                )
            }
        }
        .modifier(SearchRowSurface(
            imageURL: group.podcast.imageURL,
            position: row.position,
            minHeight: compactRowHeight
        ))
    }

    private func episodeContent(
        _ podcast: SearchPodcastSummary,
        _ episode: SearchEpisodeSummary,
        title: SearchEvidence?,
        detail: SearchEvidence?
    ) -> some View {
        let imageURL = episode.imageURL ?? podcast.imageURL
        return HStack(spacing: 12) {
            artwork(imageURL)

            VStack(alignment: .leading, spacing: 3) {
                highlightedTitle(title, fallback: episode.title)

                if simplifiedRowsEnabled == false, let publishDate = episode.publishDate {
                    Text(publishDate.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption)
                        .esaForeground(.secondary)
                }

                if let detail {
                    provenance(detail)
                    snippet(detail)
                } else if let title {
                    provenance(title)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            playButton(episode, evidence: detail)
        }
        .modifier(SearchRowSurface(imageURL: imageURL, position: row.position, minHeight: compactRowHeight))
    }

    private func passageContent(
        _ podcast: SearchPodcastSummary,
        _ episode: SearchEpisodeSummary,
        _ evidence: SearchEvidence
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                provenance(evidence)
                snippet(evidence)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Aligns with the episode text column.
            .padding(.leading, artworkSize + 12)

            playButton(episode, evidence: evidence)
        }
        .modifier(SearchRowSurface(
            imageURL: episode.imageURL ?? podcast.imageURL,
            position: row.position,
            minHeight: 44
        ))
    }

    private func moreButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .esaForeground(.control)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
                .modifier(SearchRowSurface(imageURL: nil, position: row.position, minHeight: 44))
        }
        .buttonStyle(.plain)
    }

    private func artwork(_ url: URL?) -> some View {
        CoverImageView(
            imageURL: url,
            maxPixelSize: 256,
            loadDelay: .milliseconds(200),
            cornerRadius: GroupedListRowStyle.artworkCornerRadius
        )
        .frame(width: artworkSize, height: artworkSize)
        .accessibilityHidden(true)
    }

    private func highlightedTitle(_ evidence: SearchEvidence?, fallback: String) -> some View {
        (evidence.map { Text(searchSnippet: $0.snippet) } ?? Text(fallback))
            .font(.headline)
            .lineLimit(3)
            .esaForeground(.primary)
    }

    private func provenance(_ evidence: SearchEvidence) -> some View {
        Text(evidence.provenanceLabel)
            .font(.caption.weight(.semibold))
            .esaForeground(.secondary)
    }

    private func snippet(_ evidence: SearchEvidence) -> some View {
        Text(searchSnippet: evidence.snippet)
            .font(.caption)
            .lineLimit(simplifiedRowsEnabled ? 2 : 3)
            .esaForeground(.primary)
    }

    @ViewBuilder
    private func playButton(_ episode: SearchEpisodeSummary, evidence: SearchEvidence?) -> some View {
        if let evidence, let startTime = evidence.startTime, let url = episode.url {
            Button {
                // Chapter times are audio time already.
                let audioTime = evidence.field == .transcript
                    ? TranscriptSynchronizationStore.shared.audioTime(
                        forTranscriptTime: startTime,
                        episodeURL: url
                    ) ?? startTime
                    : startTime
                Task {
                    await Player.shared.playEpisode(url, playDirectly: true, startingAt: audioTime)
                }
            } label: {
                Image(systemName: "play.fill")
                    .esaForeground(.control)
                    .frame(width: 44, height: 44)
                    .background(.thinMaterial, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play from \(Duration.seconds(startTime).formatted(.units(width: .abbreviated)))")
        }
    }

    private func destination(
        _ episode: SearchEpisodeSummary,
        evidence: SearchEvidence?
    ) -> SearchEpisodeDestination {
        var navigation: TranscriptSearchNavigation?
        if let evidence, evidence.field == .transcript, let startTime = evidence.startTime {
            navigation = TranscriptSearchNavigation(episodeID: episode.key, timestamp: startTime, query: query)
        }
        return SearchEpisodeDestination(episodeID: episode.persistentID, navigation: navigation)
    }
}

/// The grouped row background used by Library and episode lists.
private struct SearchRowSurface: ViewModifier {
    let imageURL: URL?
    let position: GroupedListRowPosition
    let minHeight: CGFloat

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.esaVisualStyle) private var visualStyle
    @Environment(\.esaArtworkBlurLevel) private var artworkBlurLevel

    func body(content: Content) -> some View {
        let row = content
            .padding(.horizontal, UpNextVisualDesignMetrics.rowHorizontalPadding)
            .padding(.vertical, UpNextVisualDesignMetrics.rowVerticalPadding)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)

        if visualStyle != .artwork {
            row.ESA_RowView(image: imageURL, minHeight: minHeight)
                .clipShape(position.backgroundShape)
                .contentShape(Rectangle())
        } else if colorSchemeContrast == .increased {
            row.background {
                position.backgroundShape.fill(Color(white: colorScheme == .dark ? 0 : 1))
            }
        } else {
            row
                .background {
                    position.backgroundShape.fill(artworkBlurLevel.rowMaterial)
                }
                .background {
                    // Decoration only: it must not take part in sizing the row.
                    GeometryReader { geometry in
                        BlurredCoverImageView(
                            imageURL: imageURL,
                            radius: artworkBlurLevel.rowBlurRadius,
                            maxPixelSize: 256,
                            loadDelay: .milliseconds(350)
                        )
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipShape(position.backgroundShape)
                        .opacity(imageURL == nil ? 0 : 1)
                        .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
    }
}

private extension Text {
    /// The snippet with its matched ranges emphasized.
    init(searchSnippet snippet: SearchSnippet) {
        var text = AttributedString(snippet.text)
        let length = text.characters.count
        for range in snippet.highlights where range.lowerBound >= 0 && range.upperBound <= length {
            let lower = text.characters.index(text.startIndex, offsetBy: range.lowerBound)
            let upper = text.characters.index(lower, offsetBy: range.count)
            text[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            text[lower..<upper].underlineStyle = Text.LineStyle.single
        }
        self.init(text)
    }
}

private extension SearchEvidence {
    var provenanceLabel: String {
        let time = startTime.map {
            Duration.seconds($0).formatted(.time(pattern: $0 >= 3600 ? .hourMinuteSecond : .minuteSecond))
        }
        switch field {
        case .podcastTitle:
            return String(localized: "Matched in podcast title")
        case .episodeTitle:
            return String(localized: "Matched in episode title")
        case .podcastAuthor:
            return String(localized: "Matched in podcast author")
        case .episodeAuthor:
            return String(localized: "Matched in author")
        case .podcastDescription:
            return String(localized: "Matched in podcast description")
        case .showNotes:
            return String(localized: "Matched in show notes")
        case .chapter:
            guard let time else { return String(localized: "Matched in chapter") }
            return String(localized: "Chapter at \(time)")
        case .transcript:
            let label = time.map { String(localized: "Transcript at \($0)") }
                ?? String(localized: "Matched in transcript")
            guard let speaker, speaker.isEmpty == false else { return label }
            return "\(label) · \(speaker)"
        }
    }
}

private struct SearchPodcastDestination: View {
    @Environment(\.modelContext) private var modelContext
    let podcastID: PersistentIdentifier

    var body: some View {
        if let podcast: Podcast = modelContext.existingModel(for: podcastID) {
            PodcastDetailView(podcast: podcast)
        } else {
            ContentUnavailableView(
                "Podcast Unavailable",
                systemImage: "trash",
                description: Text("This podcast could not be loaded.")
            )
        }
    }
}

private struct SearchEpisodeDestination: View {
    @Environment(\.modelContext) private var modelContext
    let episodeID: PersistentIdentifier
    let navigation: TranscriptSearchNavigation?

    var body: some View {
        if let episode: Episode = modelContext.existingModel(for: episodeID) {
            EpisodeDetailView(episode: episode, transcriptSearchNavigation: navigation)
        } else {
            ContentUnavailableView(
                "Episode Unavailable",
                systemImage: "trash",
                description: Text("This episode could not be loaded.")
            )
        }
    }
}
