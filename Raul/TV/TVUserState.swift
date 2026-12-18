#if os(tvOS)
import Foundation
import SwiftData

/// The Apple TV copy of the synced `UserState.sqlite`. It uses the same models
/// and CloudKit container as the iPhone, iPad and Mac apps.
enum TVUserState {
    static let cloudContainerIdentifier = "iCloud.de.holgerkrupp.PodcastClient"

    /// Screenshot and simulator runs without an iCloud account.
    static var usesSampleData: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["UPNEXT_TV_SAMPLE"] == "1"
#else
        false
#endif
    }

    static func makeContainer() throws -> ModelContainer {
        let schema = Schema(UserStateSchema.models)
        let configuration: ModelConfiguration
        if usesSampleData {
            configuration = ModelConfiguration(
                "UserState",
                schema: schema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        } else {
            // tvOS offers no durable app storage. If the system purges Caches,
            // the next launch downloads everything from iCloud again.
            configuration = ModelConfiguration(
                "UserState",
                schema: schema,
                url: URL.cachesDirectory.appending(path: "UserState.sqlite"),
                cloudKitDatabase: .private(cloudContainerIdentifier)
            )
        }
        let container = try ModelContainer(for: schema, configurations: configuration)
#if DEBUG
        if usesSampleData { TVSampleData.seed(into: container) }
#endif
        return container
    }
}

#if DEBUG
enum TVSampleData {
    static let feeds = [
        "https://feeds.simplecast.com/BqbsxVfO",
        "https://feeds.megaphone.fm/vergecast"
    ]

    static func seed(into container: ModelContainer) {
        let context = ModelContext(container)
        for feed in feeds {
            context.insert(SubscriptionSync(feedURL: feed))
        }
        try? context.save()
    }
}
#endif
#endif
