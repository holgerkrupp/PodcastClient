import Foundation

/// How long each part of a first restore took. DEBUG builds only: in Release
/// every call is empty and nothing is stored. Counts and durations only.
///
/// Kept in `UserDefaults`, so a restore that spans several launches still has
/// one timeline.
@MainActor
enum LibraryRestoreTimings {
    /// Points on the timeline, measured from the start of the restore. Only the
    /// first time counts.
    enum Milestone: String, Codable, CaseIterable, Sendable {
        case previewShown = "Up Next preview shown"
        case cloudRequestStarted = "iCloud request started"
        case membershipReceived = "Subscriptions and playlists received"
        case upNextRestored = "Up Next restored"
        case firstEpisodePlayable = "First episode playable"
        case episodeStatesReceived = "Playback progress received"
        case episodeStatesApplied = "Playback progress applied"
        case firstPodcastLoaded = "First podcast loaded"
        case upNextPlayable = "All of Up Next playable"
        case restoreFinished = "Restore finished (progress bar gone)"
        case fullImportFinished = "Full iCloud import finished"
        case fullImportApplied = "Full iCloud import applied"
    }

    /// Work that can run more than once, or several times at once.
    enum Step: String, Codable, CaseIterable, Sendable {
        case fetchSubscriptions = "iCloud: subscriptions"
        case fetchPlaylists = "iCloud: playlists"
        case fetchPlaylistEntries = "iCloud: playlist entries"
        case fetchEpisodeStates = "iCloud: playback progress"
        case apply = "Apply to library"
        case podcastFeed = "Podcast feeds"
        case failedPodcastFeed = "Podcast feeds (failed)"

        init?(entity: String) {
            switch entity {
            case "SubscriptionSync": self = .fetchSubscriptions
            case "PlaylistSync": self = .fetchPlaylists
            case "PlaylistEntrySync": self = .fetchPlaylistEntries
            case "EpisodeStateSync": self = .fetchEpisodeStates
            default: return nil
            }
        }
    }

    /// Starts a new timeline.
    static func begin() {
#if DEBUG
        LibraryRestoreTimingStore.shared.begin()
#endif
    }

    /// Counts launches while a restore is pending, once per process.
    static func noteLaunch() {
#if DEBUG
        LibraryRestoreTimingStore.shared.noteLaunch()
#endif
    }

    static func reached(_ milestone: Milestone) {
#if DEBUG
        LibraryRestoreTimingStore.shared.update { $0.reached(milestone, at: .now) }
#endif
    }

    static func finished(_ step: Step, since start: ContinuousClock.Instant, items: Int = 0) {
#if DEBUG
        finished(step, milliseconds: LibraryRestoreSignposts.milliseconds(start.duration(to: .now)), items: items)
#endif
    }

    static func finished(_ step: Step, milliseconds: Int64, items: Int = 0) {
#if DEBUG
        LibraryRestoreTimingStore.shared.update { $0.add(step, milliseconds: milliseconds, items: items) }
#endif
    }
}

#if DEBUG
struct LibraryRestoreTimeline: Codable, Equatable, Sendable {
    struct StepTotal: Codable, Equatable, Sendable {
        var runs = 0
        var items = 0
        var totalMilliseconds: Int64 = 0
        var longestMilliseconds: Int64 = 0
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let milestone: LibraryRestoreTimings.Milestone
        /// Since the start of the restore.
        let elapsed: TimeInterval
        /// Since the milestone before it.
        let step: TimeInterval

        var id: String { milestone.rawValue }
    }

    var startedAt: Date
    var launches = 1
    // Keyed by raw value: an unknown key from another build is ignored
    // instead of making the whole timeline unreadable.
    private var milestones: [String: Date] = [:]
    private var steps: [String: StepTotal] = [:]

    init(startedAt: Date) {
        self.startedAt = startedAt
    }

    /// Podcasts can finish loading before or after the full import.
    var isComplete: Bool {
        [LibraryRestoreTimings.Milestone.restoreFinished, .fullImportApplied]
            .allSatisfy { milestones[$0.rawValue] != nil }
    }

    mutating func reached(_ milestone: LibraryRestoreTimings.Milestone, at date: Date) {
        if milestones[milestone.rawValue] == nil { milestones[milestone.rawValue] = date }
    }

    mutating func add(_ step: LibraryRestoreTimings.Step, milliseconds: Int64, items: Int) {
        var total = steps[step.rawValue] ?? StepTotal()
        total.runs += 1
        total.items += items
        total.totalMilliseconds += milliseconds
        total.longestMilliseconds = max(total.longestMilliseconds, milliseconds)
        steps[step.rawValue] = total
    }

    func total(of step: LibraryRestoreTimings.Step) -> StepTotal? { steps[step.rawValue] }

    /// Reached milestones in the order they happened.
    var entries: [Entry] {
        var previous = startedAt
        return LibraryRestoreTimings.Milestone.allCases
            .compactMap { milestone in milestones[milestone.rawValue].map { (milestone, $0) } }
            .sorted { $0.1 < $1.1 }
            .map { milestone, date in
                defer { previous = date }
                return Entry(
                    milestone: milestone,
                    elapsed: date.timeIntervalSince(startedAt),
                    step: date.timeIntervalSince(previous)
                )
            }
    }

    var missing: [LibraryRestoreTimings.Milestone] {
        LibraryRestoreTimings.Milestone.allCases.filter { milestones[$0.rawValue] == nil }
    }

    var report: String {
        var lines = ["Restore started \(startedAt.ISO8601Format()), app launches: \(launches)", ""]
        lines += entries.map {
            "\(Self.format($0.elapsed))  \($0.milestone.rawValue) (+\(Self.format($0.step)))"
        }
        lines += missing.map { "–  \($0.rawValue)" }
        lines.append("")
        lines += LibraryRestoreTimings.Step.allCases.compactMap { step in
            total(of: step).map { "\(step.rawValue): \(Self.describe($0))" }
        }
        return lines.joined(separator: "\n")
    }

    static func describe(_ total: StepTotal) -> String {
        var parts = [format(Double(total.totalMilliseconds) / 1_000)]
        if total.items > 0 { parts.append("\(total.items) records") }
        if total.runs > 1 {
            parts.append("\(total.runs) runs")
            parts.append("average \(format(Double(total.totalMilliseconds) / Double(total.runs) / 1_000))")
            parts.append("longest \(format(Double(total.longestMilliseconds) / 1_000))")
        }
        return parts.joined(separator: ", ")
    }

    static func format(_ seconds: TimeInterval) -> String {
        guard seconds >= 60 else { return String(format: "%.1f s", seconds) }
        let whole = Int(seconds.rounded())
        return "\(whole / 60) min \(whole % 60) s"
    }
}

@MainActor
@Observable
final class LibraryRestoreTimingStore {
    static let shared = LibraryRestoreTimingStore()
    private static let defaultsKey = "LibraryBootstrap.debugTimings"

    private(set) var timeline: LibraryRestoreTimeline?
    @ObservationIgnored private var hasNotedLaunch = false

    private init() {
        timeline = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(LibraryRestoreTimeline.self, from: $0) }
    }

    func begin() {
        hasNotedLaunch = true
        timeline = LibraryRestoreTimeline(startedAt: .now)
        save()
    }

    func noteLaunch() {
        guard hasNotedLaunch == false else { return }
        hasNotedLaunch = true
        update { $0.launches += 1 }
    }

    /// Does nothing without a timeline or after its last milestone, so normal
    /// feed refreshes are not counted.
    func update(_ change: (inout LibraryRestoreTimeline) -> Void) {
        guard var next = timeline, next.isComplete == false else { return }
        change(&next)
        guard next != timeline else { return }
        timeline = next
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(timeline) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }
}
#endif
