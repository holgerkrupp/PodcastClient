import SwiftUI
import ESADesignKit

enum OnboardingPreferenceKeys {
    static let didCompleteOnboarding = "didCompleteOnboarding"
}

struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedPage = 0
    @AppStorage(UpNextVisualDesignPreference.storageKey, store: UpNextVisualDesignPreference.appDefaults())
    private var storedVisualStyle = ESAVisualStyle.artwork.rawValue
    @State private var selectedVisualStyle: ESAVisualStyle

    private let requiresInitialCloudImport: Bool

    init(requiresInitialCloudImport: Bool = false) {
        self.requiresInitialCloudImport = requiresInitialCloudImport
        let rawStyle = UpNextVisualDesignPreference.appDefaults().string(forKey: UpNextVisualDesignPreference.storageKey) ?? ESAVisualStyle.artwork.rawValue
        _selectedVisualStyle = State(initialValue: ESAVisualStyle(rawValue: rawStyle) ?? .artwork)
    }

    private func pages(for layout: AdaptiveAppLayout) -> [OnboardingPage] {
        [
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
            ),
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
            let pageCount = pages.count + 1 + (requiresInitialCloudImport ? 1 : 0)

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
                                storedVisualStyle = selectedVisualStyle.rawValue
                                WidgetAppearancePublisher.publishAndReloadDebounced()
                                dismiss()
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

    @ViewBuilder
    private func pageContent(pages: [OnboardingPage]) -> some View {
        #if os(macOS)
        ZStack {
            ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                if selectedPage == index {
                    OnboardingPageView(page: page)
                }
            }

            if selectedPage == pages.count {
                VisualDesignChooser(selection: $selectedVisualStyle)
            }

            if selectedPage == pages.count + 1, requiresInitialCloudImport {
                OnboardingCloudSyncPageView()
            }
        }
        #else
        TabView(selection: $selectedPage) {
            ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                OnboardingPageView(page: page)
                    .tag(index)
            }

            VisualDesignChooser(selection: $selectedVisualStyle)
                .tag(pages.count)

            if requiresInitialCloudImport {
                OnboardingCloudSyncPageView()
                    .tag(pages.count + 1)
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
