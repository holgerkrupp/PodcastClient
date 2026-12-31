//
//  ChapterListView.swift
//  PodcastClient
//
//  Created by Holger Krupp on 23.01.24.
//

import SwiftUI
import SwiftData

enum ChapterDisplaySelection: String, CaseIterable, Identifiable {
    case automatic
    case mp3
    case mp4
    case podlove
    case ai
    case extracted
    case transcriptGap

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic:
            String(localized: "Automatic")
        case .mp3:
            "MP3"
        case .mp4:
            "MP4"
        case .podlove:
            "Podlove"
        case .ai:
            String(localized: "AI")
        case .extracted:
            String(localized: "Extracted")
        case .transcriptGap:
            String(localized: "Transcript gaps")
        }
    }

    var markerType: MarkerType? {
        switch self {
        case .automatic:
            nil
        case .mp3:
            .mp3
        case .mp4:
            .mp4
        case .podlove:
            .podlove
        case .ai:
            .ai
        case .extracted:
            .extracted
        case .transcriptGap:
            .transcriptGap
        }
    }
}

private enum ChapterListTab: String, CaseIterable, Identifiable {
    case chapters
    case soundbites

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chapters:
            String(localized: "Chapters")
        case .soundbites:
            String(localized: "Soundbites")
        }
    }
}

private extension View {
    func chapterRowPadding(isReadingPane: Bool) -> some View {
#if os(macOS)
        let linePadding: CGFloat = 9
#else
        // The touch rows bring their own height.
        let linePadding: CGFloat = 2
#endif
        return padding(.horizontal, isReadingPane ? 20 : 16)
            .padding(.vertical, isReadingPane ? linePadding : 16)
    }
}

struct ChapterListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isReadingPane) private var isReadingPane
    var player = Player.shared

    @Bindable var episode: Episode
    var showsTitle = true
    var markersOverride: [Marker]? = nil
    @State private var selectedTab: ChapterListTab = .chapters
    @State private var includeDetectedAdvertisements = false
    @State private var chapterDataRevision = 0

#if DEBUG
    @AppStorage("ChapterListView.debugChapterSource") private var debugChapterSourceRaw = ChapterDisplaySelection.automatic.rawValue
#endif

    private var selectedChapterSource: ChapterDisplaySelection {
#if DEBUG
        ChapterDisplaySelection(rawValue: debugChapterSourceRaw) ?? .automatic
#else
        .automatic
#endif
    }

    private var chapterTimeline: [ChapterTimelineSegment] {
        episode.chapterTimelineForDisplay(
            from: markersOverride ?? episode.chapters ?? [],
            preferredType: selectedChapterSource.markerType,
            includeDetectedAdvertisements: includeDetectedAdvertisements,
            requireCurrentVariantForDetectedAdvertisements: true
        )
    }

    private var sortedChapters: [Marker] {
        guard let markersOverride else {
            return episode.chaptersForDisplay(preferredType: selectedChapterSource.markerType)
        }

        return episode.chaptersForDisplay(
            from: markersOverride,
            preferredType: selectedChapterSource.markerType
        )
    }

    private var sortedSoundbites: [Marker] {
        guard let markersOverride else { return episode.soundbitesForDisplay }
        return markersOverride
            .filter { $0.type == .soundbite }
            .sorted { ($0.start ?? 0) < ($1.start ?? 0) }
    }

    private var displayedMarkers: [Marker] {
        switch selectedTab {
        case .chapters:
            sortedChapters
        case .soundbites:
            sortedSoundbites
        }
    }

    private var hasSoundbites: Bool {
        sortedSoundbites.isEmpty == false
    }

    private var displayedPlayPosition: Double? {
        if player.currentEpisodeURL == episode.url {
            return player.playPosition
        }

        guard episode.hasPlaybackHistory else { return nil }
        return episode.metaData?.playPosition
    }

    private func displayedChapterRows() -> [ChapterRowLayout] {
        ChapterRowLayout.rows(
            markers: displayedMarkers,
            playPosition: displayedPlayPosition,
            hasPlaybackHistory: episode.hasPlaybackHistory,
            episodeDuration: episode.duration
        )
    }

    private func displayedTimelineRows() -> [ChapterTimelineRowLayout] {
        ChapterTimelineRowLayout.rows(
            segments: chapterTimeline,
            playPosition: displayedPlayPosition,
            hasPlaybackHistory: episode.hasPlaybackHistory,
            episodeDuration: episode.duration
        )
    }

    private var emptyStateText: String {
        if selectedTab == .soundbites {
            return String(localized: "No soundbites to display")
        }

        if selectedChapterSource == .automatic {
            return String(localized: "No chapters to display")
        } else {
            return String(localized: "No chapters available from this source")
        }
    }

    var body: some View {
        // Computed once per update and threaded through the whole body. Reading
        // any of the marker-derived properties inside the `ForEach` closure is
        // what made this view quadratic.
        let rows = displayedChapterRows()
        let timelineRows = displayedTimelineRows()
        let showsTabPicker = hasSoundbites
        let _ = chapterDataRevision

        return ScrollView {
            LazyVStack(spacing: 0) {
                if showsTitle {
                    HStack {
                        Spacer()
                        Text("Chapters")
                            .font(.title)
                        Spacer()
                    }
                    .padding()
                }

#if DEBUG
                debugControls
#endif

                if showsTabPicker {
                    Picker("Marker type", selection: $selectedTab) {
                        ForEach(ChapterListTab.allCases) { tab in
                            Text(tab.title)
                                .tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .accessibilityLabel("Chapter list tab")
                }

                if selectedTab == .chapters && timelineRows.isEmpty {
                    Text(emptyStateText)
                        .font(.callout)
                        .esaForeground(.secondary)
                        .padding()
                } else if selectedTab == .chapters {
                    ForEach(timelineRows) { row in
                        ZStack {
                            Rectangle()
                                .fill(Color.accent.opacity(0.1))
                                .scaleEffect(x: row.backgroundProgress, y: 1, anchor: .leading)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .animation(reduceMotion ? nil : .easeInOut, value: row.backgroundProgress)

                            VStack(spacing: isReadingPane ? 0 : nil) {
                                ChapterRowView(
                                    segment: row.segment,
                                    episode: episode,
                                    isCurrentChapter: row.isCurrent,
                                    markerLabel: "chapter",
                                    showsPlayToggle: row.segment.sourceMarker != nil
                                        && (row.segment.isTranscriptGap == false
                                            || player.automaticallySkipTranscriptGapChaptersEnabled == false),
                                    isAutomaticallySkipped: row.segment.isTranscriptGap
                                        && player.automaticallySkipTranscriptGapChaptersEnabled
                                )
                                .chapterRowPadding(isReadingPane: isReadingPane)
                                if row.isLast == false { Divider() }
                            }
                        }
                    }
                } else if rows.isEmpty {
                    Text(emptyStateText)
                        .font(.callout)
                        .esaForeground(.secondary)
                        .padding()
                } else {
                    ForEach(rows) { row in
                        ZStack {
                            Rectangle()
                                .fill(Color.accent.opacity(0.1))
                                .scaleEffect(x: row.backgroundProgress, y: 1, anchor: .leading)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .animation(reduceMotion ? nil : .easeInOut, value: row.backgroundProgress)

                            VStack(spacing: isReadingPane ? 0 : nil) {
                                ChapterRowView(
                                    chapter: row.marker,
                                    isCurrentChapter: row.isCurrent,
                                    markerLabel: selectedTab == .soundbites ? "soundbite" : "chapter",
                                    showsPlayToggle: selectedTab != .soundbites
                                        && (row.marker.allowsAutomaticTranscriptGapSkip == false
                                            || player.automaticallySkipTranscriptGapChaptersEnabled == false),
                                    isAutomaticallySkipped: row.marker.allowsAutomaticTranscriptGapSkip
                                        && player.automaticallySkipTranscriptGapChaptersEnabled
                                )
                                    .chapterRowPadding(isReadingPane: isReadingPane)
                                if row.isLast == false {
                                    Divider()
                                }
                            }
                        }
                    }
                }

                if selectedTab == .chapters,
                   let chapterInfo = chapterTimeline.first(where: { $0.isAdvertisement == false && $0.sourceMarker != nil })?.sourceType.desc {
                    Spacer()
                    Text(chapterInfo)
                        .font(.caption)
                        .esaForeground(.primary)
                        .padding()
                } else if selectedTab == .soundbites,
                          let chapterInfo = rows.first?.marker.type.desc {
                    Spacer()
                    Text(chapterInfo)
                        .font(.caption)
                        .esaForeground(.primary)
                        .padding()
                }
            }
        }
        .onAppear {
            if sortedChapters.isEmpty, hasSoundbites {
                selectedTab = .soundbites
            }
        }
        .task(id: episode.url) {
            includeDetectedAdvertisements = await player.detectedAdvertisementsEnabled(for: episode)
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerChapterDataDidChange).receive(on: DispatchQueue.main)) { _ in
            chapterDataRevision &+= 1
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .episodeReferencesDidChange)
                .receive(on: DispatchQueue.main)
        ) { notification in
            let changedURL = notification.userInfo?[EpisodeReferenceNotificationKey.episodeURL] as? URL
            guard PlayerReferenceNotificationPolicy.matches(changedURL: changedURL, episodeURL: episode.url) else { return }
            chapterDataRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .podcastSettingsDidChange).receive(on: DispatchQueue.main)) { _ in
            Task { @MainActor in
                includeDetectedAdvertisements = await player.detectedAdvertisementsEnabled(for: episode)
                chapterDataRevision &+= 1
            }
        }
    }

#if DEBUG
    private var debugControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Chapter source")
                    .font(.caption.weight(.semibold))
                    .esaForeground(.secondary)

                Spacer()

                Picker("Chapter source", selection: $debugChapterSourceRaw) {
                    ForEach(ChapterDisplaySelection.allCases) { selection in
                        Text(selection.title)
                            .tag(selection.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            Divider()
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
#endif

}
