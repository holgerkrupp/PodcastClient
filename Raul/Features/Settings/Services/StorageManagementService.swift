import Foundation
import SwiftData

enum StorageFileRoot: String, CaseIterable, Identifiable, Hashable, Sendable {
    case caches
    case documents
    case shared

    var id: String { rawValue }

    var title: String {
        switch self {
        case .caches:
            String(localized: "Cache Files")
        case .documents:
            String(localized: "Documents")
        case .shared:
            String(localized: "Shared Files")
        }
    }

    var systemImage: String {
        switch self {
        case .caches:
            "internaldrive"
        case .documents:
            "doc.text"
        case .shared:
            "rectangle.2.swap"
        }
    }

    var baseURL: URL? {
        switch self {
        case .caches:
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        case .documents:
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        case .shared:
            ModelContainerManager.sharedContainerURL
        }
    }
}

enum StorageDatabaseCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case podcasts
    case episodes
    case transcriptLines
    case chapters
    case bookmarks
    case transcriptionRecords
    case playlists
    case listeningHistory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .podcasts:
            String(localized: "Podcasts")
        case .episodes:
            String(localized: "Episodes")
        case .transcriptLines:
            String(localized: "Transcript Lines")
        case .chapters:
            String(localized: "Chapters")
        case .bookmarks:
            String(localized: "Bookmarks")
        case .transcriptionRecords:
            String(localized: "Transcription Records")
        case .playlists:
            String(localized: "Playlists")
        case .listeningHistory:
            String(localized: "Listening History")
        }
    }
}

struct StorageTypeUsage: Identifiable, Hashable, Sendable {
    let category: StorageDatabaseCategory
    let count: Int
    let bytes: Int64

    var id: StorageDatabaseCategory { category }
}

struct StorageDatabaseArtifact: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let size: Int64

    var id: String { url.path }
}

struct StorageFileEntry: Identifiable, Hashable, Sendable {
    let url: URL
    let root: StorageFileRoot
    let relativePath: String
    let size: Int64
    let associatedEpisodeURL: URL?
    let episodeTitle: String?
    let podcastID: String?
    let podcastTitle: String?

    var id: String { url.path }
    var displayName: String { url.lastPathComponent }

    var storageKind: StorageFileKind {
        StorageFileKind.classify(url: url, root: root, relativePath: relativePath)
    }
}

enum StorageFileKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case media
    case transcript
    case artwork
    case cache
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .media: String(localized: "Media")
        case .transcript: String(localized: "Transcripts")
        case .artwork: String(localized: "Artwork")
        case .cache: String(localized: "Cache")
        case .other: String(localized: "Other")
        }
    }

    var systemImage: String {
        switch self {
        case .media: "waveform"
        case .transcript: "captions.bubble"
        case .artwork: "photo"
        case .cache: "internaldrive"
        case .other: "doc"
        }
    }

    fileprivate static func classify(url: URL, root: StorageFileRoot, relativePath: String) -> StorageFileKind {
        let path = relativePath.lowercased()
        let ext = url.pathExtension.lowercased()
        if path.contains("transcript") || path.contains("caption") || path.contains("subtitle")
            || ["vtt", "srt", "lrc"].contains(ext) {
            return .transcript
        }
        if path.contains("artwork") || path.contains("cover") || path.contains("thumbnail")
            || ["jpg", "jpeg", "png", "heic", "webp", "gif"].contains(ext) {
            return .artwork
        }
        if root == .caches { return .cache }
        if ["mp3", "m4a", "m4b", "aac", "wav", "flac", "mp4", "mov", "m4v"].contains(ext) {
            return .media
        }
        return .other
    }
}

struct StorageKindUsage: Identifiable, Hashable, Sendable {
    let kind: StorageFileKind
    let fileCount: Int
    let bytes: Int64

    var id: StorageFileKind { kind }
}

struct StorageCleanupPreview: Sendable, Hashable {
    let generatedAt: Date
    let totalBytes: Int64
    let uniqueFileCount: Int
    let uniqueFileBytes: Int64
    let candidateFileCount: Int
    let candidateBytes: Int64
    let protectedFileCount: Int
    let protectedBytes: Int64
    let budgetBytes: Int64?
    let overBudgetBytes: Int64

    var canMeetBudgetWithCandidates: Bool {
        guard budgetBytes != nil else { return true }
        return overBudgetBytes <= candidateBytes
    }
}

struct PodcastStorageUsage: Identifiable, Hashable, Sendable {
    let id: String
    let podcastTitle: String
    let estimatedDatabaseBytes: Int64
    let fileBytes: Int64
    let fileCount: Int
    let episodeCount: Int
    let transcriptLineCount: Int
    let chapterCount: Int
    let bookmarkCount: Int
    let transcriptionRecordCount: Int
    let typeBreakdown: [StorageTypeUsage]

    var totalBytes: Int64 {
        estimatedDatabaseBytes + fileBytes
    }
}

struct StorageUsageReport: Sendable {
    let generatedAt: Date
    let databaseBytes: Int64
    let fileBytes: Int64
    let databaseArtifacts: [StorageDatabaseArtifact]
    let databaseBreakdown: [StorageTypeUsage]
    let podcasts: [PodcastStorageUsage]
    let files: [StorageFileEntry]
    let upNextEpisodeURLStrings: Set<String>
    let archiveRetentionProtectedEpisodeURLStrings: Set<String>
    let upNextProtectedFileBytes: Int64
    let upNextProtectedFileCount: Int
    let archiveRetentionProtectedFileBytes: Int64
    let archiveRetentionProtectedFileCount: Int
    let unattributedDatabaseBytes: Int64
    let unattributedFileBytes: Int64
    let unattributedFileCount: Int

    var totalStorageBytes: Int64 {
        databaseBytes + fileBytes
    }

    /// File enumeration is path-based and can encounter the same physical
    /// item through more than one app-owned root. Report unique standardized
    /// paths for budget decisions and user-facing counts.
    var uniqueFiles: [StorageFileEntry] {
        Dictionary(grouping: files, by: { $0.url.standardizedFileURL.path })
            .values
            .compactMap { $0.max { lhs, rhs in lhs.size < rhs.size } }
    }

    var uniqueFileCount: Int { uniqueFiles.count }

    var uniqueFileBytes: Int64 {
        uniqueFiles.reduce(into: Int64(0)) { $0 += $1.size }
    }

    var fileKindBreakdown: [StorageKindUsage] {
        let grouped = Dictionary(grouping: uniqueFiles, by: \.storageKind)
        return grouped.map { kind, entries in
            StorageKindUsage(
                kind: kind,
                fileCount: entries.count,
                bytes: entries.reduce(into: Int64(0)) { $0 += $1.size }
            )
        }
        .sorted {
            if $0.bytes == $1.bytes { return $0.kind.title < $1.kind.title }
            return $0.bytes > $1.bytes
        }
    }
}

struct StorageCleanupResult: Sendable {
    let deletedFileCount: Int
    let deletedBytes: Int64
    let keptUpNextFileCount: Int
}

struct StorageReportProgress: Sendable {
    let fractionCompleted: Double
    let message: String
}

actor StorageManagementService {
    private let modelContainer: ModelContainer

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    func makeReport(
        onProgress: (@Sendable (StorageReportProgress) async -> Void)? = nil
    ) async throws -> StorageUsageReport {
        @Sendable func reportProgress(_ fractionCompleted: Double, _ message: String) async {
            guard let onProgress else { return }
            await onProgress(
                StorageReportProgress(
                    fractionCompleted: min(max(fractionCompleted, 0), 1),
                    message: message
                )
            )
        }

        await reportProgress(0.02, "Loading database records…")
        let context = ModelContext(modelContainer)

        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        let transcriptionRecords = try context.fetch(FetchDescriptor<TranscriptionRecord>())
        let playlists = try context.fetch(FetchDescriptor<Playlist>())
        let playlistEntries = try context.fetch(FetchDescriptor<PlaylistEntry>())
        let playSessions = try context.fetch(FetchDescriptor<PlaySession>())
        let listeningStats = try context.fetch(FetchDescriptor<ListeningStat>())
        let summaries = try context.fetch(FetchDescriptor<PlaySessionSummary>())

        var databaseCategoryTotals: [StorageDatabaseCategory: RawUsage] = [:]
        var podcastBuckets: [String: PodcastAccumulator] = [:]
        var podcastTitleIndex: [String: String] = [:]
        var episodeAssociationsByFileURL: [URL: FileAssociation] = [:]
        var episodeAssociationsByEpisodeURL: [URL: FileAssociation] = [:]
        var archiveRetentionProtectedEpisodeURLStrings: Set<String> = []
        var retentionDaysByFeedKey: [String: Int] = [:]
        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)
        let now = Date()

        func retentionCacheKey(for feed: URL?) -> String {
            feed?.absoluteString ?? "__global__"
        }

        func addGlobalUsage(_ category: StorageDatabaseCategory, count: Int = 1, bytes: Int64) {
            guard bytes > 0 || count > 0 else { return }
            var usage = databaseCategoryTotals[category, default: RawUsage()]
            usage.count += count
            usage.bytes += max(bytes, 0)
            databaseCategoryTotals[category] = usage
        }

        func podcastKey(for podcast: Podcast) -> (id: String, title: String) {
            let title = Self.cleanedTitle(podcast.title, fallback: podcast.feed?.host ?? String(localized: "Untitled Podcast"))
            let id = podcast.feed?.absoluteString ?? "podcast:\(title)"
            return (id, title)
        }

        func ensurePodcastBucket(id: String, title: String) {
            if podcastBuckets[id] == nil {
                podcastBuckets[id] = PodcastAccumulator(id: id, title: title)
            }
            podcastTitleIndex[title] = id
        }

        let totalPodcastCount = max(podcasts.count, 1)
        let totalEpisodeCount = max(
            podcasts.reduce(into: 0) { partialResult, podcast in
                partialResult += podcast.episodes?.count ?? 0
            },
            1
        )
        var processedPodcastCount = 0
        var processedEpisodeCount = 0

        await reportProgress(0.10, "Analyzing podcasts and episodes…")
        for podcast in podcasts {
            let key = podcastKey(for: podcast)
            ensurePodcastBucket(id: key.id, title: key.title)

            let podcastBytes = Self.estimate(podcast: podcast)
            addGlobalUsage(.podcasts, bytes: podcastBytes)
            podcastBuckets[key.id]?.add(.podcasts, bytes: podcastBytes)

            for episode in podcast.episodes ?? [] {
                let episodeBytes = Self.estimate(episode: episode)
                addGlobalUsage(.episodes, bytes: episodeBytes)
                podcastBuckets[key.id]?.add(.episodes, bytes: episodeBytes)

                let fileAssociation = FileAssociation(
                    associatedEpisodeURL: episode.url,
                    episodeTitle: Self.cleanedTitle(episode.title, fallback: "Untitled Episode"),
                    podcastID: key.id,
                    podcastTitle: key.title
                )

                if let episodeURL = episode.url {
                    episodeAssociationsByEpisodeURL[episodeURL] = fileAssociation
                }
                if let localFile = episode.localFile?.standardizedFileURL {
                    episodeAssociationsByFileURL[localFile] = fileAssociation
                }

                if episode.metaData?.isArchived == true,
                   let episodeURLString = episode.url?.absoluteString {
                    let retentionKey = retentionCacheKey(for: podcast.feed)
                    let retentionDays: Int
                    if let cached = retentionDaysByFeedKey[retentionKey] {
                        retentionDays = cached
                    } else {
                        let resolved = await settingsActor.getArchiveFileRetentionDays(for: podcast.feed)
                        retentionDaysByFeedKey[retentionKey] = resolved
                        retentionDays = resolved
                    }
                    let archivedAt = episode.metaData?.archivedAt
                        ?? episode.metaData?.completionDate
                        ?? episode.metaData?.lastPlayed
                        ?? now
                    let earliestDeletionDate = Calendar.current.date(byAdding: .day, value: retentionDays, to: archivedAt) ?? archivedAt

                    if earliestDeletionDate > now {
                        archiveRetentionProtectedEpisodeURLStrings.insert(episodeURLString)
                    }
                }

                for transcriptLine in episode.transcriptLines ?? [] {
                    let bytes = Self.estimate(transcriptLine: transcriptLine)
                    addGlobalUsage(.transcriptLines, bytes: bytes)
                    podcastBuckets[key.id]?.add(.transcriptLines, bytes: bytes)
                }

                for chapter in episode.chapters ?? [] {
                    let bytes = Self.estimate(marker: chapter)
                    addGlobalUsage(.chapters, bytes: bytes)
                    podcastBuckets[key.id]?.add(.chapters, bytes: bytes)
                }

                for bookmark in episode.bookmarks ?? [] {
                    let bytes = Self.estimate(marker: bookmark)
                    addGlobalUsage(.bookmarks, bytes: bytes)
                    podcastBuckets[key.id]?.add(.bookmarks, bytes: bytes)
                }

                processedEpisodeCount += 1
                if processedEpisodeCount == totalEpisodeCount
                    || processedEpisodeCount.isMultiple(of: 25) {
                    let fraction = 0.10
                        + (Double(processedPodcastCount) / Double(totalPodcastCount) * 0.08)
                        + (Double(processedEpisodeCount) / Double(totalEpisodeCount) * 0.46)
                    await reportProgress(
                        fraction,
                        String(localized: "Analyzing \(min(processedEpisodeCount, totalEpisodeCount)) of \(totalEpisodeCount) episodes…")
                    )
                }
            }

            processedPodcastCount += 1
            if processedPodcastCount == totalPodcastCount
                || processedPodcastCount.isMultiple(of: 5) {
                let fraction = 0.10
                    + (Double(processedPodcastCount) / Double(totalPodcastCount) * 0.08)
                    + (Double(processedEpisodeCount) / Double(totalEpisodeCount) * 0.46)
                await reportProgress(
                    fraction,
                    String(localized: "Analyzing \(min(processedPodcastCount, totalPodcastCount)) of \(totalPodcastCount) podcasts…")
                )
            }
        }

        let totalSecondaryRecordCount = max(
            transcriptionRecords.count
                + playlistEntries.count
                + playSessions.count
                + listeningStats.count
                + summaries.count,
            1
        )
        var processedSecondaryRecordCount = 0

        await reportProgress(0.66, "Processing listening history and playlists…")
        for record in transcriptionRecords {
            let bytes = Self.estimate(transcriptionRecord: record)
            addGlobalUsage(.transcriptionRecords, bytes: bytes)

            if let episodeURL = record.episodeURL,
               let association = episodeAssociationsByEpisodeURL[episodeURL] {
                podcastBuckets[association.podcastID]?.add(.transcriptionRecords, bytes: bytes)
            } else if let title = record.podcastTitle.flatMap(Self.cleanOptionalString),
                      let podcastID = podcastTitleIndex[title] {
                podcastBuckets[podcastID]?.add(.transcriptionRecords, bytes: bytes)
            }

            processedSecondaryRecordCount += 1
            if processedSecondaryRecordCount == totalSecondaryRecordCount
                || processedSecondaryRecordCount.isMultiple(of: 25) {
                let fraction = 0.66 + (Double(processedSecondaryRecordCount) / Double(totalSecondaryRecordCount) * 0.12)
                await reportProgress(
                    fraction,
                    String(localized: "Processing \(min(processedSecondaryRecordCount, totalSecondaryRecordCount)) of \(totalSecondaryRecordCount) secondary records…")
                )
            }
        }

        let playlistBytes = playlists.reduce(into: Int64(0)) { partialResult, playlist in
            partialResult += Self.estimate(playlist: playlist)
        }
        addGlobalUsage(.playlists, count: playlists.count, bytes: playlistBytes)

        for entry in playlistEntries {
            let bytes = Self.estimate(playlistEntry: entry)
            addGlobalUsage(.playlists, bytes: bytes)

            if let podcast = entry.episode?.podcast {
                let key = podcastKey(for: podcast)
                ensurePodcastBucket(id: key.id, title: key.title)
                podcastBuckets[key.id]?.add(.playlists, bytes: bytes)
            }

            processedSecondaryRecordCount += 1
            if processedSecondaryRecordCount == totalSecondaryRecordCount
                || processedSecondaryRecordCount.isMultiple(of: 25) {
                let fraction = 0.66 + (Double(processedSecondaryRecordCount) / Double(totalSecondaryRecordCount) * 0.12)
                await reportProgress(
                    fraction,
                    String(localized: "Processing \(min(processedSecondaryRecordCount, totalSecondaryRecordCount)) of \(totalSecondaryRecordCount) secondary records…")
                )
            }
        }

        for session in playSessions {
            let bytes = Self.estimate(playSession: session)
            let segmentCount = session.segments?.count ?? 0
            addGlobalUsage(.listeningHistory, count: 1 + segmentCount, bytes: bytes)

            if let podcast = session.episode?.podcast {
                let key = podcastKey(for: podcast)
                ensurePodcastBucket(id: key.id, title: key.title)
                podcastBuckets[key.id]?.add(.listeningHistory, count: 1 + segmentCount, bytes: bytes)
            } else if let title = session.podcastName.flatMap(Self.cleanOptionalString),
                      let podcastID = podcastTitleIndex[title] {
                podcastBuckets[podcastID]?.add(.listeningHistory, count: 1 + segmentCount, bytes: bytes)
            }

            processedSecondaryRecordCount += 1
            if processedSecondaryRecordCount == totalSecondaryRecordCount
                || processedSecondaryRecordCount.isMultiple(of: 25) {
                let fraction = 0.66 + (Double(processedSecondaryRecordCount) / Double(totalSecondaryRecordCount) * 0.12)
                await reportProgress(
                    fraction,
                    String(localized: "Processing \(min(processedSecondaryRecordCount, totalSecondaryRecordCount)) of \(totalSecondaryRecordCount) secondary records…")
                )
            }
        }

        for stat in listeningStats {
            let bytes = Self.estimate(listeningStat: stat)
            addGlobalUsage(.listeningHistory, bytes: bytes)

            if let podcastID = stat.podcastFeed?.absoluteString ?? stat.podcastName.flatMap({ podcastTitleIndex[Self.cleanedTitle($0)] }) {
                podcastBuckets[podcastID]?.add(.listeningHistory, bytes: bytes)
            }

            processedSecondaryRecordCount += 1
            if processedSecondaryRecordCount == totalSecondaryRecordCount
                || processedSecondaryRecordCount.isMultiple(of: 25) {
                let fraction = 0.66 + (Double(processedSecondaryRecordCount) / Double(totalSecondaryRecordCount) * 0.12)
                await reportProgress(
                    fraction,
                    String(localized: "Processing \(min(processedSecondaryRecordCount, totalSecondaryRecordCount)) of \(totalSecondaryRecordCount) secondary records…")
                )
            }
        }

        for summary in summaries {
            let bytes = Self.estimate(summary: summary)
            addGlobalUsage(.listeningHistory, bytes: bytes)

            if let podcastID = summary.podcastFeed?.absoluteString ?? summary.podcastName.flatMap({ podcastTitleIndex[Self.cleanedTitle($0)] }) {
                podcastBuckets[podcastID]?.add(.listeningHistory, bytes: bytes)
            }

            processedSecondaryRecordCount += 1
            if processedSecondaryRecordCount == totalSecondaryRecordCount
                || processedSecondaryRecordCount.isMultiple(of: 25) {
                let fraction = 0.66 + (Double(processedSecondaryRecordCount) / Double(totalSecondaryRecordCount) * 0.12)
                await reportProgress(
                    fraction,
                    String(localized: "Processing \(min(processedSecondaryRecordCount, totalSecondaryRecordCount)) of \(totalSecondaryRecordCount) secondary records…")
                )
            }
        }

        await reportProgress(0.80, "Inspecting database files…")
        let databaseArtifacts = Self.databaseArtifacts()
        let databaseBytes = databaseArtifacts.reduce(into: Int64(0)) { partialResult, artifact in
            partialResult += artifact.size
        }

        let upNextEpisodeURLStrings = await currentUpNextEpisodeURLStrings()
        let databasePaths = Set(databaseArtifacts.map { $0.url.standardizedFileURL.path })
        await reportProgress(0.86, "Scanning stored files…")
        let files = await Self.enumerateFiles(
            excludingPaths: databasePaths,
            associationsByFileURL: episodeAssociationsByFileURL
        ) { fractionCompleted in
            await reportProgress(
                0.86 + (fractionCompleted * 0.10),
                String(localized: "Scanning stored files…")
            )
        }
        let fileBytes = files.reduce(into: Int64(0)) { partialResult, file in
            partialResult += file.size
        }

        for file in files {
            if let podcastID = file.podcastID {
                podcastBuckets[podcastID]?.fileBytes += file.size
                podcastBuckets[podcastID]?.fileCount += 1
            }
        }

        let upNextProtectedFiles = files.filter { file in
            guard let episodeURLString = file.associatedEpisodeURL?.absoluteString else { return false }
            return upNextEpisodeURLStrings.contains(episodeURLString)
        }
        let upNextProtectedFileBytes = upNextProtectedFiles.reduce(into: Int64(0)) { partialResult, file in
            partialResult += file.size
        }

        let archiveRetentionProtectedFiles = files.filter { file in
            guard let episodeURLString = file.associatedEpisodeURL?.absoluteString else { return false }
            return archiveRetentionProtectedEpisodeURLStrings.contains(episodeURLString)
        }
        let archiveRetentionProtectedFileBytes = archiveRetentionProtectedFiles.reduce(into: Int64(0)) { partialResult, file in
            partialResult += file.size
        }

        let rawDatabaseBytes = databaseCategoryTotals.values.reduce(into: Int64(0)) { partialResult, usage in
            partialResult += usage.bytes
        }
        let scaleFactor = rawDatabaseBytes > 0 ? Double(databaseBytes) / Double(rawDatabaseBytes) : 0
        let databaseBreakdown = Self.scale(usages: databaseCategoryTotals, totalBytes: databaseBytes)

        let podcastsOutput = podcastBuckets.values
            .compactMap { accumulator -> PodcastStorageUsage? in
                let rawPodcastBytes = accumulator.rawDatabaseBytes
                let scaledPodcastBytes = rawPodcastBytes > 0
                    ? Int64((Double(rawPodcastBytes) * scaleFactor).rounded())
                    : 0
                let typeBreakdown = Self.scale(usages: accumulator.rawTypeBreakdown, totalBytes: scaledPodcastBytes)

                if scaledPodcastBytes == 0 && accumulator.fileBytes == 0 {
                    return nil
                }

                return PodcastStorageUsage(
                    id: accumulator.id,
                    podcastTitle: accumulator.title,
                    estimatedDatabaseBytes: scaledPodcastBytes,
                    fileBytes: accumulator.fileBytes,
                    fileCount: accumulator.fileCount,
                    episodeCount: accumulator.rawTypeBreakdown[.episodes]?.count ?? 0,
                    transcriptLineCount: accumulator.rawTypeBreakdown[.transcriptLines]?.count ?? 0,
                    chapterCount: accumulator.rawTypeBreakdown[.chapters]?.count ?? 0,
                    bookmarkCount: accumulator.rawTypeBreakdown[.bookmarks]?.count ?? 0,
                    transcriptionRecordCount: accumulator.rawTypeBreakdown[.transcriptionRecords]?.count ?? 0,
                    typeBreakdown: typeBreakdown
                )
            }
            .sorted { lhs, rhs in
                if lhs.totalBytes == rhs.totalBytes {
                    return lhs.podcastTitle.localizedCaseInsensitiveCompare(rhs.podcastTitle) == .orderedAscending
                }
                return lhs.totalBytes > rhs.totalBytes
            }

        let attributedDatabaseBytes = podcastsOutput.reduce(into: Int64(0)) { partialResult, podcast in
            partialResult += podcast.estimatedDatabaseBytes
        }
        let attributedFileBytes = podcastsOutput.reduce(into: Int64(0)) { partialResult, podcast in
            partialResult += podcast.fileBytes
        }
        let attributedFileCount = podcastsOutput.reduce(into: 0) { partialResult, podcast in
            partialResult += podcast.fileCount
        }

        await reportProgress(0.98, "Finalizing storage report…")
        return StorageUsageReport(
            generatedAt: Date(),
            databaseBytes: databaseBytes,
            fileBytes: fileBytes,
            databaseArtifacts: databaseArtifacts,
            databaseBreakdown: databaseBreakdown,
            podcasts: podcastsOutput,
            files: files,
            upNextEpisodeURLStrings: upNextEpisodeURLStrings,
            archiveRetentionProtectedEpisodeURLStrings: archiveRetentionProtectedEpisodeURLStrings,
            upNextProtectedFileBytes: upNextProtectedFileBytes,
            upNextProtectedFileCount: upNextProtectedFiles.count,
            archiveRetentionProtectedFileBytes: archiveRetentionProtectedFileBytes,
            archiveRetentionProtectedFileCount: archiveRetentionProtectedFiles.count,
            unattributedDatabaseBytes: max(databaseBytes - attributedDatabaseBytes, 0),
            unattributedFileBytes: max(fileBytes - attributedFileBytes, 0),
            unattributedFileCount: max(files.count - attributedFileCount, 0)
        )
    }

    func delete(file: StorageFileEntry) async {
        await delete(files: [file], clearURLCache: false)
    }

    func deleteAll(files: [StorageFileEntry], clearURLCache: Bool = true) async {
        await delete(files: files, clearURLCache: clearURLCache)
    }

    func deleteFilesOutsideUpNext() async throws -> StorageCleanupResult {
        let cleanupPlan = try await makeCleanupPlan()
        let filesToDelete = cleanupPlan.filesToDelete
        let deletedBytes = filesToDelete.reduce(into: Int64(0)) { partialResult, file in
            partialResult += file.size
        }

        guard filesToDelete.isEmpty == false else {
            return StorageCleanupResult(
                deletedFileCount: 0,
                deletedBytes: 0,
                keptUpNextFileCount: cleanupPlan.keptUpNextFileCount
            )
        }

        await delete(files: filesToDelete, clearURLCache: false)

        return StorageCleanupResult(
            deletedFileCount: filesToDelete.count,
            deletedBytes: deletedBytes,
            keptUpNextFileCount: cleanupPlan.keptUpNextFileCount
        )
    }

    /// Read-only preview. Deletion re-runs the eligibility calculation at the
    /// point of action, so this snapshot can never authorize a stale cleanup.
    func makeCleanupPreview(budgetBytes: Int64? = nil) async throws -> StorageCleanupPreview {
        let report = try await makeReport()
        let uniqueFiles = report.uniqueFiles
        let candidates = Self.uniqueFiles(Self.filesOutsideUpNext(in: report))
        let candidatePaths = Set(candidates.map { $0.url.standardizedFileURL.path })
        let protectedFiles = uniqueFiles.filter { candidatePaths.contains($0.url.standardizedFileURL.path) == false }
        let overBudgetBytes = budgetBytes.map { max(report.totalStorageBytes - $0, 0) } ?? 0
        return StorageCleanupPreview(
            generatedAt: report.generatedAt,
            totalBytes: report.totalStorageBytes,
            uniqueFileCount: uniqueFiles.count,
            uniqueFileBytes: report.uniqueFileBytes,
            candidateFileCount: candidates.count,
            candidateBytes: candidates.reduce(into: Int64(0)) { $0 += $1.size },
            protectedFileCount: protectedFiles.count,
            protectedBytes: protectedFiles.reduce(into: Int64(0)) { $0 += $1.size },
            budgetBytes: budgetBytes,
            overBudgetBytes: overBudgetBytes
        )
    }

    /// Scalar snapshot of an archived episode whose file may be under retention.
    private struct ArchivedCleanupCandidate: Sendable {
        let feed: URL?
        let episodeURLString: String
        let archivedAt: Date
    }

    /// Reads every cleanup input as values in one synchronous pass. The
    /// context and its models die with this call, so no live Podcast/Episode
    /// is held across the settings-actor await below (#552).
    private static func snapshotCleanupCandidates(
        in modelContainer: ModelContainer,
        now: Date
    ) throws -> (associations: [URL: FileAssociation], archived: [ArchivedCleanupCandidate]) {
        let context = ModelContext(modelContainer)
        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        var associations: [URL: FileAssociation] = [:]
        var archived: [ArchivedCleanupCandidate] = []

        for podcast in podcasts {
            let title = cleanedTitle(podcast.title, fallback: podcast.feed?.host ?? String(localized: "Untitled Podcast"))
            let podcastID = podcast.feed?.absoluteString ?? "podcast:\(title)"
            let feed = podcast.feed
            for episode in podcast.episodes ?? [] {
                let fileAssociation = FileAssociation(
                    associatedEpisodeURL: episode.url,
                    episodeTitle: cleanedTitle(episode.title, fallback: "Untitled Episode"),
                    podcastID: podcastID,
                    podcastTitle: title
                )

                if let localFile = episode.localFile?.standardizedFileURL {
                    associations[localFile] = fileAssociation
                }

                if let metaData = episode.metaData,
                   metaData.isArchived == true,
                   let episodeURLString = episode.url?.absoluteString {
                    archived.append(ArchivedCleanupCandidate(
                        feed: feed,
                        episodeURLString: episodeURLString,
                        archivedAt: metaData.archivedAt
                            ?? metaData.completionDate
                            ?? metaData.lastPlayed
                            ?? now
                    ))
                }
            }
        }
        return (associations, archived)
    }

    private func makeCleanupPlan() async throws -> (filesToDelete: [StorageFileEntry], keptUpNextFileCount: Int) {
        let now = Date()
        let snapshot = try Self.snapshotCleanupCandidates(in: modelContainer, now: now)
        CrashBreadcrumbs.shared.record(
            "storage_cleanup_plan_snapshot",
            details: "files=\(snapshot.associations.count) archived=\(snapshot.archived.count)"
        )
        let episodeAssociationsByFileURL = snapshot.associations
        var archiveRetentionProtectedEpisodeURLStrings: Set<String> = []
        var retentionDaysByFeedKey: [String: Int] = [:]

        let settingsActor = PodcastSettingsModelActor(modelContainer: modelContainer)

        for candidate in snapshot.archived {
            let retentionKey = candidate.feed?.absoluteString ?? "__global__"
            let retentionDays: Int
            if let cached = retentionDaysByFeedKey[retentionKey] {
                retentionDays = cached
            } else {
                let resolved = await settingsActor.getArchiveFileRetentionDays(for: candidate.feed)
                retentionDaysByFeedKey[retentionKey] = resolved
                retentionDays = resolved
            }
            let earliestDeletionDate = Calendar.current.date(
                byAdding: .day,
                value: retentionDays,
                to: candidate.archivedAt
            ) ?? candidate.archivedAt

            if earliestDeletionDate > now {
                archiveRetentionProtectedEpisodeURLStrings.insert(candidate.episodeURLString)
            }
        }

        let upNextEpisodeURLStrings = await currentUpNextEpisodeURLStrings()
        let databasePaths = Set(Self.databaseArtifacts().map { $0.url.standardizedFileURL.path })
        let files = await Self.enumerateFiles(
            excludingPaths: databasePaths,
            associationsByFileURL: episodeAssociationsByFileURL
        )

        let keptUpNextFileCount = files.reduce(into: 0) { partialResult, file in
            guard let episodeURLString = file.associatedEpisodeURL?.absoluteString else { return }
            if upNextEpisodeURLStrings.contains(episodeURLString) {
                partialResult += 1
            }
        }

        let filesToDelete = files.filter {
            Self.isCleanupCandidate(
                $0,
                upNext: upNextEpisodeURLStrings,
                retained: archiveRetentionProtectedEpisodeURLStrings
            )
        }

        return (filesToDelete: filesToDelete, keptUpNextFileCount: keptUpNextFileCount)
    }

    private func delete(files: [StorageFileEntry], clearURLCache: Bool) async {
        let episodeActor = EpisodeActor(modelContainer: modelContainer)
        let episodeURLs = Set(files.compactMap(\.associatedEpisodeURL))
        let standaloneFiles = files.filter { $0.associatedEpisodeURL == nil }

        for episodeURL in episodeURLs {
            let outcome = await episodeActor.deleteFile(episodeURL: episodeURL)
            guard outcome == .removed || outcome == .alreadyMissing else {
                AppDiagnostics.log("Storage cleanup could not remove managed episode media (\(outcome))")
                continue
            }
        }

        for file in standaloneFiles {
            try? FileManager.default.removeItem(at: file.url)
        }

        if clearURLCache {
            URLCache.shared.removeAllCachedResponses()
        }
    }

    private func currentUpNextEpisodeURLStrings() async -> Set<String> {
        guard let playlistActor = try? PlaylistModelActor(modelContainer: modelContainer) else {
            return []
        }

        let urls = (try? await playlistActor.orderedEpisodeURLs()) ?? []
        return Set(urls.map(\.absoluteString))
    }
}

extension StorageManagementService {
    /// Every store and its sidecars: the library, UserState, PodcastCache and the
    /// runtime library. Listing only `SharedDatabase.sqlite` let cleanup delete the rest.
    static func isStoreFile(_ name: String) -> Bool {
        name.contains(".sqlite")
    }

    /// The App Group container also holds the stores, preferences, the write outbox
    /// and the share extension's pending imports. Cleanup there is limited to
    /// files that belong to an episode.
    static func isManagedFile(in root: StorageFileRoot, belongsToEpisode: Bool) -> Bool {
        root != .shared || belongsToEpisode
    }

    /// What cleanup may remove: downloaded episodes, and the audio copies made
    /// for ad detection. Everything else in these folders (covers, transcript
    /// progress, the network cache) is limited or removed by its own feature.
    static func isEpisodeAudioFile(_ url: URL, in root: StorageFileRoot) -> Bool {
        guard root == .caches else { return false }
        if DownloadedFilesManager.isManagedDownloadFile(url) { return true }
        return url.pathComponents.dropLast().suffix(2) == ["AdDetection", "Assets"]
    }

    private static func isCleanupCandidate(
        _ file: StorageFileEntry,
        upNext: Set<String>,
        retained: Set<String>
    ) -> Bool {
        guard isEpisodeAudioFile(file.url, in: file.root) else { return false }
        guard let episodeURLString = file.associatedEpisodeURL?.absoluteString else { return true }
        return upNext.contains(episodeURLString) == false
            && retained.contains(episodeURLString) == false
    }

    static func filesOutsideUpNext(in report: StorageUsageReport) -> [StorageFileEntry] {
        uniqueFiles(report.files.filter {
            isCleanupCandidate(
                $0,
                upNext: report.upNextEpisodeURLStrings,
                retained: report.archiveRetentionProtectedEpisodeURLStrings
            )
        })
    }

    static func uniqueFiles(_ files: [StorageFileEntry]) -> [StorageFileEntry] {
        Dictionary(grouping: files, by: { $0.url.standardizedFileURL.path })
            .values
            .compactMap { $0.max { lhs, rhs in lhs.size < rhs.size } }
    }

    static func isProtectedByUpNext(_ file: StorageFileEntry, in report: StorageUsageReport) -> Bool {
        guard let episodeURLString = file.associatedEpisodeURL?.absoluteString else {
            return false
        }

        return report.upNextEpisodeURLStrings.contains(episodeURLString)
    }
}

private extension StorageManagementService {
    struct RawUsage {
        var count: Int = 0
        var bytes: Int64 = 0
    }

    struct PodcastAccumulator {
        let id: String
        let title: String
        var rawTypeBreakdown: [StorageDatabaseCategory: RawUsage] = [:]
        var fileBytes: Int64 = 0
        var fileCount: Int = 0

        var rawDatabaseBytes: Int64 {
            rawTypeBreakdown.values.reduce(into: Int64(0)) { partialResult, usage in
                partialResult += usage.bytes
            }
        }

        mutating func add(_ category: StorageDatabaseCategory, count: Int = 1, bytes: Int64) {
            var usage = rawTypeBreakdown[category, default: RawUsage()]
            usage.count += count
            usage.bytes += max(bytes, 0)
            rawTypeBreakdown[category] = usage
        }
    }

    struct FileAssociation {
        let associatedEpisodeURL: URL?
        let episodeTitle: String
        let podcastID: String
        let podcastTitle: String
    }

    static func databaseArtifacts() -> [StorageDatabaseArtifact] {
        guard let sharedContainerURL = ModelContainerManager.sharedContainerURL else {
            return []
        }

        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]

        let urls = (try? FileManager.default.contentsOfDirectory(
            at: sharedContainerURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        )) ?? []

        return urls.compactMap { url in
            guard isStoreFile(url.lastPathComponent) else { return nil }
            let values = try? url.resourceValues(forKeys: resourceKeys)
            guard values?.isRegularFile == true else { return nil }

            return StorageDatabaseArtifact(
                url: url.standardizedFileURL,
                name: url.lastPathComponent,
                size: fileSize(for: values)
            )
        }
        .sorted { lhs, rhs in
            if lhs.size == rhs.size {
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return lhs.size > rhs.size
        }
    }

    static func enumerateFiles(
        excludingPaths: Set<String>,
        associationsByFileURL: [URL: FileAssociation],
        onProgress: (@Sendable (Double) async -> Void)? = nil
    ) async -> [StorageFileEntry] {
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]

        let rootCount = max(StorageFileRoot.allCases.count, 1)
        var files: [StorageFileEntry] = []

        for (rootIndex, root) in StorageFileRoot.allCases.enumerated() {
            guard let baseURL = root.baseURL else {
                await onProgress?(Double(rootIndex + 1) / Double(rootCount))
                continue
            }

            let enumerator = FileManager.default.enumerator(
                at: baseURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsPackageDescendants]
            )

            var entries: [StorageFileEntry] = []
            var enumeratedCount = 0
            while let url = enumerator?.nextObject() as? URL {
                let standardizedURL = url.standardizedFileURL
                if excludingPaths.contains(standardizedURL.path) {
                    continue
                }

                let values = try? standardizedURL.resourceValues(forKeys: resourceKeys)
                guard values?.isRegularFile == true else {
                    continue
                }

                let association = associationsByFileURL[standardizedURL]
                guard isManagedFile(in: root, belongsToEpisode: association != nil) else {
                    continue
                }
                entries.append(
                    StorageFileEntry(
                        url: standardizedURL,
                        root: root,
                        relativePath: relativePath(for: standardizedURL, baseURL: baseURL),
                        size: fileSize(for: values),
                        associatedEpisodeURL: association?.associatedEpisodeURL,
                        episodeTitle: association?.episodeTitle,
                        podcastID: association?.podcastID,
                        podcastTitle: association?.podcastTitle
                    )
                )

                enumeratedCount += 1
                if enumeratedCount.isMultiple(of: 50) {
                    let partialRootFraction = (Double(rootIndex) + 0.75) / Double(rootCount)
                    await onProgress?(partialRootFraction)
                }
            }

            files.append(contentsOf: entries)
            await onProgress?(Double(rootIndex + 1) / Double(rootCount))
        }

        return files.sorted { lhs, rhs in
            if lhs.root == rhs.root {
                if lhs.size == rhs.size {
                    return lhs.relativePath.localizedCaseInsensitiveCompare(rhs.relativePath) == .orderedAscending
                }
                return lhs.size > rhs.size
            }
            return lhs.root.rawValue < rhs.root.rawValue
        }
    }

    static func scale(
        usages: [StorageDatabaseCategory: RawUsage],
        totalBytes: Int64
    ) -> [StorageTypeUsage] {
        let relevant = usages.filter { $0.value.bytes > 0 || $0.value.count > 0 }
        guard relevant.isEmpty == false else { return [] }

        let rawTotal = relevant.values.reduce(into: Int64(0)) { partialResult, usage in
            partialResult += usage.bytes
        }

        guard totalBytes > 0, rawTotal > 0 else {
            return relevant.map { category, usage in
                StorageTypeUsage(category: category, count: usage.count, bytes: usage.bytes)
            }
            .sorted(by: compareStorageUsage)
        }

        var scaled = relevant.map { category, usage in
            StorageTypeUsage(
                category: category,
                count: usage.count,
                bytes: Int64((Double(usage.bytes) / Double(rawTotal) * Double(totalBytes)).rounded())
            )
        }

        let currentTotal = scaled.reduce(into: Int64(0)) { partialResult, usage in
            partialResult += usage.bytes
        }
        let delta = totalBytes - currentTotal

        if delta != 0, let index = scaled.indices.max(by: { scaled[$0].bytes < scaled[$1].bytes }) {
            let adjustedBytes = max(scaled[index].bytes + delta, 0)
            scaled[index] = StorageTypeUsage(
                category: scaled[index].category,
                count: scaled[index].count,
                bytes: adjustedBytes
            )
        }

        return scaled.sorted(by: compareStorageUsage)
    }

    static func compareStorageUsage(_ lhs: StorageTypeUsage, _ rhs: StorageTypeUsage) -> Bool {
        if lhs.bytes == rhs.bytes {
            return lhs.category.title.localizedCaseInsensitiveCompare(rhs.category.title) == .orderedAscending
        }
        return lhs.bytes > rhs.bytes
    }

    static func fileSize(for values: URLResourceValues?) -> Int64 {
        Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize ?? 0)
    }

    static func relativePath(for url: URL, baseURL: URL) -> String {
        let standardizedBase = baseURL.standardizedFileURL.path
        let standardizedPath = url.standardizedFileURL.path
        let prefix = standardizedBase.hasSuffix("/") ? standardizedBase : standardizedBase + "/"

        if standardizedPath.hasPrefix(prefix) {
            return String(standardizedPath.dropFirst(prefix.count))
        }

        return url.lastPathComponent
    }

    static func cleanedTitle(_ title: String, fallback: String = "Untitled") -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    static func cleanOptionalString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func estimate(podcast: Podcast) -> Int64 {
        var bytes: Int64 = 256
        bytes += estimate(string: podcast.title)
        bytes += estimate(string: podcast.desc)
        bytes += estimate(string: podcast.author)
        bytes += estimate(url: podcast.feed)
        bytes += estimate(url: podcast.link)
        bytes += estimate(string: podcast.language)
        bytes += estimate(string: podcast.copyright)
        bytes += estimate(url: podcast.imageURL)
        bytes += estimate(date: podcast.lastBuildDate)
        bytes += estimate(funding: podcast.funding)
        bytes += estimate(social: podcast.social)
        bytes += estimate(people: podcast.people)

        if let metaData = podcast.metaData {
            bytes += 96
            bytes += estimate(date: metaData.lastRefresh)
            bytes += estimate(bool: metaData.feedUpdated)
            bytes += estimate(date: metaData.feedUpdateCheckDate)
            bytes += estimate(date: metaData.subscriptionDate)
            bytes += estimate(bool: metaData.isSubscribed)
        }

        if let settings = podcast.settings {
            bytes += 192
            bytes += estimate(string: settings.title)
            bytes += estimate(bool: settings.isEnabled)
            bytes += estimate(bool: settings.autoDownload)
            bytes += estimate(string: String(describing: settings.playnextPosition))
            bytes += estimate(float: settings.playbackSpeed)
            bytes += estimate(skipKeys: settings.autoSkipKeywords)
            bytes += estimate(float: settings.cutFront)
            bytes += estimate(float: settings.cutEnd)
            bytes += estimate(int: settings.skipForward.rawValue)
            bytes += estimate(int: settings.skipBack.rawValue)
            bytes += estimate(bool: settings.markAsPlayedAfterSubscribe)
            bytes += estimate(bool: settings.playSumAdjustedbyPlayspeed)
            bytes += estimate(bool: settings.enableLockscreenSlider)
            bytes += estimate(bool: settings.enableInAppSlider)
            bytes += estimate(bool: settings.getContinuousPlay)
            bytes += estimate(double: settings.sleepTimerAddMinutes)
            bytes += estimate(double: settings.sleepTimerDurationToReactivate)
            bytes += estimate(bool: settings.sleepTimerVoiceFeedbackEnabled)
            bytes += estimate(string: settings.sleepTimerText)
            bytes += estimate(string: settings.sleepTimerVoice)
            bytes += estimate(dictionary: settings.voices)
        }

        return bytes
    }

    static func estimate(episode: Episode) -> Int64 {
        var bytes: Int64 = 384
        bytes += estimate(string: episode.guid)
        bytes += estimate(string: episode.title)
        bytes += estimate(string: episode.author)
        bytes += estimate(string: episode.desc)
        bytes += estimate(string: episode.subtitle)
        bytes += estimate(string: episode.content)
        bytes += estimate(date: episode.publishDate)
        bytes += estimate(url: episode.url)
        bytes += estimate(urls: episode.deeplinks)
        bytes += estimate(int64: episode.fileSize)
        bytes += estimate(url: episode.link)
        bytes += estimate(url: episode.imageURL)
        bytes += estimate(double: episode.duration)
        bytes += estimate(string: episode.number)
        bytes += estimate(string: episode.type?.rawValue)
        bytes += estimate(externalFiles: episode.externalFiles)
        bytes += estimate(funding: episode.funding)
        bytes += estimate(social: episode.social)
        bytes += estimate(people: episode.people)

        if let metaData = episode.metaData {
            bytes += estimate(metaData: metaData)
        }

        return bytes
    }

    static func estimate(metaData: EpisodeMetaData) -> Int64 {
        var bytes: Int64 = 160
        bytes += estimate(bool: metaData.isAvailableLocally)
        bytes += estimate(date: metaData.lastPlayed)
        bytes += estimate(double: metaData.maxPlayposition)
        bytes += estimate(double: metaData.playPosition)
        bytes += estimate(bool: metaData.isArchived)
        bytes += estimate(bool: metaData.isHistory)
        bytes += estimate(bool: metaData.isInbox)
        bytes += estimate(string: metaData.status?.rawValue)
        bytes += estimate(date: metaData.completionDate)
        bytes += estimate(dates: metaData.playbackStartTimes?.elements)
        bytes += estimate(doubles: metaData.playbackDurations?.elements)
        bytes += estimate(double: metaData.totalListenTime)
        bytes += estimate(doubles: metaData.playbackSpeeds?.elements)
        bytes += estimate(date: metaData.firstListenDate)
        bytes += estimate(bool: metaData.wasSkipped)
        return bytes
    }

    static func estimate(transcriptLine: TranscriptLineAndTime) -> Int64 {
        var bytes: Int64 = 64
        bytes += estimate(uuid: transcriptLine.id)
        bytes += estimate(string: transcriptLine.speaker)
        bytes += estimate(string: transcriptLine.text)
        bytes += estimate(double: transcriptLine.startTime)
        bytes += estimate(double: transcriptLine.endTime)
        return bytes
    }

    static func estimate(marker: Marker) -> Int64 {
        var bytes: Int64 = 128
        bytes += estimate(uuid: marker.uuid)
        bytes += estimate(string: marker.title)
        bytes += estimate(url: marker.link)
        bytes += estimate(url: marker.image)
        bytes += estimate(data: marker.imageData)
        bytes += estimate(double: marker.start)
        bytes += estimate(double: marker.endTime)
        bytes += estimate(double: marker.duration)
        bytes += estimate(date: marker.creationtime)
        bytes += estimate(double: marker.progress)
        bytes += estimate(string: marker.type.rawValue)
        bytes += estimate(bool: marker.shouldPlay)
        return bytes
    }

    static func estimate(transcriptionRecord: TranscriptionRecord) -> Int64 {
        var bytes: Int64 = 96
        bytes += estimate(uuid: transcriptionRecord.id)
        bytes += estimate(url: transcriptionRecord.episodeURL)
        bytes += estimate(string: transcriptionRecord.episodeTitle)
        bytes += estimate(string: transcriptionRecord.podcastTitle)
        bytes += estimate(string: transcriptionRecord.localeIdentifier)
        bytes += estimate(date: transcriptionRecord.startedAt)
        bytes += estimate(date: transcriptionRecord.finishedAt)
        bytes += estimate(double: transcriptionRecord.audioDuration)
        bytes += estimate(double: transcriptionRecord.transcriptionDuration)
        return bytes
    }

    static func estimate(playSession: PlaySession) -> Int64 {
        var bytes: Int64 = 144
        bytes += estimate(uuid: playSession.id)
        bytes += estimate(string: playSession.podcastName)
        bytes += estimate(string: playSession.deviceModel)
        bytes += estimate(string: playSession.osVersion)
        bytes += estimate(string: playSession.appVersion)
        bytes += estimate(date: playSession.startTime)
        bytes += estimate(date: playSession.endTime)
        bytes += estimate(double: playSession.startPosition)
        bytes += estimate(double: playSession.endPosition)
        bytes += estimate(bool: playSession.endedCleanly)

        for segment in playSession.segments ?? [] {
            bytes += 72
            bytes += estimate(uuid: segment.id)
            bytes += estimate(float: segment.rate)
            bytes += estimate(date: segment.startTime)
            bytes += estimate(double: segment.startPosition)
            bytes += estimate(date: segment.endTime)
            bytes += estimate(double: segment.endPosition)
        }

        return bytes
    }

    static func estimate(listeningStat: ListeningStat) -> Int64 {
        var bytes: Int64 = 72
        bytes += estimate(uuid: listeningStat.id)
        bytes += estimate(date: listeningStat.startOfHour)
        bytes += estimate(url: listeningStat.podcastFeed)
        bytes += estimate(string: listeningStat.podcastName)
        bytes += estimate(double: listeningStat.totalSeconds)
        return bytes
    }

    static func estimate(summary: PlaySessionSummary) -> Int64 {
        var bytes: Int64 = 80
        bytes += estimate(uuid: summary.id)
        bytes += estimate(string: summary.periodKind)
        bytes += estimate(date: summary.periodStart)
        bytes += estimate(url: summary.podcastFeed)
        bytes += estimate(string: summary.podcastName)
        bytes += estimate(double: summary.totalSeconds)
        bytes += estimate(int: summary.activeHourCount)
        return bytes
    }

    static func estimate(playlist: Playlist) -> Int64 {
        var bytes: Int64 = 96
        bytes += estimate(string: playlist.title)
        bytes += estimate(uuid: playlist.id)
        bytes += estimate(bool: playlist.deleteable)
        bytes += estimate(bool: playlist.hidden)
        return bytes
    }

    static func estimate(playlistEntry: PlaylistEntry) -> Int64 {
        var bytes: Int64 = 72
        bytes += estimate(uuid: playlistEntry.id)
        bytes += estimate(date: playlistEntry.dateAdded)
        bytes += estimate(int: playlistEntry.order)
        return bytes
    }

    static func estimate(funding: [FundingInfo]) -> Int64 {
        funding.reduce(into: Int64(0)) { partialResult, funding in
            partialResult += 48
            partialResult += estimate(uuid: funding.id)
            partialResult += estimate(url: funding.url)
            partialResult += estimate(string: funding.label)
        }
    }

    static func estimate(social: [SocialInfo]) -> Int64 {
        social.reduce(into: Int64(0)) { partialResult, social in
            partialResult += 64
            partialResult += estimate(uuid: social.id)
            partialResult += estimate(url: social.url)
            partialResult += estimate(string: social.socialprotocol)
            partialResult += estimate(string: social.accountId)
            partialResult += estimate(url: social.accountURL)
            partialResult += estimate(int: social.priority)
        }
    }

    static func estimate(people: [PersonInfo]) -> Int64 {
        people.reduce(into: Int64(0)) { partialResult, person in
            partialResult += 64
            partialResult += estimate(uuid: person.id)
            partialResult += estimate(string: person.name)
            partialResult += estimate(string: person.role)
            partialResult += estimate(url: person.href)
            partialResult += estimate(url: person.img)
        }
    }

    static func estimate(skipKeys: [skipKey]) -> Int64 {
        skipKeys.reduce(into: Int64(0)) { partialResult, key in
            partialResult += 32
            partialResult += estimate(string: key.keyWord)
            partialResult += estimate(string: String(describing: key.keyOperator))
        }
    }

    static func estimate(externalFiles: [ExternalFile]) -> Int64 {
        externalFiles.reduce(into: Int64(0)) { partialResult, file in
            partialResult += 40
            partialResult += estimate(string: file.url)
            partialResult += estimate(string: file.category?.rawValue)
            partialResult += estimate(string: file.source)
            partialResult += estimate(string: file.fileType)
        }
    }

    static func estimate(dictionary: [String: [String: String]]?) -> Int64 {
        guard let dictionary else { return 0 }

        return dictionary.reduce(into: Int64(0)) { partialResult, pair in
            partialResult += 24
            partialResult += estimate(string: pair.key)
            partialResult += pair.value.reduce(into: Int64(0)) { nestedResult, nestedPair in
                nestedResult += 16
                nestedResult += estimate(string: nestedPair.key)
                nestedResult += estimate(string: nestedPair.value)
            }
        }
    }

    static func estimate(urls: [URL]?) -> Int64 {
        (urls ?? []).reduce(into: Int64(0)) { partialResult, url in
            partialResult += 16
            partialResult += estimate(url: url)
        }
    }

    static func estimate(dates: [Date]?) -> Int64 {
        Int64((dates ?? []).count) * 8
    }

    static func estimate(doubles: [Double]?) -> Int64 {
        Int64((doubles ?? []).count) * 8
    }

    static func estimate(string: String?) -> Int64 {
        Int64(cleanOptionalString(string)?.utf8.count ?? 0)
    }

    static func estimate(url: URL?) -> Int64 {
        Int64(url?.absoluteString.utf8.count ?? 0)
    }

    static func estimate(data: Data?) -> Int64 {
        Int64(data?.count ?? 0)
    }

    static func estimate(date: Date?) -> Int64 {
        date == nil ? 0 : 8
    }

    static func estimate(double: Double?) -> Int64 {
        double == nil ? 0 : 8
    }

    static func estimate(float: Float?) -> Int64 {
        float == nil ? 0 : 4
    }

    static func estimate(int: Int?) -> Int64 {
        int == nil ? 0 : Int64(MemoryLayout<Int>.size)
    }

    static func estimate(int64: Int64?) -> Int64 {
        int64 == nil ? 0 : 8
    }

    static func estimate(bool: Bool?) -> Int64 {
        bool == nil ? 0 : 1
    }

    static func estimate(uuid: UUID?) -> Int64 {
        uuid == nil ? 0 : 16
    }
}
