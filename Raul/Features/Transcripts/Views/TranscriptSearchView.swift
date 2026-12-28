import SwiftData
import SwiftUI

struct TranscriptSearchView: View {
    private static let pageSize = 50

    let scope: TranscriptSearchScope
    let title: String
    let emptyDescription: String

    @Environment(\.modelContext) private var modelContext
    @State private var query = ""
    @State private var groups: [LibrarySearchGroup] = []
    @State private var nextCursor: TranscriptSearchCursor?
    @State private var isSearching = false
    @State private var didFail = false
    @State private var wasInterrupted = false
    @State private var searchTask: Task<Void, Never>?
    @State private var searchActor: TranscriptSearchActor?
    @State private var disclosure = SearchGroupDisclosure()

    init(
        scope: TranscriptSearchScope = .library,
        title: String = String(localized: "Transcript Search"),
        emptyDescription: String = String(localized: "Search every transcript available on this device.")
    ) {
        self.scope = scope
        self.title = title
        self.emptyDescription = emptyDescription
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        content
            .navigationTitle(title)
            .searchable(text: $query, prompt: "Search Transcripts")
            .onChange(of: trimmedQuery) { restart() }
            .onAppear {
                guard wasInterrupted else { return }
                wasInterrupted = false
                // Loaded results stay; Load More continues from the cursor.
                if groups.isEmpty { restart() }
            }
            .onDisappear {
                guard isSearching else { return }
                searchTask?.cancel()
                isSearching = false
                wasInterrupted = true
            }
    }

    @ViewBuilder
    private var content: some View {
        if trimmedQuery.isEmpty {
            ContentUnavailableView {
                Label(title, systemImage: "text.magnifyingglass")
            } description: {
                Text(emptyDescription)
            } actions: {
                Text("Search stays on this device and opens exact playback timestamps.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        } else if groups.isEmpty == false {
            SearchResultsList(
                groups: groups,
                query: trimmedQuery,
                countStyle: .passages,
                isPartial: isSearching || nextCursor != nil,
                isSearching: isSearching,
                hasMore: nextCursor != nil,
                disclosure: $disclosure,
                loadMore: { loadMore() }
            )
        } else if isSearching {
            ProgressView("Searching transcripts…")
        } else if didFail {
            ContentUnavailableView {
                Label("Transcript Search Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text("The search could not be completed.")
            } actions: {
                Button("Retry") { restart() }
            }
        } else {
            ContentUnavailableView(
                "No Transcript Matches",
                systemImage: "text.magnifyingglass",
                description: Text("No transcript matches for \"\(trimmedQuery)\".")
            )
        }
    }

    /// Latest request wins; rows of the previous query are dropped at once.
    private func restart() {
        searchTask?.cancel()
        groups = []
        nextCursor = nil
        didFail = false
        disclosure = SearchGroupDisclosure()
        let requestedQuery = trimmedQuery
        isSearching = requestedQuery.isEmpty == false
        guard isSearching else { return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard Task.isCancelled == false else { return }
            await load(requestedQuery, from: nil)
        }
    }

    private func loadMore() {
        guard isSearching == false, let cursor = nextCursor else { return }
        isSearching = true
        didFail = false
        let requestedQuery = trimmedQuery
        searchTask = Task {
            await load(requestedQuery, from: cursor)
        }
    }

    /// Pages may be partial or empty, so continue until a full page or the end.
    private func load(_ requestedQuery: String, from start: TranscriptSearchCursor?) async {
        let service: TranscriptSearchActor
        if let searchActor {
            service = searchActor
        } else {
            service = await TranscriptSearchActor.make(modelContainer: modelContext.container)
            searchActor = service
        }

        var cursor = start
        var found = 0
        do {
            repeat {
                try Task.checkCancellation()
                let page = try await service.page(TranscriptPageRequest(
                    query: requestedQuery,
                    scope: scope,
                    cursor: cursor,
                    limit: Self.pageSize - found
                ))
                guard Task.isCancelled == false else { return }
                found += page.passages.count
                cursor = page.next
                nextCursor = cursor
                append(page.passages)
            } while found < Self.pageSize && cursor != nil
            isSearching = false
        } catch {
            guard Task.isCancelled == false else { return }
            didFail = true
            isSearching = false
        }
    }

    /// Keeps the service's order: episodes newest first, passages by time.
    private func append(_ passages: [TranscriptSearchPassage]) {
        guard passages.isEmpty == false else { return }
        var updated = groups
        for passage in passages {
            let evidence = SearchEvidence(
                id: "transcript-\(passage.id)",
                field: .transcript,
                quality: passage.quality,
                snippet: passage.snippet,
                startTime: passage.startTime,
                speaker: passage.speaker
            )
            let groupIndex: Int
            if let index = updated.firstIndex(where: { $0.id == passage.podcast.key }) {
                groupIndex = index
            } else {
                groupIndex = updated.endIndex
                updated.append(LibrarySearchGroup(podcast: passage.podcast, podcastEvidence: [], episodes: []))
            }
            if let index = updated[groupIndex].episodes.firstIndex(where: { $0.id == passage.episode.key }) {
                updated[groupIndex].episodes[index].evidence.append(evidence)
            } else {
                updated[groupIndex].episodes.append(
                    LibrarySearchEpisodeResult(episode: passage.episode, evidence: [evidence])
                )
            }
        }
        groups = updated
    }
}
