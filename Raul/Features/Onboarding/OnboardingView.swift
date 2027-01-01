import SwiftUI
import ESADesignKit

enum OnboardingPreferenceKeys {
    static let didCompleteOnboarding = "didCompleteOnboarding"
}

/// The ways to get the first podcasts, offered on the first page of the setup.
enum FirstPodcastSource: CaseIterable {
    case importFile
    case search
    case topCharts
}

struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedPage = 0
    @AppStorage(UpNextVisualDesignPreference.storageKey, store: UpNextVisualDesignPreference.appDefaults())
    private var storedVisualStyle = ESAVisualStyle.artwork.rawValue
    @State private var selectedVisualStyle: ESAVisualStyle

    private let requiresInitialCloudImport: Bool
    /// Settings shows the tour without it: the listener has podcasts already.
    private let onAddPodcasts: ((FirstPodcastSource) -> Void)?

    init(
        requiresInitialCloudImport: Bool = false,
        onAddPodcasts: ((FirstPodcastSource) -> Void)? = nil
    ) {
        self.requiresInitialCloudImport = requiresInitialCloudImport
        self.onAddPodcasts = onAddPodcasts
        let rawStyle = UpNextVisualDesignPreference.appDefaults().string(forKey: UpNextVisualDesignPreference.storageKey) ?? ESAVisualStyle.artwork.rawValue
        _selectedVisualStyle = State(initialValue: ESAVisualStyle(rawValue: rawStyle) ?? .artwork)
    }

    private func finish() {
        storedVisualStyle = selectedVisualStyle.rawValue
        WidgetAppearancePublisher.publishAndReloadDebounced()
        dismiss()
    }

    private func addPodcasts(from source: FirstPodcastSource) {
        onAddPodcasts?(source)
        finish()
    }

    private func pages(for layout: AdaptiveAppLayout) -> [OnboardingPage] {
        // The page with the choices takes the place of these two.
        let introduction = onAddPodcasts == nil ? [
            OnboardingPage(
                title: "Welcome to Up Next",
                summary: "Up Next helps you collect new podcast episodes, choose what is worth hearing, and keep one clear playback list.",
                systemImage: "play.circle.fill",
                tint: .accentColor,
                bullets: [
                    "Subscribe to podcasts from search, categories, hot podcasts, or an OPML import.",
                    "Fresh episodes arrive in Inbox first unless your settings send them directly to a playlist.",
                    "The player follows your playlist order and keeps playback ready across the app."
                ]
            ),
            OnboardingPage(
                title: "Subscribe",
                summary: "Use Add to find shows by name, paste a feed URL, browse categories, or import your subscriptions.",
                systemImage: "plus.circle.fill",
                tint: .green,
                bullets: [
                    layout.usesSidebar
                        ? "Select Search in the sidebar."
                        : "Select the Search tab (magnifying glass).",
                    "Search for a podcast or paste its RSS feed URL.",
                    "Select Subscribe to add the show to your library and start receiving episodes."
                ]
            )
        ] : []
        return introduction + [
            OnboardingPage(
                title: "Inbox",
                summary: "Inbox is the calm sorting place for new episodes before they join your listening queue.",
                systemImage: "tray.fill",
                tint: .orange,
                bullets: [
                    "Review newly found episodes without cluttering your playlist.",
                    "Move episodes you want to hear into a playlist.",
                    "Adding an episode to a playlist removes it from Inbox. You can also remove it directly when you are done triaging."
                ]
            ),
            OnboardingPage(
                title: "Playlists",
                summary: "Playlists decide what plays next. Keep one main Up Next queue or create separate lists for different moods.",
                systemImage: "text.line.first.and.arrowtriangle.forward",
                tint: .blue,
                bullets: [
                    "Add episodes from Inbox, Library, or podcast detail screens.",
                    "Reorder episodes manually when your listening priorities change.",
                    "Use Settings to choose where new episodes from subscriptions should go."
                ]
            )
        ]
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = AdaptiveAppLayout.resolve(
                width: geometry.size.width,
                horizontalSizeClass: horizontalSizeClass,
                isDesktop: PlatformSupport.usesDesktopLayout,
                isPhone: PlatformSupport.isPhone
            )
            let pages = pages(for: layout)
            let pageCount = firstTextPage + pages.count + 1 + (requiresInitialCloudImport ? 1 : 0)

            NavigationStack {
                pageContent(pages: pages)
                    .navigationTitle("Getting Started")
                    .platformInlineNavigationTitle()
                    .safeAreaInset(edge: .bottom) {
                        HStack {
                            HStack {
                                ForEach(0..<pageCount, id: \.self) { index in
                                    Button {
                                        withAnimation { selectedPage = index }
                                    } label: {
                                        Image(systemName: selectedPage == index ? "circle.fill" : "circle")
                                            .font(.caption)
                                            .foregroundStyle(selectedPage == index ? Color.accentColor : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Page \(index + 1) of \(pageCount)")
                                    .accessibilityAddTraits(selectedPage == index ? .isSelected : [])
                                }
                            }

                            Spacer()

                            Button {
                                finish()
                            } label: {
                                Text("Start Listening")
                                    .font(.headline)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.horizontal)
                        .padding(.vertical)
                    }
            }
        }
    }

    private var firstTextPage: Int { onAddPodcasts == nil ? 0 : 1 }

    @ViewBuilder
    private func pageContent(pages: [OnboardingPage]) -> some View {
        #if os(macOS)
        ZStack {
            if onAddPodcasts != nil, selectedPage == 0 {
                FirstPodcastsPageView(restoresFromCloud: requiresInitialCloudImport, onChoose: addPodcasts)
            }

            ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                if selectedPage == firstTextPage + index {
                    OnboardingPageView(page: page)
                }
            }

            if selectedPage == firstTextPage + pages.count {
                VisualDesignChooser(selection: $selectedVisualStyle)
            }

            if selectedPage == firstTextPage + pages.count + 1, requiresInitialCloudImport {
                OnboardingCloudSyncPageView()
            }
        }
        #else
        TabView(selection: $selectedPage) {
            if onAddPodcasts != nil {
                FirstPodcastsPageView(restoresFromCloud: requiresInitialCloudImport, onChoose: addPodcasts)
                    .tag(0)
            }

            ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                OnboardingPageView(page: page)
                    .tag(firstTextPage + index)
            }

            VisualDesignChooser(selection: $selectedVisualStyle)
                .tag(firstTextPage + pages.count)

            if requiresInitialCloudImport {
                OnboardingCloudSyncPageView()
                    .tag(firstTextPage + pages.count + 1)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        #endif
    }
}

private struct OnboardingPage {
    let title: LocalizedStringKey
    let summary: LocalizedStringKey
    let systemImage: String
    let tint: Color
    let bullets: [LocalizedStringKey]
}

private struct OnboardingPageView: View {
    let page: OnboardingPage

    var body: some View {
        GeometryReader { geometry in
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
            }
            .frame(maxWidth: min(geometry.size.width, geometry.size.height) * 0.9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var content: some View {
        VStack(alignment: .leading) {
            HStack {
                Image(systemName: page.systemImage)
                    .font(.largeTitle)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(page.tint)
                    .padding()
                    .background(page.tint.opacity(0.12), in: .circle)

                Text(page.title)
                    .font(.title.bold())
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom)

            Text(page.summary)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom)

            VStack(alignment: .leading) {
                ForEach(Array(page.bullets.enumerated()), id: \.offset) { _, bullet in
                    Label {
                        Text(bullet)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(page.tint)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding()
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FirstPodcastsPageView: View {
    let restoresFromCloud: Bool
    let onChoose: (FirstPodcastSource) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Welcome to Up Next")
                    .font(.title.bold())
                Text("How do you want to add your first podcasts? You can start listening while the rest is still loading.")
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)

                ForEach(FirstPodcastSource.allCases, id: \.self) { source in
                    Button {
                        onChoose(source)
                    } label: {
                        row(for: source)
                    }
                    .buttonStyle(.plain)
                }

                if restoresFromCloud {
                    Label("Already using Up Next on another device? Your library comes back through iCloud, so you don’t need to import it.", systemImage: "icloud")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
            .padding()
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func row(for source: FirstPodcastSource) -> some View {
        HStack(spacing: 14) {
            Image(systemName: source.symbolName)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title)
                    .font(.headline)
                Text(source.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.footnote.bold())
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding()
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16))
        .contentShape(.rect(cornerRadius: 16))
    }
}

private extension FirstPodcastSource {
    var title: LocalizedStringKey {
        switch self {
        case .importFile: "Import Subscriptions"
        case .search: "Search or Add a Feed"
        case .topCharts: "Browse Popular Podcasts"
        }
    }

    var summary: LocalizedStringKey {
        switch self {
        case .importFile: "From Apple Podcasts, Overcast, Pocket Casts, Castro or any OPML file."
        case .search: "Find a show by name, or paste a website or RSS link."
        case .topCharts: "See the top charts in your region."
        }
    }

    var symbolName: String {
        switch self {
        case .importFile: "square.and.arrow.down"
        case .search: "magnifyingglass"
        case .topCharts: "chart.line.uptrend.xyaxis"
        }
    }
}

/// Uses the same first-restore milestones as the library and queue.
private struct OnboardingCloudSyncPageView: View {
    var body: some View {
        OnboardingPageView(page: OnboardingPage(
            title: "Your Library on This Device",
            summary: "Up Next uses iCloud to restore your saved library, with your current episode and queue first. You can finish setup at any time.",
            systemImage: "icloud",
            tint: .blue,
            bullets: []
        ))
        .safeAreaInset(edge: .top, spacing: 0) {
            LibraryStatusStrip()
        }
    }
}

#Preview {
    OnboardingView()
}
