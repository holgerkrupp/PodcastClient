import SwiftUI

/// Shared queue page geometry. The filter header stays in the top safe-area
/// bar while each page state owns the full-height region below it.
struct QueuePageLayout<Content: View>: View {
    let projection: QueueProjection
    @Binding var filterState: QueueFilterState
    let hidesEmptySummary: Bool
    let content: Content
    @Environment(\.usesSidebarPages) private var usesSidebarPages

    init(
        projection: QueueProjection,
        filterState: Binding<QueueFilterState>,
        hidesEmptySummary: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.projection = projection
        _filterState = filterState
        self.hidesEmptySummary = hidesEmptySummary
        self.content = content()
    }

    var body: some View {
        if usesSidebarPages {
            // The filter is one toolbar menu and the summary is the subtitle,
            // so the whole window height belongs to the episodes.
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .platformNavigationSubtitle(summary)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        QueueFilterBar(projection: projection, filterState: $filterState)
                    }
                }
        } else {
            contentBelowBar
        }
    }

    private var contentBelowBar: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .safeAreaBar(edge: .top, alignment: .leading, spacing: 0) {
                QueueFilterBar(
                    projection: projection,
                    filterState: $filterState,
                    hidesEmptySummary: hidesEmptySummary
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var summary: String {
        guard hidesEmptySummary == false || projection.count > 0 else { return "" }
        let filtered = projection.filtered(using: filterState)
        return QueueProjectionFormatting.countAndDuration(
            count: filtered.count,
            duration: filtered.knownRemainingDuration,
            hasUnknownDuration: filtered.hasUnknownDuration
        )
    }
}

/// Temporary, scene-local filters for an ordered playlist projection.
/// Filtering never changes playlist membership, order, or playback context.
struct QueueFilterBar: View {
    let projection: QueueProjection
    @Binding var filterState: QueueFilterState
    var hidesEmptySummary = false
    @Environment(\.usesSidebarPages) private var usesSidebarPages
#if os(visionOS)
    private static let chipSize = ControlSize.regular
#else
    private static let chipSize = ControlSize.small
#endif
    @State private var showingCustomDuration = false
    @State private var customDurationText = ""

    private var filteredProjection: QueueProjection {
        projection.filtered(using: filterState)
    }

    private var podcastTitles: [String] {
        Array(Set(projection.entries.map(\.podcastTitle).filter { !$0.isEmpty }))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private var categories: [String] {
        Array(Set(projection.entries.flatMap(\.categories)))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var body: some View {
        Group {
            if usesSidebarPages {
                moreFiltersMenu
            } else {
                filterBar
            }
        }
        .sheet(isPresented: $showingCustomDuration) {
            customDurationSheet
        }
    }

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterButton(
                        String(localized: "All"),
                        systemImage: "line.3.horizontal.decrease.circle",
                        isSelected: filterState.isFiltering == false
                    ) {
                        filterState.clear()
                    }

                    filterButton(
                        String(localized: "In Progress"),
                        systemImage: "play.circle",
                        isSelected: filterState.inProgress
                    ) {
                        filterState.inProgress.toggle()
                    }

                    filterButton(
                        String(localized: "Short"),
                        systemImage: "timer",
                        isSelected: filterState.isShortSelected
                    ) {
                        if filterState.isShortSelected {
                            filterState.maximumDurationMinutes = nil
                        } else {
                            filterState.maximumDurationMinutes = QueueFilterState.defaultShortDurationMinutes
                            filterState.minimumDurationMinutes = nil
                        }
                    }

                    filterButton(
                        String(localized: "Downloaded"),
                        systemImage: "arrow.down.circle",
                        isSelected: filterState.downloadedOnly
                    ) {
                        filterState.downloadedOnly.toggle()
                    }

                    moreFiltersMenu
                }
                .padding(.horizontal)
            }

            if hidesEmptySummary == false || projection.count > 0 {
                Text(
                    QueueProjectionFormatting.countAndDuration(
                        count: filteredProjection.count,
                        duration: filteredProjection.knownRemainingDuration,
                        hasUnknownDuration: filteredProjection.hasUnknownDuration
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
                .accessibilityLabel(summaryAccessibilityLabel)
            }
        }
        .padding(.vertical, 8)
    }

    private var summaryAccessibilityLabel: String {
        let count = filteredProjection.count
        if let duration = QueueProjectionFormatting.duration(filteredProjection.knownRemainingDuration) {
            return String(localized: "\(count) episodes, \(duration) remaining")
        }
        return String(localized: "\(count) episodes")
    }

    @ViewBuilder
    private var moreFiltersMenu: some View {
        if usesSidebarPages {
            Menu {
                Toggle("In Progress", systemImage: "play.circle", isOn: $filterState.inProgress)
                Toggle("Downloaded", systemImage: "arrow.down.circle", isOn: $filterState.downloadedOnly)
                Divider()
                filterChoices
            } label: {
                Label("Filter", systemImage: filterState.isFiltering
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease")
            }
            .help("Filter")
            .accessibilityLabel(menuAccessibilityLabel)
        } else {
            Menu {
                filterChoices
            } label: {
                Label {
                    if filterState.activeFilterCount > 0 {
                        Text("More (\(filterState.activeFilterCount))")
                    } else {
                        Text("More Filters")
                    }
                } icon: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(Self.chipSize)
            .accessibilityLabel(menuAccessibilityLabel)
        }
    }

    private var menuAccessibilityLabel: LocalizedStringKey {
        filterState.activeFilterCount > 0
            ? "More filters, \(filterState.activeFilterCount) active"
            : "More Filters"
    }

    @ViewBuilder
    private var filterChoices: some View {
        durationMenu

        if podcastTitles.isEmpty == false {
            Menu("Podcast") {
                Button {
                    filterState.podcastTitle = nil
                } label: {
                    filterChoiceLabel(String(localized: "All podcasts"), isSelected: filterState.podcastTitle == nil)
                }
                ForEach(podcastTitles, id: \.self) { title in
                    Button {
                        filterState.podcastTitle = title
                    } label: {
                        filterChoiceLabel(title, isSelected: filterState.podcastTitle == title)
                    }
                }
            }
        }

        if categories.isEmpty == false {
            Menu("Category") {
                Button {
                    filterState.category = nil
                } label: {
                    filterChoiceLabel(String(localized: "All categories"), isSelected: filterState.category == nil)
                }
                ForEach(categories, id: \.self) { category in
                    Button {
                        filterState.category = category
                    } label: {
                        filterChoiceLabel(category, isSelected: filterState.category == category)
                    }
                }
            }
        }

        if filterState.isFiltering {
            Divider()
            Button("Clear Filters", role: .destructive) {
                filterState.clear()
            }
        }
    }

    @ViewBuilder
    private var durationMenu: some View {
        Menu("Duration") {
            durationChoice(String(localized: "Any duration"), minimum: nil, maximum: nil)
            durationChoice("Under 15 minutes", minimum: nil, maximum: 15)
            durationChoice("Under 30 minutes", minimum: nil, maximum: 30)
            durationChoice("Under 60 minutes", minimum: nil, maximum: 60)
            durationChoice("15–30 minutes", minimum: 15, maximum: 30)
            Divider()
            Button("Custom maximum…") {
                customDurationText = filterState.maximumDurationMinutes.map(Self.formatMinutes) ?? ""
                showingCustomDuration = true
            }
        }
    }

    private var customDurationSheet: some View {
        NavigationStack {
            Form {
                TextField("Maximum minutes", text: $customDurationText)
                Text("Episodes without a known duration are excluded from duration filters.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .navigationTitle("Custom Duration")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingCustomDuration = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        let value = Double(customDurationText.replacingOccurrences(of: ",", with: "."))
                        if let value, value > 0, value.isFinite {
                            filterState.minimumDurationMinutes = nil
                            filterState.maximumDurationMinutes = value
                        }
                        showingCustomDuration = false
                    }
                    .disabled(Double(customDurationText.replacingOccurrences(of: ",", with: ".")) ?? 0 <= 0)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private static func formatMinutes(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private func durationChoice(
        _ title: String,
        minimum: Double?,
        maximum: Double?
    ) -> some View {
        Button {
            filterState.minimumDurationMinutes = minimum
            filterState.maximumDurationMinutes = maximum
        } label: {
            filterChoiceLabel(
                title,
                isSelected: filterState.minimumDurationMinutes == minimum
                    && filterState.maximumDurationMinutes == maximum
            )
        }
    }

    private func filterButton(
        _ title: String,
        systemImage: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.bordered)
        .controlSize(Self.chipSize)
#if os(visionOS)
        // A .secondary tint fills the chip almost white behind a white label.
        .tint(isSelected ? .accentColor : .gray)
#else
        .tint(isSelected ? .accentColor : .secondary)
#endif
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func filterChoiceLabel(_ title: String, isSelected: Bool) -> some View {
        HStack {
            Text(title)
            if isSelected {
                Spacer()
                Image(systemName: "checkmark")
            }
        }
    }
}
