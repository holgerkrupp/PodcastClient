import Foundation
import Observation
import SwiftData

/// Portable, value-only collection definition. The coordinator-owned UserState
/// record can persist this shape without exposing SwiftData models to views or
/// App Intents.
struct PodcastCollectionDefinition: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var symbolName: String
    var sortIndex: Int
    var modifiedAt: Date
    var deletedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        symbolName: String = "folder",
        sortIndex: Int = 0,
        modifiedAt: Date = .now,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.symbolName = symbolName
        self.sortIndex = sortIndex
        self.modifiedAt = modifiedAt
        self.deletedAt = deletedAt
    }

    var isDeleted: Bool { deletedAt != nil }
}

/// Membership is keyed by the normalized podcast feed identity, never by a
/// device-local SwiftData identifier. Keeping membership separate from the
/// definition also makes empty collections and tombstones representable.
struct PodcastCollectionMembershipSnapshot: Codable, Hashable, Sendable {
    let collectionID: UUID
    let podcastKeys: Set<String>
    let modifiedAt: Date
    let revision: UInt64
}

struct PodcastCollectionsSnapshot: Hashable, Sendable {
    let definitions: [PodcastCollectionDefinition]
    let memberships: [UUID: PodcastCollectionMembershipSnapshot]
    let revision: UInt64

    var activeDefinitions: [PodcastCollectionDefinition] {
        definitions
            .filter { $0.isDeleted == false }
            .sorted {
                if $0.sortIndex != $1.sortIndex { return $0.sortIndex < $1.sortIndex }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    func definition(for id: UUID) -> PodcastCollectionDefinition? {
        definitions.first { $0.id == id && $0.isDeleted == false }
    }

    func membershipKeys(for id: UUID) -> Set<String> {
        memberships[id]?.podcastKeys ?? []
    }
}

/// Main-actor adapter used by Library, Inbox, CarPlay, and App Intents. Its
/// snapshot is immutable from the caller's perspective and updates atomically
/// after each actor mutation.
@MainActor
@Observable
final class PodcastCollectionWorkspace {
    static let shared = PodcastCollectionWorkspace()

    private var persistentActor: PersonalCollectionModelActor?
    private var snapshotRevision: UInt64 = 0
    private(set) var snapshot: PodcastCollectionsSnapshot
    private var pendingOpenCollectionID: UUID?

    init() {
        self.snapshot = PodcastCollectionsSnapshot(
            definitions: [],
            memberships: [:],
            revision: 0
        )
    }

    func refresh() async {
        guard let persistentActor else { return }
        snapshotRevision &+= 1
        snapshot = makeSnapshot(from: (try? await persistentActor.snapshots()) ?? [])
    }

    func configure(userStateContainer: ModelContainer) async {
        if persistentActor != nil {
            await refresh()
            return
        }
        persistentActor = PersonalCollectionModelActor(modelContainer: userStateContainer)
        await refresh()
    }

    var isConfigured: Bool { persistentActor != nil }

    func requestOpen(collectionID: UUID) {
        pendingOpenCollectionID = collectionID
    }

    func consumePendingOpenCollectionID() -> UUID? {
        defer { pendingOpenCollectionID = nil }
        return pendingOpenCollectionID
    }

    func create(name: String, symbolName: String) async {
        guard let persistentActor else { return }
        let id = UUID().uuidString
        _ = try? await persistentActor.upsertCollection(id: id, name: name, symbolName: symbolName, sortIndex: snapshot.activeDefinitions.count)
        await refresh()
    }

    func update(id: UUID, name: String, symbolName: String) async {
        guard let persistentActor else { return }
        _ = try? await persistentActor.upsertCollection(id: id.uuidString, name: name, symbolName: symbolName, sortIndex: snapshot.definition(for: id)?.sortIndex ?? 0)
        await refresh()
    }

    func delete(id: UUID) async {
        guard let persistentActor else { return }
        try? await persistentActor.deleteCollection(id: id.uuidString)
        await refresh()
        SmartPlaylistMembershipCache.invalidate(collectionIDs: [id.uuidString])
        NotificationCenter.default.post(name: .podcastCollectionsDidChange, object: nil)
    }

    func reorder(ids: [UUID]) async {
        guard let persistentActor else { return }
        for (index, id) in ids.enumerated() {
            guard let definition = snapshot.definition(for: id) else { continue }
            _ = try? await persistentActor.upsertCollection(id: id.uuidString, name: definition.name, symbolName: definition.symbolName, sortIndex: index)
        }
        await refresh()
    }

    func setMembership(collectionID: UUID, podcastKeys: Set<String>) async {
        guard let persistentActor else { return }
        let current = snapshot.membershipKeys(for: collectionID)
        let add = podcastKeys.subtracting(current).compactMap(URL.init(string:))
        let remove = current.subtracting(podcastKeys).compactMap(URL.init(string:))
        try? await persistentActor.assign(feedURLs: add, to: collectionID.uuidString)
        try? await persistentActor.remove(feedURLs: remove, from: collectionID.uuidString)
        await refresh()
        SmartPlaylistMembershipCache.invalidate(collectionIDs: [collectionID.uuidString])
        NotificationCenter.default.post(name: .podcastCollectionsDidChange, object: nil)
    }

    /// Writes one podcast's membership without diffing against the snapshot,
    /// so quick successive taps cannot undo each other.
    func setMembership(collectionID: UUID, podcastKey: String, isMember: Bool) async {
        guard let persistentActor, let url = URL(string: podcastKey) else { return }
        if isMember {
            try? await persistentActor.assign(feedURLs: [url], to: collectionID.uuidString)
        } else {
            try? await persistentActor.remove(feedURLs: [url], from: collectionID.uuidString)
        }
        await refresh()
        SmartPlaylistMembershipCache.invalidate(collectionIDs: [collectionID.uuidString])
        NotificationCenter.default.post(name: .podcastCollectionsDidChange, object: nil)
    }

    func addMembership(collectionID: UUID, podcastKeys: Set<String>) async {
        let merged = snapshot.membershipKeys(for: collectionID).union(podcastKeys)
        await setMembership(collectionID: collectionID, podcastKeys: merged)
    }

    func removeMembership(collectionID: UUID, podcastKeys: Set<String>) async {
        let remaining = snapshot.membershipKeys(for: collectionID).subtracting(podcastKeys)
        await setMembership(collectionID: collectionID, podcastKeys: remaining)
    }

    private func makeSnapshot(from values: [PersonalCollectionSnapshot]) -> PodcastCollectionsSnapshot {
        let definitions = values.compactMap { value -> PodcastCollectionDefinition? in
            guard let id = UUID(uuidString: value.id) else { return nil }
            return PodcastCollectionDefinition(
                id: id,
                name: value.name,
                symbolName: value.symbolName,
                sortIndex: value.sortIndex,
                modifiedAt: .now,
                deletedAt: value.isDeleted ? .now : nil
            )
        }
        let memberships = Dictionary(uniqueKeysWithValues: values.compactMap { value -> (UUID, PodcastCollectionMembershipSnapshot)? in
            guard let id = UUID(uuidString: value.id) else { return nil }
            return (id, PodcastCollectionMembershipSnapshot(collectionID: id, podcastKeys: Set(value.memberFeedURLs), modifiedAt: .now, revision: 0))
        })
        return PodcastCollectionsSnapshot(definitions: definitions, memberships: memberships, revision: snapshotRevision)
    }
}

enum PodcastCollectionNotificationKey {
    static let collectionID = "collectionID"
}

extension Notification.Name {
    static let podcastCollectionOpenRequested = Notification.Name("podcastCollectionOpenRequested")
    static let podcastCollectionsDidChange = Notification.Name("podcastCollectionsDidChange")
}
