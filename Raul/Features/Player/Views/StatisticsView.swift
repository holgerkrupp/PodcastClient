import SwiftUI
import SwiftData
import Charts
#if canImport(UIKit)
import UIKit
#endif

private struct ListeningOverviewPoint: Identifiable {
    let date: Date
    let totalSeconds: Double

    var id: Date { date }
}

private struct PeriodListeningTotal: Identifiable {
    let start: Date
    let totalSeconds: Double

    var id: Date { start }
}

private struct WeekdayListeningTotal: Identifiable {
    let weekday: Int
    let label: String
    let totalSeconds: Double

    var id: Int { weekday }
}

private struct RecentListeningSession: Identifiable {
    let id: String
    let episodeTitle: String
    let podcastName: String
    let listenedSeconds: Double
    let startTime: Date
    let endedCleanly: Bool
    let startPosition: Double?
    let endPosition: Double?
    let sourceDeviceName: String
    let deviceModel: String?
}

private struct DeviceListeningRollup: Identifiable {
    let id: String
    let name: String
    let totalSeconds: Double
    /// Fraction of the account's listening in this period, 0...1. Statistics are
    /// per-account, so the share is the point of the breakdown; the absolute
    /// figure is context for it.
    let share: Double
}

private struct ListeningHeatMapSnapshot {
    static let empty = ListeningHeatMapSnapshot(secondsByWeekday: [:], maxSeconds: 1)

    let secondsByWeekday: [Int: [Double]]
    let maxSeconds: Double

    var hasData: Bool {
        secondsByWeekday.values.contains { hours in
            hours.contains(where: { $0 > 0 })
        }
    }

    func seconds(weekday: Int, hour: Int) -> Double {
        guard let hours = secondsByWeekday[weekday], hours.indices.contains(hour) else { return 0 }
        return hours[hour]
    }
}

private struct ListeningHistorySnapshot {
    static let empty = ListeningHistorySnapshot(
        selectedPodcastTitle: String(localized: "All Podcasts"),
        groupedTotals: [],
        chartPoints: [],
        selectedPeriodTotalSeconds: 0,
        totalListeningSeconds: 0,
        silenceGapTimeSavedSeconds: 0,
        playbackRateTimeSavedSeconds: 0,
        averagePeriodSeconds: 0,
        bestPeriod: nil,
        trackedDayCount: 0,
        averageTrackedDaySeconds: 0,
        bestTrackedDay: nil,
        trackingStartDate: nil,
        trackingEndDate: nil,
        podcastBreakdown: [],
        shareTimeline: [],
        selectedPeriodSessions: [],
        selectedPeriodSessionCount: 0,
        weekdayTotals: [],
        heatMap: .empty,
        deviceBreakdown: [],
        isUsingSummaryTotals: false,
        completedEpisodeCount: nil
    )

    var selectedPodcastTitle: String
    var groupedTotals: [PeriodListeningTotal]
    var chartPoints: [ListeningOverviewPoint]
    var selectedPeriodTotalSeconds: Double
    var totalListeningSeconds: Double
    var silenceGapTimeSavedSeconds: Double
    var playbackRateTimeSavedSeconds: Double
    var averagePeriodSeconds: Double
    var bestPeriod: PeriodListeningTotal?
    var trackedDayCount: Int
    var averageTrackedDaySeconds: Double
    var bestTrackedDay: PeriodListeningTotal?
    var trackingStartDate: Date?
    var trackingEndDate: Date?
    var podcastBreakdown: [PodcastRollup]
    var shareTimeline: [TopPodcastShareTimelineRollup]
    var selectedPeriodSessions: [RecentListeningSession]
    var selectedPeriodSessionCount: Int
    var weekdayTotals: [WeekdayListeningTotal]
    var heatMap: ListeningHeatMapSnapshot
    var deviceBreakdown: [DeviceListeningRollup]
    var isUsingSummaryTotals: Bool
    var completedEpisodeCount: Int?
}

struct StatisticsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Podcast.title) private var podcasts: [Podcast]

    @State private var selectedPeriod: PlaySessionSummaryPeriod = .week
    @State private var selectedPeriodStart = Calendar.current.startOfDay(for: Date())
    @State private var selectedPodcastFeedString: String? = nil
    @State private var snapshot = ListeningHistorySnapshot.empty
    @State private var loadedSnapshotSignature = ""
    @State private var isPreparingPodcastShare = false
    @State private var isLoadingHistorySnapshot = false
    @State private var historyLoadingProgress: Double = 0
    @State private var historyLoadingMessage = String(localized: "Loading listening history")
    @State private var showPodcastShareSheet = false
    @State private var podcastShareImage: UIImage?
    @State private var showInitialShareGallery = false
    @State private var didPresentInitialShareGallery = false
    @State private var isRebuildingAnalytics = false
    @State private var rebuildAnalyticsStatusMessage: String?
    @State private var showRebuildAnalyticsStatus = false
    @State private var canonicalStatisticsAggregator: ListeningStatisticsAggregationActor?
    @State private var canonicalStatisticsSnapshot: ListeningStatisticsSnapshot?
    @State private var listeningHistoryRevision = 0

    private let presentShareGalleryOnAppear: Bool

    init(
        initialPeriod: PlaySessionSummaryPeriod = .week,
        initialPeriodStart: Date? = nil,
        presentShareGalleryOnAppear: Bool = false
    ) {
        self.presentShareGalleryOnAppear = presentShareGalleryOnAppear
        let calendar = Calendar.autoupdatingCurrent
        let defaultStart: Date
        switch initialPeriod {
        case .day:
            defaultStart = calendar.startOfDay(for: Date())
        case .week:
            defaultStart = calendar.dateInterval(of: .weekOfYear, for: Date())?.start
                ?? calendar.startOfDay(for: Date())
        case .month:
            defaultStart = calendar.dateInterval(of: .month, for: Date())?.start
                ?? calendar.startOfDay(for: Date())
        case .year:
            defaultStart = calendar.dateInterval(of: .year, for: Date())?.start
                ?? calendar.startOfDay(for: Date())
        case .forever:
            defaultStart = .distantPast
        }
        _selectedPeriod = State(initialValue: initialPeriod)
        _selectedPeriodStart = State(initialValue: initialPeriodStart ?? defaultStart)
    }

    private let summaryGrid = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var weekdayLabels: [String] {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        let symbols = formatter.shortWeekdaySymbols ?? Calendar.current.shortWeekdaySymbols
        let firstWeekday = Calendar.current.firstWeekday - 1
        return (0..<7).map { offset in
            symbols[(firstWeekday + offset) % 7]
        }
    }

    private var weekdayOrder: [Int] {
        let firstWeekday = Calendar.current.firstWeekday - 1
        return (0..<7).map { (firstWeekday + $0) % 7 }
    }

    private var selectedPeriodSingular: String {
        selectedPeriod == .forever ? String(localized: "All Time") : selectedPeriod.singularTitle
    }

    private var selectedPeriodLabel: String {
        periodLabel(for: selectedPeriodStart, period: selectedPeriod)
    }

    private var selectedShareDateRangeLabel: String {
        if selectedPeriod == .forever {
            return foreverDateRangeLabel()
        }
        return periodDateRangeLabel(for: selectedPeriodStart, period: selectedPeriod)
    }

    private var selectedSharePeriodLabel: String {
        sharePeriodLabel(for: selectedPeriodStart, period: selectedPeriod)
    }

    private var selectedShareStats: TopPodcastShareStats {
        let topPodcast = snapshot.podcastBreakdown.first
        // Use the canonical period total, not only the attributed podcast rows.
        // A pre-split all-podcasts baseline can make the latter incomplete.
        let totalListeningSeconds = snapshot.selectedPeriodTotalSeconds
        let busiestDay = snapshot.weekdayTotals.max { $0.totalSeconds < $1.totalSeconds }

        return TopPodcastShareStats(
            title: String(localized: "Your Up Next \(selectedSharePeriodLabel)"),
            dateRangeLabel: selectedShareDateRangeLabel,
            topPodcastName: topPodcast?.podcastName ?? String(localized: "No podcast yet"),
            topPodcastListeningTime: topPodcast.map { formatDuration($0.totalSeconds) } ?? "0m",
            totalListeningTime: formatDuration(totalListeningSeconds),
            podcastCount: snapshot.podcastBreakdown.count,
            listeningSessionCount: snapshot.selectedPeriodSessionCount,
            busiestDayLabel: busiestDay.map { $0.totalSeconds > 0 ? $0.label : String(localized: "No data yet") } ?? String(localized: "No data yet"),
            busiestHourLabel: busiestHourLabel(for: snapshot.heatMap)
        )
    }

    private var canMoveToNextPeriod: Bool {
        guard selectedPeriod != .forever else { return false }
        return selectedPeriodStart < periodStart(for: Date(), period: selectedPeriod)
    }

    private var refreshSignature: String {
        let podcastSignature = podcasts.prefix(3).map(\.title).joined(separator: "|")
        return "\(selectedPeriod.rawValue)|\(selectedPeriodStart.timeIntervalSinceReferenceDate)|\(selectedPodcastFeedString ?? "all")|\(podcasts.count)|\(podcastSignature)|\(listeningHistoryRevision)"
    }

    private var isShowingCurrentSnapshot: Bool {
        loadedSnapshotSignature == refreshSignature
    }

    var body: some View {
        List {
            if StoreCutoverState.isDeferredMigrationPending {
                Section {
                    Text("Older listening history is still being moved after the update, so totals may be incomplete for now.")
                        .font(.footnote)
                        .esaForeground(.secondary)
                }
            }
            if canonicalStatisticsSnapshot?.hasUnattributedHistoricalData == true {
                Section {
                    Text("Some older lifetime listening is available only as an account total, so it cannot be assigned to a podcast or earlier date range.")
                        .font(.footnote)
                        .esaForeground(.secondary)
                }
            }
            Section {
                Picker("Period", selection: $selectedPeriod) {
                    ForEach([PlaySessionSummaryPeriod.week, .month, .year, .forever]) { period in
                        Text(period == .forever ? String(localized: "All Time") : period.title).tag(period)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Podcast", selection: $selectedPodcastFeedString) {
                    Text("All Podcasts").tag(String?.none)
                    ForEach(podcasts, id: \.id) { podcast in
                        Text(podcast.title).tag(Optional(podcast.feed?.absoluteString ?? ""))
                    }
                }
                .pickerStyle(.menu)

                HStack(spacing: 12) {
                    Button {
                        moveSelectedPeriod(by: -1)
                    } label: {
                        Label("", systemImage: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(Text("Move to previous \(selectedPeriodSingular)"))
                    .disabled(selectedPeriod == .forever)

                    Spacer(minLength: 8)

                    VStack(spacing: 2) {
                        Text(selectedPeriodLabel)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(isShowingCurrentSnapshot ? snapshot.selectedPodcastTitle : String(localized: "Loading"))
                            .font(.caption2)
                            .esaForeground(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button {
                        moveSelectedPeriod(by: 1)
                    } label: {
                        Label("", systemImage: "chevron.right")
                    }
                    .accessibilityLabel(Text("Move to next \(selectedPeriodSingular)"))
                    .buttonStyle(.bordered)
                    .disabled(!canMoveToNextPeriod)
                }

            }

            if isLoadingHistorySnapshot || !isShowingCurrentSnapshot {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: historyLoadingProgress)
                            .progressViewStyle(.linear)
                        Text(historyLoadingMessage)
                            .font(.caption)
                            .esaForeground(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }

            Section{
                NavigationLink {
                    TopPodcastShareGalleryView(
                        rollups: snapshot.podcastBreakdown,
                        timelineRollups: snapshot.shareTimeline,
                        period: selectedPeriod,
                        periodStart: selectedPeriodStart,
                        periodLabel: selectedSharePeriodLabel,
                        dateRangeLabel: selectedShareDateRangeLabel,
                        stats: selectedShareStats
                    )
                } label: {
                    Label("Share Top Podcasts", systemImage: "photo.on.rectangle.angled")
                }
                .disabled(!isShowingCurrentSnapshot || snapshot.podcastBreakdown.isEmpty)
            }
            
            Section {

                
                LazyVGrid(columns: summaryGrid, spacing: 12) {
                    if !isShowingCurrentSnapshot {
                        summaryLoadingCard(title: selectedPeriod == .forever ? String(localized: "Total Listening") : String(localized: "Overview Listening"))
                        summaryLoadingCard(title: selectedPeriod == .forever ? String(localized: "Average Day") : String(localized: "Average \(selectedPeriodSingular)"))
                        summaryLoadingCard(title: selectedPeriod == .forever ? String(localized: "Best Day") : String(localized: "Best \(selectedPeriodSingular)"))
                        summaryLoadingCard(title: selectedPeriod == .forever ? String(localized: "First Listen") : selectedPeriodLabel)
                        summaryLoadingCard(title: String(localized: "Silence Saved"))
                        summaryLoadingCard(title: String(localized: "Playback Speed Saved"))
                    } else if selectedPeriod == .forever {
                        summaryCard(
                            title: String(localized: "Total Listening"),
                            value: formatDuration(snapshot.totalListeningSeconds),
                            detail: trackedDaysLabel(snapshot.trackedDayCount)
                        )
                        summaryCard(
                            title: String(localized: "Average Day"),
                            value: formatDuration(snapshot.averageTrackedDaySeconds),
                            detail: String(localized: "Across tracked days")
                        )
                        summaryCard(
                            title: String(localized: "Best Day"),
                            value: snapshot.bestTrackedDay.map { formatDuration($0.totalSeconds) } ?? String(localized: "None"),
                            detail: snapshot.bestTrackedDay.map { localizedDateString(for: $0.start) } ?? String(localized: "No data yet")
                        )
                        summaryCard(
                            title: String(localized: "First Listen"),
                            value: snapshot.trackingStartDate.map { localizedDateString(for: $0) } ?? String(localized: "None"),
                            detail: snapshot.trackingEndDate.map { String(localized: "Latest \(localizedDateString(for: $0))") } ?? String(localized: "No data yet")
                        )
                        completedEpisodesSummaryCard
                        timeSavedSummaryCards
                    } else {
                        summaryCard(
                            title: String(localized: "Overview Listening"),
                            value: formatDuration(snapshot.totalListeningSeconds),
                            detail: String(localized: "All recorded listening")
                        )
                        summaryCard(
                            title: String(localized: "Average \(selectedPeriodSingular)"),
                            value: formatDuration(snapshot.averagePeriodSeconds),
                            detail: snapshot.selectedPodcastTitle
                        )
                        summaryCard(
                            title: String(localized: "Best \(selectedPeriodSingular)"),
                            value: snapshot.bestPeriod.map { formatDuration($0.totalSeconds) } ?? String(localized: "None"),
                            detail: snapshot.bestPeriod.map { periodLabel(for: $0.start, period: selectedPeriod) } ?? String(localized: "No data yet")
                        )
                        summaryCard(
                            title: selectedPeriodLabel,
                            value: formatDuration(snapshot.selectedPeriodTotalSeconds),
                            detail: String(localized: "\(selectedPeriodSingular) total")
                        )
                        completedEpisodesSummaryCard
                        timeSavedSummaryCards
                    }
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                .listRowBackground(Color.clear)
            }

            if isShowingCurrentSnapshot && !snapshot.deviceBreakdown.isEmpty {
                Section("Listening by Device") {
                    ForEach(snapshot.deviceBreakdown) { device in
                        HStack(alignment: .firstTextBaseline) {
                            Label(
                                device.name,
                                systemImage: device.id == ListeningDeviceIdentity.legacySharedID
                                    ? "clock.arrow.trianglehead.counterclockwise.rotate.90"
                                    : "iphone.and.arrow.forward"
                            )
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(device.share, format: .percent.precision(.fractionLength(0)))
                                    .font(.headline)
                                    .monospacedDigit()
                                Text(formatDuration(device.totalSeconds))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .esaForeground(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            if isShowingCurrentSnapshot && !snapshot.chartPoints.isEmpty {
                Section("Listening Trend") {
                    Text("Y-axis: listening time per \(listeningTrendUnitLabel).")
                        .font(.caption)
                        .esaForeground(.secondary)

                    Chart(snapshot.chartPoints) { point in
                        if usesAnnualListeningBars {
                            BarMark(
                                x: .value("Year", point.date, unit: .year),
                                y: .value("Listening", point.totalSeconds)
                            )
                            .foregroundStyle(.accent)
                            .cornerRadius(3)
                        } else {
                            AreaMark(
                                x: .value("Period", point.date),
                                y: .value("Listening", point.totalSeconds)
                            )
                            .foregroundStyle(.accent.opacity(0.22))
                            .interpolationMethod(.catmullRom)

                            LineMark(
                                x: .value("Period", point.date),
                                y: .value("Listening", point.totalSeconds)
                            )
                            .foregroundStyle(.accent)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                            .interpolationMethod(.catmullRom)
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: listeningTrendXAxisDates) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(.secondary.opacity(0.35))
                            AxisTick()
                            AxisValueLabel {
                                if let date = value.as(Date.self) {
                                    Text(listeningTrendXAxisLabel(for: date))
                                        .font(.caption2)
                                }
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel {
                                if let seconds = value.as(Double.self) {
                                    Text(shortDuration(seconds))
                                }
                            }
                        }
                    }
                    .frame(height: 220)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Listening Trend")
                    .accessibilityValue(chartAccessibilitySummary)
                }
            }

            if isShowingCurrentSnapshot && snapshot.heatMap.hasData {
                Section("Listening Habits") {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("When you usually listen")
                            .font(.headline)
                        Text("Weekday totals and an hour-by-weekday heat map based on your listening history.")
                            .font(.caption)
                            .esaForeground(.secondary)

                        Chart(snapshot.weekdayTotals) { item in
                            BarMark(
                                x: .value("Weekday", item.label),
                                y: .value("Listening", item.totalSeconds)
                            )
                            .foregroundStyle(.accent)
                        }
                        .chartYAxis {
                            AxisMarks(position: .leading) { value in
                                AxisGridLine()
                                AxisTick()
                                AxisValueLabel {
                                    if let seconds = value.as(Double.self) {
                                        Text(shortDuration(seconds))
                                    }
                                }
                            }
                        }
                        .frame(height: 180)

                        listeningHeatMap
                    }
                    .padding(.vertical, 6)
                }
            }

            if isShowingCurrentSnapshot && selectedPodcastFeedString == nil && !snapshot.podcastBreakdown.isEmpty {
                Section {
                    NavigationLink {
                        TopPodcastShareGalleryView(
                            rollups: snapshot.podcastBreakdown,
                            timelineRollups: snapshot.shareTimeline,
                            period: selectedPeriod,
                            periodStart: selectedPeriodStart,
                            periodLabel: selectedSharePeriodLabel,
                            dateRangeLabel: selectedShareDateRangeLabel,
                            stats: selectedShareStats
                        )
                    } label: {
                        Label("Share Top Podcasts", systemImage: "photo.on.rectangle.angled")
                    }
                    .disabled(snapshot.podcastBreakdown.isEmpty)
                    
                    let maxPodcastSeconds = snapshot.podcastBreakdown.first?.totalSeconds ?? 0
                    ForEach(snapshot.podcastBreakdown.prefix(8)) { rollup in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(rollup.podcastName)
                                    .font(.headline)
                                Text(formatDuration(rollup.totalSeconds))
                                    .font(.caption)
                                    .esaForeground(.secondary)
                            }
                            Spacer()
                            ProgressView(
                                value: rollup.totalSeconds,
                                total: maxPodcastSeconds == 0 ? rollup.totalSeconds : maxPodcastSeconds
                            )
                            .frame(width: 100)
                        }
                    }
                } header: {
                    HStack {
                        Text("Top Podcasts")
                        
                    }
                }
            }
            

            Section("\(selectedPeriodSingular) Sessions") {
                if !isShowingCurrentSnapshot {
                    ContentUnavailableView(
                        "Loading History",
                        systemImage: "clock",
                        description: Text("Loading listening data for this \(selectedPeriodSingular.lowercased()).")
                    )
                } else if snapshot.groupedTotals.isEmpty {
                    ContentUnavailableView(
                        "No Listening History",
                        systemImage: "chart.bar.xaxis",
                        description: Text("Start listening to see your summarized playback history here.")
                    )
                } else if snapshot.selectedPeriodSessions.isEmpty {
                    ContentUnavailableView(
                        "No Sessions",
                        systemImage: "calendar.badge.minus",
                        description: Text("No listening sessions in this \(selectedPeriodSingular.lowercased()).")
                    )
                } else {
                    ForEach(snapshot.selectedPeriodSessions.prefix(15)) { session in
                        RecentListeningSessionRow(session: session)
                    }

                    if snapshot.selectedPeriodSessionCount > 15 {
                        NavigationLink {
                            ListeningSessionsListView(
                                sessions: snapshot.selectedPeriodSessions,
                                title: "\(selectedPeriodSingular) Sessions",
                                subtitle: selectedShareDateRangeLabel
                            )
                        } label: {
                            Label(
                                selectedPeriod == .forever ? "Show Recent Play Sessions" : "Show All Play Sessions",
                                systemImage: "list.bullet.rectangle"
                            )
                            .badge(snapshot.selectedPeriodSessionCount)
                        }
                    }
                }
            }

            if isShowingCurrentSnapshot && !snapshot.groupedTotals.isEmpty {
                Section("Recent \(selectedPeriod.title)") {
                    ForEach(snapshot.groupedTotals.prefix(24)) { item in
                        Button {
                            selectedPeriodStart = periodStart(for: item.start, period: selectedPeriod)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(periodLabel(for: item.start, period: selectedPeriod))
                                        .font(.headline)
                                    Text(snapshot.selectedPodcastTitle)
                                        .font(.caption)
                                        .esaForeground(.secondary)
                                }
                                Spacer()
                                Text(formatDuration(item.totalSeconds))
                                    .font(.headline)
                                    .monospacedDigit()

                                if isSamePeriodStart(item.start, as: selectedPeriodStart, period: selectedPeriod) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.accent)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

       
        }
        .navigationTitle("Listening History")
        .listStyle(.inset)
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Button {
                    rebuildAnalytics()
                } label: {
                    if isRebuildingAnalytics {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Rebuild Analytics", systemImage: "arrow.clockwise.circle")
                    }
                }
                .disabled(isRebuildingAnalytics)
                .accessibilityLabel("Rebuild Analytics")
                .accessibilityHint("Recalculate hourly listening stats and period summaries from recorded play sessions")
                .accessibilityInputLabels([Text("Rebuild Analytics"), Text("Rebuild listening history")])
            }
        }
        .alert("Rebuild Analytics", isPresented: $showRebuildAnalyticsStatus) {
        } message: {
            Text(rebuildAnalyticsStatusMessage ?? "")
        }
        .task(id: refreshSignature) {
            await refreshSnapshotWithLoading()
            presentInitialShareGalleryIfNeeded()
        }
        .sheet(isPresented: $showPodcastShareSheet) {
            if let podcastShareImage {
                ShareSheet(activityItems: [podcastShareImage])
            }
        }
        .sheet(isPresented: $showInitialShareGallery) {
            NavigationStack {
                TopPodcastShareGalleryView(
                    rollups: snapshot.podcastBreakdown,
                    timelineRollups: snapshot.shareTimeline,
                    period: selectedPeriod,
                    periodStart: selectedPeriodStart,
                    periodLabel: selectedSharePeriodLabel,
                    dateRangeLabel: selectedShareDateRangeLabel,
                    stats: selectedShareStats
                )
                .platformSheetDoneButton()
            }
        }
        .onChange(of: selectedPeriod) { _, newValue in
            selectedPeriodStart = periodStart(for: Date(), period: newValue)
        }
        .onReceive(NotificationCenter.default.publisher(for: .listeningHistoryDidChange)) { _ in
            listeningHistoryRevision &+= 1
            canonicalStatisticsAggregator = nil
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    let horizontal = value.translation.width
                    let vertical = value.translation.height
                    guard abs(horizontal) > abs(vertical) * 1.25, abs(horizontal) > 50 else { return }

                    if horizontal < 0 {
                        if canMoveToNextPeriod {
                            moveSelectedPeriod(by: 1)
                        }
                    } else {
                        moveSelectedPeriod(by: -1)
                    }
                }
        )
    }

    /// Mirrors the Settings ▸ Data & Storage action so the rebuild is reachable
    /// from the screen whose numbers it repairs.
    @MainActor
    private func rebuildAnalytics() {
        guard !isRebuildingAnalytics else { return }
        isRebuildingAnalytics = true
        rebuildAnalyticsStatusMessage = nil

        Task {
            await ModelContainerManager.shared.rebuildAllAnalytics()

            isRebuildingAnalytics = false
            rebuildAnalyticsStatusMessage = String(localized: "Analytics rebuilt.")
            showRebuildAnalyticsStatus = true
            await refreshSnapshotWithLoading()
        }
    }

    @MainActor
    private func refreshSnapshotWithLoading() async {
        let requestedSignature = refreshSignature
        historyLoadingProgress = selectedPeriod == .forever ? 0.08 : 0
        historyLoadingMessage = String(localized: "Loading listening history")
        isLoadingHistorySnapshot = true
        await Task.yield()

        await refreshSnapshot(expectedSignature: requestedSignature)

        guard !Task.isCancelled, requestedSignature == refreshSignature else { return }
        loadedSnapshotSignature = requestedSignature
        historyLoadingProgress = 1
        historyLoadingMessage = String(localized: "Listening history loaded")
        await Task.yield()
        isLoadingHistorySnapshot = false
    }

    @MainActor
    private func updateHistoryLoadingProgress(_ progress: Double, _ message: String) {
        guard isLoadingHistorySnapshot else { return }
        historyLoadingProgress = progress
        historyLoadingMessage = message
    }

    @MainActor
    private func refreshSnapshot(expectedSignature: String) async {
        let selectedPeriodEnd = nextPeriodStart(from: selectedPeriodStart, period: selectedPeriod)
        let canonicalSnapshot = await loadCanonicalStatisticsSnapshot(
            period: selectedPeriod,
            start: selectedPeriod == .forever ? .distantPast : selectedPeriodStart,
            end: selectedPeriod == .forever ? .distantFuture : selectedPeriodEnd,
            podcastFeedURL: selectedPodcastFeedString
        )
        canonicalStatisticsSnapshot = canonicalSnapshot
        let lookbackPeriods = overviewPeriodCount(for: selectedPeriod)
        let overviewStart = periodStartByAdding(-lookbackPeriods, to: selectedPeriodStart, period: selectedPeriod)
        // Year rows can undercount badly: one real device's 2026 row held 230h
        // while its months added up to far more and matched session history. Years
        // are built from months, so every view agrees.
        let groupsByYear = selectedPeriod == .year || selectedPeriod == .forever
        let summaryFetchPeriod: PlaySessionSummaryPeriod = groupsByYear ? .month : selectedPeriod
        let selectedPodcastURL = selectedPodcastFeedString.flatMap(URL.init(string:))
        let selectedPodcastTitle: String
        if let selectedPodcastFeedString {
            selectedPodcastTitle = podcasts.first(where: { $0.feed?.absoluteString == selectedPodcastFeedString })?.title ?? String(localized: "Selected Podcast")
        } else {
            selectedPodcastTitle = String(localized: "All Podcasts")
        }

        updateHistoryLoadingProgress(0.16, String(localized: "Loading summary totals"))
        await Task.yield()
        var fetchedSummaries = fetchSummariesInWindow(
            period: summaryFetchPeriod,
            overviewStart: overviewStart,
            selectedPeriodEnd: selectedPeriodEnd,
            selectedPodcastFeedString: selectedPodcastFeedString,
            selectedPodcastURL: selectedPodcastURL,
            lookbackPeriods: lookbackPeriods
        )
        if groupsByYear, fetchedSummaries.isEmpty {
            fetchedSummaries = fetchSummariesInWindow(
                period: .year,
                overviewStart: overviewStart,
                selectedPeriodEnd: selectedPeriodEnd,
                selectedPodcastFeedString: selectedPodcastFeedString,
                selectedPodcastURL: selectedPodcastURL,
                lookbackPeriods: lookbackPeriods
            )
        }

        updateHistoryLoadingProgress(0.32, String(localized: "Loading play sessions"))
        await Task.yield()
        let sessionsInWindow = fetchSessionsInWindow(
            overviewStart: overviewStart,
            selectedPeriodEnd: selectedPeriodEnd,
            selectedPodcastFeedString: selectedPodcastFeedString
        )

        let summaryTotals = Dictionary(grouping: fetchedSummaries.compactMap { summary -> (Date, Double)? in
            guard let start = summary.periodStart else { return nil }
            return (groupsByYear ? periodStart(for: start, period: .year) : start, summary.totalSeconds ?? 0)
        }, by: \.0)
        .map { key, values in
            PeriodListeningTotal(start: key, totalSeconds: values.reduce(0) { $0 + $1.1 })
        }
        .sorted { $0.start > $1.start }

        let rawSessionTotals = Dictionary(grouping: sessionsInWindow.compactMap { session -> (Date, Double)? in
            guard let startTime = session.startTime else { return nil }
            let listened = listenedSeconds(for: session)
            guard listened > 0 else { return nil }
            return (periodStart(for: startTime, period: selectedPeriod == .forever ? .year : selectedPeriod), listened)
        }, by: \.0)
        .map { key, values in
            PeriodListeningTotal(start: key, totalSeconds: values.reduce(0) { $0 + $1.1 })
        }
        .sorted { $0.start > $1.start }

        let groupedTotals = summaryTotals.isEmpty ? rawSessionTotals : summaryTotals
        let overviewListeningSeconds = groupedTotals.reduce(0) { $0 + $1.totalSeconds }
        let averagePeriodSeconds = groupedTotals.isEmpty ? 0 : (overviewListeningSeconds / Double(groupedTotals.count))
        let totalListeningSeconds = lifetimeListeningSeconds(
            selectedPodcastFeedString: selectedPodcastFeedString,
            selectedPodcastURL: selectedPodcastURL
        )
        let chartPoints: [ListeningOverviewPoint]
        if selectedPeriod == .year {
            let monthlySummaries = fetchSummariesInWindow(
                period: .month,
                overviewStart: selectedPeriodStart,
                selectedPeriodEnd: selectedPeriodEnd,
                selectedPodcastFeedString: selectedPodcastFeedString,
                selectedPodcastURL: selectedPodcastURL,
                lookbackPeriods: 0
            )
            chartPoints = yearlyMonthlyChartPoints(
                summaries: monthlySummaries,
                sessions: sessionsInWindow,
                yearStart: selectedPeriodStart,
                yearEnd: selectedPeriodEnd
            )
        } else {
            chartPoints = Array(
                groupedTotals
                    .prefix(12)
                    .map { ListeningOverviewPoint(date: $0.start, totalSeconds: $0.totalSeconds) }
                    .reversed()
            )
        }

        let selectedPeriodRawSessions = sessionsInWindow
            .filter { session in
                guard let startTime = session.startTime else { return false }
                return startTime >= selectedPeriodStart && startTime < selectedPeriodEnd
            }
        let selectedPeriodSummaries = fetchedSummaries.filter { summary in
            guard let periodStart = summary.periodStart else { return false }
            if selectedPeriod == .forever {
                return true
            }
            return isSamePeriodStart(periodStart, as: selectedPeriodStart, period: selectedPeriod)
        }
        let summarySilenceGapTimeSavedSeconds = selectedPeriodSummaries.reduce(0) {
            $0 + ($1.silenceGapTimeSavedSeconds ?? 0)
        }
        let rawSilenceGapTimeSavedSeconds = selectedPeriodRawSessions.reduce(0) {
            $0 + max(0, $1.silenceGapTimeSavedSeconds ?? 0)
        }
        let summaryPlaybackRateTimeSavedSeconds = selectedPeriodSummaries.reduce(0) {
            $0 + ($1.playbackRateTimeSavedSeconds ?? 0)
        }
        let rawPlaybackRateTimeSavedSeconds = selectedPeriodRawSessions.reduce(0) {
            $0 + playbackRateTimeSaved(for: $1)
        }
        let silenceGapTimeSavedSeconds = summarySilenceGapTimeSavedSeconds > 0
            ? summarySilenceGapTimeSavedSeconds
            : rawSilenceGapTimeSavedSeconds
        let playbackRateTimeSavedSeconds = summaryPlaybackRateTimeSavedSeconds > 0
            ? summaryPlaybackRateTimeSavedSeconds
            : rawPlaybackRateTimeSavedSeconds

        let selectedPeriodSessionDisplayLimit = selectedPeriod == .forever ? 50 : Int.max
        let selectedPeriodSessions = selectedPeriodRawSessions
            .prefix(selectedPeriodSessionDisplayLimit)
            .map { session in
                RecentListeningSession(
                    id: session.id?.uuidString ?? "\(session.startTime?.timeIntervalSinceReferenceDate ?? 0)-\(session.podcastName ?? "unknown")",
                    episodeTitle: session.historyEpisodeTitle ?? String(localized: "Unknown Episode"),
                    podcastName: session.podcastName ?? String(localized: "Unknown Podcast"),
                    listenedSeconds: listenedSeconds(for: session),
                    startTime: session.startTime ?? Date(),
                    endedCleanly: session.endedCleanly ?? false,
                    startPosition: session.startPosition,
                    endPosition: session.endPosition,
                    sourceDeviceName: session.sourceDeviceName
                        ?? session.deviceModel
                        ?? String(localized: "Unknown device"),
                    deviceModel: session.deviceModel
                )
            }

        let calendar = Calendar.current
        let trackedDayTotals = Dictionary(grouping: selectedPeriodRawSessions.compactMap { session -> (Date, Double)? in
            guard let startTime = session.startTime else { return nil }
            let listened = listenedSeconds(for: session)
            guard listened > 0 else { return nil }
            return (calendar.startOfDay(for: startTime), listened)
        }, by: \.0)
        .map { key, values in
            PeriodListeningTotal(start: key, totalSeconds: values.reduce(0) { $0 + $1.1 })
        }
        .sorted { $0.start > $1.start }
        let trackedDayTotalSeconds = trackedDayTotals.reduce(0) { $0 + $1.totalSeconds }
        let trackedDayCount = trackedDayTotals.count
        let averageTrackedDaySeconds = trackedDayCount == 0 ? 0 : trackedDayTotalSeconds / Double(trackedDayCount)
        let trackingDates = selectedPeriodRawSessions.compactMap(\.startTime)

        let podcastBreakdown: [PodcastRollup]
        var shareTimeline: [TopPodcastShareTimelineRollup] = []
        var selectedPeriodListeningStatsForHabits: [ListeningStat]?
        if selectedPodcastFeedString == nil {
            updateHistoryLoadingProgress(0.48, String(localized: "Preparing podcast totals"))
            await Task.yield()
            let archivedCovers = PodcastCoverArchive.coverFiles()
            let podcastCoversByFeed = Dictionary(
                grouping: podcasts.compactMap { podcast -> (String, URL?)? in
                    guard let feed = podcast.feed?.absoluteString else { return nil }
                    return (feed, podcast.imageURL)
                },
                by: \.0
            )
            .mapValues { $0.first?.1 }
            .merging(archivedCovers.byFeed.mapValues(Optional.some)) { library, archived in library ?? archived }

            let podcastCoversByTitle = Dictionary(grouping: podcasts, by: \.title)
                .mapValues { $0.first?.imageURL }
                .merging(archivedCovers.byTitle.mapValues(Optional.some)) { library, archived in library ?? archived }

            updateHistoryLoadingProgress(0.60, String(localized: "Preparing share timeline"))
            await Task.yield()
            let selectedPeriodListeningStats = fetchListeningStatsInPeriod(
                selectedPeriodStart: selectedPeriodStart,
                selectedPeriodEnd: selectedPeriodEnd,
                selectedPodcastFeedString: nil,
                selectedPodcastURL: nil
            )
            if selectedPeriod != .day {
                selectedPeriodListeningStatsForHabits = selectedPeriodListeningStats
            }
            let selectedPeriodDaySummaries = fetchSummariesInWindow(
                period: .day,
                overviewStart: selectedPeriodStart,
                selectedPeriodEnd: selectedPeriodEnd,
                selectedPodcastFeedString: nil,
                selectedPodcastURL: nil,
                lookbackPeriods: 0
            )
            let selectedPeriodWeekSummaries = fetchSummariesInWindow(
                period: .week,
                overviewStart: selectedPeriodStart,
                selectedPeriodEnd: selectedPeriodEnd,
                selectedPodcastFeedString: nil,
                selectedPodcastURL: nil,
                lookbackPeriods: 0
            )
            let selectedPeriodMonthSummaries = fetchSummariesInWindow(
                period: .month,
                overviewStart: selectedPeriodStart,
                selectedPeriodEnd: selectedPeriodEnd,
                selectedPodcastFeedString: nil,
                selectedPodcastURL: nil,
                lookbackPeriods: 0
            )
            shareTimeline = shareTimelineRollups(
                stats: selectedPeriodListeningStats,
                sessions: selectedPeriodRawSessions,
                daySummaries: selectedPeriodDaySummaries,
                weekSummaries: selectedPeriodWeekSummaries,
                monthSummaries: selectedPeriodMonthSummaries,
                calendar: calendar,
                coversByFeed: podcastCoversByFeed,
                coversByTitle: podcastCoversByTitle
            )

            if !selectedPeriodSummaries.isEmpty {
                podcastBreakdown = Dictionary(grouping: selectedPeriodSummaries.compactMap { summary -> (String, URL?, String, Double)? in
                    let totalSeconds = summary.totalSeconds ?? 0
                    guard totalSeconds > 0 else { return nil }
                    let feed = summary.podcastFeed
                    let feedKey = feed?.absoluteString ?? summary.podcastName ?? String(localized: "Unknown Podcast")
                    let displayName = summary.podcastName ?? podcasts.first(where: { $0.feed == feed })?.title ?? String(localized: "Unknown Podcast")
                    return (feedKey, feed, displayName, totalSeconds)
                }, by: \.0)
                .map { _, values in
                    let first = values[0]
                    let feed = first.1
                    let name = first.2
                    return PodcastRollup(
                        podcastName: name,
                        podcastFeed: feed,
                        coverURL: feed.flatMap { podcastCoversByFeed[$0.absoluteString] ?? nil } ?? podcastCoversByTitle[name] ?? nil,
                        totalSeconds: values.reduce(0) { $0 + $1.3 }
                    )
                }
                .sorted { $0.totalSeconds > $1.totalSeconds }
            } else {
                podcastBreakdown = Dictionary(grouping: selectedPeriodRawSessions.compactMap { session -> (String, URL?, String, Double)? in
                    let listenedSeconds = listenedSeconds(for: session)
                    guard listenedSeconds > 0 else { return nil }
                    let feed = session.historyPodcastFeed
                    let name = session.podcastName ?? String(localized: "Unknown Podcast")
                    let key = feed?.absoluteString ?? name
                    return (key, feed, name, listenedSeconds)
                }, by: \.0)
                .map { _, values in
                    let first = values[0]
                    let feed = first.1
                    let name = first.2
                    return PodcastRollup(
                        podcastName: name,
                        podcastFeed: feed,
                        coverURL: feed.flatMap { podcastCoversByFeed[$0.absoluteString] ?? nil } ?? podcastCoversByTitle[name] ?? nil,
                        totalSeconds: values.reduce(0) { $0 + $1.3 }
                    )
                }
                .sorted { $0.totalSeconds > $1.totalSeconds }
            }
        } else {
            podcastBreakdown = []
        }

        let selectedPeriodTotalSeconds = selectedPeriod == .forever
            ? totalListeningSeconds
            : groupedTotals.first(where: {
                isSamePeriodStart($0.start, as: selectedPeriodStart, period: selectedPeriod)
            })?.totalSeconds ?? selectedPeriodSessions.reduce(0) { $0 + $1.listenedSeconds }

        var weekdaySeconds: [Int: Double] = [:]
        var secondsByWeekday = Dictionary(uniqueKeysWithValues: weekdayOrder.map { ($0, Array(repeating: 0.0, count: 24)) })

        let listeningHabitsStart = selectedPeriod == .day
            ? periodStart(for: selectedPeriodStart, period: .week)
            : selectedPeriodStart
        let listeningHabitsEnd = selectedPeriod == .day
            ? nextPeriodStart(from: listeningHabitsStart, period: .week)
            : selectedPeriodEnd

        updateHistoryLoadingProgress(0.78, String(localized: "Preparing listening habits"))
        await Task.yield()
        let listeningStatsInPeriod = selectedPeriodListeningStatsForHabits ?? fetchListeningStatsInPeriod(
            selectedPeriodStart: listeningHabitsStart,
            selectedPeriodEnd: listeningHabitsEnd,
            selectedPodcastFeedString: selectedPodcastFeedString,
            selectedPodcastURL: selectedPodcastURL
        )

        if !listeningStatsInPeriod.isEmpty {
            for stat in listeningStatsInPeriod {
                guard let startOfHour = stat.startOfHour, let totalSeconds = stat.totalSeconds, totalSeconds > 0 else { continue }
                accumulateListening(
                    seconds: totalSeconds,
                    on: startOfHour,
                    calendar: calendar,
                    weekdaySeconds: &weekdaySeconds,
                    secondsByWeekday: &secondsByWeekday
                )
            }
        } else {
            let listeningHabitSessions = fetchSessionsInWindow(
                overviewStart: listeningHabitsStart,
                selectedPeriodEnd: listeningHabitsEnd,
                selectedPodcastFeedString: selectedPodcastFeedString
            )

            for session in listeningHabitSessions {
                let listenedSeconds = listenedSeconds(for: session)
                guard listenedSeconds > 0, let startTime = session.startTime else { continue }
                accumulateListening(
                    seconds: listenedSeconds,
                    on: startTime,
                    calendar: calendar,
                    weekdaySeconds: &weekdaySeconds,
                    secondsByWeekday: &secondsByWeekday
                )
            }
        }

        updateHistoryLoadingProgress(0.92, String(localized: "Updating listening history"))
        await Task.yield()
        let weekdayTotals = weekdayOrder.enumerated().map { index, weekday in
            WeekdayListeningTotal(
                weekday: weekday,
                label: weekdayLabels[index],
                totalSeconds: weekdaySeconds[weekday] ?? 0
            )
        }
        let heatMap = ListeningHeatMapSnapshot(
            secondsByWeekday: secondsByWeekday,
            maxSeconds: max(secondsByWeekday.values.compactMap { $0.max() }.max() ?? 0, 1)
        )
        let deviceBreakdown = syncedDeviceBreakdown(
            period: selectedPeriod,
            periodStart: selectedPeriodStart,
            selectedPodcastFeedString: selectedPodcastFeedString
        )

        guard !Task.isCancelled, expectedSignature == refreshSignature else { return }
        snapshot = ListeningHistorySnapshot(
            selectedPodcastTitle: selectedPodcastTitle,
            groupedTotals: groupedTotals,
            chartPoints: chartPoints,
            selectedPeriodTotalSeconds: selectedPeriodTotalSeconds,
            totalListeningSeconds: totalListeningSeconds,
            silenceGapTimeSavedSeconds: silenceGapTimeSavedSeconds,
            playbackRateTimeSavedSeconds: playbackRateTimeSavedSeconds,
            averagePeriodSeconds: averagePeriodSeconds,
            bestPeriod: groupedTotals.max { $0.totalSeconds < $1.totalSeconds },
            trackedDayCount: trackedDayCount,
            averageTrackedDaySeconds: averageTrackedDaySeconds,
            bestTrackedDay: trackedDayTotals.max { $0.totalSeconds < $1.totalSeconds },
            trackingStartDate: trackingDates.min(),
            trackingEndDate: trackingDates.max(),
            podcastBreakdown: podcastBreakdown,
            shareTimeline: shareTimeline,
            selectedPeriodSessions: Array(selectedPeriodSessions),
            selectedPeriodSessionCount: selectedPeriodRawSessions.count,
            weekdayTotals: weekdayTotals,
            heatMap: heatMap,
            deviceBreakdown: deviceBreakdown,
            isUsingSummaryTotals: !summaryTotals.isEmpty,
            completedEpisodeCount: nil
        )

        if let canonicalSnapshot {
            snapshot = applyingCanonicalSnapshot(canonicalSnapshot, to: snapshot)
        }
    }

    @MainActor
    private func loadCanonicalStatisticsSnapshot(
        period: PlaySessionSummaryPeriod,
        start: Date,
        end: Date,
        podcastFeedURL: String?
    ) async -> ListeningStatisticsSnapshot? {
        guard let userStateContainer = ModelContainerManager.shared.preparedUserStateContainer else {
            return nil
        }
        if canonicalStatisticsAggregator == nil {
            canonicalStatisticsAggregator = ListeningStatisticsAggregationActor(
                modelContainer: userStateContainer
            )
        }
        guard let canonicalStatisticsAggregator else { return nil }
        let query = ListeningStatisticsQuery(
            period: period,
            start: start,
            end: end,
            podcastFeedURL: podcastFeedURL,
            calendar: .autoupdatingCurrent
        )
        return try? await canonicalStatisticsAggregator.snapshot(query: query)
    }

    @MainActor
    private func applyingCanonicalSnapshot(
        _ canonical: ListeningStatisticsSnapshot,
        to legacy: ListeningHistorySnapshot
    ) -> ListeningHistorySnapshot {
        var merged = legacy
        // A completed split migration can leave the old hourly/month summaries
        // intact while only a short tail of session rows reached UserState.
        // Keep the richer local history until the repair action can republish
        // the missing rows; otherwise the canonical path makes a real history
        // look empty simply because UserState is the newer store.
        let legacyHasMoreHistory = legacy.selectedPeriodTotalSeconds > canonical.totalSeconds + 1
        guard legacyHasMoreHistory == false else {
            merged.totalListeningSeconds = max(
                legacy.totalListeningSeconds,
                canonical.lifetimeTotalSeconds
            )
            merged.completedEpisodeCount = canonical.completedEpisodeCount
            return merged
        }
        merged.selectedPeriodTotalSeconds = canonical.totalSeconds
        merged.totalListeningSeconds = canonical.lifetimeTotalSeconds
        merged.silenceGapTimeSavedSeconds = canonical.silenceGapTimeSavedSeconds
        merged.playbackRateTimeSavedSeconds = canonical.playbackRateTimeSavedSeconds
        merged.chartPoints = canonical.buckets.map {
            ListeningOverviewPoint(date: $0.start, totalSeconds: $0.totalSeconds)
        }
        merged.groupedTotals = canonical.buckets.map {
            PeriodListeningTotal(start: $0.start, totalSeconds: $0.totalSeconds)
        }
        merged.averagePeriodSeconds = canonical.buckets.isEmpty
            ? 0
            : canonical.buckets.reduce(0) { $0 + $1.totalSeconds } / Double(canonical.buckets.count)
        merged.bestPeriod = canonical.buckets.max { $0.totalSeconds < $1.totalSeconds }
            .map { PeriodListeningTotal(start: $0.start, totalSeconds: $0.totalSeconds) }
        merged.podcastBreakdown = canonical.podcasts.map { rollup in
            let feed = rollup.feedURL.flatMap(URL.init(string:))
            return PodcastRollup(
                podcastName: rollup.podcastName,
                podcastFeed: feed,
                coverURL: coverURL(for: feed, podcastName: rollup.podcastName),
                totalSeconds: rollup.totalSeconds
            )
        }
        merged.shareTimeline = canonicalShareTimelineRollups(from: canonical)
        merged.selectedPeriodSessions = canonical.sessions
            .prefix(selectedPeriod == .forever ? 50 : Int.max)
            .map { session in
                RecentListeningSession(
                    id: session.id,
                    episodeTitle: session.episodeTitle ?? String(localized: "Unknown Episode"),
                    podcastName: session.podcastName ?? String(localized: "Unknown Podcast"),
                    listenedSeconds: periodContributionSeconds(for: session),
                    startTime: session.startedAt,
                    endedCleanly: session.endedCleanly,
                    startPosition: session.startPosition,
                    endPosition: session.endPosition,
                    sourceDeviceName: session.sourceDeviceName ?? session.deviceModel ?? String(localized: "Unknown device"),
                    deviceModel: session.deviceModel
                )
            }
        merged.selectedPeriodSessionCount = canonical.sessionCount
        merged.deviceBreakdown = canonical.devices.map { device in
            DeviceListeningRollup(
                id: device.deviceID,
                name: device.displayName,
                totalSeconds: device.totalSeconds,
                share: device.share
            )
        }
        merged.completedEpisodeCount = canonical.completedEpisodeCount
        merged.isUsingSummaryTotals = false

        let calendar = Calendar.autoupdatingCurrent
        var weekdaySeconds: [Int: Double] = [:]
        var secondsByWeekday = Dictionary(
            uniqueKeysWithValues: weekdayOrder.map { ($0, Array(repeating: 0.0, count: 24)) }
        )
        for pattern in canonical.patterns {
            weekdaySeconds[pattern.weekday, default: 0] += pattern.totalSeconds
            secondsByWeekday[pattern.weekday]?[pattern.hour] += pattern.totalSeconds
        }
        merged.weekdayTotals = weekdayOrder.enumerated().map { index, weekday in
            WeekdayListeningTotal(
                weekday: weekday,
                label: weekdayLabels[index],
                totalSeconds: weekdaySeconds[weekday] ?? 0
            )
        }
        merged.heatMap = ListeningHeatMapSnapshot(
            secondsByWeekday: secondsByWeekday,
            maxSeconds: max(secondsByWeekday.values.compactMap { $0.max() }.max() ?? 0, 1)
        )

        if let first = canonical.sessions.map(\.startedAt).min() {
            merged.trackingStartDate = first
            merged.trackingEndDate = canonical.sessions.map(\.startedAt).max()
            let dayTotals = Dictionary(grouping: canonical.sessions) { calendar.startOfDay(for: $0.startedAt) }
                .map { key, sessions in
                    PeriodListeningTotal(
                        start: key,
                        totalSeconds: sessions.reduce(0) { $0 + $1.listenedSeconds }
                    )
                }
            merged.trackedDayCount = dayTotals.count
            merged.averageTrackedDaySeconds = dayTotals.isEmpty
                ? 0
                : dayTotals.reduce(0) { $0 + $1.totalSeconds } / Double(dayTotals.count)
            merged.bestTrackedDay = dayTotals.max { $0.totalSeconds < $1.totalSeconds }
        }
        return merged
    }

    private func canonicalShareTimelineRollups(
        from canonical: ListeningStatisticsSnapshot
    ) -> [TopPodcastShareTimelineRollup] {
        struct BucketKey: Hashable {
            let hourStart: Date
            let feed: String
            let podcastName: String
        }

        let calendar = Calendar.autoupdatingCurrent
        var secondsByBucket: [BucketKey: Double] = [:]

        for session in canonical.sessions {
            let overlapStart = max(session.startedAt, canonical.start)
            let overlapEnd = min(session.endedAt, canonical.end)
            let overlapDuration = overlapEnd.timeIntervalSince(overlapStart)
            let wallDuration = session.endedAt.timeIntervalSince(session.startedAt)
            guard overlapDuration > 0, wallDuration > 0 else { continue }

            let contributedSeconds = max(0, session.listenedSeconds)
                * overlapDuration / wallDuration
            var cursor = overlapStart
            while cursor < overlapEnd {
                guard
                    let hourStart = calendar.dateInterval(of: .hour, for: cursor)?.start,
                    let nextHour = calendar.date(byAdding: .hour, value: 1, to: hourStart)
                else { break }

                let segmentEnd = min(nextHour, overlapEnd)
                let segmentDuration = segmentEnd.timeIntervalSince(cursor)
                guard segmentDuration > 0 else { break }

                let key = BucketKey(
                    hourStart: hourStart,
                    feed: session.feedURL,
                    podcastName: session.podcastName?.isEmpty == false
                        ? session.podcastName!
                        : String(localized: "Unknown Podcast")
                )
                secondsByBucket[key, default: 0] += contributedSeconds
                    * segmentDuration / overlapDuration
                cursor = segmentEnd
            }
        }

        return secondsByBucket.compactMap { key, totalSeconds in
            guard totalSeconds > 0 else { return nil }
            let feed = key.feed.isEmpty ? nil : URL(string: key.feed)
            return TopPodcastShareTimelineRollup(
                date: key.hourStart,
                podcastName: key.podcastName,
                podcastFeed: feed,
                coverURL: coverURL(for: feed, podcastName: key.podcastName),
                totalSeconds: totalSeconds
            )
        }
        .sorted { $0.date < $1.date }
    }

    /// Session rows can cross a calendar boundary. Keep their detail values
    /// consistent with the period total instead of showing the full raw row
    /// when only part of it belongs to the selected period.
    private func periodContributionSeconds(for session: ListeningStatisticsSessionValue) -> Double {
        guard selectedPeriod != .forever else { return max(0, session.listenedSeconds) }
        let end = nextPeriodStart(from: selectedPeriodStart, period: selectedPeriod)
        let overlapStart = max(session.startedAt, selectedPeriodStart)
        let overlapEnd = min(session.endedAt, end)
        let wallDuration = session.endedAt.timeIntervalSince(session.startedAt)
        guard overlapEnd > overlapStart, wallDuration > 0 else { return 0 }
        let fraction = min(1, max(0, overlapEnd.timeIntervalSince(overlapStart) / wallDuration))
        return max(0, session.listenedSeconds) * fraction
    }

    private func coverURL(for feed: URL?, podcastName: String) -> URL? {
        let archivedCovers = PodcastCoverArchive.coverFiles()
        if let feed,
           let podcast = podcasts.first(where: { podcast in
               guard let podcastFeed = podcast.feed else { return false }
               return podcastFeed == feed
                   || podcastFeed.podcastFeedComparisonKeys
                       .intersection(feed.podcastFeedComparisonKeys)
                       .isEmpty == false
           }) {
            return podcast.imageURL
                ?? archivedCovers.byFeed[podcast.feed?.absoluteString ?? feed.absoluteString]
                ?? archivedCovers.byFeed[feed.absoluteString]
        }
        return podcasts.first(where: { $0.title == podcastName })?.imageURL
            ?? feed.flatMap { archivedCovers.byFeed[$0.absoluteString] }
            ?? archivedCovers.byTitle[podcastName]
    }

    private func presentInitialShareGalleryIfNeeded() {
        guard presentShareGalleryOnAppear, didPresentInitialShareGallery == false else { return }
        guard snapshot.podcastBreakdown.isEmpty == false else { return }
        didPresentInitialShareGallery = true
        showInitialShareGallery = true
    }

    private func shareTopPodcasts(as design: TopPodcastShareDesign) {
        let rollups = design.usesAllItems
            ? snapshot.podcastBreakdown
            : Array(snapshot.podcastBreakdown.prefix(design.itemLimit))
        guard !rollups.isEmpty else { return }

        let totalListeningSeconds = snapshot.selectedPeriodTotalSeconds
        isPreparingPodcastShare = true
        Task {
            let items = await topPodcastShareItems(from: rollups)
            let renderedImage = renderTopPodcastShareImage(
                items: items,
                design: design,
                periodLabel: selectedSharePeriodLabel,
                dateRangeLabel: selectedShareDateRangeLabel,
                totalListeningSeconds: totalListeningSeconds,
                shareTitle: String(localized: "My Podcasts"),
                background: .current,
                renderSize: TopPodcastShareAspect.renderSize(for: TopPodcastShareAspect.defaultVideoSize),
                stats: selectedShareStats,
                period: selectedPeriod,
                periodStart: selectedPeriodStart,
                timelineEntries: [],
                usesMonthlyMiniMonthBackgrounds: false,
                durationFormatter: formatDuration
            )
            podcastShareImage = renderedImage
            showPodcastShareSheet = renderedImage != nil
            isPreparingPodcastShare = false
        }
    }

    private func accumulateListening(
        seconds: Double,
        on date: Date,
        calendar: Calendar,
        weekdaySeconds: inout [Int: Double],
        secondsByWeekday: inout [Int: [Double]]
    ) {
        let weekday = calendar.component(.weekday, from: date) - 1
        let hour = calendar.component(.hour, from: date)
        weekdaySeconds[weekday, default: 0] += seconds

        var hours = secondsByWeekday[weekday] ?? Array(repeating: 0, count: 24)
        if hours.indices.contains(hour) {
            hours[hour] += seconds
        }
        secondsByWeekday[weekday] = hours
    }

    private func shareTimelineRollups(
        stats: [ListeningStat],
        sessions: [PlaySession],
        daySummaries: [PlaySessionSummary],
        weekSummaries: [PlaySessionSummary],
        monthSummaries: [PlaySessionSummary],
        calendar: Calendar,
        coversByFeed: [String: URL?],
        coversByTitle: [String: URL?]
    ) -> [TopPodcastShareTimelineRollup] {
        let statRollups = stats.compactMap { stat -> TopPodcastShareTimelineRollup? in
            guard let date = stat.startOfHour, let totalSeconds = stat.totalSeconds, totalSeconds > 0 else { return nil }
            let feed = stat.podcastFeed
            let name = stat.podcastName ?? String(localized: "Unknown Podcast")
            return TopPodcastShareTimelineRollup(
                date: date,
                podcastName: name,
                podcastFeed: feed,
                coverURL: feed.flatMap { coversByFeed[$0.absoluteString] ?? nil } ?? coversByTitle[name] ?? nil,
                totalSeconds: totalSeconds
            )
        }

        let daysWithHourlyStats = Set(statRollups.map { calendar.startOfDay(for: $0.date) })
        let summaryRollups = daySummaries.compactMap { summary -> TopPodcastShareTimelineRollup? in
            guard
                let date = summary.periodStart,
                !daysWithHourlyStats.contains(calendar.startOfDay(for: date)),
                let totalSeconds = summary.totalSeconds,
                totalSeconds > 0
            else {
                return nil
            }

            let feed = summary.podcastFeed
            let name = summary.podcastName ?? String(localized: "Unknown Podcast")
            return TopPodcastShareTimelineRollup(
                date: date,
                podcastName: name,
                podcastFeed: feed,
                coverURL: feed.flatMap { coversByFeed[$0.absoluteString] ?? nil } ?? coversByTitle[name] ?? nil,
                totalSeconds: totalSeconds
            )
        }

        let weekRollups = fallbackSummaryRollups(
            summaries: weekSummaries,
            period: .week,
            existingRollups: statRollups + summaryRollups,
            calendar: calendar,
            coversByFeed: coversByFeed,
            coversByTitle: coversByTitle
        )
        let monthRollups = fallbackSummaryRollups(
            summaries: monthSummaries,
            period: .month,
            existingRollups: statRollups + summaryRollups + weekRollups,
            calendar: calendar,
            coversByFeed: coversByFeed,
            coversByTitle: coversByTitle
        )

        let persistedRollups = (statRollups + summaryRollups + weekRollups + monthRollups).sorted { $0.date < $1.date }
        if !persistedRollups.isEmpty {
            return persistedRollups
        }

        return sessions.compactMap { session -> TopPodcastShareTimelineRollup? in
            guard let startTime = session.startTime else { return nil }
            let totalSeconds = listenedSeconds(for: session)
            guard totalSeconds > 0 else { return nil }
            let feed = session.historyPodcastFeed
            let name = session.podcastName ?? String(localized: "Unknown Podcast")
            let hourStart = calendar.dateInterval(of: .hour, for: startTime)?.start ?? startTime
            return TopPodcastShareTimelineRollup(
                date: hourStart,
                podcastName: name,
                podcastFeed: feed,
                coverURL: feed.flatMap { coversByFeed[$0.absoluteString] ?? nil } ?? coversByTitle[name] ?? nil,
                totalSeconds: totalSeconds
            )
        }
        .sorted { $0.date < $1.date }
    }

    private func fallbackSummaryRollups(
        summaries: [PlaySessionSummary],
        period: PlaySessionSummaryPeriod,
        existingRollups: [TopPodcastShareTimelineRollup],
        calendar: Calendar,
        coversByFeed: [String: URL?],
        coversByTitle: [String: URL?]
    ) -> [TopPodcastShareTimelineRollup] {
        summaries.compactMap { summary -> TopPodcastShareTimelineRollup? in
            guard
                let date = summary.periodStart,
                let totalSeconds = summary.totalSeconds,
                totalSeconds > 0,
                !existingRollups.contains(where: { rollup in
                    rollup.podcastFeed == summary.podcastFeed
                    && isDate(rollup.date, inPeriodStarting: date, period: period, calendar: calendar)
                })
            else {
                return nil
            }

            let feed = summary.podcastFeed
            let name = summary.podcastName ?? String(localized: "Unknown Podcast")
            return TopPodcastShareTimelineRollup(
                date: date,
                podcastName: name,
                podcastFeed: feed,
                coverURL: feed.flatMap { coversByFeed[$0.absoluteString] ?? nil } ?? coversByTitle[name] ?? nil,
                totalSeconds: totalSeconds,
                coveragePeriod: period
            )
        }
    }

    private func isDate(
        _ date: Date,
        inPeriodStarting periodStart: Date,
        period: PlaySessionSummaryPeriod,
        calendar: Calendar
    ) -> Bool {
        let end: Date
        switch period {
        case .day:
            end = calendar.date(byAdding: .day, value: 1, to: periodStart) ?? periodStart
        case .week:
            end = calendar.date(byAdding: .weekOfYear, value: 1, to: periodStart) ?? periodStart
        case .month:
            end = calendar.date(byAdding: .month, value: 1, to: periodStart) ?? periodStart
        case .year:
            end = calendar.date(byAdding: .year, value: 1, to: periodStart) ?? periodStart
        case .forever:
            end = .distantFuture
        }
        return date >= periodStart && date < end
    }

    private func trackedDaysLabel(_ count: Int) -> String {
        count == 1 ? String(localized: "1 day tracked") : String(localized: "\(count) days tracked")
    }

    private var usesAnnualListeningBars: Bool {
        selectedPeriod == .forever
    }

    private var listeningTrendUnitLabel: String {
        switch selectedPeriod {
        case .year:
            return "month"
        case .forever:
            return "year"
        default:
            return selectedPeriodSingular.lowercased()
        }
    }

    private var listeningTrendXAxisDates: [Date] {
        guard usesAnnualListeningBars else {
            return snapshot.chartPoints.map(\.date)
        }

        let calendar = Calendar.current
        guard
            let firstDate = snapshot.chartPoints.map(\.date).min(),
            let lastDate = snapshot.chartPoints.map(\.date).max()
        else {
            return []
        }

        let firstYear = calendar.component(.year, from: firstDate)
        let lastYear = calendar.component(.year, from: lastDate)
        return (firstYear...lastYear).compactMap { year in
            calendar.date(from: DateComponents(year: year))
        }
    }

    private func listeningTrendXAxisLabel(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent

        switch selectedPeriod {
        case .day:
            formatter.setLocalizedDateFormatFromTemplate("ddMMM")
            return formatter.string(from: date)
        case .week:
            let week = Calendar.current.component(.weekOfYear, from: date)
            return String(format: "W%02d", week)
        case .month:
            formatter.setLocalizedDateFormatFromTemplate("MMM")
            return formatter.string(from: date)
        case .year:
            formatter.setLocalizedDateFormatFromTemplate("MMM")
            return formatter.string(from: date)
        case .forever:
            formatter.setLocalizedDateFormatFromTemplate("yyyy")
            return formatter.string(from: date)
        }
    }

    private func yearlyMonthlyChartPoints(
        summaries: [PlaySessionSummary],
        sessions: [PlaySession],
        yearStart: Date,
        yearEnd: Date
    ) -> [ListeningOverviewPoint] {
        let calendar = Calendar.current
        let summaryTotals = Dictionary(grouping: summaries.compactMap { summary -> (Date, Double)? in
            guard let start = summary.periodStart else { return nil }
            return (periodStart(for: start, period: .month), summary.totalSeconds ?? 0)
        }, by: \.0)
        .mapValues { values in
            values.reduce(0) { $0 + $1.1 }
        }

        let rawTotals = Dictionary(grouping: sessions.compactMap { session -> (Date, Double)? in
            guard
                let start = session.startTime,
                start >= yearStart,
                start < yearEnd
            else {
                return nil
            }
            return (periodStart(for: start, period: .month), listenedSeconds(for: session))
        }, by: \.0)
        .mapValues { values in
            values.reduce(0) { $0 + $1.1 }
        }

        let totals = summaryTotals.isEmpty ? rawTotals : summaryTotals
        let currentMonthStart = periodStart(for: Date(), period: .month)
        let finalMonthStart: Date
        if calendar.isDate(yearStart, equalTo: Date(), toGranularity: .year) {
            finalMonthStart = currentMonthStart
        } else {
            finalMonthStart = calendar.date(byAdding: .month, value: -1, to: yearEnd) ?? yearStart
        }

        var points: [ListeningOverviewPoint] = []
        var monthStart = yearStart
        while monthStart <= finalMonthStart && monthStart < yearEnd {
            points.append(
                ListeningOverviewPoint(
                    date: monthStart,
                    totalSeconds: totals[monthStart] ?? 0
                )
            )
            guard let nextMonth = calendar.date(byAdding: .month, value: 1, to: monthStart) else {
                break
            }
            monthStart = nextMonth
        }
        return points
    }

    private func summaryLoadingCard(title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.caption)
                .esaForeground(.secondary)
            ProgressView()
                .controlSize(.small)
            Text("Loading…")
                .font(.caption2)
                .esaForeground(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
    }

    @ViewBuilder
    private var completedEpisodesSummaryCard: some View {
        if let completedEpisodeCount = snapshot.completedEpisodeCount {
            summaryCard(
                title: String(localized: "Episodes Completed"),
                value: "\(completedEpisodeCount)",
                detail: String(localized: "Episodes with a recorded completion")
            )
        }
    }

    @ViewBuilder
    private var timeSavedSummaryCards: some View {
        summaryCard(
            title: String(localized: "Silence Saved"),
            value: formatSavedDuration(snapshot.silenceGapTimeSavedSeconds),
            detail: String(localized: "By reducing silence gaps")
        )
        summaryCard(
            title: String(localized: "Playback Speed Saved"),
            value: formatSavedDuration(snapshot.playbackRateTimeSavedSeconds),
            detail: String(localized: "By listening above 1x")
        )
    }

    private func summaryCard(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption)
                .esaForeground(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
            Text(detail)
                .font(.caption2)
                .esaForeground(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
    }

    private var listeningHeatMap: some View {
        let labelColumnWidth: CGFloat = 26
        let columnSpacing: CGFloat = 8
        let rowSpacing: CGFloat = 4
        let headerHeight: CGFloat = 16
        let cellHeight: CGFloat = 12
        let mapHeight = headerHeight + rowSpacing + CGFloat(24) * cellHeight + CGFloat(23) * rowSpacing

        return VStack(alignment: .leading, spacing: 10) {
            Text("Hour By Weekday")
                .font(.subheadline.weight(.semibold))

            GeometryReader { geometry in
                let availableWidth = geometry.size.width - labelColumnWidth - CGFloat(7) * columnSpacing
                let columnWidth = max(18, availableWidth / 7)

                HStack(alignment: .top, spacing: columnSpacing) {
                    VStack(alignment: .trailing, spacing: rowSpacing) {
                        Text("")
                            .font(.caption2)
                            .frame(width: labelColumnWidth, height: headerHeight)
                        ForEach(0..<24, id: \.self) { hour in
                            Text(String(format: "%02d", hour))
                                .font(.caption2.monospacedDigit())
                                .esaForeground(.secondary)
                                .frame(width: labelColumnWidth, height: cellHeight, alignment: .trailing)
                        }
                    }

                    ForEach(Array(weekdayOrder.enumerated()), id: \.offset) { index, weekday in
                        VStack(spacing: rowSpacing) {
                            Text(weekdayLabels[index])
                                .font(.caption2.weight(.semibold))
                                .esaForeground(.secondary)
                                .frame(width: columnWidth, height: headerHeight)

                            ForEach(0..<24, id: \.self) { hour in
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(heatColor(for: snapshot.heatMap.seconds(weekday: weekday, hour: hour)))
                                    .frame(width: columnWidth, height: cellHeight)
                            }
                        }
                    }
                }
            }
            .frame(height: mapHeight)

            HStack(spacing: 10) {
                Text("Less")
                    .font(.caption2)
                    .esaForeground(.secondary)
                LinearGradient(colors: [
                    heatColor(for: 0),
                    heatColor(for: snapshot.heatMap.maxSeconds * 0.35),
                    heatColor(for: snapshot.heatMap.maxSeconds)
                ], startPoint: .leading, endPoint: .trailing)
                .frame(height: 10)
                .clipShape(Capsule())
                Text("More")
                    .font(.caption2)
                    .esaForeground(.secondary)
            }
        }
    }

    private func listenedSeconds(for session: PlaySession) -> Double {
        max(0, (session.endTime ?? session.startTime ?? Date()).timeIntervalSince(session.startTime ?? Date()))
    }

    private func playbackRateTimeSaved(for session: PlaySession) -> Double {
        PlaybackRateSavingsCalculator.secondsSaved(in: session)
    }

    private func formatTimestamp(_ seconds: Double) -> String {
        let totalSeconds = Int(seconds.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainingSeconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%02d:%02d", minutes, remainingSeconds)
    }

    private func formatDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0m" }
        let totalSeconds = Int(seconds.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    private func formatSavedDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0s" }
        if seconds < 60 {
            return "\(Int(seconds.rounded()))s"
        }
        return formatDuration(seconds)
    }

    private func shortDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0m" }
        if seconds >= 3600 {
            return String(format: "%.1fh", seconds / 3600)
        }
        return "\(Int((seconds / 60).rounded()))m"
    }

    private var chartAccessibilitySummary: String {
        guard !snapshot.chartPoints.isEmpty else { return String(localized: "No listening data") }
        let total = snapshot.chartPoints.reduce(0) { $0 + $1.totalSeconds }
        let peak = snapshot.chartPoints.max { $0.totalSeconds < $1.totalSeconds }
        let peakValue = peak.map { " " + String(localized: "Peak: \(shortDuration($0.totalSeconds)).") } ?? ""
        return String(localized: "\(snapshot.chartPoints.count) time buckets totaling \(formatDuration(total)).\(peakValue) The list below provides the same period totals as text.")
    }

    private func busiestHourLabel(for heatMap: ListeningHeatMapSnapshot) -> String {
        let busiestHour = heatMap.secondsByWeekday.values
            .flatMap { $0.enumerated().map { (hour: $0.offset, seconds: $0.element) } }
            .max { $0.seconds < $1.seconds }

        guard let busiestHour, busiestHour.seconds > 0 else { return String(localized: "No data yet") }

        var components = DateComponents()
        components.calendar = .autoupdatingCurrent
        components.hour = busiestHour.hour

        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("j")

        guard let date = components.date else {
            return String(format: "%02d:00", busiestHour.hour)
        }
        return formatter.string(from: date)
    }

    private func periodLabel(for date: Date, period: PlaySessionSummaryPeriod) -> String {
        switch period {
        case .day:
            return localizedDateString(for: date)
        case .week:
            let end = Calendar.current.date(byAdding: .day, value: 6, to: date) ?? date
            return dateRangeLabel(start: date, end: end)
        case .month:
            return localizedMonthYearString(for: date)
        case .year:
            return localizedYearString(for: date)
        case .forever:
            return String(localized: "Forever")
        }
    }

    private func sharePeriodLabel(for date: Date, period: PlaySessionSummaryPeriod) -> String {
        switch period {
        case .day:
            return localizedDateString(for: date)
        case .week:
            let end = Calendar.current.date(byAdding: .day, value: 6, to: date) ?? date
            return dateRangeLabel(start: date, end: end)
        case .month:
            return localizedMonthYearString(for: date)
        case .year:
            return localizedYearString(for: date)
        case .forever:
            return String(localized: "Forever")
        }
    }

    private func periodDateRangeLabel(for date: Date, period: PlaySessionSummaryPeriod) -> String {
        if period == .forever {
            return foreverDateRangeLabel()
        }
        let calendar = Calendar.current
        let start = periodStart(for: date, period: period)
        let exclusivePeriodEnd = nextPeriodStart(from: start, period: period)
        let inclusivePeriodEnd = calendar.date(byAdding: .day, value: -1, to: exclusivePeriodEnd) ?? exclusivePeriodEnd
        let end = min(inclusivePeriodEnd, calendar.startOfDay(for: Date()))

        if calendar.isDate(start, inSameDayAs: end) {
            return localizedDateString(for: start)
        }

        let formatter = DateIntervalFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: start, to: end)
    }

    private func foreverDateRangeLabel() -> String {
        let preciseDates = snapshot.shareTimeline.map(\.date)
            + snapshot.selectedPeriodSessions.map(\.startTime)
        let summaryStarts = snapshot.groupedTotals.map(\.start)

        let start = preciseDates.min() ?? summaryStarts.min()
        guard let start else {
            return String(localized: "All time")
        }

        let summaryEnds = summaryStarts.map { calendarEnd(for: $0, period: .year) }
        let end = preciseDates.max() ?? summaryEnds.max() ?? start
        return dateRangeLabel(start: start, end: end)
    }

    private func calendarEnd(for start: Date, period: PlaySessionSummaryPeriod) -> Date {
        let calendar = Calendar.current
        let exclusiveEnd = nextPeriodStart(from: start, period: period)
        return calendar.date(byAdding: .day, value: -1, to: exclusiveEnd) ?? start
    }

    private func localizedDateString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    private func localizedMonthYearString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMM y")
        return formatter.string(from: date)
    }

    private func localizedYearString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("y")
        return formatter.string(from: date)
    }

    private func dateRangeLabel(start: Date, end: Date) -> String {
        let calendar = Calendar.current
        let cappedEnd = min(end, calendar.startOfDay(for: Date()))
        if calendar.isDate(start, inSameDayAs: cappedEnd) {
            return localizedDateString(for: start)
        }

        let formatter = DateIntervalFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: start, to: cappedEnd)
    }

    private func periodStart(for date: Date, period: PlaySessionSummaryPeriod) -> Date {
        let calendar = Calendar.current
        switch period {
        case .day:
            return calendar.startOfDay(for: date)
        case .week:
            let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
            return calendar.date(from: components) ?? calendar.startOfDay(for: date)
        case .month:
            let components = calendar.dateComponents([.year, .month], from: date)
            return calendar.date(from: components) ?? calendar.startOfDay(for: date)
        case .year:
            let components = calendar.dateComponents([.year], from: date)
            return calendar.date(from: components) ?? calendar.startOfDay(for: date)
        case .forever:
            return .distantPast
        }
    }

    private func nextPeriodStart(from date: Date, period: PlaySessionSummaryPeriod) -> Date {
        let calendar = Calendar.current
        let unit: Calendar.Component
        switch period {
        case .day:
            unit = .day
        case .week:
            unit = .weekOfYear
        case .month:
            unit = .month
        case .year:
            unit = .year
        case .forever:
            return .distantFuture
        }

        let next = calendar.date(byAdding: unit, value: 1, to: date) ?? date
        return periodStart(for: next, period: period)
    }

    private func moveSelectedPeriod(by amount: Int) {
        guard selectedPeriod != .forever else { return }
        let calendar = Calendar.current
        let unit: Calendar.Component
        switch selectedPeriod {
        case .day:
            unit = .day
        case .week:
            unit = .weekOfYear
        case .month:
            unit = .month
        case .year:
            unit = .year
        case .forever:
            return
        }

        guard let updated = calendar.date(byAdding: unit, value: amount, to: selectedPeriodStart) else { return }
        selectedPeriodStart = periodStart(for: updated, period: selectedPeriod)
    }

    private func periodStartByAdding(_ value: Int, to date: Date, period: PlaySessionSummaryPeriod) -> Date {
        let calendar = Calendar.current
        let unit: Calendar.Component
        switch period {
        case .day:
            unit = .day
        case .week:
            unit = .weekOfYear
        case .month:
            unit = .month
        case .year:
            unit = .year
        case .forever:
            return .distantPast
        }

        let shifted = calendar.date(byAdding: unit, value: value, to: date) ?? date
        return periodStart(for: shifted, period: period)
    }

    private func overviewPeriodCount(for period: PlaySessionSummaryPeriod) -> Int {
        switch period {
        case .day:
            return 120
        case .week:
            return 104
        case .month:
            return 60
        case .year:
            return 20
        case .forever:
            return 0
        }
    }

    private func lifetimeListeningSeconds(
        selectedPodcastFeedString: String?,
        selectedPodcastURL: URL?
    ) -> Double {
        let legacySummaryTotal = legacyLifetimeSummarySeconds(
            selectedPodcastFeedString: selectedPodcastFeedString,
            selectedPodcastURL: selectedPodcastURL
        )

        // An upgraded device's summaries already hold its whole history and keep
        // updating, so the total agrees with the other figures on this screen.
        if ModelContainerManager.shared.isFirstLibraryBuildRuntime == false,
           let legacySummaryTotal {
            return legacySummaryTotal
        }

        if StoreDevelopmentConfiguration.newStoreReadsEnabled,
           let syncedTotal = syncedLifetimeListeningSeconds(
               selectedPodcastFeedString: selectedPodcastFeedString
           ) {
            if let legacySummaryTotal {
                return max(syncedTotal, legacySummaryTotal)
            }
            return syncedTotal
        }

        if let legacySummaryTotal {
            return legacySummaryTotal
        }

        return legacyLifetimeSessionSeconds(
            selectedPodcastFeedString: selectedPodcastFeedString
        )
    }

    private func legacyLifetimeSummarySeconds(
        selectedPodcastFeedString: String?,
        selectedPodcastURL: URL?
    ) -> Double? {
        let endOfToday = Calendar.current.date(
            byAdding: .day,
            value: 1,
            to: Calendar.current.startOfDay(for: Date())
        ) ?? Date().addingTimeInterval(86_400)
        for period in [PlaySessionSummaryPeriod.month, .year] {
            let summaries = fetchSummariesInWindow(
                period: period,
                overviewStart: .distantPast,
                selectedPeriodEnd: endOfToday,
                selectedPodcastFeedString: selectedPodcastFeedString,
                selectedPodcastURL: selectedPodcastURL,
                lookbackPeriods: 0
            )
            if !summaries.isEmpty {
                return summaries.reduce(0) { $0 + max(0, $1.totalSeconds ?? 0) }
            }
        }

        return nil
    }

    private func legacyLifetimeSessionSeconds(
        selectedPodcastFeedString: String?
    ) -> Double {
        let endOfToday = Calendar.current.date(
            byAdding: .day,
            value: 1,
            to: Calendar.current.startOfDay(for: Date())
        ) ?? Date().addingTimeInterval(86_400)

        return fetchSessionsInWindow(
            overviewStart: .distantPast,
            selectedPeriodEnd: endOfToday,
            selectedPodcastFeedString: selectedPodcastFeedString
        ).reduce(0) { $0 + listenedSeconds(for: $1) }
    }

    /// Lifetime listening for the account, from the synced store.
    ///
    /// One rule, and it holds because there is nothing else in the synced store
    /// to reconcile against: the frozen pre-split baseline, plus every session
    /// recorded since. `isLegacyMigrated` rows are the sessions the migration
    /// copied out of the legacy store, and the baseline was computed from
    /// aggregates that already contain them, so counting them again is exactly
    /// the double-count this design removes.
    ///
    /// The fallback matters on a device that has not captured a baseline yet —
    /// there, the migrated rows are the only record of the pre-split era.
    private func syncedLifetimeListeningSeconds(
        selectedPodcastFeedString: String?
    ) -> Double? {
        guard ModelContainerManager.shared.preparedUserStateContainer != nil else {
            return nil
        }
        let baseline = syncedBaselineSeconds(
            selectedPodcastFeedString: selectedPodcastFeedString
        )
        // The baseline already holds what the legacy summaries held when it was
        // captured, including sessions that were also written as live history.
        let baselineCapturedAt = baseline == nil ? nil : latestBaselineCaptureDate()
        let live = syncedHistoryRows(
            scope: .live,
            selectedPodcastFeedString: selectedPodcastFeedString
        ).reduce(0.0) { total, row in
            if let baselineCapturedAt, row.startedAt < baselineCapturedAt { return total }
            return total + max(0, row.listenedSeconds)
        }
        let migrated = syncedHistoryListeningSeconds(
            selectedPodcastFeedString: selectedPodcastFeedString,
            migratedOnly: true
        )
        guard baseline != nil || live > 0 || migrated > 0 else { return nil }
        return AccountListeningTotals.lifetimeSeconds(
            baselineSeconds: baseline,
            liveSeconds: live,
            migratedSeconds: migrated
        )
    }

    private func latestBaselineCaptureDate() -> Date? {
        guard let container = ModelContainerManager.shared.preparedUserStateContainer else {
            return nil
        }
        return ((try? ModelContext(container).fetch(FetchDescriptor<ListeningBaselineSync>())) ?? [])
            .map(\.capturedAt)
            .max()
    }

    /// The frozen pre-split total for the selected scope, or `nil` when this
    /// account has no baseline (a device that installed after the split).
    private func syncedBaselineSeconds(
        selectedPodcastFeedString: String?
    ) -> Double? {
        guard let container = ModelContainerManager.shared.preparedUserStateContainer else {
            return nil
        }
        let rows = (try? ModelContext(container).fetch(
            FetchDescriptor<ListeningBaselineSync>()
        )) ?? []
        guard rows.isEmpty == false else { return nil }

        guard let selectedPodcastFeedString,
              let selectedURL = URL(string: selectedPodcastFeedString) else {
            // Prefer the per-feed rows. A historical all-podcasts row is only a
            // fallback; adding both would count the same listening twice.
            let perFeed = rows.filter { $0.feedURL != ListeningBaselineSync.allPodcastsFeedURL }
            let scoped = perFeed.isEmpty ? rows : perFeed
            return ListeningBaselineSync.oncePerFeed(scoped).reduce(0) { $0 + max(0, $1.totalSeconds) }
        }
        let selectedKeys = selectedURL.podcastFeedComparisonKeys
        let matching = rows.filter { row in
            guard let feed = URL(string: row.feedURL) else { return false }
            return feed.podcastFeedComparisonKeys.isDisjoint(with: selectedKeys) == false
        }
        guard matching.isEmpty == false else { return nil }
        return ListeningBaselineSync.oncePerFeed(matching).reduce(0) { $0 + max(0, $1.totalSeconds) }
    }

    /// Which session rows a total is allowed to include.
    ///
    /// Migrated rows are already inside the frozen baseline. Naming the two sets
    /// is what stops "include everything" from silently becoming a double-count
    /// the next time one of these call sites is edited.
    private enum SyncedHistoryScope {
        /// Sessions recorded since the migration. Adds to the baseline.
        case live
        /// Sessions the migration copied from the legacy store. Already inside
        /// the baseline; only counted when this account has no baseline.
        case migrated
    }

    private func syncedHistoryRows(
        scope: SyncedHistoryScope,
        selectedPodcastFeedString: String?
    ) -> [ListeningHistorySync] {
        guard let container = ModelContainerManager.shared.preparedUserStateContainer else {
            return []
        }
        let context = ModelContext(container)
        let selectedKeys = selectedPodcastFeedString
            .flatMap(URL.init(string:))?
            .podcastFeedComparisonKeys
        var newestByIdentity: [String: ListeningHistorySync] = [:]
        var offset = 0
        let pageSize = 250
        while true {
            var descriptor = FetchDescriptor<ListeningHistorySync>()
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = pageSize
            let page = (try? context.fetch(descriptor)) ?? []
            guard page.isEmpty == false else { break }
            for record in page {
                guard record.isLegacyMigrated == (scope == .migrated) else { continue }
                if let selectedKeys {
                    guard let feed = URL(string: record.feedURL),
                          feed.podcastFeedComparisonKeys
                            .isDisjoint(with: selectedKeys) == false else { continue }
                }
                // The same session can arrive twice with different ids after a
                // re-publish; keep the newest per canonical identity.
                let key = ListeningHistoryIdentity.canonicalAggregationKey(for: record)
                if let existing = newestByIdentity[key] {
                    if record.updatedAt > existing.updatedAt {
                        newestByIdentity[key] = record
                    }
                } else {
                    newestByIdentity[key] = record
                }
            }
            offset += page.count
            if page.count < pageSize { break }
        }
        return Array(newestByIdentity.values)
    }

    private func syncedHistoryListeningSeconds(
        selectedPodcastFeedString: String?,
        migratedOnly: Bool
    ) -> Double {
        syncedHistoryRows(
            scope: migratedOnly ? .migrated : .live,
            selectedPodcastFeedString: selectedPodcastFeedString
        ).reduce(0) { $0 + max(0, $1.listenedSeconds) }
    }

    /// Listening by device, as shares of the account total.
    ///
    /// Derived from the session rows rather than from per-device aggregates.
    /// `ListeningHistorySync` already carries `sourceDeviceID`, `sourceDeviceName`
    /// and `deviceModel`, so the attribution the breakdown needs is in the same
    /// rows the total comes from — which is why the account total and the shares
    /// can no longer disagree.
    ///
    /// The pre-split baseline has no device attribution (it predates it), so it
    /// appears as a single "Migrated history" row on the lifetime view only.
    private func syncedDeviceBreakdown(
        period: PlaySessionSummaryPeriod,
        periodStart: Date,
        selectedPodcastFeedString: String?
    ) -> [DeviceListeningRollup] {
        let rows = syncedHistoryRows(
            scope: .live,
            selectedPodcastFeedString: selectedPodcastFeedString
        )
        // A session belongs to the period its playback started in. Splitting one
        // across a boundary would be more precise and would make the shares stop
        // adding to the total, which is the property this view is for.
        let scoped = period == .forever
            ? rows
            : rows.filter {
                isSamePeriodStart($0.startedAt, as: periodStart, period: period)
            }

        var secondsByDevice: [String: Double] = [:]
        var nameByDevice: [String: (name: String, updatedAt: Date)] = [:]
        for record in scoped {
            let deviceID = record.sourceDeviceID
            secondsByDevice[deviceID, default: 0] += max(0, record.listenedSeconds)
            let name = record.sourceDeviceName
                .flatMap { $0 == "This device" ? nil : $0 }
                ?? record.deviceModel
                ?? String(localized: "Unknown device")
            if record.updatedAt > (nameByDevice[deviceID]?.updatedAt ?? .distantPast) {
                nameByDevice[deviceID] = (name, record.updatedAt)
            }
        }

        let liveSeconds = secondsByDevice.values.reduce(0, +)
        let summarySeconds = legacySummarySeconds(
            period: period,
            periodStart: periodStart,
            selectedPodcastFeedString: selectedPodcastFeedString
        )
        let historicalSeconds = max(0, summarySeconds - liveSeconds)
        let baseline = period == .forever
            ? syncedBaselineSeconds(selectedPodcastFeedString: selectedPodcastFeedString)
                ?? historicalSeconds
            : (historicalSeconds > 0 ? historicalSeconds : nil)

        return AccountListeningTotals.deviceShares(
            secondsByDevice: secondsByDevice,
            baselineSeconds: baseline
        ).map { share in
            DeviceListeningRollup(
                id: share.deviceID,
                name: share.deviceID == ListeningDeviceIdentity.legacySharedID
                    ? String(localized: "Migrated history")
                    : nameByDevice[share.deviceID]?.name ?? String(localized: "Unknown device"),
                totalSeconds: share.seconds,
                share: share.share
            )
        }
    }

    private func legacySummarySeconds(
        period: PlaySessionSummaryPeriod,
        periodStart: Date,
        selectedPodcastFeedString: String?
    ) -> Double {
        let selectedPodcastURL = selectedPodcastFeedString.flatMap(URL.init(string:))
        let end = period == .forever
            ? Date().addingTimeInterval(86_400)
            : nextPeriodStart(from: periodStart, period: period)
        let candidatePeriods: [PlaySessionSummaryPeriod] = {
            switch period {
            case .year, .forever:
                return [.month, .year]
            default:
                return [period]
            }
        }()

        for summaryPeriod in candidatePeriods {
            let summaries = fetchSummariesInWindow(
                period: summaryPeriod,
                overviewStart: period == .forever ? .distantPast : periodStart,
                selectedPeriodEnd: end,
                selectedPodcastFeedString: selectedPodcastFeedString,
                selectedPodcastURL: selectedPodcastURL,
                lookbackPeriods: 0
            )
            if summaries.isEmpty == false {
                return summaries.reduce(0) { $0 + max(0, $1.totalSeconds ?? 0) }
            }
        }
        return 0
    }

    private func hasAnySummary() -> Bool {
        var descriptor = FetchDescriptor<PlaySessionSummary>()
        descriptor.fetchLimit = 1
        return ((try? modelContext.fetch(descriptor)) ?? []).isEmpty == false
    }

    private func hasAnySession() -> Bool {
        var descriptor = FetchDescriptor<PlaySession>()
        descriptor.fetchLimit = 1
        return ((try? modelContext.fetch(descriptor)) ?? []).isEmpty == false
    }

    private func fetchSummariesInWindow(
        period: PlaySessionSummaryPeriod,
        overviewStart: Date,
        selectedPeriodEnd: Date,
        selectedPodcastFeedString: String?,
        selectedPodcastURL: URL?,
        lookbackPeriods: Int
    ) -> [PlaySessionSummary] {
        let periodRawValue = period.rawValue

        let primary: [PlaySessionSummary] = {
            let predicate: Predicate<PlaySessionSummary>
            if let selectedPodcastURL {
                predicate = #Predicate<PlaySessionSummary> { summary in
                    summary.periodKind == periodRawValue
                    && summary.periodStart != nil
                    && summary.periodStart! >= overviewStart
                    && summary.periodStart! < selectedPeriodEnd
                    && summary.podcastFeed == selectedPodcastURL
                }
            } else {
                predicate = #Predicate<PlaySessionSummary> { summary in
                    summary.periodKind == periodRawValue
                    && summary.periodStart != nil
                    && summary.periodStart! >= overviewStart
                    && summary.periodStart! < selectedPeriodEnd
                }
            }
            let descriptor = FetchDescriptor<PlaySessionSummary>(
                predicate: predicate,
                sortBy: [SortDescriptor(\.periodStart, order: .reverse)]
            )
            return (try? modelContext.fetch(descriptor)) ?? []
        }()

        if !primary.isEmpty {
            return primary
        }

        let fallbackDescriptor = FetchDescriptor<PlaySessionSummary>(
            sortBy: [SortDescriptor(\.periodStart, order: .reverse)]
        )
        let fallback = (try? modelContext.fetch(fallbackDescriptor)) ?? []
        return fallback.filter { summary in
            guard
                summary.periodKind == periodRawValue,
                let start = summary.periodStart,
                start >= overviewStart,
                start < selectedPeriodEnd
            else { return false }

            if let selectedPodcastFeedString {
                return summary.podcastFeed?.absoluteString == selectedPodcastFeedString
            }
            return true
        }
    }

    private func fetchSessionsInWindow(
        overviewStart: Date,
        selectedPeriodEnd: Date,
        selectedPodcastFeedString: String?
    ) -> [PlaySession] {
        let isAllTime = overviewStart == .distantPast
        let primary: [PlaySession] = {
            let predicate = #Predicate<PlaySession> { session in
                session.startTime != nil
                && session.startTime! >= overviewStart
                && session.startTime! < selectedPeriodEnd
            }
            var descriptor = FetchDescriptor<PlaySession>(
                predicate: predicate,
                sortBy: [SortDescriptor(\.startTime, order: .reverse)]
            )
            if !isAllTime {
                descriptor.fetchLimit = 2500
            }
            return (try? modelContext.fetch(descriptor)) ?? []
        }()

        let applyPodcastFilter: ([PlaySession]) -> [PlaySession] = { sessions in
            sessions.filter { session in
                selectedPodcastFeedString == nil || session.historyPodcastFeed?.absoluteString == selectedPodcastFeedString
            }
        }

        if !primary.isEmpty {
            return applyPodcastFilter(primary)
        }

        var fallbackDescriptor = FetchDescriptor<PlaySession>(
            sortBy: [SortDescriptor(\.startTime, order: .reverse)]
        )
        if !isAllTime {
            fallbackDescriptor.fetchLimit = 5000
        }
        let fallback = (try? modelContext.fetch(fallbackDescriptor)) ?? []
        return applyPodcastFilter(
            fallback.filter { session in
                guard let start = session.startTime else { return false }
                return start >= overviewStart && start < selectedPeriodEnd
            }
        )
    }

    private func fetchListeningStatsInPeriod(
        selectedPeriodStart: Date,
        selectedPeriodEnd: Date,
        selectedPodcastFeedString: String?,
        selectedPodcastURL: URL?
    ) -> [ListeningStat] {
        let isAllTime = selectedPeriodStart == .distantPast
        let primary: [ListeningStat] = {
            let predicate: Predicate<ListeningStat>
            if let selectedPodcastURL {
                predicate = #Predicate<ListeningStat> { stat in
                    stat.startOfHour != nil
                    && stat.startOfHour! >= selectedPeriodStart
                    && stat.startOfHour! < selectedPeriodEnd
                    && stat.podcastFeed == selectedPodcastURL
                }
            } else {
                predicate = #Predicate<ListeningStat> { stat in
                    stat.startOfHour != nil
                    && stat.startOfHour! >= selectedPeriodStart
                    && stat.startOfHour! < selectedPeriodEnd
                }
            }
            let descriptor = FetchDescriptor<ListeningStat>(predicate: predicate)
            return (try? modelContext.fetch(descriptor)) ?? []
        }()

        if !primary.isEmpty {
            return primary
        }

        var fallbackDescriptor = FetchDescriptor<ListeningStat>(
            sortBy: [SortDescriptor(\.startOfHour, order: .reverse)]
        )
        if !isAllTime {
            fallbackDescriptor.fetchLimit = 24 * 90
        }
        let fallback = (try? modelContext.fetch(fallbackDescriptor)) ?? []
        return fallback.filter { stat in
            guard let hour = stat.startOfHour, hour >= selectedPeriodStart, hour < selectedPeriodEnd else {
                return false
            }
            if let selectedPodcastFeedString {
                return stat.podcastFeed?.absoluteString == selectedPodcastFeedString
            }
            return true
        }
    }

    private func isSamePeriodStart(_ lhs: Date, as rhs: Date, period: PlaySessionSummaryPeriod) -> Bool {
        let calendar = Calendar.current
        switch period {
        case .day:
            return calendar.isDate(lhs, inSameDayAs: rhs)
        case .week:
            return calendar.isDate(lhs, equalTo: rhs, toGranularity: .weekOfYear)
        case .month:
            return calendar.isDate(lhs, equalTo: rhs, toGranularity: .month)
        case .year:
            return calendar.isDate(lhs, equalTo: rhs, toGranularity: .year)
        case .forever:
            return true
        }
    }

    private func heatColor(for seconds: Double) -> Color {
        let intensity = min(max(seconds / snapshot.heatMap.maxSeconds, 0), 1)
        return Color.accentColor.opacity(0.12 + intensity * 0.88)
    }
}

private struct RecentListeningSessionRow: View {
    let session: RecentListeningSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.episodeTitle)
                        .font(.headline)
                    Text(session.podcastName)
                        .font(.caption)
                        .esaForeground(.secondary)
                }
                Spacer()
                Text(Self.formatDuration(session.listenedSeconds))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
            }

            HStack {
                Text(session.startTime, format: .dateTime.month().day().hour().minute())
                Spacer()
                Text(session.endedCleanly ? "Ended cleanly" : "Recovered / interrupted")
            }
            .font(.caption)
            .esaForeground(.secondary)

            Label(
                session.deviceModel.map { "\(session.sourceDeviceName) · \($0)" }
                    ?? session.sourceDeviceName,
                systemImage: "iphone.and.arrow.forward"
            )
            .font(.caption)
            .esaForeground(.secondary)

            if let startPosition = session.startPosition, let endPosition = session.endPosition {
                Text("From \(Self.formatTimestamp(startPosition)) to \(Self.formatTimestamp(endPosition))")
                    .font(.caption)
                    .esaForeground(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private static func formatTimestamp(_ seconds: Double) -> String {
        let totalSeconds = Int(seconds.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainingSeconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%02d:%02d", minutes, remainingSeconds)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0m" }
        let totalSeconds = Int(seconds.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }
}

private struct ListeningSessionsListView: View {
    let sessions: [RecentListeningSession]
    let title: String
    let subtitle: String

    var body: some View {
        List {
            Section {
                ForEach(sessions) { session in
                    RecentListeningSessionRow(session: session)
                }
            } header: {
                Text(subtitle)
            }
        }
        .listStyle(.inset)
        .navigationTitle(title)
        .platformInlineNavigationTitle()
    }
}

#Preview {
    NavigationStack {
        StatisticsView()
    }
}
