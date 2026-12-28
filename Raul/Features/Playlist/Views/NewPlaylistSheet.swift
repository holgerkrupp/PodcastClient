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
                            if draft.kind == .smart {
                                try draft.smartFilter.validateRuleTree()
                            }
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
        guard draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return false }
        guard draft.kind == .smart else { return true }
        return (try? draft.smartFilter.validateRuleTree()) != nil || draft.smartFilter.rootGroup == nil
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
        case .morningBriefing: String(localized: "Morning Briefing")
        case .serialCatchUp: String(localized: "Serial Catch-up")
        case .commute: String(localized: "Commute")
        case .offlineCommute: String(localized: "Offline Commute")
        case .shortEpisodes: String(localized: "Short Episodes")
        case .freshNews: String(localized: "Fresh News")
        case .germanListening: String(localized: "German Listening")
        case .deepDive: String(localized: "Deep Dive")
        case .continueListening: String(localized: "Continue Listening")
        case .savedForLater: String(localized: "Saved for Later")
        case .favorites: String(localized: "Favorites")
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
        case .savedForLater: "clock"
        case .favorites: "star"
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
    @State private var workingRoot: SmartPlaylistRuleGroup

    init(filter: Binding<SmartPlaylistFilter>) {
        self._filter = filter
        self._workingRoot = State(initialValue: filter.wrappedValue.rootGroup ?? SmartPlaylistRuleGroup(
            operation: filter.wrappedValue.matchMode == .any ? .any : .all,
            children: filter.wrappedValue.rules.map { .rule($0) }
        ))
    }

    var body: some View {
        Section("Rules") {
            SmartPlaylistRuleGroupEditor(
                group: workingRoot,
                depth: 0,
                podcasts: podcasts,
                collectionWorkspace: collectionWorkspace,
                onChange: updateRoot
            )
            Toggle("Downloaded episodes only", isOn: $filter.requireDownloaded)
            Toggle("Include archived episodes", isOn: $filter.includeArchived)
            SmartPlaylistOrderingEditor(filter: $filter)
        }
        .onChange(of: workingRoot) { _, root in updateRoot(root) }
    }

    private func updateRoot(_ root: SmartPlaylistRuleGroup) {
        workingRoot = root
        filter.rootGroup = root
    }
}

private struct SmartPlaylistRuleGroupEditor: View {
    let group: SmartPlaylistRuleGroup
    let depth: Int
    let podcasts: [Podcast]
    let collectionWorkspace: PodcastCollectionWorkspace
    let onChange: (SmartPlaylistRuleGroup) -> Void

    @State private var collapsed = false
    @State private var pendingUngroupID: UUID?

    private var title: String {
        switch group.operation {
        case .all: String(localized: "Match all (AND)")
        case .any: String(localized: "Match any (OR)")
        case .none: String(localized: "Match none (NOT)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    collapsed.toggle()
                } label: {
                    Label(title, systemImage: collapsed ? "chevron.right" : "chevron.down")
                        .font(.headline)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)
                Picker("Group operator", selection: operationBinding) {
                    Text("All (AND)").tag(SmartPlaylistBooleanOperator.all)
                    Text("Any (OR)").tag(SmartPlaylistBooleanOperator.any)
                    Text("None (NOT)").tag(SmartPlaylistBooleanOperator.none)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityLabel("Boolean operator for \(title)")
            }

            if collapsed == false {
                if group.children.isEmpty {
                    Text("Add a rule or group. Empty groups cannot be saved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(group.children) { node in
                    nodeEditor(node)
                }

                HStack {
                    Button("Add Rule", systemImage: "plus") {
                        append(.rule(SmartPlaylistRule(field: .episodeTitle, query: "")))
                    }
                    Button("Add Group", systemImage: "rectangle.3.group") {
                        append(.group(SmartPlaylistRuleGroup(
                            operation: .all,
                            children: [.rule(SmartPlaylistRule(field: .episodeTitle, query: ""))]
                        )))
                    }
                    .disabled(depth >= SmartPlaylistRuleGroup.maximumAdditionalDepth)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
        .alert("Ungroup rules?", isPresented: pendingUngroupBinding) {
            Button("Ungroup", role: .destructive) {
                if let pendingUngroupID { ungroup(pendingUngroupID) }
            }
            Button(role: .cancel) { pendingUngroupID = nil }
        } message: {
            Text("This changes the Boolean grouping and may change which episodes match.")
        }
    }

    @ViewBuilder
    private func nodeEditor(_ node: SmartPlaylistRuleNode) -> some View {
        switch node {
        case let .rule(rule):
            SmartPlaylistRuleEditorRow(rule: rule, podcasts: podcasts, collectionWorkspace: collectionWorkspace) { updated in
                replace(node.id, with: .rule(updated))
            }
        case let .group(child):
            HStack(alignment: .top, spacing: 6) {
                SmartPlaylistRuleGroupEditor(
                    group: child,
                    depth: depth + 1,
                    podcasts: podcasts,
                    collectionWorkspace: collectionWorkspace,
                    onChange: { updated in replace(node.id, with: .group(updated)) }
                )
                nodeMenu(node)
            }
        }
    }

    private var operationBinding: Binding<SmartPlaylistBooleanOperator> {
        Binding(
            get: { group.operation },
            set: { operation in
                var updated = group
                updated.operation = operation
                onChange(updated)
            }
        )
    }

    private var pendingUngroupBinding: Binding<Bool> {
        Binding(
            get: { pendingUngroupID != nil },
            set: { if $0 == false { pendingUngroupID = nil } }
        )
    }

    private func append(_ node: SmartPlaylistRuleNode) {
        var updated = group
        updated.children.append(node)
        onChange(updated)
    }

    private func replace(_ id: UUID, with node: SmartPlaylistRuleNode) {
        var updated = group
        guard let index = updated.children.firstIndex(where: { $0.id == id }) else { return }
        updated.children[index] = node
        onChange(updated)
    }

    @ViewBuilder
    private func nodeMenu(_ node: SmartPlaylistRuleNode) -> some View {
        Menu {
            Button("Move Up", systemImage: "arrow.up") { move(node.id, offset: -1) }
                .disabled(index(of: node.id) == 0)
            Button("Move Down", systemImage: "arrow.down") { move(node.id, offset: 1) }
                .disabled(index(of: node.id) == group.children.count - 1)
            Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(node.id) }
            if case let .group(child) = node {
                Button("Ungroup", systemImage: "rectangle.3.group") {
                    if child.operation == group.operation { ungroup(node.id) }
                    else { pendingUngroupID = node.id }
                }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { remove(node.id) }
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel("Actions for rule")
        }
        .buttonStyle(.borderless)
    }

    private func index(of id: UUID) -> Int? { group.children.firstIndex { $0.id == id } }

    private func move(_ id: UUID, offset: Int) {
        var updated = group
        guard let index = updated.children.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard updated.children.indices.contains(destination) else { return }
        updated.children.swapAt(index, destination)
        onChange(updated)
    }

    private func duplicate(_ id: UUID) {
        var updated = group
        guard let index = updated.children.firstIndex(where: { $0.id == id }) else { return }
        updated.children.insert(duplicated(updated.children[index]), at: index + 1)
        onChange(updated)
    }

    private func remove(_ id: UUID) {
        var updated = group
        updated.children.removeAll { $0.id == id }
        onChange(updated)
    }

    private func ungroup(_ id: UUID) {
        var updated = group
        guard let index = updated.children.firstIndex(where: { $0.id == id }),
              case let .group(child) = updated.children[index] else { return }
        updated.children.replaceSubrange(index...index, with: child.children)
        pendingUngroupID = nil
        onChange(updated)
    }

    private func duplicated(_ node: SmartPlaylistRuleNode) -> SmartPlaylistRuleNode {
        switch node {
        case let .rule(rule):
            var copy = rule
            copy.id = UUID()
            return .rule(copy)
        case let .group(group):
            return .group(SmartPlaylistRuleGroup(
                operation: group.operation,
                children: group.children.map(duplicated)
            ))
        }
    }
}

private struct SmartPlaylistRuleEditorRow: View {
    let podcasts: [Podcast]
    let collectionWorkspace: PodcastCollectionWorkspace
    let onChange: (SmartPlaylistRule) -> Void
    @State private var rule: SmartPlaylistRule
    @State private var searchText = ""

    init(rule: SmartPlaylistRule, podcasts: [Podcast], collectionWorkspace: PodcastCollectionWorkspace, onChange: @escaping (SmartPlaylistRule) -> Void) {
        self.podcasts = podcasts
        self.collectionWorkspace = collectionWorkspace
        self.onChange = onChange
        _rule = State(initialValue: rule)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Field", selection: fieldBinding) {
                    ForEach(SmartPlaylistField.allCases, id: \.self) { field in
                        Text(field.displayName).tag(field)
                    }
                }
                Picker("Condition", selection: comparatorBinding) {
                    ForEach(SmartPlaylistComparator.allCases, id: \.self) { comparator in
                        Text(comparator.displayName).tag(comparator)
                    }
                }
            }
            valueEditor
        }
        .padding(.leading, 8)
        .onChange(of: rule) { _, updated in onChange(updated) }
    }

    @ViewBuilder
    private var valueEditor: some View {
        switch rule.field {
        case .downloaded, .archived, .savedForLater, .favorite:
            Picker("Value", selection: queryBinding) {
                Text("Yes").tag("Yes")
                Text("No").tag("No")
            }
        case .status:
            Picker("Value", selection: queryBinding) {
                ForEach(["Unplayed", "In Progress", "Played"], id: \.self) { Text($0).tag($0) }
            }
        case .episodeType:
            Picker("Value", selection: queryBinding) {
                ForEach(["full", "bonus", "trailer"], id: \.self) { Text($0.capitalized).tag($0) }
            }
        case .source:
            Picker("Value", selection: queryBinding) {
                Text("Subscribed feeds").tag("feed")
                Text("Sideloaded").tag("sideloaded")
            }
        case .language:
            Picker("Language", selection: queryBinding) {
                ForEach(["de", "en", "es", "fr", "it", "ja", "nl", "pt", "sv"], id: \.self) {
                    Text(Locale.current.localizedString(forLanguageCode: $0)?.capitalized ?? $0.uppercased()).tag($0)
                }
            }
        case .podcastTitle:
            VStack(alignment: .leading, spacing: 4) {
                TextField("Search Podcasts", text: $searchText)
                    .autocorrectionDisabled()
                ForEach(filteredPodcastTitles.prefix(8), id: \.self) { title in
                    Button(title) { rule.query = title; searchText = title }
                        .buttonStyle(.borderless)
                }
                if rule.query.isEmpty == false { Text("Selected: \(rule.query)").font(.caption).foregroundStyle(.secondary) }
            }
        case .collection:
            VStack(alignment: .leading, spacing: 4) {
                TextField("Search collections", text: $searchText)
                    .autocorrectionDisabled()
                ForEach(filteredCollections) { option in
                    Toggle(option.title, isOn: collectionBinding(option.id))
                }
                Picker("Match collections", selection: collectionModeBinding) {
                    Text("Any selected collection").tag(SmartPlaylistMatchMode.any)
                    Text("All selected collections").tag(SmartPlaylistMatchMode.all)
                }
                Text("Unavailable collections never match, including inside NOT groups.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        default:
#if os(iOS)
            TextField(placeholder, text: queryBinding)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
#else
            TextField(placeholder, text: queryBinding)
                .autocorrectionDisabled()
#endif
        }
    }

    private var fieldBinding: Binding<SmartPlaylistField> { Binding(get: { rule.field }, set: { rule.field = $0 }) }
    private var comparatorBinding: Binding<SmartPlaylistComparator> { Binding(get: { rule.comparator }, set: { rule.comparator = $0 }) }
    private var queryBinding: Binding<String> { Binding(get: { rule.query }, set: { rule.query = $0 }) }
    private var collectionModeBinding: Binding<SmartPlaylistMatchMode> { Binding(get: { rule.collectionMatchMode }, set: { rule.collectionMatchMode = $0 }) }
    private var filteredPodcastTitles: [String] {
        let values = Set(podcasts.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return values.filter { searchText.isEmpty || $0.localizedCaseInsensitiveContains(searchText) }.sorted()
    }
    private var filteredCollections: [SmartPlaylistCollectionOption] {
        collectionWorkspace.snapshot.activeDefinitions
            .map { SmartPlaylistCollectionOption(id: $0.id.uuidString, title: $0.name) }
            .filter { searchText.isEmpty || $0.title.localizedCaseInsensitiveContains(searchText) }
    }
    private var placeholder: String {
        switch rule.field {
        case .duration: String(localized: "Minutes")
        case .published: String(localized: "Days or ISO date")
        case .status: String(localized: "Unplayed, In Progress, Played")
        case .language: String(localized: "Language, e.g. de or en")
        default: "Match text"
        }
    }
    private func collectionBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { rule.collectionIDs.contains(id) },
            set: { selected in
                if selected { rule.collectionIDs.append(contentsOf: rule.collectionIDs.contains(id) ? [] : [id]) }
                else { rule.collectionIDs.removeAll { $0 == id } }
            }
        )
    }
}

private struct SmartPlaylistOrderingEditor: View {
    @Binding var filter: SmartPlaylistFilter

    @Query(sort: \Podcast.title) private var podcasts: [Podcast]
    @State private var isExpanded = false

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
        Section {
            DisclosureGroup("Order & Limits", isExpanded: $isExpanded) {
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
                Text("\(preview.count) episodes · \(preview.durationSummary)")
                if preview.unknownDurationCount > 0 {
                    Text("\(preview.unknownDurationCount) matching episodes have no known duration and are not counted in the budget.")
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

/// The same rule editor used by playlist creation and existing smart playlists.
/// It owns a draft until the user explicitly saves, so leaving a settings
/// screen cannot publish half-edited Boolean groups.
struct SmartPlaylistRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var draftFilter: SmartPlaylistFilter
    @State private var collectionWorkspace = PodcastCollectionWorkspace.shared
    @State private var preview: SmartPlaylistPreview?
    @State private var previewLoading = false
    @State private var previewFailed = false
    @State private var saveFailed = false
    @State private var invalidRules = false
    @State private var discardConfirmation = false

    let initialFilter: SmartPlaylistFilter
    let onSave: (SmartPlaylistFilter) -> Bool

    init(initialFilter: SmartPlaylistFilter, onSave: @escaping (SmartPlaylistFilter) -> Bool) {
        self.initialFilter = initialFilter
        self.onSave = onSave
        _draftFilter = State(initialValue: initialFilter)
    }

    var body: some View {
        NavigationStack {
            Form {
                SmartPlaylistFilterEditor(filter: $draftFilter)
                SmartPlaylistPreviewSection(preview: preview, isLoading: previewLoading, failed: previewFailed)
            }
            .navigationTitle("Edit Rules")
            .platformInlineNavigationTitle()
            .interactiveDismissDisabled(draftFilter != initialFilter)
            .task(id: SmartPlaylistPreviewKey(
                filter: draftFilter,
                collectionRevision: collectionWorkspace.snapshot.revision
            )) {
                await refreshPreview()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if draftFilter == initialFilter {
                            dismiss()
                        } else {
                            discardConfirmation = true
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try draftFilter.validateRuleTree()
                            guard onSave(draftFilter) else {
                                saveFailed = true
                                return
                            }
                            dismiss()
                        } catch {
                            invalidRules = true
                        }
                    }
                }
            }
            .alert("Could Not Save Rules", isPresented: $saveFailed) {
                Button("Retry", role: .cancel) {}
            } message: {
                Text("The draft is still available. Check storage or sync status, then try Save again.")
            }
            .alert("Review Rules", isPresented: $invalidRules) {
            } message: {
                Text("Every group needs a configured rule. Unsupported or incomplete rules cannot be saved.")
            }
            .alert("Discard Rule Changes?", isPresented: $discardConfirmation) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("Your unsaved rule changes will be lost.")
            }
        }
    }

    private func refreshPreview() async {
        previewLoading = true
        previewFailed = false
        do {
            try await Task.sleep(for: .milliseconds(250))
            let actor = SmartPlaylistPreviewActor(modelContainer: modelContext.container)
            let result = try await actor.preview(
                filter: draftFilter,
                collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot(collectionWorkspace.snapshot)
            )
            guard Task.isCancelled == false else { return }
            preview = result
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
