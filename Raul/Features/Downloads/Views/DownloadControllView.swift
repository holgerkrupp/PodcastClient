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

struct DownloadControllView: View {
    @Environment(DownloadedFilesManager.self) var fileManager

    @State var episode: Episode
    var showDelete: Bool = true
    var showsLabels: Bool = false
    /// List rows historically hide the completed state. Detail/discovery
    /// controls opt in so the same compact control remains stable after the
    /// transient episode has been materialized.
    var showsCompletedState: Bool = false

    var body: some View {
        let downloadedFiles = fileManager.downloadedFiles
        let isDownloaded = isDownloaded(downloadedFiles: downloadedFiles)
        // Keyed shared state: no per-row DownloadManager lookup or
        // notification subscriptions (#498).
        let presentation = episode.url.map { EpisodeDownloadPresentationStore.shared.entry(for: $0) }

        Group {
            if episode.source == .sideLoaded {
                EmptyView()
            } else if isDownloaded {
                if showDelete {
                    downloadedMenu
                } else if showsCompletedState {
                    completedStatus
                }
            } else if presentation?.isStarting == true {
                startingStatus
            } else if let item = presentation?.item,
                      item.isDownloading || item.isPaused || item.isStalled || item.errorMessage != nil {
                DownloadProgressView(item: item, episode: episode)
            } else if episode.url != nil {
                downloadButton
            }
        }
    }

    private var downloadButton: some View {
        Button {
            EpisodeDownloadPresentationStore.shared.startDownload(for: episode)
        } label: {
            Label("Download", systemImage: "arrow.down")
                .labelStyle(AnyEpisodeDownloadLabelStyle(showsTitle: showsLabels))
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
        .buttonStyle(.glass(.clear))
        .buttonBorderShape(.circle)
        .contentShape(Circle())
        .accessibilityLabel("Download episode")
        .accessibilityHint("Downloads this episode for offline playback")
    }

    private var startingStatus: some View {
        Button(action: {}) {
            ProgressView()
                .controlSize(.small)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
        .buttonStyle(.glass(.clear))
        .buttonBorderShape(.circle)
        .disabled(true)
        .accessibilityLabel("Starting download")
    }

    private var completedStatus: some View {
        Button(action: {}) {
            Label("Downloaded", systemImage: "checkmark")
                .labelStyle(.iconOnly)
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
        .buttonStyle(.glass(.clear))
        .buttonBorderShape(.circle)
        .disabled(true)
        .accessibilityLabel("Downloaded")
        .accessibilityValue("Available offline")
    }

    private var downloadedMenu: some View {
        Menu {
            Button("Remove Download", systemImage: "trash", role: .destructive) {
                deleteDownload()
            }
        } label: {
            Label("Downloaded", systemImage: "checkmark")
                .labelStyle(.iconOnly)
                .symbolRenderingMode(.hierarchical)
                .esaForeground(.control)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
        .buttonStyle(.glass(.clear))
        .buttonBorderShape(.circle)
        .contentShape(Circle())
        .accessibilityLabel("Downloaded")
        .accessibilityHint("Shows actions for this downloaded episode")
    }

    private func deleteDownload() {
        Task {
            if let container = episode.modelContext?.container {
                await EpisodeActor(modelContainer: container).deleteFile(episodeURL: episode.url)
            }
        }
    }

    private func isDownloaded(downloadedFiles: Set<URL>) -> Bool {
        guard episode.source != .sideLoaded else { return true }
        guard let localFile = episode.localFile?.standardizedFileURL else { return false }
        return downloadedFiles.contains(localFile) || episode.metaData?.calculatedIsAvailableLocally == true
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

    private var store: EpisodeDownloadPresentationStore { .shared }

    var body: some View {
        if let error = item.errorMessage {
            retryMenu(
                label: "Download failed",
                systemImage: "exclamationmark.triangle.fill",
                accessibilityValue: error
            )
        } else if item.isStalled {
            retryMenu(
                label: "Download stalled",
                systemImage: "exclamationmark.triangle.fill",
                accessibilityValue: "No progress. Retry available."
            )
        } else if !item.isFinished {
            Menu {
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
            } label: {
                progressIndicator
            }
            .buttonStyle(.glass(.clear))
            .buttonBorderShape(.circle)
            .contentShape(Circle())
            .accessibilityLabel(item.isPaused ? "Download paused" : "Downloading episode")
            .accessibilityValue(progressValue)
            .accessibilityHint(item.isPaused
                ? "Opens actions to resume or cancel the download"
                : "Opens actions to pause or cancel the download")
        }
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if let totalBytes = item.totalBytes, totalBytes > 0 {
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

    private func retryMenu(
        label: String,
        systemImage: String,
        accessibilityValue: String
    ) -> some View {
        Menu {
            Button("Retry", systemImage: "arrow.clockwise") {
                store.retryDownload(for: episode)
            }
        } label: {
            Label(label, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .foregroundStyle(.orange)
                .frame(width: EpisodeCompactActionMetrics.diameter,
                       height: EpisodeCompactActionMetrics.diameter)
        }
        .buttonStyle(.glass(.clear))
        .buttonBorderShape(.circle)
        .contentShape(Circle())
        .accessibilityLabel(label)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Opens the retry action")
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

    DownloadControllView(episode: episode)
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
    ))
        .padding()
}
