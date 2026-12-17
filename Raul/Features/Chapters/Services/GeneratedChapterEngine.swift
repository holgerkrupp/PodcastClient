import Foundation

struct GeneratedEditorialChapterCandidate: Equatable, Sendable {
    let title: String
    let start: TimeInterval

    init(title: String, start: TimeInterval) {
        self.title = title
        self.start = start
    }
}

struct GeneratedChapterProposal: Equatable, Sendable {
    let title: String
    let start: TimeInterval
    let audioVariantID: String?
}

/// Ensures one language-model pass per episode. "Transcribe & generate chapters"
/// otherwise runs the automatic pass and the requested pass side by side.
actor GeneratedChapterWorkRegistry {
    static let shared = GeneratedChapterWorkRegistry()

    enum Claim: Equatable {
        case owner
        case completed(Bool)
    }

    private var waiters: [URL: [CheckedContinuation<Bool?, Never>]] = [:]

    /// Returns `.owner` when the caller must do the work and then call `finish`,
    /// or the result of the pass that was already running.
    func claim(_ episodeURL: URL) async -> Claim {
        while waiters[episodeURL] != nil {
            let result = await withCheckedContinuation { continuation in
                waiters[episodeURL, default: []].append(continuation)
            }
            if let result { return .completed(result) }
        }
        waiters[episodeURL] = []
        return .owner
    }

    /// `result` is `nil` when the owner was cancelled, which hands the work to
    /// the next waiter instead of reporting that no chapters exist.
    func finish(_ episodeURL: URL, result: Bool?) {
        let pending = waiters.removeValue(forKey: episodeURL) ?? []
        pending.forEach { $0.resume(returning: result) }
    }
}

/// Turns the language model's topic boundaries into a sparse chapter list.
///
/// Advertisements are deliberately not created here: a topic boundary says where
/// something starts but not where it ends, and an ad chapter with a guessed end
/// can skip most of an episode. `EpisodeAdDetection` owns ad chapters.
enum GeneratedChapterEngine {
    static let minimumEditorialSeparation: TimeInterval = 5 * 60

    static func makeProposals(
        editorialCandidates: [GeneratedEditorialChapterCandidate],
        existingTypes: [MarkerType],
        audioVariantID: String?
    ) -> [GeneratedChapterProposal] {
        guard shouldGenerateAlongsideExistingChapters(existingTypes) else { return [] }

        return editorialCandidates
            .filter { $0.start.isFinite && $0.start >= 0 }
            .sorted { $0.start < $1.start }
            .reduce(into: [GeneratedChapterProposal]()) { result, candidate in
                let title = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard title.isEmpty == false else { return }
                if let previous = result.last,
                   candidate.start - previous.start < minimumEditorialSeparation {
                    return
                }
                result.append(GeneratedChapterProposal(
                    title: title,
                    start: candidate.start,
                    audioVariantID: audioVariantID
                ))
            }
    }

    static func shouldGenerateAlongsideExistingChapters(_ types: [MarkerType]) -> Bool {
        let timelineTypes = Set(types).subtracting([.bookmark, .soundbite, .transcriptGap])
        guard timelineTypes.isEmpty == false else { return true }
        return timelineTypes.allSatisfy { $0 == .ai || $0 == .extracted }
    }
}
