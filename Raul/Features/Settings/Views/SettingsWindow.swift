import SwiftData
import SwiftUI

enum SettingsDestination: String, Codable, Hashable {
    case main
    case playback
    case suggestedChapterRule
}

struct SettingsWindowRequest: Codable, Hashable, Identifiable {
    static let sceneID = "settings"

    let podcastID: PersistentIdentifier?
    var destination: SettingsDestination = .main
    var chapterRuleSuggestion: ChapterSkipRuleSuggestion?

    static let global = SettingsWindowRequest(podcastID: nil)

    var id: String {
        let scope = podcastID.map { String(describing: $0) } ?? "global"
        return "\(destination.rawValue)-\(scope)-\(chapterRuleSuggestion?.keyword ?? "")"
    }

    static func podcast(_ podcast: Podcast) -> SettingsWindowRequest {
        SettingsWindowRequest(podcastID: podcast.persistentModelID)
    }

    static func playback(for podcast: Podcast?) -> SettingsWindowRequest {
        SettingsWindowRequest(
            podcastID: podcast?.persistentModelID,
            destination: .playback
        )
    }

    static func suggestedChapterRule(
        for podcast: Podcast,
        suggestion: ChapterSkipRuleSuggestion
    ) -> SettingsWindowRequest {
        SettingsWindowRequest(
            podcastID: podcast.persistentModelID,
            destination: .suggestedChapterRule,
            chapterRuleSuggestion: suggestion
        )
    }

    private enum CodingKeys: String, CodingKey {
        case podcastID
        case destination
        case chapterRuleSuggestion
    }

    init(
        podcastID: PersistentIdentifier?,
        destination: SettingsDestination = .main,
        chapterRuleSuggestion: ChapterSkipRuleSuggestion? = nil
    ) {
        self.podcastID = podcastID
        self.destination = destination
        self.chapterRuleSuggestion = chapterRuleSuggestion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        podcastID = try container.decodeIfPresent(PersistentIdentifier.self, forKey: .podcastID)
        destination = try container.decodeIfPresent(SettingsDestination.self, forKey: .destination) ?? .main
        chapterRuleSuggestion = try container.decodeIfPresent(ChapterSkipRuleSuggestion.self, forKey: .chapterRuleSuggestion)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(podcastID, forKey: .podcastID)
        try container.encode(destination, forKey: .destination)
        try container.encodeIfPresent(chapterRuleSuggestion, forKey: .chapterRuleSuggestion)
    }
}

struct OpenPodcastSettingsAction {
    fileprivate let handler: @MainActor (SettingsWindowRequest) -> Void

    @MainActor
    func callAsFunction(_ request: SettingsWindowRequest = .global) {
        handler(request)
    }
}

struct OpenPodcastSettingsFocusedValueKey: FocusedValueKey {
    typealias Value = OpenPodcastSettingsAction
}

extension FocusedValues {
    var openPodcastSettingsAction: OpenPodcastSettingsAction? {
        get { self[OpenPodcastSettingsFocusedValueKey.self] }
        set { self[OpenPodcastSettingsFocusedValueKey.self] = newValue }
    }
}

private struct OpenPodcastSettingsKey: EnvironmentKey {
    static let defaultValue = OpenPodcastSettingsAction { _ in }
}

extension EnvironmentValues {
    var openPodcastSettings: OpenPodcastSettingsAction {
        get { self[OpenPodcastSettingsKey.self] }
        set { self[OpenPodcastSettingsKey.self] = newValue }
    }
}

struct SettingsWindowContent: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    let request: SettingsWindowRequest
    var onOpenAllSettings: (() -> Void)?

    var body: some View {
        PodcastSettingsView(
            podcastID: request.podcastID,
            modelContainer: modelContext.container,
            embedInNavigationStack: true,
            destination: request.destination,
            chapterRuleSuggestion: request.chapterRuleSuggestion,
            onOpenAllSettings: onOpenAllSettings
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
#if os(iOS) && !targetEnvironment(macCatalyst)
        .toolbar {
            if PlatformSupport.isPhone == false {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
#endif
    }
}

#if os(macOS) || targetEnvironment(macCatalyst)
struct PodcastSettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @Binding var settingsRequest: SettingsWindowRequest

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                settingsRequest = .global
                openWindow(id: SettingsWindowRequest.sceneID)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}
#endif

private struct SettingsPresentationHost: ViewModifier {
#if os(macOS) || targetEnvironment(macCatalyst)
    @Environment(\.openWindow) private var openWindow
#else
    @State private var sheetRequest: SettingsWindowRequest?
#endif

    let modelContainer: ModelContainer
    @Binding var settingsRequest: SettingsWindowRequest

    func body(content: Content) -> some View {
        let settingsAction = OpenPodcastSettingsAction { request in
#if os(macOS) || targetEnvironment(macCatalyst)
            settingsRequest = request
            openWindow(id: SettingsWindowRequest.sceneID)
#else
            // Keep iPad Settings in the originating scene so dismissing it
            // preserves the current navigation and playback state. iPhone and
            // Duo continue to use this same sheet path.
            sheetRequest = request
#endif
        }

        return content
            .environment(\.openPodcastSettings, settingsAction)
            .focusedSceneValue(\.openPodcastSettingsAction, settingsAction)
#if !(os(macOS) || targetEnvironment(macCatalyst))
            .sheet(item: $sheetRequest) { request in
                SettingsWindowContent(
                    request: request,
                    onOpenAllSettings: { sheetRequest = .global }
                )
                    .modelContainer(modelContainer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
#endif
    }
}

extension View {
    func hostsSettingsPresentation(
        modelContainer: ModelContainer,
        settingsRequest: Binding<SettingsWindowRequest>
    ) -> some View {
        modifier(
            SettingsPresentationHost(
                modelContainer: modelContainer,
                settingsRequest: settingsRequest
            )
        )
    }
}
