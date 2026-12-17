import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// One recognized word on the clock of the audio file it was recognized from.
struct AdTimedWord: Codable, Equatable, Sendable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

struct AdSentence: Codable, Equatable, Sendable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

enum AdSentenceBuilder {
    /// A pause this long ends a sentence even without punctuation, which is
    /// typical for the seam of an inserted ad.
    static let sentenceBreakingPause: TimeInterval = 0.9
    static let maximumWords = 45

    static func sentences(from words: [AdTimedWord]) -> [AdSentence] {
        let ordered = words
            .filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        var result: [AdSentence] = []
        var current: [AdTimedWord] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let text = current
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.isEmpty == false }
                .joined(separator: " ")
            if text.isEmpty == false {
                result.append(AdSentence(text: text, start: first.start, end: last.end))
            }
            current.removeAll(keepingCapacity: true)
        }

        for word in ordered {
            if let last = current.last, word.start - last.end >= sentenceBreakingPause {
                flush()
            }
            current.append(word)
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let endsSentence = trimmed.last.map { ".!?…。！？".contains($0) } ?? false
            if endsSentence || current.count >= maximumWords {
                flush()
            }
        }
        flush()
        return result
    }
}

/// Decides which sentences of a transcript are advertising.
///
/// The language model only ever answers with sentence numbers. Times come from
/// the recognized words, so a model that is vague about time cannot move a boundary.
protocol AdSentenceClassifying: Sendable {
    /// Ranges of indices into `sentences` that are advertising.
    func advertisingRanges(in sentences: [String]) async throws -> [ClosedRange<Int>]
    /// The first and last index of the whole break that contains `hint`, looking
    /// at it together with the sentences around it.
    func breakBounds(in sentences: [String], around hint: ClosedRange<Int>) async throws -> ClosedRange<Int>?
    /// Whether a sentence at the start of a break is still the show talking.
    func isShowTalk(_ sentence: String, followedBy next: String) async throws -> Bool
    /// A second, independent look at one candidate passage.
    func isAdvertising(passage: String) async throws -> Bool
}

struct AdBreakCandidate: Equatable, Sendable {
    let sentences: ClosedRange<Int>
    let isConfident: Bool
}

enum AdBreakFinder {
    static let minimumDuration: TimeInterval = 8
    static let maximumDuration: TimeInterval = 8 * 60
    /// Candidates closer together than this belong to one break.
    static let mergeGap: TimeInterval = 6
    /// A transcript window has to fit a 4k context together with instructions and output.
    static let windowCharacterBudget = 2_200
    static let windowOverlapSentences = 5
    /// How much surrounding transcript is shown when settling a break's edges.
    static let boundaryContextSentences = 9
    static let maximumTrimmedLeadingSentences = 4

    static func windows(for sentences: [AdSentence]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = 0
        while start < sentences.count {
            var end = start
            var characters = 0
            while end < sentences.count,
                  end == start || characters + sentences[end].text.count + 6 <= windowCharacterBudget {
                characters += sentences[end].text.count + 6
                end += 1
            }
            result.append(start..<end)
            guard end < sentences.count else { break }
            start = max(end - windowOverlapSentences, start + 1)
        }
        return result
    }

    static func merged(
        _ ranges: [ClosedRange<Int>],
        sentences: [AdSentence]
    ) -> [ClosedRange<Int>] {
        let ordered = ranges
            .filter { $0.lowerBound >= 0 && $0.upperBound < sentences.count }
            .sorted { $0.lowerBound < $1.lowerBound }
        var result: [ClosedRange<Int>] = []
        for range in ordered {
            if let last = result.last,
               range.lowerBound <= last.upperBound + 1
                || sentences[range.lowerBound].start - sentences[last.upperBound].end <= mergeGap {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    static func find(
        in sentences: [AdSentence],
        classifier: any AdSentenceClassifying
    ) async throws -> [AdBreakCandidate] {
        var raw: [ClosedRange<Int>] = []
        for window in windows(for: sentences) {
            try Task.checkCancellation()
            let ranges = try await classifier.advertisingRanges(in: sentences[window].map(\.text))
            raw += ranges.compactMap { range in
                guard range.lowerBound >= 0, range.upperBound < window.count else { return nil }
                return (range.lowerBound + window.lowerBound)...(range.upperBound + window.lowerBound)
            }
        }

        var refined: [ClosedRange<Int>] = []
        for range in merged(raw, sentences: sentences) {
            try Task.checkCancellation()
            let lower = max(0, range.lowerBound - boundaryContextSentences)
            let upper = min(sentences.count - 1, range.upperBound + boundaryContextSentences)
            let hint = (range.lowerBound - lower)...(range.upperBound - lower)
            if upper - lower < 55,
               let bounds = try await classifier.breakBounds(in: sentences[lower...upper].map(\.text), around: hint),
               bounds.overlaps(hint) {
                // Lines both passes call advertising stay in; either may add to the edges.
                refined.append(min(range.lowerBound, bounds.lowerBound + lower)...max(range.upperBound, bounds.upperBound + lower))
            } else {
                refined.append(range)
            }
        }

        var result: [AdBreakCandidate] = []
        for var range in merged(refined, sentences: sentences) {
            try Task.checkCancellation()
            // Both passes like to take the host's goodbye or segue with them, and a
            // skip that cuts the show is worse than one that starts a moment late.
            var trimmed = 0
            while trimmed < maximumTrimmedLeadingSentences,
                  range.lowerBound < range.upperBound,
                  try await classifier.isShowTalk(
                    sentences[range.lowerBound].text,
                    followedBy: sentences[range.lowerBound + 1].text
                  ) {
                range = (range.lowerBound + 1)...range.upperBound
                trimmed += 1
            }
            let duration = sentences[range.upperBound].end - sentences[range.lowerBound].start
            // A range this long is a misclassified topic, never something to skip.
            guard duration >= minimumDuration, duration <= maximumDuration else { continue }
            let passage = sentences[range].map(\.text).joined(separator: " ")
            let confirmed = try await classifier.isAdvertising(passage: String(passage.prefix(windowCharacterBudget)))
            result.append(AdBreakCandidate(sentences: range, isConfident: confirmed))
        }
        return result
    }
}

#if canImport(FoundationModels)
struct FoundationModelAdClassifier: AdSentenceClassifying {
    static var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    static let detectionInstructions = """
        You find advertisements in podcast transcripts, in any language.
        An advertisement talks to the listener to sell or promote something: a commercial, a sponsor message read by the host, or a trailer for another podcast. Typical signs are "brought to you by", "sponsored by", "listen wherever you get your podcasts", prices, discounts, promo codes and web addresses to visit.
        It starts with the line that introduces the sponsor or begins the pitch and ends with the last line of the pitch, call to action or thanks to the sponsor.
        These are NOT advertisements: the hosts discussing, reviewing, recommending or criticising products, companies or news; greetings; the show's own introduction; goodbyes; interviews.
        The excerpt is numbered line by line. Answer only with the line ranges of the advertisements, one per line, in the form 4-9. If the excerpt contains no advertisement, answer none.
        """

    /// Plain text answers, so the model can run with the guardrails meant for
    /// transforming existing text. Podcasts talk about crime, war and illness.
    private func answer(instructions: String, prompt: String, maximumTokens: Int = 120) async throws -> String? {
        let session = LanguageModelSession(
            model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
            instructions: instructions
        )
        do {
            return try await session.respond(
                to: prompt,
                options: GenerationOptions(sampling: .greedy, maximumResponseTokens: maximumTokens)
            ).content
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .assetsUnavailable, .rateLimited, .concurrentRequests:
                throw error
            default:
                return nil
            }
        } catch {
            // A refused or unreadable excerpt fails the same way on every attempt.
            return nil
        }
    }

    static func lineRanges(in text: String, lineCount: Int) -> [ClosedRange<Int>] {
        text.matches(of: #/(\d+)\s*(?:-|\u{2013}|\u{2014}|to)\s*(\d+)/#).compactMap { match in
            guard let first = Int(match.output.1), let last = Int(match.output.2),
                  first >= 1, last >= first, last <= lineCount else { return nil }
            return (first - 1)...(last - 1)
        }
    }

    private func numbered(_ sentences: [String]) -> String {
        sentences.enumerated()
            .map { "\($0.offset + 1)| \($0.element)" }
            .joined(separator: "\n")
    }

    func advertisingRanges(in sentences: [String]) async throws -> [ClosedRange<Int>] {
        guard sentences.isEmpty == false else { return [] }
        guard let text = try await answer(
            instructions: Self.detectionInstructions,
            prompt: numbered(sentences)
        ) else { return [] }
        return Self.lineRanges(in: text, lineCount: sentences.count)
    }

    func breakBounds(in sentences: [String], around hint: ClosedRange<Int>) async throws -> ClosedRange<Int>? {
        let instructions = """
            You label the lines of a podcast transcript excerpt, in any language. The excerpt contains an advertising break together with some of the show before and after it.
            Label a line AD if it belongs to a commercial, to a sponsor message read by the host (including a personal story that leads into the sponsor, and the thanks to the sponsor), or to a trailer for another podcast.
            A trailer describes another show, its host and its stories and often only says at the very end where to listen. All of its lines are AD, from the first line that describes the other show.
            An advertisement often opens with a question or an appeal to the listener, such as "if you love hiking". That opening line is AD.
            Label a line SHOW if it belongs to the episode itself: conversation, interview, questions, announcing a break, saying what comes after the break, goodbyes and credits.
            Answer with one line per excerpt line, in the form 7 AD or 8 SHOW, and nothing else.
            """
        guard let text = try await answer(
            instructions: instructions,
            prompt: numbered(sentences),
            maximumTokens: sentences.count * 8 + 40
        ) else { return nil }
        var isAd = [Bool](repeating: false, count: sentences.count)
        for match in text.matches(of: #/(\d+)\W*(AD|SHOW)/#) {
            guard let line = Int(match.output.1), line >= 1, line <= sentences.count else { continue }
            isAd[line - 1] = match.output.2 == "AD"
        }
        return Self.run(in: isAd, overlapping: hint)
    }

    /// The stretch of advertising lines that shares the most lines with `hint`.
    /// A single differently labelled line does not split a break.
    static func run(in isAd: [Bool], overlapping hint: ClosedRange<Int>) -> ClosedRange<Int>? {
        var runs: [ClosedRange<Int>] = []
        for (index, ad) in isAd.enumerated() where ad {
            if let last = runs.last, index - last.upperBound <= 2 {
                runs[runs.count - 1] = last.lowerBound...index
            } else {
                runs.append(index...index)
            }
        }
        let overlapping = runs.filter { $0.overlaps(hint) }
        guard let first = overlapping.first, let last = overlapping.last else { return nil }
        return first.lowerBound...last.upperBound
    }

    func isShowTalk(_ sentence: String, followedBy next: String) async throws -> Bool {
        let text = try await answer(
            instructions: """
                A podcast transcript reaches an advertising break at about this point, in any language. You get one sentence and the sentence after it. Decide what the first sentence is.
                Answer SHOW if it is the episode itself: conversation with a guest, a goodbye, credits, announcing the next episode, announcing a break or a word from a sponsor, or saying what comes after the break.
                Answer AD if it is already part of the advertisement or trailer: naming or describing the product, sponsor or other show, or a pitch or appeal to the listener to buy, try or listen to something.
                A trailer for another podcast typically begins like "Every week on" or "Join us on" and names that podcast or its host. That is AD, even though it sounds like a show introducing itself.
                A goodbye to the listeners of this episode, such as "take care" or "we will be back in two weeks", is SHOW.
                Answer with one word: SHOW or AD.
                """,
            prompt: "Sentence: \(sentence)\nThe sentence after it: \(next)"
        )
        return text?.uppercased().contains("SHOW") ?? false
    }

    func isAdvertising(passage: String) async throws -> Bool {
        let text = try await answer(
            instructions: """
                You check whether a passage from a podcast transcript is an advertisement, in any language. \
                A commercial, a sponsor message read by the host and a trailer for another podcast are advertisements. \
                Hosts discussing, reviewing or criticising a product or company without selling it are not. \
                Answer with one word: yes or no.
                """,
            prompt: passage
        )
        return text?.lowercased().contains("yes") ?? false
    }
}
#endif
