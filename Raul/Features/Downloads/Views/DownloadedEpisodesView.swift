import SwiftUI
import SwiftData

struct DownloadedEpisodesView: View {
    @Environment(DownloadedFilesManager.self) private var filesManager
    @Environment(\.modelContext) private var modelContext
    @Environment(\.usesSidebarPages) private var usesSidebarPages

    // Optional: simple sort toggle
    enum Sort: String, CaseIterable, Identifiable { case newestFirst, titleAZ; var id: String { rawValue } }
    @AppStorage("DownloadedEpisodesSort") private var sortRaw: String = Sort.newestFirst.rawValue
    @State private var downloadedEpisodes: [Episode] = []
    @State private var refreshGeneration = 0
    private var sort: Sort { Sort(rawValue: sortRaw) ?? .newestFirst }

    var body: some View {
        EpisodeList(actionContext: .downloads) {
#if os(iOS)
            // The sidebar has an entry of its own for these files.
            if usesSidebarPages == false {
                NavigationLink(destination: SideLoadedEpisodesView(modelContainer: modelContext.container)) {
                    Label("Sideloaded", systemImage: AppSection.sideloaded.symbolName)
                        .font(.headline)
                }
            }
#endif
            if downloadedEpisodes.isEmpty {
                ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle", description: Text("Episodes you download will appear here."))
            } else {
                Section {
                    ForEach(Array(downloadedEpisodes.enumerated()), id: \.element.persistentModelID) { index, episode in
                        ZStack{
                            EpisodeRowView(
                                episode: episode,
                                actionContext: .downloads,
                                groupPosition: EpisodeRowGroupPosition(index: index, count: downloadedEpisodes.count)
                            )

#if !os(macOS)
                            NavigationLink(destination: EpisodeDetailView(episode: episode)) {
                                EmptyView()
                            }.opacity(0)
#endif
                        }
                        .buttonStyle(.plain)
                        .episodeRowSwipeActions(for: episode)
                        .accessibilityLabel("Open episode \(episode.title)")
                        .accessibilityHint("Opens this episode details screen")
                       // .onDelete(perform: delete)
                        .episodeListRow(episode)
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Downloads")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Sort By", systemImage: "arrow.up.arrow.down", selection: $sortRaw) {
                        Text("Newest First").tag(Sort.newestFirst.rawValue)
                        Text("Title A–Z").tag(Sort.titleAZ.rawValue)
                    }
                    .pickerStyle(.menu)

                    Button("Rescan Files", systemImage: "arrow.clockwise") {
                        filesManager.rescanDownloadedFiles()
                        Task { await refreshDownloadedEpisodes() }
                    }

                    Divider()

                    Button("Delete Played Downloads", systemImage: "trash", role: .destructive) {
                        Task { await deletePlayedEpisodes() }
                    }
                    .disabled(downloadedEpisodes.isEmpty)
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .accessibilityLabel("Download actions and sort")
                .accessibilityHint("Sort downloads, rescan files, or delete played episodes")
                .accessibilityInputLabels([Text("Download actions"), Text("Download sort")])
            }
        }
        .task {
            await refreshDownloadedEpisodes()
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitRuntimeDidHydrate)) { _ in
            Task { await refreshDownloadedEpisodes() }
        }
        .onChange(of: sortRaw) { _, _ in
            Task { await refreshDownloadedEpisodes() }
        }
        .onChange(of: filesManager.downloadedFiles) { _, _ in
            Task { await refreshDownloadedEpisodes() }
        }
    }
    
    private func refreshDownloadedEpisodes() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let downloadedFiles = filesManager.downloadedFiles
        guard !downloadedFiles.isEmpty else {
            downloadedEpisodes = []
            return
        }

        let querySort: EpisodeListQuerySort = switch sort {
        case .newestFirst: .newestFirst
        case .titleAZ: .titleAZ
        }
        let actor = EpisodeListQueryActor(modelContainer: modelContext.container)

        do {
            let episodeIDs = try await actor.downloadedEpisodeIDs(
                downloadedFiles: downloadedFiles,
                sort: querySort
            )
            guard Task.isCancelled == false, generation == refreshGeneration else {
                return
            }
            let episodesByID: [PersistentIdentifier: Episode] = modelContext.existingModels(
                for: episodeIDs
            )
            downloadedEpisodes = episodeIDs.compactMap { episodesByID[$0] }
        } catch {
            guard generation == refreshGeneration else { return }
            downloadedEpisodes = []
        }
    }


    private func deleteEpisode(_ episodeURL: URL?, refreshSnapshot: Bool = true) async {
        let actor = EpisodeActor(modelContainer: modelContext.container)
        let outcome = await actor.deleteFile(episodeURL: episodeURL)
        if outcome != .removed && outcome != .alreadyMissing {
            AppDiagnostics.log("Downloads removal did not complete (\(outcome))")
        }

        if refreshSnapshot {
            filesManager.rescanDownloadedFiles()
        }
    }
    
    private func deletePlayedEpisodes() async {
        // Capture IDs on the main actor to avoid sending non-Sendable values into concurrent tasks
        let playedURLs: [URL] = downloadedEpisodes
            .filter { $0.maxPlayProgress == 1 }
            .compactMap(\.url)

        guard !playedURLs.isEmpty else { return }

        let modelContainer = modelContext.container
        await withTaskGroup(of: Void.self) { group in
            for url in playedURLs {
                group.addTask(priority: .background) {
                    let outcome = await EpisodeActor(modelContainer: modelContainer)
                        .deleteFile(episodeURL: url)
                    if outcome != .removed && outcome != .alreadyMissing {
                        AppDiagnostics.log("Bulk download removal did not complete (\(outcome))")
                    }
                }
            }
            await group.waitForAll()
        }

        filesManager.rescanDownloadedFiles()
    }
}

#Preview {
    NavigationStack {
        DownloadedEpisodesView()
            .environment(DownloadedFilesManager(folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!))
    }
}
