//
//  NewPlaylistSheet.swift
//  Raul
//

import SwiftUI
import SwiftData

private struct SmartPlaylistPreviewKey: Equatable {
    let filter: SmartPlaylistFilter
    let collectionRevision: UInt64
}

struct NewPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @State private var draft = PlaylistCreationDraft()
    @State private var collectionWorkspace = PodcastCollectionWorkspace.shared
    @State private var preview: SmartPlaylistPreview?
    @State private var previewLoading = false
    @State private var previewFailed = false

    @State private var saveFailed = false
    let onCreate: (PlaylistCreationDraft) throws -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Playlist") {
                    TextField("Name", text: $draft.name)
                    Picker("Type", selection: $draft.kind) {
                        Text("Manual").tag(Playlist.Kind.manual)
                        Text("Smart").tag(Playlist.Kind.smart)
                    }
                    .onChange(of: draft.kind) { oldKind, newKind in
                        if newKind == .smart, oldKind == .manual,
                           draft.symbolName == Playlist.defaultManualSymbolName {
                            draft.symbolName = Playlist.smartPlaylistSymbolName
                        } else if newKind == .manual, oldKind == .smart,
                                  draft.symbolName == Playlist.smartPlaylistSymbolName {
                            draft.symbolName = Playlist.defaultManualSymbolName
                        }
                    }
                }

                if draft.kind == .smart {
                    Section("Examples") {
                        Picker("Start with", selection: $draft.example) {
                            Text("Blank").tag(SmartPlaylistExample?.none)
                            ForEach(SmartPlaylistExample.allCases, id: \.self) { example in
                                Text(example.title).tag(Optional(example))
                            }
                        }
                        .onChange(of: draft.example) { _, example in
                            guard let example else { return }
                            draft.name = example.title
                            draft.symbolName = example.symbol
                            draft.smartFilter = example.filter
                        }
                    }
                    SmartPlaylistFilterEditor(filter: $draft.smartFilter)
                    SmartPlaylistPreviewSection(
                        preview: preview,
                        isLoading: previewLoading,
                        failed: previewFailed
                    )
                }

                Section("Icon") {
                    PlaylistSymbolGridPicker(selection: $draft.symbolName)
                }
            }
            .alert("Could Not Save Playlist", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Playlist changes could not be saved. Please try again when storage is available.")
            }
            .navigationTitle("New Playlist")
            .platformInlineNavigationTitle()
            .task(id: SmartPlaylistPreviewKey(
                filter: draft.smartFilter,
                collectionRevision: collectionWorkspace.snapshot.revision
            )) {
                await refreshPreview()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        do {
                            try onCreate(draft)
                            dismiss()
                        } catch {
                            saveFailed = true
                        }
                    }
                    .disabled(canCreate == false)
                }
            }
        }
    }

    private var canCreate: Bool {
        draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func refreshPreview() async {
        guard draft.kind == .smart else {
            preview = nil
            return
        }
        previewLoading = true
        previewFailed = false
        do {
            try await Task.sleep(nanoseconds: 250_000_000)
            let actor = SmartPlaylistPreviewActor(modelContainer: modelContext.container)
            let nextPreview = try await actor.preview(
                filter: draft.smartFilter,
                collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot(collectionWorkspace.snapshot)
            )
            guard Task.isCancelled == false else { return }
            preview = nextPreview
        } catch is CancellationError {
            return
        } catch {
            guard Task.isCancelled == false else { return }
            preview = nil
            previewFailed = true
        }
        previewLoading = false
    }
}

struct PlaylistCreationDraft {
    var name: String = ""
    var symbolName: String = Playlist.defaultManualSymbolName
    var kind: Playlist.Kind = .manual
    var smartFilter = SmartPlaylistFilter()
    var example: SmartPlaylistExample? = nil
}

enum SmartPlaylistExample: String, CaseIterable, Hashable {
    case morningBriefing, serialCatchUp, commute
    case offlineCommute, shortEpisodes, freshNews, germanListening, deepDive, continueListening, savedForLater, favorites
    var title: String {
        switch self {
        case .morningBriefing: "Morning Briefing"
        case .serialCatchUp: "Serial Catch-up"
        case .commute: "Commute"
        case .offlineCommute: "Offline Commute"
        case .shortEpisodes: "Short Episodes"
        case .freshNews: "Fresh News"
        case .germanListening: "German Listening"
        case .deepDive: "Deep Dive"
        case .continueListening: "Continue Listening"
        case .savedForLater: "Saved for Later"
        case .favorites: "Favorites"
        }
    }
    var symbol: String {
        switch self {
        case .morningBriefing: "sun.max"
        case .serialCatchUp: "text.book.closed.fill"
        case .commute: "car"
        case .offlineCommute: "car"
        case .shortEpisodes: "timer"
        case .freshNews: "newspaper"
        case .germanListening: "globe"
        case .deepDive: "text.book.closed.fill"
        case .continueListening: "play.circle.fill"
        case .savedForLater: "bookmark"
        case .favorites: "heart"
        }
    }
    var filter: SmartPlaylistFilter {
        func rule(_ field: SmartPlaylistField, _ comparator: SmartPlaylistComparator = .equals, _ value: String) -> SmartPlaylistRule {
            SmartPlaylistRule(field: field, comparator: comparator, query: value)
        }
        var result = SmartPlaylistFilter()
        switch self {
        case .morningBriefing:
            result.rules = [rule(.status, .equals, "Unplayed")]
            result.perPodcastEpisodeLimit = 1
            result.sortOption = .newestFirst
            result.interleavePodcasts = true
        case .serialCatchUp:
            result.rules = [rule(.status, .equals, "Unplayed")]
            result.sortOption = .oldestFirst
        case .commute:
            result.rules = [rule(.downloaded, .equals, "Yes"), rule(.status, .equals, "Unplayed")]
            result.durationLimitMinutes = 45
            result.sortOption = .shortestFirst
        case .offlineCommute:
            result.rules = [rule(.downloaded, .equals, "Yes"), rule(.status, .equals, "Unplayed"), rule(.duration, .lessThan, "30")]
        case .shortEpisodes:
            result.rules = [rule(.duration, .lessThan, "20"), rule(.status, .equals, "Unplayed")]
        case .freshNews:
            result.rules = [rule(.category, .equals, "News"), rule(.published, .withinLastDays, "2"), rule(.status, .equals, "Unplayed")]
        case .germanListening:
            result.rules = [rule(.language, .equals, "de"), rule(.status, .equals, "Unplayed")]
        case .deepDive:
            result.rules = [rule(.duration, .greaterThan, "60")]
        case .continueListening:
            result.rules = [rule(.status, .equals, "In Progress")]
        case .savedForLater:
            result.rules = [rule(.savedForLater, .equals, "Yes")]
        case .favorites:
            result.rules = [rule(.favorite, .equals, "Yes")]
        }
        return result
    }
}

struct SmartPlaylistFilterEditor: View {
    @Binding var filter: SmartPlaylistFilter
    @Query(sort: \Podcast.title) private var podcasts: [Podcast]
    @State private var collectionWorkspace = PodcastCollectionWorkspace.shared

    init(filter: Binding<SmartPlaylistFilter>) {
        self._filter = filter
    }

    var body: some View {
        Section("Smart Filters") {
            Picker("Match", selection: $filter.matchMode) {
                ForEach(SmartPlaylistMatchMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Toggle("Downloaded episodes only", isOn: $filter.requireDownloaded)
            Toggle("Include archived episodes", isOn: $filter.includeArchived)

            ForEach($filter.rules) { $rule in
                Picker("Field", selection: $rule.field) {
                    ForEach(SmartPlaylistField.allCases, id: \.self) { field in
                        Text(field.displayName).tag(field)
                    }
                }
                Picker("Condition", selection: $rule.comparator) {
                    ForEach(SmartPlaylistComparator.allCases, id: \.self) { comparator in
                        Text(comparator.displayName).tag(comparator)
                    }
                }
                if let values = selectableValues(for: rule.field), values.isEmpty == false {
                    Picker("Value", selection: $rule.query) {
                        if values.contains(rule.query) == false, rule.query.isEmpty == false {
                            Text(rule.query).tag(rule.query)
                        }
                        ForEach(values, id: \.self) { value in
                            Text(displayValue(value, for: rule.field)).tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("Value for \(rule.field.displayName)")
                } else if rule.field == .collection {
                    let options = collectionWorkspace.snapshot.activeDefinitions.map {
                        SmartPlaylistCollectionOption(id: $0.id.uuidString, title: $0.name)
                    }
                    if options.isEmpty {
                        TextField("Collection IDs, comma-separated", text: collectionTextBinding(for: $rule))
                            .autocorrectionDisabled()
                    } else {
                        ForEach(options) { option in
                            Toggle(
                                option.title,
                                isOn: collectionSelectionBinding(option.id, rule: $rule)
                            )
                        }
                    }
                    Picker("Match collections", selection: $rule.collectionMatchMode) {
                        Text("Any selected collection").tag(SmartPlaylistMatchMode.any)
                        Text("All selected collections").tag(SmartPlaylistMatchMode.all)
                    }
                    Text("A missing or deleted collection never matches all episodes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
#if os(iOS)
                    TextField(valuePlaceholder(for: rule.field), text: $rule.query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
#else
                    TextField(valuePlaceholder(for: rule.field), text: $rule.query)
                        .autocorrectionDisabled()
#endif
                }
                Button("Remove Filter", systemImage: "minus.circle", role: .destructive) {
                    guard let index = filter.rules.firstIndex(where: { $0.id == rule.id }) else { return }
                    filter.rules.remove(at: index)
                }
                .buttonStyle(.borderless)
            }

            Button("Add Filter", systemImage: "plus.circle") {
                filter.rules.append(SmartPlaylistRule(field: .episodeTitle, query: ""))
            }

            SmartPlaylistOrderingEditor(filter: $filter)
        }
    }

    private func valuePlaceholder(for field: SmartPlaylistField) -> String {
        switch field {
        case .downloaded, .archived, .savedForLater, .favorite: "Yes or No"
        case .duration: "Minutes"
        case .published: "Days (or ISO date)"
        case .status: "Unplayed, In Progress, Played"
        case .episodeType: "Full, Bonus, Trailer"
        case .source: "Feed or Sideloaded"
        case .language: "Language, e.g. de or en"
        case .category: "Feed category"
        case .collection: "Stable collection ID"
        default: "Match text"
        }
    }

    private func selectableValues(for field: SmartPlaylistField) -> [String]? {
        switch field {
        case .podcastTitle:
            let titles = podcasts.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return Array(Set(titles)).sorted {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
        case .downloaded, .archived, .savedForLater, .favorite:
            return ["Yes", "No"]
        case .status:
            return ["Unplayed", "In Progress", "Played"]
        case .episodeType:
            return ["full", "bonus", "trailer"]
        case .source:
            return ["feed", "sideloaded"]
        case .language:
            let available = podcasts.compactMap { $0.language }
                .map { $0.replacingOccurrences(of: "_", with: "-").split(separator: "-").first.map(String.init)?.lowercased() }
                .compactMap { $0 }
            return Array(Set(available + ["de", "en", "es", "fr", "it", "ja", "nl", "pt", "sv"])).sorted()
        case .category:
            let categories = podcasts.flatMap { $0.optionalTags?.categories ?? [] }
                .flatMap(categoryNames)
            return Array(Set(categories)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        case .collection:
            return nil
        default:
            return nil
        }
    }

    private func categoryNames(_ node: NamespaceNode) -> [String] {
        let ownName = node.attributes["text"] ?? node.value
        let nested = node.children.flatMap(categoryNames)
        guard let ownName, ownName.isEmpty == false else { return nested }
        return [ownName] + nested
    }

    private func displayValue(_ value: String, for field: SmartPlaylistField) -> String {
        switch field {
        case .podcastTitle:
            value
        case .episodeType:
            value.capitalized
        case .source:
            value == "feed" ? "Subscribed feeds" : "Sideloaded"
        case .language:
            Locale.current.localizedString(forLanguageCode: value)?.capitalized ?? value.uppercased()
        default:
            value
        }
    }

    private func collectionTextBinding(for rule: Binding<SmartPlaylistRule>) -> Binding<String> {
        Binding(
            get: { rule.wrappedValue.collectionIDs.joined(separator: ", ") },
            set: { rawValue in
                rule.wrappedValue.collectionIDs = rawValue
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.isEmpty == false }
            }
        )
    }

    private func collectionSelectionBinding(
        _ id: String,
        rule: Binding<SmartPlaylistRule>
    ) -> Binding<Bool> {
        Binding(
            get: { rule.wrappedValue.collectionIDs.contains(id) },
            set: { isSelected in
                if isSelected {
                    if rule.wrappedValue.collectionIDs.contains(id) == false {
                        rule.wrappedValue.collectionIDs.append(id)
                    }
                } else {
                    rule.wrappedValue.collectionIDs.removeAll { $0 == id }
                }
            }
        )
    }
}

private struct SmartPlaylistOrderingEditor: View {
    @Binding var filter: SmartPlaylistFilter

    @Query(sort: \Podcast.title) private var podcasts: [Podcast]

    private var capEnabled: Binding<Bool> {
        Binding(
            get: { filter.perPodcastEpisodeLimit != nil },
            set: { filter.perPodcastEpisodeLimit = $0 ? (filter.perPodcastEpisodeLimit ?? 1) : nil }
        )
    }

    private var durationText: Binding<String> {
        Binding(
            get: { filter.durationLimitMinutes.map { String(Int($0)) } ?? "" },
            set: { filter.durationLimitMinutes = Double($0.replacingOccurrences(of: ",", with: ".")) }
        )
    }

    private var priorityText: Binding<String> {
        Binding(
            get: {
                filter.podcastPriorities
                    .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }
                    .map(\.key)
                    .joined(separator: ", ")
            },
            set: { rawValue in
                let keys = rawValue
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.isEmpty == false }
                filter.podcastPriorities = Dictionary(
                    uniqueKeysWithValues: keys.enumerated().map { ($0.element, $0.offset) }
                )
            }
        )
    }

    var body: some View {
        Section("Ordering & Limits") {
            Picker("Order", selection: $filter.sortOption) {
                ForEach(SmartPlaylistSortOption.allCases, id: \.self) { option in
                    Text(option.displayName).tag(option)
                }
            }
            Picker("Unknown metadata", selection: $filter.unknownMetadataPolicy) {
                ForEach(SmartPlaylistUnknownMetadataPolicy.allCases, id: \.self) { policy in
                    Text(policy.displayName).tag(policy)
                }
            }
            Text(filter.sortOption.requiredMetadataDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Limit episodes per podcast", isOn: capEnabled)
            if filter.perPodcastEpisodeLimit != nil {
                Stepper(value: Binding(
                    get: { filter.perPodcastEpisodeLimit ?? 1 },
                    set: { filter.perPodcastEpisodeLimit = min(max($0, 1), 50) }
                ), in: 1...50) {
                    LabeledContent("Episodes per podcast") {
                        Text("\(filter.perPodcastEpisodeLimit ?? 1)").monospacedDigit()
                    }
                }
            }

            Toggle("Interleave podcasts", isOn: $filter.interleavePodcasts)
            DisclosureGroup("Podcast priority order") {
                TextField("Stable feed IDs, comma-separated", text: priorityText)
                    .autocorrectionDisabled()
                Text("Priority order is applied after each podcast's cap. Podcasts not listed follow their first appearance.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if podcasts.isEmpty == false {
                    Text("Use the podcast feed identity from a podcast's details when entering a priority.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            TextField("Listening limit in minutes (optional)", text: durationText)
#if os(iOS)
                .keyboardType(.decimalPad)
#endif
            Text("The duration limit uses actual media duration. Episodes without a duration are excluded from this budget.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Limit total episodes", isOn: Binding(
                get: { filter.resultLimit != nil },
                set: { filter.resultLimit = $0 ? (filter.resultLimit ?? 20) : nil }
            ))
            if filter.resultLimit != nil {
                Stepper(value: Binding(
                    get: { filter.resultLimit ?? 1 },
                    set: { filter.resultLimit = min(max($0, 1), 500) }
                ), in: 1...500) {
                    LabeledContent("Total episodes") {
                        Text("\(filter.resultLimit ?? 1)").monospacedDigit()
                    }
                }
            }
        }
    }
}

private struct SmartPlaylistPreviewSection: View {
    let preview: SmartPlaylistPreview?
    let isLoading: Bool
    let failed: Bool

    var body: some View {
        Section("Preview") {
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking matching episodes…")
                        .foregroundStyle(.secondary)
                }
            } else if failed {
                Text("Preview unavailable. The playlist can still be saved and will retry when opened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let preview {
                Text("\(preview.count) episode\(preview.count == 1 ? "" : "s") · \(preview.durationSummary)")
                if preview.unknownDurationCount > 0 {
                    Text("\(preview.unknownDurationCount) matching episode\(preview.unknownDurationCount == 1 ? " has" : "s have") no known duration and is not counted in the budget.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(preview.firstTitles, id: \.self) { title in
                    Text(title)
                        .font(.caption)
                        .lineLimit(1)
                }
                if preview.count == 0 {
                    Text("No episodes match these rules. Check collection IDs, metadata, or the downloaded-only option.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
