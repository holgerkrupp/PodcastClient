import CoreData
import Foundation
import SwiftData
import Synchronization

/// Progress, scratch rows and receipts for copies into or out of the local library.
///
/// They live in their own small file on purpose. The library's models contain
/// Codable enums and structs, so Core Data answers *any* change to the library
/// schema by copying the whole database before it opens: minutes of blocked
/// launch on a large library. Keep these tables out of `SharedDatabase.sqlite`.
enum StoreSplitMigrationScratch {
    private struct Entry {
        weak var library: ModelContainer?
        let scratch: ModelContainer
    }

    private static let entries = Mutex<[ObjectIdentifier: Entry]>([:])

    /// The scratch store belonging to `library`. An in-memory library gets an
    /// in-memory scratch store.
    static func container(for library: ModelContainer) throws -> ModelContainer {
        try entries.withLock { entries in
            let key = ObjectIdentifier(library)
            if let entry = entries[key], entry.library === library { return entry.scratch }
            entries = entries.filter { $0.value.library != nil }
            let scratch = try makeContainer(for: library)
            entries[key] = Entry(library: library, scratch: scratch)
            return scratch
        }
    }

    private static func makeContainer(for library: ModelContainer) throws -> ModelContainer {
        let source = library.configurations.first
        let configuration: ModelConfiguration
        if let source, source.isStoredInMemoryOnly == false {
            configuration = ModelConfiguration(
                "LibraryMigration",
                url: try storeURL(forLibraryAt: source.url),
                cloudKitDatabase: .none
            )
        } else {
            configuration = ModelConfiguration(
                "LibraryMigration",
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        }
        return try ModelContainer(
            for: StoreSplitMigrationCheckpoint.self,
            CachedListeningBaselineAggregate.self,
            CachedListeningBaselineSource.self,
            StoreSplitMigrationVerification.self,
            configurations: configuration
        )
    }

    /// Named after the library's store UUID, so a rebuilt library never
    /// inherits the progress or receipts of the one it replaced.
    static func storeURL(forLibraryAt libraryURL: URL) throws -> URL {
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            type: .sqlite,
            at: libraryURL
        )
        guard let identifier = metadata[NSStoreUUIDKey] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return libraryURL.deletingLastPathComponent()
            .appending(path: "LibraryMigration-\(identifier).sqlite")
    }
}
