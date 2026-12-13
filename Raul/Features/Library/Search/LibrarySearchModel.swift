import Foundation
import Observation
import os
import SwiftData

/// Latest-request-wins coordinator for Library Search (#559). Metadata stages
/// run in order; transcripts run beside them and never delay them.
@MainActor
@Observable
final class LibrarySearchModel {
    enum Phase: Equatable {
        case idle, searching, results, empty, failed
    }

    typealias LibrarySourceFactory = @Sendable (ModelContainer) async -> any LibrarySearching
    typealias TranscriptSourceFactory = @Sendable (ModelContainer) async -> any TranscriptSearching

    private(set) var phase: Phase = .idle
    private(set) var groups: [LibrarySearchGroup] = []
    /// Sources are still running (or waiting for the debounce).
    private(set) var isSearching = false
    private(set) var hasMore = false
    /// The request `groups` belongs to.
    private(set) var request: LibrarySearchRequest?

    private static let pageSize = 50
    private static let signposter = OSSignposter(
        subsystem: Bundle.main.bundleIdentifier ?? "PodcastClient",
        category: "LibrarySearch"
    )

    /// An unfinished source; a `nil` cursor starts at the beginning.
    private struct Pending<Cursor> {
        var cursor: Cursor?
    }

    private let makeLibrarySource: LibrarySourceFactory
    private let makeTranscriptSource: TranscriptSourceFactory
    private let debounce: Duration

    private var task: Task<Void, Never>?
    private var generation = 0
    private var container: ModelContainer?
    private var librarySource: (any LibrarySearching)?
    private var transcriptSource: (any TranscriptSearching)?
    private var assembler = LibrarySearchAssembler()
    private var pendingStages: [LibrarySearchStage: Pending<LibrarySearchCursor>] = [:]
    private var pendingTranscripts: Pending<TranscriptSearchCursor>?
    private var wasInterrupted = false
    private var isDebouncing = false
    private var didFail = false

    init(
        makeLibrarySource: @escaping LibrarySourceFactory = {
            await LibrarySearchActor.make(modelContainer: $0)
        },
        makeTranscriptSource: @escaping TranscriptSourceFactory = {
            await TranscriptSearchActor.make(modelContainer: $0)
        },
        debounce: Duration = .milliseconds(180)
    ) {
        self.makeLibrarySource = makeLibrarySource
        self.makeTranscriptSource = makeTranscriptSource
        self.debounce = debounce
    }

    func update(
        query: String,
        scope: LibrarySearchScope,
        filters: LibrarySearchFilters,
        container: ModelContainer,
        immediate: Bool
    ) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty == false else {
            reset()
            return
        }

        let newRequest = LibrarySearchRequest(query: query, scope: scope, filters: filters)
        if newRequest == request, container === self.container, phase != .failed {
            if wasInterrupted {
                // Back on screen: continue where `cancel()` stopped.
                start(delayed: false)
                return
            }
            // Submitting during the debounce starts at once.
            guard immediate, isDebouncing else { return }
        }

        request = newRequest
        self.container = container
        librarySource = nil
        transcriptSource = nil
        assembler = LibrarySearchAssembler()
        groups = []
        hasMore = false
        didFail = false
        pendingStages = Dictionary(
            uniqueKeysWithValues: LibrarySearchStage.allCases.map { ($0, Pending()) }
        )
        pendingTranscripts = filters.transcripts && filters.episodes ? Pending() : nil
        start(delayed: immediate == false)
    }

    func loadMore() {
        guard isSearching == false, hasMore else { return }
        didFail = false
        start(delayed: false)
    }

    /// Stops all work but keeps what is already shown.
    func cancel() {
        guard isSearching else { return }
        Self.signposter.emitEvent("Cancel")
        generation += 1
        task?.cancel()
        wasInterrupted = true
        isDebouncing = false
        isSearching = false
    }

    private func reset() {
        cancel()
        wasInterrupted = false
        request = nil
        librarySource = nil
        transcriptSource = nil
        assembler = LibrarySearchAssembler()
        pendingStages = [:]
        pendingTranscripts = nil
        groups = []
        hasMore = false
        phase = .idle
    }

    /// Runs one page from every unfinished source.
    private func start(delayed: Bool) {
        guard let request, let container else { return }
        generation += 1
        let generation = generation
        let previous = task
        previous?.cancel()

        wasInterrupted = false
        isDebouncing = delayed
        isSearching = true
        hasMore = false
        if groups.isEmpty { phase = .searching }

        let debounce = debounce
        task = Task { [weak self] in
            if delayed {
                try? await Task.sleep(for: debounce)
            }
            // Only one search touches the store at a time.
            await previous?.value
            guard Task.isCancelled == false, let self else { return }
            await self.run(request, container: container, generation: generation)
        }
    }

    private func run(_ request: LibrarySearchRequest, container: ModelContainer, generation: Int) async {
        isDebouncing = false
        let interval = Self.signposter.beginInterval("Search", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("Search", interval) }

        async let metadata: Void = runMetadata(request, container: container, generation: generation)
        async let transcripts: Void = runTranscripts(request, container: container, generation: generation)
        _ = await (metadata, transcripts)

        guard isCurrent(generation) else { return }
        isSearching = false
        hasMore = pendingStages.isEmpty == false || pendingTranscripts != nil
        if groups.isEmpty {
            phase = didFail ? .failed : .empty
        }
    }

    private func runMetadata(
        _ request: LibrarySearchRequest,
        container: ModelContainer,
        generation: Int
    ) async {
        guard pendingStages.isEmpty == false else { return }
        let source: any LibrarySearching
        if let librarySource {
            source = librarySource
        } else {
            source = await makeLibrarySource(container)
            guard isCurrent(generation) else { return }
            librarySource = source
        }

        do {
            for stage in LibrarySearchStage.allCases {
                var found = 0
                while found < Self.pageSize, let pending = pendingStages[stage] {
                    try Task.checkCancellation()
                    let interval = Self.signposter.beginInterval(
                        "MetadataPage",
                        id: Self.signposter.makeSignpostID()
                    )
                    let page: LibrarySearchPage
                    do {
                        defer { Self.signposter.endInterval("MetadataPage", interval) }
                        page = try await source.page(
                            request,
                            stage: stage,
                            cursor: pending.cursor,
                            limit: Self.pageSize - found
                        )
                    }
                    guard isCurrent(generation) else { return }
                    found += page.hits.count
                    pendingStages[stage] = page.next.map { Pending(cursor: $0) }
                    publish(page.hits)
                }
            }
        } catch {
            fail(error, generation: generation)
        }
    }

    private func runTranscripts(
        _ request: LibrarySearchRequest,
        container: ModelContainer,
        generation: Int
    ) async {
        guard pendingTranscripts != nil else { return }
        let source: any TranscriptSearching
        if let transcriptSource {
            source = transcriptSource
        } else {
            source = await makeTranscriptSource(container)
            guard isCurrent(generation) else { return }
            transcriptSource = source
        }

        do {
            var found = 0
            while found < Self.pageSize, let pending = pendingTranscripts {
                try Task.checkCancellation()
                let interval = Self.signposter.beginInterval(
                    "TranscriptPage",
                    id: Self.signposter.makeSignpostID()
                )
                let page: TranscriptSearchPage
                do {
                    defer { Self.signposter.endInterval("TranscriptPage", interval) }
                    page = try await source.page(TranscriptPageRequest(
                        query: request.query,
                        scope: .library,
                        libraryScope: request.scope,
                        cursor: pending.cursor,
                        limit: Self.pageSize - found
                    ))
                }
                guard isCurrent(generation) else { return }
                found += page.passages.count
                pendingTranscripts = page.next.map { Pending(cursor: $0) }
                publish(page.passages.map(Self.hit))
            }
        } catch {
            fail(error, generation: generation)
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && Task.isCancelled == false
    }

    private func publish(_ hits: [LibrarySearchHit]) {
        guard hits.isEmpty == false else { return }
        assembler.add(hits)
        groups = assembler.groups
        phase = .results
        Self.signposter.emitEvent("Publish", "hits \(hits.count, privacy: .public)")
    }

    /// The source stays pending, so Load More retries it.
    private func fail(_ error: any Error, generation: Int) {
        guard error is CancellationError == false, isCurrent(generation) else { return }
        didFail = true
        Self.signposter.emitEvent("Failure")
    }

    private nonisolated static func hit(_ passage: TranscriptSearchPassage) -> LibrarySearchHit {
        LibrarySearchHit(
            podcast: passage.podcast,
            episode: passage.episode,
            evidence: [SearchEvidence(
                id: "transcript-\(passage.id)",
                field: .transcript,
                quality: passage.quality,
                snippet: passage.snippet,
                startTime: passage.startTime,
                speaker: passage.speaker
            )]
        )
    }
}
