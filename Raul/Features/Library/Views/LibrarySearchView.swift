import SwiftData
import SwiftUI

struct LibrarySearchView: View {
    @Environment(\.modelContext) private var modelContext

    @State private var model = LibrarySearchModel()
    @State private var searchText = ""
    @State private var scope = LibrarySearchScope.subscribed
    @State private var filters = LibrarySearchFilters()
    @State private var disclosure = SearchGroupDisclosure()
    @State private var hasSearchableTranscripts = false

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        content
            .navigationTitle("Library Search")
            .searchable(text: $searchText, prompt: "Search library")
            .onSubmit(of: .search) { submit(immediate: true) }
            .onChange(of: searchText) { submit(immediate: false) }
            .onChange(of: scope) { submit(immediate: true) }
            .onChange(of: filters) { submit(immediate: true) }
            .onChange(of: model.request) { disclosure = SearchGroupDisclosure() }
            // Also resumes a search that leaving the screen interrupted.
            .onAppear { submit(immediate: true) }
            .onDisappear { model.cancel() }
            .task { await refreshTranscriptSearchAvailability() }
            .toolbar {
                ToolbarItemGroup(placement: .secondaryAction) {
                    Menu {
                        Picker("Podcast Scope", selection: $scope) {
                            ForEach(LibrarySearchScope.allCases) { scope in
                                Text(scope.title).tag(scope)
                            }
                        }
                    } label: {
                        Label(
                            "Podcast Scope",
                            systemImage: scope == .unsubscribed ? "pause.circle" : "line.3.horizontal.decrease.circle"
                        )
                    }
                    .accessibilityLabel("Podcast scope")

                    Menu {
                        Toggle("Titles", isOn: $filters.titles)
                        Toggle("Authors", isOn: $filters.authors)
                        Toggle("Descriptions", isOn: $filters.descriptions)
                        Toggle("Episodes", isOn: $filters.episodes)
                        Toggle("Transcripts", isOn: $filters.transcripts)
                            .disabled(filters.episodes == false)
                    } label: {
                        Label("Search filters", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityLabel("Search filters")

                    if hasSearchableTranscripts {
                        NavigationLink {
                            TranscriptSearchView()
                        } label: {
                            Label("Transcript Search", systemImage: "text.magnifyingglass")
                        }
                        .accessibilityLabel("Search transcripts")
                    }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if trimmedSearchText.isEmpty {
            ContentUnavailableView {
                Label("Search Your Library", systemImage: "magnifyingglass")
            } description: {
                Text("Search podcasts, episodes, chapters, or transcripts available on this device.")
            } actions: {
                if hasSearchableTranscripts {
                    NavigationLink {
                        TranscriptSearchView()
                    } label: {
                        Label("Search transcripts", systemImage: "text.magnifyingglass")
                    }
                    .buttonStyle(.glass(.clear))
                    .accessibilityHint("Searches every transcript available on this device")
                }
            }
        } else if model.groups.isEmpty == false {
            SearchResultsList(
                groups: model.groups,
                query: model.request?.query ?? trimmedSearchText,
                countStyle: .episodes,
                isPartial: model.isSearching || model.hasMore,
                isSearching: model.isSearching,
                hasMore: model.hasMore,
                disclosure: $disclosure,
                loadMore: { model.loadMore() }
            )
        } else if model.phase == .failed {
            ContentUnavailableView {
                Label("Search Failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text("The search could not be completed.")
            } actions: {
                Button("Try Again") { submit(immediate: true) }
            }
        } else if model.phase == .empty {
            ContentUnavailableView(
                "No Results",
                systemImage: "magnifyingglass",
                description: Text("No matches found for \"\(trimmedSearchText)\".")
            )
        } else {
            ProgressView("Searching Library...")
        }
    }

    private func submit(immediate: Bool) {
        model.update(
            query: searchText,
            scope: scope,
            filters: filters,
            container: modelContext.container,
            immediate: immediate
        )
    }

    /// Only decides whether the Transcript Search entry points are offered.
    private func refreshTranscriptSearchAvailability() async {
        let service = await TranscriptSearchActor.make(modelContainer: modelContext.container)
        let available = (try? await service.hasSearchableTranscripts(in: .library)) == true
        guard Task.isCancelled == false else { return }
        hasSearchableTranscripts = available
    }
}

private extension LibrarySearchScope {
    var title: String {
        switch self {
        case .subscribed: String(localized: "Subscribed")
        case .unsubscribed: String(localized: "Not Subscribed")
        case .all: String(localized: "All")
        }
    }
}

#Preview {
    NavigationStack {
        LibrarySearchView()
    }
}
