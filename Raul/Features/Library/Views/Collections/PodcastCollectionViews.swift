import SwiftUI
import SwiftData

private let podcastCollectionSymbols = [
    "folder",
    "star",
    "bookmark",
    "heart",
    "bolt",
    "book",
    "graduationcap",
    "briefcase",
    "headphones",
    "music.note.list"
]

struct PodcastCollectionFilterMenu: View {
    let snapshot: PodcastCollectionsSnapshot
    @Binding var selection: UUID?
    var onManage: (() -> Void)?

    var body: some View {
        Menu {
            Button {
                selection = nil
            } label: {
                Label("All Podcasts", systemImage: selection == nil ? "checkmark" : "books.vertical")
            }

            if snapshot.activeDefinitions.isEmpty == false {
                Divider()
                ForEach(snapshot.activeDefinitions) { collection in
                    Button {
                        selection = collection.id
                    } label: {
                        Label(
                            collection.name,
                            systemImage: selection == collection.id ? "checkmark" : collection.symbolName
                        )
                    }
                }
            }

            if let onManage {
                Divider()
                Button("Manage Collections", systemImage: "folder.badge.gearshape", action: onManage)
            }
        } label: {
            Label(
                selection.flatMap { snapshot.definition(for: $0) }?.name ?? String(localized: "All Podcasts"),
                systemImage: selection.flatMap { snapshot.definition(for: $0) }?.symbolName ?? "books.vertical"
            )
        }
        .accessibilityLabel("Podcast collection filter")
        .accessibilityHint("Filters podcasts by collection. All Podcasts shows every subscribed podcast.")
    }
}

struct PodcastCollectionManagementView: View {
    @State private var workspace = PodcastCollectionWorkspace.shared
    @State private var showsNewCollection = false

    var body: some View {
        List {
            Section {
                if workspace.snapshot.activeDefinitions.isEmpty {
                    ContentUnavailableView(
                        "No Collections",
                        systemImage: "folder",
                        description: Text("Create a collection to group podcasts. Empty collections can be edited later.")
                    )
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(workspace.snapshot.activeDefinitions) { collection in
                        NavigationLink {
                            PodcastCollectionEditorView(collectionID: collection.id)
                        } label: {
                            PodcastCollectionRow(
                                collection: collection,
                                podcastCount: workspace.snapshot.membershipKeys(for: collection.id).count
                            )
                        }
                    }
                    .onMove { source, destination in
                        var ids = workspace.snapshot.activeDefinitions.map(\.id)
                        ids.move(fromOffsets: source, toOffset: destination)
                        Task { await workspace.reorder(ids: ids) }
                    }
                    .onDelete { offsets in
                        let ids = offsets.compactMap {
                            workspace.snapshot.activeDefinitions.indices.contains($0)
                                ? workspace.snapshot.activeDefinitions[$0].id
                                : nil
                        }
                        Task {
                            for id in ids {
                                await workspace.delete(id: id)
                            }
                        }
                    }
                }
            } header: {
                Text("Personal Collections")
            } footer: {
                Text("Collections group podcasts by your own interests. Deleting a collection never deletes a podcast or its episodes.")
            }
        }
        .navigationTitle("Collections")
        .toolbar {
#if os(iOS)
            ToolbarItem(placement: .primaryAction) {
                EditButton()
            }
#endif
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsNewCollection = true
                } label: {
                    Label("New Collection", systemImage: "plus")
                }
                .accessibilityHint("Creates an empty podcast collection")
            }
        }
        .sheet(isPresented: $showsNewCollection) {
            NavigationStack {
                PodcastCollectionDraftView { name, symbolName in
                    await workspace.create(name: name, symbolName: symbolName)
                }
            }
        }
    }
}

private struct PodcastCollectionRow: View {
    let collection: PodcastCollectionDefinition
    let podcastCount: Int

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(collection.name)
                Text("\(podcastCount) podcasts")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: collection.symbolName)
                .foregroundStyle(.tint)
        }
        .accessibilityElement(children: .combine)
    }
}

struct PodcastCollectionEditorView: View {
    let collectionID: UUID

    @State private var workspace = PodcastCollectionWorkspace.shared
    @Query(
        filter: #Predicate<Podcast> { $0.metaData?.isSubscribed != false },
        sort: [SortDescriptor<Podcast>(\.title)]
    )
    private var podcasts: [Podcast]
    @State private var draftName = ""
    @State private var draftSymbolName = "folder"
    @State private var searchText = ""
    @State private var selectedPodcastKeys: Set<String> = []

    private var collection: PodcastCollectionDefinition? {
        workspace.snapshot.definition(for: collectionID)
    }

    private var filteredPodcasts: [Podcast] {
        guard searchText.isEmpty == false else { return podcasts }
        return podcasts.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || ($0.author?.localizedCaseInsensitiveContains(searchText) == true)
        }
    }

    var body: some View {
        Form {
            Section("Collection") {
                TextField("Name", text: $draftName)
#if os(iOS)
                    .textInputAutocapitalization(.words)
#endif
                    .onSubmit { saveDefinition() }

                Picker("Symbol", selection: $draftSymbolName) {
                    ForEach(podcastCollectionSymbols, id: \.self) { symbolName in
                        Label(symbolName.replacingOccurrences(of: ".", with: " ").capitalized, systemImage: symbolName)
                            .tag(symbolName)
                    }
                }
                .onChange(of: draftSymbolName) { _, _ in saveDefinition() }
            }

            Section {
                if filteredPodcasts.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ForEach(filteredPodcasts, id: \.stablePodcastIdentityKey) { podcast in
                        let key = podcast.stablePodcastIdentityKey
                        PodcastCollectionMemberRow(
                            title: podcast.title,
                            author: podcast.author,
                            isMember: selectedPodcastKeys.contains(key)
                        ) {
                            let isMember = selectedPodcastKeys.remove(key) == nil
                            if isMember {
                                selectedPodcastKeys.insert(key)
                            }
                            Task {
                                await workspace.setMembership(
                                    collectionID: collectionID,
                                    podcastKey: key,
                                    isMember: isMember
                                )
                            }
                        }
                    }
                }
            } header: {
                Text("Podcasts")
            } footer: {
                Text("Tap a podcast to add it to this collection or remove it.")
            }
        }
        .navigationTitle(collection?.name ?? String(localized: "Collection"))
        .searchable(text: $searchText, prompt: "Search Podcasts")
        .task {
            guard let collection else { return }
            draftName = collection.name
            draftSymbolName = collection.symbolName
            selectedPodcastKeys = workspace.snapshot.membershipKeys(for: collectionID)
        }
        .onDisappear {
            saveDefinition()
        }
    }

    private func saveDefinition() {
        guard draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return }
        Task {
            await workspace.update(
                id: collectionID,
                name: draftName,
                symbolName: draftSymbolName
            )
        }
    }
}

private struct PodcastCollectionMemberRow: View {
    let title: String
    let author: String?
    let isMember: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                Image(systemName: isMember ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isMember ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let author, author.isEmpty == false {
                        Text(author)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isMember ? .isSelected : [])
    }
}

/// Context-menu submenu that adds or removes one podcast from each collection.
struct PodcastCollectionMembershipMenu: View {
    let podcastKey: String
    @State private var workspace = PodcastCollectionWorkspace.shared

    var body: some View {
        if workspace.snapshot.activeDefinitions.isEmpty == false {
            Menu {
                ForEach(workspace.snapshot.activeDefinitions) { collection in
                    Toggle(isOn: Binding(
                        get: { workspace.snapshot.membershipKeys(for: collection.id).contains(podcastKey) },
                        set: { isMember in
                            Task {
                                await workspace.setMembership(
                                    collectionID: collection.id,
                                    podcastKey: podcastKey,
                                    isMember: isMember
                                )
                            }
                        }
                    )) {
                        Label(collection.name, systemImage: collection.symbolName)
                    }
                }
            } label: {
                Label("Collections", systemImage: "folder")
            }
        }
    }
}

private struct PodcastCollectionDraftView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var symbolName = "folder"
    let onSave: (String, String) async -> Void

    var body: some View {
        Form {
            Section("New Collection") {
                TextField("Name", text: $name)
#if os(iOS)
                    .textInputAutocapitalization(.words)
#endif

                Picker("Symbol", selection: $symbolName) {
                    ForEach(podcastCollectionSymbols, id: \.self) { symbol in
                        Label(symbol.replacingOccurrences(of: ".", with: " ").capitalized, systemImage: symbol)
                            .tag(symbol)
                    }
                }
            }
        }
        .navigationTitle("New Collection")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    Task {
                        await onSave(name, symbolName)
                        dismiss()
                    }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

#Preview {
    NavigationStack {
        PodcastCollectionManagementView()
    }
}
