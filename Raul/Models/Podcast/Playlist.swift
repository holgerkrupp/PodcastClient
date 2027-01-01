//
//  Playlist.swift
//  PodcastClient
//
//  Created by Holger Krupp on 01.12.23.
//

import Foundation
import SwiftData

enum PlaylistPreferenceKeys {
    static let selectedPlaylistID = "selectedPlaylistID"
    static let inboxBasePlaylistID = "inboxBasePlaylistID"

    /// Repairs the stored playlist selection without publishing off the main
    /// thread (#546).
    ///
    /// Several views observe `selectedPlaylistID` through `@AppStorage`, which
    /// republishes a `UserDefaults` change on the thread that wrote it. The
    /// selection is resolved by background model actors (Watch snapshot,
    /// widget refresh, playback queue) right after a UserState import has
    /// reprojected playlists, so a repair written there published from a
    /// background thread. Off the main thread only the UUID crosses to the
    /// main actor, and the write is skipped if the stored value changed in the
    /// meantime, so a newer user choice is never overwritten.
    static func storeRepairedSelection(
        _ playlistID: UUID,
        replacing staleValue: String?,
        defaults: UserDefaults = .standard
    ) {
        let newValue = playlistID.uuidString
        guard staleValue != newValue else { return }
        if Thread.isMainThread {
            defaults.set(newValue, forKey: selectedPlaylistID)
            return
        }
        // UserDefaults is documented as thread-safe but not marked Sendable;
        // the instance is only read and written through its own API.
        nonisolated(unsafe) let defaults = defaults
        Task { @MainActor in
            guard defaults.string(forKey: selectedPlaylistID) == staleValue else { return }
            defaults.set(newValue, forKey: selectedPlaylistID)
        }
    }
}


struct PlaylistSymbolOption: Identifiable, Hashable, Sendable {
    let symbolName: String
    let title: String
    /// Marks a former choice that is no longer part of the curated list.
    var isCurrentSelection = false

    var id: String { symbolName }
}

enum SmartPlaylistMatchMode: String, Codable, CaseIterable, Hashable, Sendable {
    case all
    case any

    var displayName: String {
        switch self {
        case .all:
            return String(localized: "Match all filters")
        case .any:
            return String(localized: "Match any filter")
        }
    }
}

enum SmartPlaylistField: String, Codable, CaseIterable, Hashable, Sendable {
    case episodeTitle
    case podcastTitle
    case podcastFeed
    case personName
    case author
    case description
    case metadata
    case downloaded
    case language
    case duration
    case published
    case status
    case archived
    case favorite
    case episodeType
    case source
    case category
    case collection

    /// "Saved for Later" was merged into Favorites. Rules written before that,
    /// or by an older app version on another device, now mean Favorite.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let field = Self(rawValue: rawValue == "savedForLater" ? Self.favorite.rawValue : rawValue) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown smart playlist field \(rawValue)")
        }
        self = field
    }

    var displayName: String {
        switch self {
        case .episodeTitle:
            return String(localized: "Episode title")
        case .podcastTitle:
            return String(localized: "Podcast name")
        case .podcastFeed:
            return String(localized: "Podcast feed URL")
        case .personName:
            return String(localized: "Person")
        case .author:
            return String(localized: "Author")
        case .description:
            return String(localized: "Description")
        case .metadata:
            return String(localized: "Metadata")
        case .downloaded: return String(localized: "Downloaded")
        case .language: return String(localized: "Podcast language")
        case .duration: return String(localized: "Length (minutes)")
        case .published: return String(localized: "Published")
        case .status: return String(localized: "Listening status")
        case .archived: return String(localized: "Archived")
        case .favorite: return String(localized: "Favorite")
        case .episodeType: return String(localized: "Episode type")
        case .source: return String(localized: "Source")
        case .category: return String(localized: "Podcast category")
        case .collection: return String(localized: "Personal collection")
        }
    }
}

enum SmartPlaylistComparator: String, Codable, CaseIterable, Hashable, Sendable {
    case contains
    case equals
    case startsWith
    case endsWith
    case lessThan
    case greaterThan
    case withinLastDays

    var displayName: String {
        switch self {
        case .contains:
            return String(localized: "Contains")
        case .equals:
            return String(localized: "Is exactly")
        case .startsWith:
            return String(localized: "Starts with")
        case .endsWith:
            return String(localized: "Ends with")
        case .lessThan: return String(localized: "Less than")
        case .greaterThan: return String(localized: "At least")
        case .withinLastDays: return String(localized: "Within last days")
        }
    }
}

/// The ordering used by a smart playlist after its rules have matched. The
/// raw values are part of the portable playlist definition; do not rename the
/// legacy default without a decoding alias.
enum SmartPlaylistSortOption: String, Codable, CaseIterable, Hashable, Sendable {
    case newestFirst
    case oldestFirst
    case shortestFirst
    case longestFirst
    case recentlyAdded

    var displayName: String {
        switch self {
        case .newestFirst: return String(localized: "Newest first")
        case .oldestFirst: return String(localized: "Oldest first")
        case .shortestFirst: return String(localized: "Shortest first")
        case .longestFirst: return String(localized: "Longest first")
        case .recentlyAdded: return String(localized: "Recently added")
        }
    }

    var requiredMetadataDescription: String {
        switch self {
        case .newestFirst, .oldestFirst, .recentlyAdded:
            return String(localized: "Episodes without a reliable date stay after dated episodes.")
        case .shortestFirst, .longestFirst:
            return String(localized: "Episodes without a duration stay after episodes with a duration.")
        }
    }
}

/// How a smart playlist orders an episode whose selected sort value is absent.
/// `.last` preserves the old newest-first behavior while making the choice
/// explicit for new orderings. `.exclude` is useful for deliberately strict
/// previews and never treats missing metadata as a real value.
enum SmartPlaylistUnknownMetadataPolicy: String, Codable, CaseIterable, Hashable, Sendable {
    case last
    case exclude

    var displayName: String {
        switch self {
        case .last: return String(localized: "Keep unknown metadata last")
        case .exclude: return String(localized: "Exclude unknown metadata")
        }
    }
}

/// A value-only hand-off from the personal collections feature to playlist
/// evaluation. Collection models and persistence stay outside the playlist
/// layer; the evaluator only needs stable podcast identity keys.
struct SmartPlaylistCollectionMembershipSnapshot: Codable, Hashable, Sendable {
    var memberships: [String: Set<String>]
    var deletedCollectionIDs: Set<String>
    /// Monotonic workspace revision for cheap cache-key invalidation. The
    /// membership values remain part of the key so callers without a revision
    /// still get correct behavior.
    var revision: UInt64

    private enum CodingKeys: String, CodingKey {
        case memberships, deletedCollectionIDs, revision
    }

    init(
        memberships: [String: Set<String>] = [:],
        deletedCollectionIDs: Set<String> = [],
        revision: UInt64 = 0
    ) {
        self.memberships = memberships
        self.deletedCollectionIDs = deletedCollectionIDs
        self.revision = revision
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberships = try container.decodeIfPresent([String: Set<String>].self, forKey: .memberships) ?? [:]
        deletedCollectionIDs = try container.decodeIfPresent(Set<String>.self, forKey: .deletedCollectionIDs) ?? []
        revision = try container.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
    }

    func contains(podcastIdentityKey: String, in collectionID: String) -> Bool {
        guard deletedCollectionIDs.contains(collectionID) == false,
              let members = memberships[collectionID] else {
            return false
        }
        return members.contains(podcastIdentityKey)
    }

    func isKnown(collectionID: String) -> Bool {
        deletedCollectionIDs.contains(collectionID) || memberships[collectionID] != nil
    }

    /// A tombstone is known to exist but cannot answer membership questions.
    /// Callers evaluating Boolean expressions must treat it as unavailable so
    /// NOT never turns a deleted collection into a broad match.
    func isEvaluable(collectionID: String) -> Bool {
        deletedCollectionIDs.contains(collectionID) == false
            && memberships[collectionID] != nil
    }
}

extension SmartPlaylistCollectionMembershipSnapshot {
    /// Adapter for the coordinator's immutable collection snapshot. Playlist
    /// code stores only the stable string IDs and feed identity keys it needs.
    init(_ snapshot: PodcastCollectionsSnapshot) {
        var values: [String: Set<String>] = [:]
        var deleted: Set<String> = []
        for definition in snapshot.definitions {
            let id = definition.id.uuidString
            if definition.isDeleted {
                deleted.insert(id)
            } else {
                values[id] = snapshot.membershipKeys(for: definition.id)
            }
        }
        self.init(
            memberships: values,
            deletedCollectionIDs: deleted,
            revision: snapshot.revision
        )
    }
}

/// Coordinator-owned collection stores can conform to this narrow value
/// contract without exposing SwiftData actors or model instances here.
protocol SmartPlaylistCollectionMembershipSnapshotProviding: Sendable {
    func smartPlaylistMembershipSnapshot() async -> SmartPlaylistCollectionMembershipSnapshot
}

struct SmartPlaylistCollectionOption: Identifiable, Hashable, Sendable {
    let id: String
    let title: String

    init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// Boolean operation for a recursive smart-playlist rule group. `.none` is
/// deliberately defined as NOT ANY (rather than NOT ALL), matching Finder's
/// terminology and keeping nested groups unambiguous.
enum SmartPlaylistBooleanOperator: String, Codable, CaseIterable, Hashable, Sendable {
    case all
    case any
    case none
}

struct SmartPlaylistRuleGroup: Codable, Hashable, Identifiable, Sendable {
    static let currentVersion = 1
    static let maximumAdditionalDepth = 3
    static let maximumNodeCount = 256

    var id: UUID
    var operation: SmartPlaylistBooleanOperator
    var children: [SmartPlaylistRuleNode]

    init(
        id: UUID = UUID(),
        operation: SmartPlaylistBooleanOperator = .all,
        children: [SmartPlaylistRuleNode] = []
    ) {
        self.id = id
        self.operation = operation
        self.children = children
    }
}

indirect enum SmartPlaylistRuleNode: Codable, Hashable, Identifiable, Sendable {
    case rule(SmartPlaylistRule)
    case group(SmartPlaylistRuleGroup)

    var id: UUID {
        switch self {
        case let .rule(rule): return rule.id
        case let .group(group): return group.id
        }
    }
}

enum SmartPlaylistRuleTreeValidationIssue: Equatable, Sendable {
    case unsupportedVersion(Int)
    case emptyGroup(UUID)
    case unconfiguredRule(UUID)
    case duplicateID(UUID)
    case depthExceeded(UUID)
    case nodeCountExceeded
}

enum SmartPlaylistRuleTreeValidationError: LocalizedError, Equatable, Sendable {
    case invalid([SmartPlaylistRuleTreeValidationIssue])

    var issues: [SmartPlaylistRuleTreeValidationIssue] {
        switch self {
        case let .invalid(issues): return issues
        }
    }

    var errorDescription: String? {
        String(localized: "The smart playlist rules are incomplete or unsupported.")
    }
}

struct SmartPlaylistRule: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var field: SmartPlaylistField = .episodeTitle
    var comparator: SmartPlaylistComparator = .contains
    var query: String = ""
    /// Typed value storage for new predicates. Legacy text rules keep using `query`.
    var values: [String] = []
    /// Stable personal-collection IDs for `.collection` rules. This is kept
    /// separate from `values` so an unknown/deleted collection can never be
    /// mistaken for a publisher category or a free-text rule.
    var collectionIDs: [String] = []
    var collectionMatchMode: SmartPlaylistMatchMode = .any

    init(
        id: UUID = UUID(),
        field: SmartPlaylistField,
        comparator: SmartPlaylistComparator = .contains,
        query: String,
        values: [String] = [],
        collectionIDs: [String] = [],
        collectionMatchMode: SmartPlaylistMatchMode = .any
    ) {
        self.id = id
        self.field = field
        self.comparator = comparator
        self.query = query
        self.values = values
        self.collectionIDs = collectionIDs
        self.collectionMatchMode = collectionMatchMode
    }

    private enum CodingKeys: String, CodingKey {
        case id, field, comparator, query, values, collectionIDs, collectionMatchMode
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        field = try container.decodeIfPresent(SmartPlaylistField.self, forKey: .field) ?? .episodeTitle
        comparator = try container.decodeIfPresent(SmartPlaylistComparator.self, forKey: .comparator) ?? .contains
        query = try container.decodeIfPresent(String.self, forKey: .query) ?? ""
        values = try container.decodeIfPresent([String].self, forKey: .values) ?? []
        collectionIDs = try container.decodeIfPresent([String].self, forKey: .collectionIDs) ?? []
        collectionMatchMode = try container.decodeIfPresent(SmartPlaylistMatchMode.self, forKey: .collectionMatchMode) ?? .any
    }
}

struct SmartPlaylistFilter: Codable, Hashable, Sendable {
    var matchMode: SmartPlaylistMatchMode = .all
    var requireDownloaded: Bool = false
    var includeArchived: Bool = false
    var rules: [SmartPlaylistRule] = []
    var resultLimit: Int? = nil
    /// New fields are encoded in the existing smartFilter payload. Missing
    /// fields decode to these values so every pre-Phase-6 definition retains
    /// newest-first ordering and an unlimited per-show result.
    var sortOption: SmartPlaylistSortOption = .newestFirst
    var perPodcastEpisodeLimit: Int? = nil
    var durationLimitMinutes: Double? = nil
    var interleavePodcasts: Bool = false
    /// Lower values are shown first. Keys are stable podcast identity keys.
    var podcastPriorities: [String: Int] = [:]
    var unknownMetadataPolicy: SmartPlaylistUnknownMetadataPolicy = .last
    /// A present root group is authoritative. Nil preserves the legacy flat
    /// representation exactly until a user explicitly edits and saves it.
    var rootGroup: SmartPlaylistRuleGroup? {
        didSet {
            if rootGroup == nil {
                rootGroupVersion = nil
            } else if rootGroupVersion == nil {
                rootGroupVersion = SmartPlaylistRuleGroup.currentVersion
            }
        }
    }
    /// Stored only to make unsupported future tree versions fail closed rather
    /// than silently falling back to the legacy flat fields.
    private(set) var rootGroupVersion: Int?

    private enum CodingKeys: String, CodingKey {
        case matchMode, requireDownloaded, includeArchived, rules, resultLimit
        case sortOption, perPodcastEpisodeLimit, durationLimitMinutes
        case interleavePodcasts, podcastPriorities, unknownMetadataPolicy
        case rootGroup, rootGroupVersion, rootRequireDownloaded, rootIncludeArchived
        case rootLegacyMatchMode, rootLegacyRules
    }

    init(
        matchMode: SmartPlaylistMatchMode = .all,
        requireDownloaded: Bool = false,
        includeArchived: Bool = false,
        rules: [SmartPlaylistRule] = [],
        resultLimit: Int? = nil,
        sortOption: SmartPlaylistSortOption = .newestFirst,
        perPodcastEpisodeLimit: Int? = nil,
        durationLimitMinutes: Double? = nil,
        interleavePodcasts: Bool = false,
        podcastPriorities: [String: Int] = [:],
        unknownMetadataPolicy: SmartPlaylistUnknownMetadataPolicy = .last,
        rootGroup: SmartPlaylistRuleGroup? = nil
    ) {
        self.matchMode = matchMode
        self.requireDownloaded = requireDownloaded
        self.includeArchived = includeArchived
        self.rules = rules
        self.resultLimit = resultLimit
        self.sortOption = sortOption
        self.perPodcastEpisodeLimit = perPodcastEpisodeLimit
        self.durationLimitMinutes = durationLimitMinutes
        self.interleavePodcasts = interleavePodcasts
        self.podcastPriorities = podcastPriorities
        self.unknownMetadataPolicy = unknownMetadataPolicy
        self.rootGroup = rootGroup
        self.rootGroupVersion = rootGroup == nil ? nil : SmartPlaylistRuleGroup.currentVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedRootGroup = try container.decodeIfPresent(SmartPlaylistRuleGroup.self, forKey: .rootGroup)
        let encodedVersion = try container.decodeIfPresent(Int.self, forKey: .rootGroupVersion)
        let hasRuleTree = decodedRootGroup != nil || encodedVersion != nil
        let decodedLegacyRequireDownloaded = try container.decodeIfPresent(Bool.self, forKey: .requireDownloaded)
        let decodedLegacyIncludeArchived = try container.decodeIfPresent(Bool.self, forKey: .includeArchived)
        let decodedTreeRequireDownloaded = try container.decodeIfPresent(Bool.self, forKey: .rootRequireDownloaded)
        let decodedTreeIncludeArchived = try container.decodeIfPresent(Bool.self, forKey: .rootIncludeArchived)
        let decodedLegacyMatchMode = try container.decodeIfPresent(SmartPlaylistMatchMode.self, forKey: .matchMode) ?? .all
        let decodedTreeLegacyMatchMode = try container.decodeIfPresent(SmartPlaylistMatchMode.self, forKey: .rootLegacyMatchMode)
        let decodedLegacyRules = try container.decodeIfPresent([SmartPlaylistRule].self, forKey: .rules) ?? []
        let decodedTreeLegacyRules = try container.decodeIfPresent([SmartPlaylistRule].self, forKey: .rootLegacyRules)
        matchMode = hasRuleTree
            ? (decodedTreeLegacyMatchMode ?? decodedLegacyMatchMode)
            : decodedLegacyMatchMode
        requireDownloaded = hasRuleTree
            ? (decodedTreeRequireDownloaded ?? decodedLegacyRequireDownloaded ?? false)
            : (decodedLegacyRequireDownloaded ?? false)
        includeArchived = hasRuleTree
            ? (decodedTreeIncludeArchived ?? decodedLegacyIncludeArchived ?? false)
            : (decodedLegacyIncludeArchived ?? false)
        rules = hasRuleTree
            ? (decodedTreeLegacyRules ?? decodedLegacyRules)
            : decodedLegacyRules
        resultLimit = try container.decodeIfPresent(Int.self, forKey: .resultLimit)
        sortOption = try container.decodeIfPresent(SmartPlaylistSortOption.self, forKey: .sortOption) ?? .newestFirst
        perPodcastEpisodeLimit = try container.decodeIfPresent(Int.self, forKey: .perPodcastEpisodeLimit)
        durationLimitMinutes = try container.decodeIfPresent(Double.self, forKey: .durationLimitMinutes)
        interleavePodcasts = try container.decodeIfPresent(Bool.self, forKey: .interleavePodcasts) ?? false
        podcastPriorities = try container.decodeIfPresent([String: Int].self, forKey: .podcastPriorities) ?? [:]
        unknownMetadataPolicy = try container.decodeIfPresent(SmartPlaylistUnknownMetadataPolicy.self, forKey: .unknownMetadataPolicy) ?? .last
        rootGroup = decodedRootGroup
        rootGroupVersion = encodedVersion ?? (rootGroup == nil ? nil : SmartPlaylistRuleGroup.currentVersion)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let hasRuleTree = rootGroup != nil || rootGroupVersion != nil
        // A legacy client ignores the tree keys. Its compatibility view must
        // therefore fail closed instead of flattening the expression into a
        // potentially broader AND/OR rule set.
        try container.encode(hasRuleTree ? .all : matchMode, forKey: .matchMode)
        try container.encode(hasRuleTree ? false : requireDownloaded, forKey: .requireDownloaded)
        try container.encode(hasRuleTree ? false : includeArchived, forKey: .includeArchived)
        try container.encode(hasRuleTree ? [] : rules, forKey: .rules)
        if hasRuleTree {
            try container.encode(requireDownloaded, forKey: .rootRequireDownloaded)
            try container.encode(includeArchived, forKey: .rootIncludeArchived)
            try container.encode(matchMode, forKey: .rootLegacyMatchMode)
            try container.encode(rules, forKey: .rootLegacyRules)
        }
        try container.encodeIfPresent(resultLimit, forKey: .resultLimit)
        try container.encode(sortOption, forKey: .sortOption)
        try container.encodeIfPresent(perPodcastEpisodeLimit, forKey: .perPodcastEpisodeLimit)
        try container.encodeIfPresent(durationLimitMinutes, forKey: .durationLimitMinutes)
        try container.encode(interleavePodcasts, forKey: .interleavePodcasts)
        try container.encode(podcastPriorities, forKey: .podcastPriorities)
        try container.encode(unknownMetadataPolicy, forKey: .unknownMetadataPolicy)
        if let rootGroup {
            try container.encode(rootGroup, forKey: .rootGroup)
            try container.encode(
                rootGroupVersion ?? SmartPlaylistRuleGroup.currentVersion,
                forKey: .rootGroupVersion
            )
        } else if let rootGroupVersion {
            // Preserve a future/unsupported version marker across a
            // read/write round trip even when its tree cannot be evaluated.
            try container.encode(rootGroupVersion, forKey: .rootGroupVersion)
        }
    }

    var hasRules: Bool {
        if rootGroup != nil || rootGroupVersion != nil {
            return rootGroup?.containsConfiguredRule == true
        }
        return rules.contains {
            !$0.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.values.isEmpty
                || !$0.collectionIDs.isEmpty
        }
    }

    var referencedCollectionIDs: Set<String> {
        if let rootGroup {
            return rootGroup.referencedCollectionIDs
        }
        return Set(rules.flatMap(\.collectionIDs))
    }

    var usesUnsupportedRuleTreeVersion: Bool {
        guard let rootGroupVersion else { return false }
        return rootGroupVersion != SmartPlaylistRuleGroup.currentVersion
    }

    /// The editor should call this before committing a draft. The evaluator
    /// also treats every issue as fail-closed, so malformed imported data can
    /// never become a match-all filter.
    func validateRuleTree() throws {
        guard let rootGroup else {
            if let rootGroupVersion {
                throw SmartPlaylistRuleTreeValidationError.invalid([
                    .unsupportedVersion(rootGroupVersion)
                ])
            }
            return
        }

        var issues: [SmartPlaylistRuleTreeValidationIssue] = []
        var ids = Set<UUID>()
        var nodeCount = 0
        rootGroup.collectValidationIssues(
            depth: 0,
            ids: &ids,
            nodeCount: &nodeCount,
            issues: &issues
        )
        if let rootGroupVersion,
           rootGroupVersion != SmartPlaylistRuleGroup.currentVersion {
            issues.insert(.unsupportedVersion(rootGroupVersion), at: 0)
        }
        if issues.isEmpty == false {
            throw SmartPlaylistRuleTreeValidationError.invalid(issues)
        }
    }
}

private extension SmartPlaylistRuleGroup {
    var containsConfiguredRule: Bool {
        children.contains { node in
            switch node {
            case let .rule(rule):
                return rule.isConfiguredForRuleTree
            case let .group(group):
                return group.containsConfiguredRule
            }
        }
    }

    var referencedCollectionIDs: Set<String> {
        children.reduce(into: Set<String>()) { result, node in
            switch node {
            case let .rule(rule): result.formUnion(rule.collectionIDs)
            case let .group(group): result.formUnion(group.referencedCollectionIDs)
            }
        }
    }

    func collectValidationIssues(
        depth: Int,
        ids: inout Set<UUID>,
        nodeCount: inout Int,
        issues: inout [SmartPlaylistRuleTreeValidationIssue]
    ) {
        if children.isEmpty {
            issues.append(.emptyGroup(id))
        }
        if depth > SmartPlaylistRuleGroup.maximumAdditionalDepth {
            issues.append(.depthExceeded(id))
        }
        if ids.insert(id).inserted == false {
            issues.append(.duplicateID(id))
        }

        for child in children {
            nodeCount += 1
            if nodeCount > SmartPlaylistRuleGroup.maximumNodeCount {
                if issues.contains(.nodeCountExceeded) == false {
                    issues.append(.nodeCountExceeded)
                }
                return
            }
            switch child {
            case let .rule(rule):
                if ids.insert(rule.id).inserted == false {
                    issues.append(.duplicateID(rule.id))
                }
                if rule.isConfiguredForRuleTree == false {
                    issues.append(.unconfiguredRule(rule.id))
                }
            case let .group(group):
                // The recursive walk registers the child group's own ID.
                group.collectValidationIssues(
                    depth: depth + 1,
                    ids: &ids,
                    nodeCount: &nodeCount,
                    issues: &issues
                )
            }
        }
    }
}

private extension SmartPlaylistRule {
    var isConfiguredForRuleTree: Bool {
        if collectionIDs.isEmpty == false { return true }
        if values.isEmpty == false {
            return values.contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
        }
        return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }
}

@Model
class Playlist {
    static let defaultQueueTitle = "de.holgerkrupp.podbay.queue"
    /// A device-independent identity for the built-in queue in the split store.
    /// Local playlist UUIDs predate split-store sync and differ per installation.
    static let defaultQueueSyncID = "7E9C0B29-10C4-4EE1-9B8D-2FDCB6073C39"
    /// The single authoritative UserState playlist ID for Up Next membership
    /// and settings (#542). Records under `defaultQueueSyncID`, older per-device
    /// IDs and `QueueEntrySync` are legacy inputs read only by the one-time
    /// `UpNextMembershipSeed`. Its header keeps the default-queue title, so
    /// released clients alias it to their own queue.
    static let upNextMembershipID = "475C5B77-7861-4BC5-85CF-7247DC943DBA"
    /// Stored and compared as is, so it stays untranslated. Show `localizedQueueName` instead.
    static let defaultQueueDisplayName = "Up Next"
    static var localizedQueueName: String { String(localized: "Up Next") }
    static let defaultManualSymbolName = "list.bullet"
    static let defaultQueueSymbolName = "calendar.day.timeline.leading"
    static let smartPlaylistSymbolName = "line.3.horizontal.decrease.circle"
    /// One curated palette for manual and smart playlists. These are display
    /// choices, not a validation list for already-saved playlist symbols.
    static let symbolOptions: [PlaylistSymbolOption] = [
        PlaylistSymbolOption(symbolName: "list.bullet", title: String(localized: "List")),
        PlaylistSymbolOption(symbolName: "calendar.day.timeline.leading", title: String(localized: "Queue")),
        PlaylistSymbolOption(symbolName: "line.3.horizontal.decrease.circle", title: String(localized: "Smart")),
        PlaylistSymbolOption(symbolName: "music.note.list", title: String(localized: "Mix")),
        PlaylistSymbolOption(symbolName: "star", title: String(localized: "Favorites")),
        PlaylistSymbolOption(symbolName: "arrow.down.circle.fill", title: String(localized: "Downloaded")),
        PlaylistSymbolOption(symbolName: "checkmark.circle.fill", title: String(localized: "Finished")),
        PlaylistSymbolOption(symbolName: "play.circle.fill", title: String(localized: "Continue")),
        PlaylistSymbolOption(symbolName: "clock", title: String(localized: "Later")),
        PlaylistSymbolOption(symbolName: "calendar.badge.clock", title: String(localized: "Recent")),
        PlaylistSymbolOption(symbolName: "timer", title: String(localized: "Short")),
        PlaylistSymbolOption(symbolName: "sun.max", title: String(localized: "Morning")),
        PlaylistSymbolOption(symbolName: "moon", title: String(localized: "Night")),
        PlaylistSymbolOption(symbolName: "car", title: String(localized: "Commute")),
        PlaylistSymbolOption(symbolName: "airplane", title: String(localized: "Travel")),
        PlaylistSymbolOption(symbolName: "briefcase", title: String(localized: "Work")),
        PlaylistSymbolOption(symbolName: "newspaper", title: String(localized: "News")),
        PlaylistSymbolOption(symbolName: "building.columns", title: String(localized: "Politics")),
        PlaylistSymbolOption(symbolName: "chart.line.uptrend.xyaxis", title: String(localized: "Business")),
        PlaylistSymbolOption(symbolName: "macbook.and.iphone", title: String(localized: "Tech")),
        PlaylistSymbolOption(symbolName: "atom", title: String(localized: "Science")),
        PlaylistSymbolOption(symbolName: "text.book.closed.fill", title: String(localized: "Learning")),
        PlaylistSymbolOption(symbolName: "books.vertical", title: String(localized: "History")),
        PlaylistSymbolOption(symbolName: "cross.case", title: String(localized: "Health")),
        PlaylistSymbolOption(symbolName: "soccerball", title: String(localized: "Sports")),
        PlaylistSymbolOption(symbolName: "gamecontroller", title: String(localized: "Games")),
        PlaylistSymbolOption(symbolName: "film", title: String(localized: "TV & Film")),
        PlaylistSymbolOption(symbolName: "book.closed", title: String(localized: "Books")),
        PlaylistSymbolOption(symbolName: "face.smiling", title: String(localized: "Comedy")),
        PlaylistSymbolOption(symbolName: "music.note", title: String(localized: "Music")),
        PlaylistSymbolOption(symbolName: "paintpalette", title: String(localized: "Arts")),
        PlaylistSymbolOption(symbolName: "magnifyingglass", title: String(localized: "True Crime")),
        PlaylistSymbolOption(symbolName: "fork.knife", title: String(localized: "Food")),
        PlaylistSymbolOption(symbolName: "leaf", title: String(localized: "Nature")),
        PlaylistSymbolOption(symbolName: "person.3", title: String(localized: "Family")),
        PlaylistSymbolOption(symbolName: "person.2", title: String(localized: "Society")),
        PlaylistSymbolOption(symbolName: "globe", title: String(localized: "Languages"))
    ]

    /// Keep a former catalog choice visible and selected without rewriting it.
    /// Selecting one of the curated options is the only way to replace it.
    static func symbolOptions(including selection: String) -> [PlaylistSymbolOption] {
        guard !selection.isEmpty,
              !symbolOptions.contains(where: { $0.symbolName == selection }) else {
            return symbolOptions
        }
        return [PlaylistSymbolOption(symbolName: selection, title: String(localized: "Current"), isCurrentSelection: true)] + symbolOptions
    }

    var title: String = ""
    var symbolName: String = Playlist.defaultManualSymbolName
    var id: UUID = UUID()
    /// The PlaylistSync identity this local projection came from. Keeping it
    /// separate from `id` lets each device retain its local navigation identity
    /// while subsequent edits continue updating the same cloud record.
    var syncID: String?
    var deleteable: Bool = true // to enable standard lists like "play next queue" or similar that can't be deleted by the user
    var hidden: Bool = false
    var sortIndex: Int = 0
    var kindRawValue: String = Kind.manual.rawValue
    var smartFilter: SmartPlaylistFilter?
    /// Keep the episodes of this playlist downloaded without waiting for the
    /// per-podcast auto-download policy, which only ever considers a show's
    /// newest or oldest unplayed episodes.
    var autoDownloadEnabled: Bool = false
    /// How many of the playlist's episodes, counted from the top, are kept
    /// downloaded. `nil` downloads every episode in the playlist.
    var autoDownloadEpisodeLimit: Int?
    /// Whether finishing an episode somewhere else also drops it from this
    /// playlist. On by default, which is how every playlist behaved before the
    /// setting existed: a played episode is not a playlist member.
    ///
    /// Turning it off lets a playlist keep an episode it shares with another
    /// playlist — a favourites or re-listen list — after it was played there.
    var removesEpisodesPlayedElsewhere: Bool = true

    @Relationship var items: [PlaylistEntry]? = [] // we need to ensure that we can create an ordered list. Swiftdata won't ensure that the items are kept in the same order without manually managing that.

    @Transient var ordered: [PlaylistEntry] {
        items?.sorted(by: { $0.order < $1.order }) ?? []
    }

    init() {
        self.title = Self.defaultQueueTitle
        self.symbolName = Self.defaultQueueSymbolName
        self.syncID = id.uuidString
        self.deleteable = false
        self.sortIndex = 0
        self.kindRawValue = Kind.manual.rawValue
    }

    enum Kind: String, Codable, CaseIterable, Hashable, Sendable {
        case manual
        case smart
    }

    var kind: Kind {
        get {
            Kind(rawValue: kindRawValue) ?? .manual
        }
        set {
            kindRawValue = newValue.rawValue
        }
    }

    var isSmartPlaylist: Bool {
        kind == .smart
    }

    static let autoDownloadEpisodeLimitRange = 1...50
    static let defaultAutoDownloadEpisodeLimit = 5

    /// The limit the download policy actually applies. `nil` means "no limit",
    /// and a stored value is clamped so an out-of-range import can never make
    /// the policy download nothing at all.
    var resolvedAutoDownloadEpisodeLimit: Int? {
        guard let autoDownloadEpisodeLimit else { return nil }
        return min(
            max(autoDownloadEpisodeLimit, Self.autoDownloadEpisodeLimitRange.lowerBound),
            Self.autoDownloadEpisodeLimitRange.upperBound
        )
    }

    var displayTitle: String {
        title == Self.defaultQueueTitle ? Self.localizedQueueName : title
    }

    var displaySymbolName: String {
        if isSmartPlaylist {
            return Self.normalizedSymbolName(symbolName, fallback: Self.smartPlaylistSymbolName)
        }

        let fallback = title == Self.defaultQueueTitle ? Self.defaultQueueSymbolName : Self.defaultManualSymbolName
        return Self.normalizedSymbolName(symbolName, fallback: fallback)
    }

    static func visibleSorted(_ playlists: [Playlist]) -> [Playlist] {
        playlists
            .filter { $0.hidden == false }
            .sorted { lhs, rhs in
                if lhs.sortIndex != rhs.sortIndex {
                    return lhs.sortIndex < rhs.sortIndex
                }
                return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
            }
    }

    static func manualVisibleSorted(_ playlists: [Playlist]) -> [Playlist] {
        visibleSorted(playlists).filter { $0.kind == .manual }
    }

    /// Finds the built-in queue without repairing or creating it.
    ///
    /// Background entry points such as WatchConnectivity must use this lookup
    /// rather than `ensureDefaultQueue(in:)`. The latter is intentionally a
    /// foreground maintenance routine and can merge duplicate queues, which
    /// requires walking every queue entry and its episode relationship.
    static func existingDefaultQueue(in context: ModelContext) -> Playlist? {
        let defaultQueueSyncID: String? = Self.defaultQueueSyncID
        var syncIDDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { playlist in
                playlist.syncID == defaultQueueSyncID
            }
        )
        syncIDDescriptor.fetchLimit = 1
        if let playlist = try? context.fetch(syncIDDescriptor).first {
            return playlist
        }

        let defaultQueueTitle = Self.defaultQueueTitle
        var reservedTitleDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { playlist in
                playlist.title == defaultQueueTitle
            }
        )
        reservedTitleDescriptor.fetchLimit = 1
        if let playlist = try? context.fetch(reservedTitleDescriptor).first {
            return playlist
        }

        // Older installations stored the display title directly. Keep that
        // migration compatibility without resorting to an unbounded fetch.
        let defaultQueueDisplayName = Self.defaultQueueDisplayName
        var legacyTitleDescriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { playlist in
                playlist.title == defaultQueueDisplayName
            }
        )
        legacyTitleDescriptor.fetchLimit = 1
        return try? context.fetch(legacyTitleDescriptor).first
    }

    static func ensureDefaultQueue(in context: ModelContext) -> Playlist {
        do {
            return try ensureDefaultQueueCommitted(in: context)
        } catch {
            AppDiagnostics.log("Could not ensure default queue: \(error.localizedDescription)")
            CrashBreadcrumbs.shared.record(
                "default_queue_repair_failed",
                details: error.localizedDescription
            )
            // A transient fetch failure must not insert an empty replacement.
            return Playlist()
        }
    }

    static func ensureDefaultQueueCommitted(in context: ModelContext) throws -> Playlist {
        let allPlaylists = try context.fetch(FetchDescriptor<Playlist>())
        let isLegacyDefaultTitle: (String) -> Bool = { title in
            title.localizedCaseInsensitiveCompare(Playlist.defaultQueueDisplayName) == .orderedSame
        }

        let keyMatches = allPlaylists.filter { $0.title == Playlist.defaultQueueTitle }
        let legacyMatches = allPlaylists.filter { isLegacyDefaultTitle($0.title) }

        let defaultPlaylist: Playlist = {
            if let existing = keyMatches.first {
                return existing
            }
            if let legacy = legacyMatches.first {
                return legacy
            }

            let playlist = Playlist()
            context.insert(playlist)
            return playlist
        }()

        var changed = false

        if defaultPlaylist.title != defaultQueueTitle {
            defaultPlaylist.title = defaultQueueTitle
            changed = true
        }
        if defaultPlaylist.syncID != defaultQueueSyncID {
            defaultPlaylist.syncID = defaultQueueSyncID
            changed = true
        }
        if defaultPlaylist.deleteable {
            defaultPlaylist.deleteable = false
            changed = true
        }
        if defaultPlaylist.kind != .manual {
            defaultPlaylist.kind = .manual
            changed = true
        }
        if defaultPlaylist.hidden {
            defaultPlaylist.hidden = false
            changed = true
        }
        if defaultPlaylist.sortIndex != 0 {
            defaultPlaylist.sortIndex = 0
            changed = true
        }
        // Only fill in a missing icon. This runs on every launch, so matching the
        // generic list symbol here as well would make it impossible to ever pick
        // that icon for the built-in queue in playlist settings.
        if defaultPlaylist.symbolName.isEmpty {
            defaultPlaylist.symbolName = defaultQueueSymbolName
            changed = true
        }
        if defaultPlaylist.smartFilter != nil {
            defaultPlaylist.smartFilter = nil
            changed = true
        }

        let duplicateCandidates = allPlaylists.filter { playlist in
            guard playlist.id != defaultPlaylist.id else { return false }
            return playlist.title == Playlist.defaultQueueTitle || isLegacyDefaultTitle(playlist.title)
        }

        // Most launches have exactly one valid queue. Do not fault every
        // queued Episode merely to prepare a duplicate-repair operation that
        // will not run. Besides avoiding needless launch work, this keeps the
        // explicit maintenance path out of Watch background refreshes.
        guard duplicateCandidates.isEmpty == false else {
            if changed {
                try context.commitChangesIfNeeded()
            }
            return defaultPlaylist
        }

        var orderedEntries = defaultPlaylist.ordered
        var mergedEpisodeURLs = Set(orderedEntries.compactMap { $0.episode?.url })
        var mergedEpisodeIDs = Set(orderedEntries.compactMap { $0.episode?.persistentModelID })
        var nextOrder = (orderedEntries.map(\.order).max() ?? -1) + 1

        for duplicate in duplicateCandidates {
            for entry in duplicate.ordered {
                guard let episode = entry.episode else {
                    context.delete(entry)
                    changed = true
                    continue
                }

                let alreadyExists: Bool
                if let episodeURL = episode.url {
                    alreadyExists = mergedEpisodeURLs.contains(episodeURL) || mergedEpisodeIDs.contains(episode.persistentModelID)
                } else {
                    alreadyExists = mergedEpisodeIDs.contains(episode.persistentModelID)
                }

                if alreadyExists {
                    context.delete(entry)
                    changed = true
                    continue
                }

                entry.playlist = defaultPlaylist
                entry.order = nextOrder
                nextOrder += 1
                orderedEntries.append(entry)
                mergedEpisodeIDs.insert(episode.persistentModelID)
                if let episodeURL = episode.url {
                    mergedEpisodeURLs.insert(episodeURL)
                }
                changed = true
            }

            context.delete(duplicate)
            changed = true
        }

        for (index, entry) in orderedEntries.sorted(by: { $0.order < $1.order }).enumerated() {
            if entry.order != index {
                entry.order = index
                changed = true
            }
        }

        if changed {
            try context.commitChangesIfNeeded()
        }

        return defaultPlaylist
    }

    static func normalizedPlaylistName(_ raw: String?, existing: [Playlist]) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? String(localized: "Playlist") : trimmed
        let existingNames = Set(existing.map { $0.displayTitle.lowercased() })

        if existingNames.contains(baseName.lowercased()) == false {
            return baseName
        }

        var suffix = 2
        while existingNames.contains("\(baseName) \(suffix)".lowercased()) {
            suffix += 1
        }

        return "\(baseName) \(suffix)"
    }

    static func normalizedSymbolName(_ raw: String?, fallback: String = defaultManualSymbolName) -> String {
        let candidate = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? fallback : candidate
    }

    static func resolvePlaylistID(from rawValue: String?) -> UUID? {
        guard let rawValue,
              let uuid = UUID(uuidString: rawValue) else {
            return nil
        }

        return uuid
    }

    @discardableResult
    static func resolvedSelectedManualPlaylistID(
        in context: ModelContext,
        defaults: UserDefaults = .standard
    ) throws -> UUID {
        let defaultPlaylist = try ensureDefaultQueueCommitted(in: context)
        let allPlaylists = try context.fetch(FetchDescriptor<Playlist>())
        let manualPlaylists = manualVisibleSorted(allPlaylists)
        let fallbackPlaylist = manualPlaylists.first(where: { $0.id == defaultPlaylist.id })
            ?? manualPlaylists.first
            ?? defaultPlaylist

        let storedValue = defaults.string(forKey: PlaylistPreferenceKeys.selectedPlaylistID)
        let storedPlaylistID = resolvePlaylistID(from: storedValue)
        let selectedPlaylist = storedPlaylistID.flatMap { selectedID in
            manualPlaylists.first(where: { $0.id == selectedID })
        } ?? fallbackPlaylist

        PlaylistPreferenceKeys.storeRepairedSelection(
            selectedPlaylist.id, replacing: storedValue, defaults: defaults
        )

        return selectedPlaylist.id
    }

    enum Position: Identifiable, Codable, CaseIterable, Hashable, Sendable {
        case front
        case end
        case none

        var id: Self { self }
    }
}

@Model
class PlaylistEntry: Equatable, Identifiable {
    /// Queue and playlist reads are all ordered by `order`, as is the
    /// `playlist_entries` migration phase. See the note on
    /// `Episode.publishDate`.
    #Index<PlaylistEntry>([\.order])

    var id: UUID = UUID()
    @Relationship var episode: Episode?
    var dateAdded: Date?
    var order: Int = 0
    @Relationship var playlist: Playlist?

    init(episode: Episode, order: Int?) {
        self.order = order ?? 0
        self.dateAdded = Date()
        self.episode = episode
    }
}
