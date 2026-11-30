//
//  DownloadControllView.swift
//  Raul
//
//  Created by Holger Krupp on 09.04.25.
//

import SwiftUI

enum EpisodeCompactActionMetrics {
    static let diameter: CGFloat = 44
}

enum EpisodeDownloadPresentationMode {
    case rowInline
    case detailAction
    case browseAction

    var usesInlineProgress: Bool {
        self == .rowInline
    }
}

struct DownloadControllView: View {
    @Environment(DownloadedFilesManager.self) var fileManager

    @State var episode: Episode
    var showDelete: Bool = true
    var showsLabels: Bool = false
    let presentation: EpisodeDownloadPresentationMode
    /// List rows historically hide the completed state. Detail/discovery
    /// controls opt in so the same compact control remains stable after the
    /// transient episode has been materialized.
    var showsCompletedState: Bool = false

    private var usesInlinePresentation: Bool { presentation.usesInlineProgress }

    var body: some View {
        if usesInlinePresentation {
            control.controlSize(.small)
        } else {
            control
        }
    }

    @ViewBuilder
    private var control: some View {
        let downloadedFiles = fileManager.downloadedFiles
        // Keyed shared state: no per-row DownloadManager lookup or
        // notification subscriptions (#498).
        let downloadEntry = episode.url.map { EpisodeDownloadPresentationStore.shared.entry(for: $0) }
        let removalCompleted = downloadEntry?.removalOutcome == .removed
            || downloadEntry?.removalOutcome == .alreadyMissing
        let isDownloaded = isDownloaded(downloadedFiles: downloadedFiles) && !removalCompleted

        Group {
            if episode.source == .sideLoaded {
                EmptyView()
            } else if downloadEntry?.isRemoving == true {
                removingStatus
            } else if downloadEntry?.removalOutcome == .failed {
                removalFailureStatus
            } else if isDownloaded {
                if showDelete {
                    downloadedButton
                } else if showsCompletedState {
                    completedStatus
                }
            } else if downloadEntry?.isStarting == true {
                startingStatus
            } else if let item = downloadEntry?.item {
                // The child observes the item's published flags and bytes, even
                // while a newly queued transfer has not started writing yet.
                DownloadProgressView(item: item, episode: episode, presentation: presentation)
            } else if episode.url != nil {
                downloadButton
            }
        }
    }

    private var downloadButton: some View {
        Button {
            EpisodeDownloadPresentationStore.shared.startDownload(for: episode)
        } label: {
            Label("Download", systemImage: "arrow.down.circle")
                .labelStyle(AnyEpisodeDownloadLabelStyle(showsTitle: showsLabels))
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .actionControlContent(presentation: presentation)
        }
        .buttonStyle(.glass(.clear))
        .detailCapsule(presentation: presentation)
        .accessibilityLabel("Download episode")
        .accessibilityHint("Downloads this episode for offline playback")
    }

    private var startingStatus: some View {
        Button(action: {}) {
            ProgressView()
                .controlSize(.small)
                .actionControlContent(presentation: presentation)
        }
        .buttonStyle(.glass(.clear))
        .detailCapsule(presentation: presentation)
        .disabled(true)
        .accessibilityLabel("Starting download")
    }

    @ViewBuilder
    private var removingStatus: some View {
        if presentation == .detailAction {
            Button(action: {}) {
                ProgressView()
                    .controlSize(.small)
                    .actionControlContent(presentation: presentation)
            }
            .buttonStyle(.glass(.clear))
            .detailCapsule(presentation: presentation)
            .disabled(true)
            .accessibilityLabel("Removing download")
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
                .accessibilityLabel("Removing download")
        }
    }

    private var completedStatus: some View {
        Button(action: {}) {
            Label("Downloaded", systemImage: "checkmark")
                .labelStyle(.iconOnly)
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .actionControlContent(presentation: presentation)
        }
        .buttonStyle(.glass(.clear))
        .detailCapsule(presentation: presentation)
        .disabled(true)
        .accessibilityLabel("Downloaded")
        .accessibilityValue("Available offline")
    }

    private var downloadedButton: some View {
        Button {
            EpisodeDownloadPresentationStore.shared.removeDownload(for: episode)
        } label: {
            Label("Remove download", systemImage: "trash")
                .labelStyle(.iconOnly)
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .actionControlContent(presentation: presentation)
        }
        .buttonStyle(.glass(.clear))
        .detailCapsule(presentation: presentation)
        .accessibilityLabel("Remove download")
        .accessibilityHint(removalHint)
    }

    private var removalFailureStatus: some View {
        Button {
            EpisodeDownloadPresentationStore.shared.removeDownload(for: episode)
        } label: {
            Label("Retry removing download", systemImage: "exclamationmark.triangle.fill")
                .labelStyle(.iconOnly)
                .foregroundStyle(.orange)
                .actionControlContent(presentation: presentation)
        }
        .buttonStyle(.glass(.clear))
        .detailCapsule(presentation: presentation)
        .accessibilityLabel("Remove download failed")
        .accessibilityHint("Tries removing the downloaded media again")
    }

    private var removalHint: String {
        guard let url = episode.url else {
            return "Removes only this episode's downloaded media from this device"
        }
        switch EpisodeDownloadPresentationStore.shared.entry(for: url).removalOutcome {
        case .activePlayback:
            return "Stop playback before removing this download"
        case .protectedImported:
            return "Imported media is protected"
        case .failed:
            return "Removing the download failed"
        default:
            return "Removes only this episode's downloaded media from this device"
        }
    }

    private func isDownloaded(downloadedFiles: Set<URL>) -> Bool {
        guard episode.source != .sideLoaded else { return true }
        guard let localFile = episode.localFile?.standardizedFileURL else { return false }
        return downloadedFiles.contains(localFile)
    }
}

private extension View {
    @ViewBuilder
    func actionControlContent(presentation: EpisodeDownloadPresentationMode) -> some View {
        if presentation == .rowInline {
            self
        } else if presentation == .detailAction {
            self
                .font(.headline.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(minWidth: 52, minHeight: EpisodeCompactActionMetrics.diameter)
        } else {
            self
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
    }

    @ViewBuilder
    func detailCapsule(presentation: EpisodeDownloadPresentationMode) -> some View {
        if presentation == .detailAction {
            self.buttonBorderShape(.capsule)
        } else {
            self
        }
    }
}

private struct AnyEpisodeDownloadLabelStyle: LabelStyle {
    let showsTitle: Bool

    func makeBody(configuration: Configuration) -> some View {
        if showsTitle {
            HStack(spacing: 6) {
                configuration.icon
                configuration.title
            }
        } else {
            configuration.icon
        }
    }
}

struct DownloadProgressView: View {
    @ObservedObject var item: DownloadItem
    var episode: Episode
    var presentation: EpisodeDownloadPresentationMode

    private var store: EpisodeDownloadPresentationStore { .shared }

    var body: some View {
        if presentation == .rowInline {
            inlineProgress
        } else if let error = item.errorMessage {
            retryButton(
                label: "Download failed",
                systemImage: "arrow.clockwise.circle",
                accessibilityValue: error
            )
        } else if item.isStalled {
            retryButton(
                label: "Download stalled",
                systemImage: "arrow.clockwise.circle",
                accessibilityValue: "No progress. Retry available."
            )
        } else if !item.isFinished {
            Button {
                if item.isPaused {
                    store.resumeDownload(for: episode)
                } else if item.isDownloading {
                    store.cancelDownload(for: item.url)
                }
            } label: {
                progressIndicator
            }
            .buttonStyle(.glass(.clear))
            .detailCapsule(presentation: presentation)
            .accessibilityLabel(item.isPaused ? "Download paused" : "Downloading episode")
            .accessibilityValue(progressValue)
            .accessibilityHint(item.isPaused
                ? "Resumes this download; more actions are available in the context menu"
                : "Stops this download; more actions are available in the context menu")
            .contextMenu {
                if item.isPaused {
                    Button("Resume", systemImage: "play.fill") {
                        store.resumeDownload(for: episode)
                    }
                } else if item.isDownloading {
                    Button("Pause", systemImage: "pause.fill") {
                        store.pauseDownload(for: item.url)
                    }
                }
                Button("Cancel", systemImage: "xmark", role: .destructive) {
                    store.cancelDownload(for: item.url)
                }
            }
        }
    }

    /// Restore the pre-November 29 row presentation without bringing back
    /// per-row download models or observers outside the active transfer.
    @ViewBuilder
    private var inlineProgress: some View {
        if !item.isFinished {
            VStack(alignment: .leading, spacing: 4) {
                if item.errorMessage != nil {
                    Text("Download failed")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityValue(item.errorMessage ?? "")
                } else if item.isStalled {
                    Text("Download stalled")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if let totalBytes = item.totalBytes, totalBytes > 0 {
                    ProgressView(value: item.progress)
                        .progressViewStyle(.linear)
                        .tint(.accent)
                        .accessibilityLabel("Download progress")
                        .accessibilityValue(progressValue)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(item.isDownloading ? "Downloading episode" : "Waiting for download")
                }

                HStack(spacing: 8) {
                    Text(progressValue)
                        .font(.caption2)
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer(minLength: 0)

                    if item.errorMessage != nil || item.isStalled {
                        Button {
                            store.retryDownload(for: episode)
                        } label: {
                            Label("Retry download", systemImage: "arrow.clockwise.circle")
                        }
                    } else if item.isPaused {
                        Button {
                            store.resumeDownload(for: episode)
                        } label: {
                            Label("Resume download", systemImage: "play.circle")
                        }
                    } else if item.isDownloading {
                        Button {
                            store.pauseDownload(for: item.url)
                        } label: {
                            Label("Pause download", systemImage: "pause.circle")
                        }
                    }

                    Button(role: .destructive) {
                        store.cancelDownload(for: item.url)
                    } label: {
                        Label("Cancel download", systemImage: "xmark.circle")
                            .foregroundStyle(.red)
                    }
                    .accessibilityHint("Stops this transfer")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if presentation == .detailAction {
            if let totalBytes = item.totalBytes, totalBytes > 0 {
                ProgressView(value: item.progress)
                    .progressViewStyle(CircularProgressViewStyle())
                    .tint(.accent)
                    .frame(width: 22, height: 22)
                    .actionControlContent(presentation: presentation)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .actionControlContent(presentation: presentation)
            }
        } else if let totalBytes = item.totalBytes, totalBytes > 0 {
            ProgressView(value: item.progress)
                .progressViewStyle(CircularProgressViewStyle())
                .tint(.accent)
                .frame(width: 26, height: 26)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
    }

    private var progressValue: String {
        if let totalBytes = item.totalBytes, totalBytes > 0 {
            return item.progress.formatted(.percent.precision(.fractionLength(0)))
        }
        return item.downloadedBytes.formatted(.byteCount(style: .file))
    }

    private func retryButton(
        label: String,
        systemImage: String,
        accessibilityValue: String
    ) -> some View {
        Button {
            store.retryDownload(for: episode)
        } label: {
            Label(label, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .foregroundStyle(.orange)
                .actionControlContent(presentation: presentation)
        }
        .buttonStyle(.glass(.clear))
        .detailCapsule(presentation: presentation)
        .accessibilityLabel(label)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Retries this download")
    }
}

#Preview {
    let episode = Episode(
        title: "Preview Episode",
        publishDate: Date(),
        url: URL(string: "https://example.com/preview-episode.mp3")!,
        duration: 1_800,
        author: "Preview Author"
    )

    DownloadControllView(episode: episode, presentation: .rowInline)
        .padding()
        .environment(DownloadedFilesManager(folder: FileManager.default.temporaryDirectory))
}

#Preview("Partial Download") {
    let item = DownloadItem(url: URL(string: "https://example.com/preview-episode.mp3")!)
    item.isDownloading = true
    item.update(bytesWritten: 36, totalBytes: 100)

    return DownloadProgressView(item: item, episode: Episode(
        title: "Preview Episode", publishDate: .now,
        url: URL(string: "https://example.com/preview-episode.mp3")!,
        duration: 1_800, author: "Preview Author"
    ), presentation: .detailAction)
        .padding()
}
