import SwiftUI
import SwiftData

struct StorageManagementView: View {
    let modelContainer: ModelContainer

    @ObservedObject private var modelContainerManager = ModelContainerManager.shared

    @State private var report: StorageUsageReport?
#if DEBUG
    @State private var migrationStatus: StoreSplitMigrationStatus?
#endif
    @State private var isLoading = false
    @State private var loadingProgress = 0.0
    @State private var loadingMessage = String(localized: "Preparing storage scan…")
    @State private var isDeleting = false
    @State private var presentedAlert: StorageAlert?
    @AppStorage("storage.local.budget.enabled") private var localBudgetEnabled = false
    @AppStorage("storage.local.budget.gigabytes") private var localBudgetGigabytes = 10
    @State private var cleanupPreview: StorageCleanupPreview?
    @State private var isLoadingCleanupPreview = false
    @State private var cleanupPreviewMessage: String?

    var body: some View {
        List {
#if DEBUG
            migrationStatusSection
#endif

            if let report {
                overviewSection(report)
                storageInventorySection(report)
                storageBudgetSection(report)

                if report.databaseArtifacts.isEmpty == false {
                    databaseArtifactsSection(report)
                }

                if report.databaseBreakdown.isEmpty == false {
                    databaseBreakdownSection(report)
                }

                podcastsSection(report)
                fileActionsSection(report)
                fileSections(report)
            } else if isLoading {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(loadingMessage)
                            .font(.headline)

                        ProgressView(value: loadingProgress, total: 1)
                            .progressViewStyle(.linear)

                        Text("\(loadingProgress, format: .percent.precision(.fractionLength(0))) complete")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Text("Scanning the database and stored files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                }
            } else {
                ContentUnavailableView(
                    "No Storage Report",
                    systemImage: "internaldrive",
                    description: Text("Pull to refresh to calculate the app's current storage usage.")
                )
            }
        }
        .navigationTitle("Storage")
        .refreshable {
            await reload()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task {
                        await reload()
                    }
                } label: {
                    if isLoading {
                        ProgressView()
                    } else {
                        Label("Refresh Storage Report", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(isLoading || isDeleting)
                .accessibilityLabel(isLoading ? "Refreshing storage report" : "Refresh Storage Report")
                .accessibilityHint("Scans database and files to update storage usage")
            }
        }
        .task {
#if DEBUG
            refreshMigrationStatus()
#endif
            guard report == nil else { return }
            await reload()
        }
        .alert(item: $presentedAlert) { alert in
            switch alert {
            case .deletion(let deletion):
                Alert(
                    title: Text(deletion.title),
                    message: Text(deletion.message),
                    primaryButton: .destructive(Text("Delete")) {
                        Task {
                            await performDeletion(deletion)
                        }
                    },
                    secondaryButton: .cancel()
                )
            case .error(let message):
                Alert(
                    title: Text("Storage Error"),
                    message: Text(message),
                    dismissButton: .cancel(Text("OK"))
                )
            }
        }
    }

#if DEBUG
    private var migrationStatusSection: some View {
        Section {
            if let migrationStatus {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(
                            migrationStatusTitle(migrationStatus),
                            systemImage: migrationStatusSystemImage(migrationStatus)
                        )
                        .font(.headline)

                        Spacer()

                        Text(migrationStatus.fractionCompleted, format: .percent.precision(.fractionLength(0)))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: migrationStatus.fractionCompleted, total: 1)
                        .progressViewStyle(.linear)
                }
                .padding(.vertical, 2)

                LabeledContent("Phases") {
                    Text("\(migrationStatus.completedPhaseCount) of \(migrationStatus.totalPhaseCount)")
                        .monospacedDigit()
                }

                LabeledContent("Items Examined") {
                    Text("\(migrationStatus.scannedItemCount)")
                        .monospacedDigit()
                }

                if migrationStatus.failedItemCount > 0 {
                    LabeledContent("Failures") {
                        Text("\(migrationStatus.failedItemCount)")
                            .monospacedDigit()
                            .foregroundStyle(.red)
                    }
                }

                if let lastMigrationAt = migrationStatus.lastMigrationAt {
                    LabeledContent("Last Run") {
                        Text(lastMigrationAt, format: .dateTime)
                            .multilineTextAlignment(.trailing)
                    }
                }

                ForEach(migrationStatus.phases) { phase in
                    HStack(spacing: 10) {
                        Image(systemName: phase.isComplete ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(phase.isComplete ? Color.green : Color.secondary)

                        Text(phase.title)

                        Spacer()

                        if phase.activeDestinationCount > 0 || phase.isComplete {
                            Text("\(phase.activeDestinationCount) active")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if phase.failedCount > 0 {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .accessibilityLabel("\(phase.failedCount) migration failures")
                        }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Waiting for migration stores…")
                        .foregroundStyle(.secondary)
                }

                if let error = modelContainerManager.cacheInitializationError
                    ?? modelContainerManager.userStateInitializationError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Database Migration")
        } footer: {
            Text("Checkpoints recorded by the one-time library migration. The frozen SharedDatabase backup is only ever read.")
        }
    }

    private func migrationStatusTitle(_ status: StoreSplitMigrationStatus) -> String {
        if status.isRunning {
            if status.completedPhaseCount == status.totalPhaseCount {
                return "Checking for New iCloud Data"
            }
            return "Migration in Progress"
        }
        if status.isComplete {
            return "Migration Complete"
        }
        if status.failedItemCount > 0, status.completedPhaseCount == status.totalPhaseCount {
            return "Migration Completed with Issues"
        }
        if status.completedPhaseCount > 0 {
            return "Migration Partially Complete"
        }
        return "Migration Not Started"
    }

    private func migrationStatusSystemImage(_ status: StoreSplitMigrationStatus) -> String {
        if status.isRunning {
            return "arrow.triangle.2.circlepath"
        }
        if status.isComplete {
            return "checkmark.circle.fill"
        }
        if status.failedItemCount > 0 {
            return "exclamationmark.triangle.fill"
        }
        return "clock"
    }

#endif

    private func overviewSection(_ report: StorageUsageReport) -> some View {
        Section("Overview") {
            LabeledContent("Total Used") {
                Text(report.totalStorageBytes.formattedAsStorage)
                    .monospacedDigit()
            }

            LabeledContent("Database") {
                Text(report.databaseBytes.formattedAsStorage)
                    .monospacedDigit()
            }

            LabeledContent("Files") {
                Text(report.fileBytes.formattedAsStorage)
                    .monospacedDigit()
            }

            LabeledContent("Stored Files") {
                Text("\(report.uniqueFileCount)")
                    .monospacedDigit()
            }

            if report.unattributedFileBytes > 0 {
                LabeledContent("Unattributed Files") {
                    Text(report.unattributedFileBytes.formattedAsStorage)
                        .monospacedDigit()
                }
            }

            Text("The database total uses the real SQLite files on disk. The podcast and data-type breakdowns below estimate each record's share and scale that estimate to the actual database size.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func storageInventorySection(_ report: StorageUsageReport) -> some View {
        Section("Local Inventory") {
            LabeledContent("Unique Files") {
                Text("\(report.uniqueFileCount)")
                    .monospacedDigit()
            }

            LabeledContent("Unique File Storage") {
                Text(report.uniqueFileBytes.formattedAsStorage)
                    .monospacedDigit()
            }

            ForEach(report.fileKindBreakdown) { usage in
                HStack {
                    Label(usage.kind.title, systemImage: usage.kind.systemImage)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(usage.bytes.formattedAsStorage)
                            .monospacedDigit()
                        Text("\(usage.fileCount) files")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text("Counts use unique standardized file paths. Media, transcripts, artwork, cache, and other files remain device-local and are not synchronized.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func storageBudgetSection(_ report: StorageUsageReport) -> some View {
        Section {
            Toggle("Use a device-local budget", isOn: $localBudgetEnabled)

            if localBudgetEnabled {
                Stepper(value: $localBudgetGigabytes, in: 1...1000) {
                    LabeledContent("Budget") {
                        Text(Measurement(value: Double(localBudgetGigabytes), unit: UnitInformationStorage.gigabytes), format: .measurement(width: .abbreviated, usage: .asProvided))
                            .monospacedDigit()
                    }
                }

                if report.totalStorageBytes > localBudgetBytes {
                    Text("This device is \((report.totalStorageBytes - localBudgetBytes).formattedAsStorage) over budget. A preview can show which unprotected files are eligible for cleanup.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("The current report is within this device-local budget.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                Task { await loadCleanupPreview() }
            } label: {
                if isLoadingCleanupPreview {
                    Label("Preparing cleanup preview…", systemImage: "arrow.triangle.2.circlepath")
                } else {
                    Label("Preview Safe Cleanup", systemImage: "checkmark.shield")
                }
            }
            .disabled(isLoadingCleanupPreview || isDeleting)

            if let cleanupPreview {
                LabeledContent("Eligible Files") {
                    Text(verbatim: "\(cleanupPreview.candidateFileCount) (\(cleanupPreview.candidateBytes.formattedAsStorage))")
                        .monospacedDigit()
                }
                LabeledContent("Protected Files") {
                    Text(verbatim: "\(cleanupPreview.protectedFileCount) (\(cleanupPreview.protectedBytes.formattedAsStorage))")
                        .monospacedDigit()
                }
                if cleanupPreview.budgetBytes != nil {
                    Text(cleanupPreview.overBudgetBytes == 0
                        ? "The report is within the \(cleanupPreview.budgetBytes?.formattedAsStorage ?? "device") budget."
                        : cleanupPreview.canMeetBudgetWithCandidates
                            ? "Up to \(cleanupPreview.overBudgetBytes.formattedAsStorage) could be reclaimed while keeping protected files."
                            : "The budget cannot be met from eligible files alone; protected storage remains in use.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let cleanupPreviewMessage {
                Text(cleanupPreviewMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Local Storage Budget")
        } footer: {
            Text("The budget is stored only on this device. Preview never deletes files; deletion rechecks playback and retention protection after you confirm an existing cleanup action.")
        }
    }

    private var localBudgetBytes: Int64 {
        Int64(localBudgetGigabytes) * 1_000_000_000
    }

    private func databaseArtifactsSection(_ report: StorageUsageReport) -> some View {
        Section("Database Files") {
            ForEach(report.databaseArtifacts) { artifact in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(artifact.name)
                            .font(.body.monospaced())
                            .lineLimit(1)

                        Spacer()

                        Text(artifact.size.formattedAsStorage)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Text(artifact.url.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func databaseBreakdownSection(_ report: StorageUsageReport) -> some View {
        Section {
            ForEach(report.databaseBreakdown) { usage in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(usage.category.title)
                        Text("\(usage.count) items")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text(usage.bytes.formattedAsStorage)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Database Breakdown")
        } footer: {
            if report.unattributedDatabaseBytes > 0 {
                Text("\(report.unattributedDatabaseBytes.formattedAsStorage) is shared metadata or SQLite overhead that can’t be tied to a single podcast.")
            }
        }
    }

    private func podcastsSection(_ report: StorageUsageReport) -> some View {
        Section("By Podcast") {
            if report.podcasts.isEmpty {
                ContentUnavailableView(
                    "No Podcast Storage Yet",
                    systemImage: "dot.radiowaves.left.and.right",
                    description: Text("Podcast-attributed storage will appear here once content is stored locally.")
                )
            } else {
                ForEach(report.podcasts) { usage in
                    NavigationLink {
                        PodcastStorageDetailView(
                            usage: usage,
                            files: report.files.filter { $0.podcastID == usage.id }
                        )
                    } label: {
                        PodcastStorageRow(usage: usage)
                    }
                }
            }
        }
    }

    private func fileActionsSection(_ report: StorageUsageReport) -> some View {
        let outsideUpNextFiles = filesOutsideUpNext(report)

        return Section("File Cleanup") {
            if report.files.isEmpty {
                ContentUnavailableView(
                    "No Stored Files",
                    systemImage: "trash.slash",
                    description: Text("Downloaded audio and cache files will appear here when they exist.")
                )
            } else {
                if outsideUpNextFiles.isEmpty == false {
                    Button(role: .destructive) {
                        presentedAlert = .deletion(
                            .outsideUpNext(
                                fileCount: outsideUpNextFiles.count,
                                bytes: outsideUpNextFiles.totalBytes
                            )
                        )
                    } label: {
                        Label("Delete Unprotected Files", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    .disabled(isDeleting)
                }

                Button(role: .destructive) {
                    presentedAlert = .deletion(.allFiles)
                } label: {
                    Label("Delete All Stored Files", systemImage: "trash")
                }
                .disabled(isDeleting)

                if report.upNextProtectedFileCount > 0 {
                    Text("\(report.upNextProtectedFileCount) files (\(report.upNextProtectedFileBytes.formattedAsStorage)) are currently protected because their episodes are in Up Next.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if report.archiveRetentionProtectedFileCount > 0 {
                    Text("\(report.archiveRetentionProtectedFileCount) files (\(report.archiveRetentionProtectedFileBytes.formattedAsStorage)) are currently protected by archive retention settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if outsideUpNextFiles.isEmpty == false {
                    Text("\(outsideUpNextFiles.count) files (\(outsideUpNextFiles.totalBytes.formattedAsStorage)) can be removed without deleting downloads needed for Up Next or archived episodes still inside their retention window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Delete Unprotected Files removes downloaded episodes only. Delete All Stored Files also removes covers and other cached files. Both keep your subscriptions and playback history.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func fileSections(_ report: StorageUsageReport) -> some View {
        if report.files.isEmpty == false {
            ForEach(StorageFileRoot.allCases) { root in
                let rootFiles = report.files.filter { $0.root == root }

                if rootFiles.isEmpty == false {
                    Section {
                        ForEach(rootFiles) { file in
                            StorageFileRow(
                                file: file,
                                isProtectedByUpNext: isProtectedByUpNext(file, report: report)
                            )
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        presentedAlert = .deletion(.file(file))
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    } header: {
                        HStack {
                            Label(root.title, systemImage: root.systemImage)
                            Spacer()
                            Text(rootFiles.totalBytes.formattedAsStorage)
                                .foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("\(rootFiles.count) files")
                    }
                }
            }
        }
    }

    private func reload() async {
        guard isLoading == false else { return }
        isLoading = true
        loadingProgress = 0.03
        loadingMessage = String(localized: "Preparing storage scan…")
        defer {
            isLoading = false
            loadingProgress = 0
        }

        do {
            report = try await StorageManagementService(modelContainer: modelContainer).makeReport { progress in
                await MainActor.run {
                    loadingProgress = progress.fractionCompleted
                    loadingMessage = progress.message
                }
            }
#if DEBUG
            refreshMigrationStatus()
#endif
        } catch {
            presentedAlert = .error(error.localizedDescription)
        }
    }

    private func loadCleanupPreview() async {
        isLoadingCleanupPreview = true
        cleanupPreviewMessage = nil
        defer { isLoadingCleanupPreview = false }

        let budgetBytes: Int64? = localBudgetEnabled
            ? Int64(localBudgetGigabytes) * 1_000_000_000
            : nil
        do {
            cleanupPreview = try await StorageManagementService(modelContainer: modelContainer)
                .makeCleanupPreview(budgetBytes: budgetBytes)
        } catch {
            cleanupPreview = nil
            cleanupPreviewMessage = String(localized: "Cleanup preview is unavailable. Refresh storage and try again.")
        }
    }

#if DEBUG
    private func refreshMigrationStatus() {
        migrationStatus = modelContainerManager.storeSplitMigrationStatus()
    }
#endif

    private func performDeletion(_ deletion: PendingDeletion) async {
        isDeleting = true
        defer {
            isDeleting = false
        }

        do {
            switch deletion {
            case .file(let file):
                await StorageManagementService(modelContainer: modelContainer).delete(file: file)
            case .outsideUpNext:
                _ = try await StorageManagementService(modelContainer: modelContainer).deleteFilesOutsideUpNext()
            case .allFiles:
                await StorageManagementService(modelContainer: modelContainer).deleteAll(files: report?.files ?? [])
            }

            await reload()
        } catch {
            presentedAlert = .error(error.localizedDescription)
        }
    }

    private func filesOutsideUpNext(_ report: StorageUsageReport?) -> [StorageFileEntry] {
        guard let report else { return [] }

        return StorageManagementService.filesOutsideUpNext(in: report)
    }

    private func isProtectedByUpNext(_ file: StorageFileEntry, report: StorageUsageReport) -> Bool {
        StorageManagementService.isProtectedByUpNext(file, in: report)
    }
}

private struct PodcastStorageRow: View {
    let usage: PodcastStorageUsage

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text(usage.podcastTitle)
                    .lineLimit(2)

                Text(metadataLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                Text(usage.totalBytes.formattedAsStorage)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                if usage.fileBytes > 0 {
                    Text("Files \(usage.fileBytes.formattedAsStorage)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var metadataLine: String {
        var parts = [
            String(localized: "\(usage.episodeCount) episodes")
        ]

        if usage.transcriptLineCount > 0 {
            parts.append(String(localized: "\(usage.transcriptLineCount) transcript lines"))
        }

        if usage.chapterCount > 0 {
            parts.append(String(localized: "\(usage.chapterCount) chapters"))
        }

        if usage.bookmarkCount > 0 {
            parts.append(String(localized: "\(usage.bookmarkCount) bookmarks"))
        }

        if usage.transcriptionRecordCount > 0 {
            parts.append(String(localized: "\(usage.transcriptionRecordCount) transcription records"))
        }

        return parts.joined(separator: " • ")
    }
}

private struct StorageFileRow: View {
    let file: StorageFileEntry
    var isProtectedByUpNext: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(file.displayName)
                    .lineLimit(1)

                if isProtectedByUpNext {
                    Text("Up Next")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.tint.opacity(0.15), in: Capsule())
                        .foregroundStyle(.tint)
                }

                Spacer()

                Text(file.size.formattedAsStorage)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let podcastTitle = file.podcastTitle {
                Text(file.episodeTitle.map { "\(podcastTitle) • \($0)" } ?? podcastTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Text(file.relativePath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }
}

private struct PodcastStorageDetailView: View {
    let usage: PodcastStorageUsage
    let files: [StorageFileEntry]

    var body: some View {
        List {
            Section("Overview") {
                LabeledContent("Total") {
                    Text(usage.totalBytes.formattedAsStorage)
                        .monospacedDigit()
                }

                LabeledContent("Database Estimate") {
                    Text(usage.estimatedDatabaseBytes.formattedAsStorage)
                        .monospacedDigit()
                }

                LabeledContent("Stored Files") {
                    Text(usage.fileBytes.formattedAsStorage)
                        .monospacedDigit()
                }

                if usage.fileCount > 0 {
                    LabeledContent("File Count") {
                        Text("\(usage.fileCount)")
                            .monospacedDigit()
                    }
                }
            }

            if usage.typeBreakdown.isEmpty == false {
                Section("Database Estimate by Type") {
                    ForEach(usage.typeBreakdown) { type in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(type.category.title)
                                Text("\(type.count) items")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Text(type.bytes.formattedAsStorage)
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("Counts") {
                LabeledContent("Episodes") {
                    Text("\(usage.episodeCount)")
                        .monospacedDigit()
                }
                LabeledContent("Transcript Lines") {
                    Text("\(usage.transcriptLineCount)")
                        .monospacedDigit()
                }
                LabeledContent("Chapters") {
                    Text("\(usage.chapterCount)")
                        .monospacedDigit()
                }
                LabeledContent("Bookmarks") {
                    Text("\(usage.bookmarkCount)")
                        .monospacedDigit()
                }
                if usage.transcriptionRecordCount > 0 {
                    LabeledContent("Transcription Records") {
                        Text("\(usage.transcriptionRecordCount)")
                            .monospacedDigit()
                    }
                }
            }

            Section("Stored Files") {
                if files.isEmpty {
                    ContentUnavailableView(
                        "No Files for This Podcast",
                        systemImage: "waveform.badge.minus",
                        description: Text("This podcast currently has no standalone files stored outside the database.")
                    )
                } else {
                    ForEach(files) { file in
                        StorageFileRow(file: file)
                    }
                }
            }
        }
        .navigationTitle(usage.podcastTitle)
    }
}

private enum PendingDeletion: Identifiable {
    case file(StorageFileEntry)
    case outsideUpNext(fileCount: Int, bytes: Int64)
    case allFiles

    var id: String {
        switch self {
        case .file(let file):
            "file:\(file.id)"
        case .outsideUpNext:
            "outsideUpNext"
        case .allFiles:
            "allFiles"
        }
    }

    var title: String {
        switch self {
        case .file(let file):
            String(localized: "Delete \(file.displayName)?")
        case .outsideUpNext:
            String(localized: "Delete unprotected files?")
        case .allFiles:
            String(localized: "Delete all stored files?")
        }
    }

    var message: String {
        switch self {
        case .file:
            String(localized: "This removes the selected file from local storage.")
        case .outsideUpNext(let fileCount, let bytes):
            String(localized: "This removes \(fileCount) files (\(bytes.formattedAsStorage)) while keeping files for episodes that are still in Up Next or still protected by archive retention.")
        case .allFiles:
            String(localized: "This removes all listed files from local storage but keeps the database.")
        }
    }
}

private enum StorageAlert: Identifiable {
    case deletion(PendingDeletion)
    case error(String)

    var id: String {
        switch self {
        case .deletion(let deletion):
            "deletion:\(deletion.id)"
        case .error(let message):
            "error:\(message)"
        }
    }
}

private extension Int64 {
    var formattedAsStorage: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}

private extension Array where Element == StorageFileEntry {
    var totalBytes: Int64 {
        reduce(into: Int64(0)) { partialResult, entry in
            partialResult += entry.size
        }
    }
}

#Preview {
    NavigationStack {
        StorageManagementView(modelContainer: ModelContainerManager.shared.container)
    }
}
