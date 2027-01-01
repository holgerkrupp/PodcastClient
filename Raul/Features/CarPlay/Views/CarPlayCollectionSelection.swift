#if os(iOS)
import CarPlay
import SwiftData

/// Read-only CarPlay adapter. Collection editing stays in the native app so
/// the vehicle surface remains a short, glanceable browsing path.
@MainActor
final class CarPlayCollectionSelection {
    private let modelContainer: ModelContainer
    private let interfaceController: CPInterfaceController
    var template: CPListTemplate

    init(modelContainer: ModelContainer, interfaceController: CPInterfaceController) {
        self.modelContainer = modelContainer
        self.interfaceController = interfaceController
        self.template = CPListTemplate(title: String(localized: "Collections"), sections: [])
        setupTemplate()
    }

    private func setupTemplate() {
        let workspace = PodcastCollectionWorkspace.shared
        var items: [CPListItem] = [
            makeItem(
                title: String(localized: "All Podcasts"),
                detail: String(localized: "Every subscribed podcast"),
                collectionID: nil
            )
        ]
        items.append(contentsOf: workspace.snapshot.activeDefinitions.prefix(max(1, CPListTemplate.maximumItemCount - 1)).map { collection in
            makeItem(
                title: collection.name,
                detail: String(localized: "\(workspace.snapshot.membershipKeys(for: collection.id).count) podcasts"),
                collectionID: collection.id
            )
        })
        template.updateSections([CPListSection(items: items)])
    }

    private func makeItem(title: String, detail: String, collectionID: UUID?) -> CPListItem {
        let item = CPListItem(text: title, detailText: detail, image: nil)
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
            completion()
            guard let self else { return }
            let list = CarPlayCollectionPodcastList(
                modelContainer: modelContainer,
                interfaceController: interfaceController,
                collectionID: collectionID
            )
            interfaceController.pushTemplate(list.template, animated: true, completion: CarPlayDiagnostics.navigationResult)
        }
        return item
    }
}

@MainActor
private final class CarPlayCollectionPodcastList {
    private let modelContainer: ModelContainer
    private let interfaceController: CPInterfaceController
    private let collectionID: UUID?
    let template: CPListTemplate

    init(
        modelContainer: ModelContainer,
        interfaceController: CPInterfaceController,
        collectionID: UUID?
    ) {
        self.modelContainer = modelContainer
        self.interfaceController = interfaceController
        self.collectionID = collectionID
        let title = collectionID
            .flatMap { PodcastCollectionWorkspace.shared.snapshot.definition(for: $0) }?.name
            ?? String(localized: "All Podcasts")
        self.template = CPListTemplate(title: title, sections: [])
        setupTemplate()
    }

    private func setupTemplate() {
        let context = ModelContext(modelContainer)
        let podcasts = (try? context.fetch(FetchDescriptor<Podcast>(
            predicate: #Predicate { $0.metaData?.isSubscribed != false },
            sortBy: [SortDescriptor(\.title)]
        ))) ?? []
        let membershipKeys = collectionID.map {
            PodcastCollectionWorkspace.shared.snapshot.membershipKeys(for: $0)
        }
        let filtered = podcasts.filter { podcast in
            guard let membershipKeys else { return true }
            return membershipKeys.contains(podcast.stablePodcastIdentityKey)
        }
        let items = filtered.prefix(max(1, CPListTemplate.maximumItemCount)).map { podcast in
            let item = CPListItem(text: podcast.title, detailText: podcast.author, image: nil)
            item.accessoryType = .none
            item.handler = { _, completion in
                // CarPlay browsing intentionally does not open a phone-only
                // podcast editor or mutate collection membership.
                completion()
            }
            return item
        }
        if items.isEmpty {
            template.emptyViewTitleVariants = [String(localized: "No Podcasts")]
            template.emptyViewSubtitleVariants = [
                collectionID == nil
                    ? String(localized: "Subscribe to podcasts on iPhone.")
                    : String(localized: "Assign podcasts to this collection on iPhone.")
            ]
            template.updateSections([])
        } else {
            template.updateSections([CPListSection(items: Array(items))])
        }
    }
}
#endif
