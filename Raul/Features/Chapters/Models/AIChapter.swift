//
//  AIChapter.swift
//  Raul
//
//  Created by Holger Krupp on 24.06.25.
//

import Foundation
import FoundationModels

struct TranscriptLineSnapshot: Sendable {
    let speaker: String?
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval?
    let timedSpans: [TranscriptTimedSpan]
    let generatedMediaFingerprint: String?

    init(speaker: String?, text: String, startTime: TimeInterval, endTime: TimeInterval?, timedSpans: [TranscriptTimedSpan] = [], generatedMediaFingerprint: String? = nil) {
        self.speaker = speaker
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.timedSpans = timedSpans
        self.generatedMediaFingerprint = generatedMediaFingerprint
    }
}

/// Merges short transcript cues into blocks before they reach the language model.
///
/// On-device transcripts hold a cue every few words, so timestamps took up about
/// half of each prompt. Chapter boundaries are coarse, and fewer timestamps mean
/// more transcript per chunk and fewer model calls per episode.
enum TranscriptPromptCoalescer {
    static let maximumBlockDuration: TimeInterval = 20
    static let minimumSentenceBlockDuration: TimeInterval = 6
    static let maximumBlockBytes = 1_200

    static func coalesce(_ lines: [TranscriptLineSnapshot]) -> [TranscriptLineSnapshot] {
        var blocks: [TranscriptLineSnapshot] = []
        var first: TranscriptLineSnapshot?
        var text = ""
        var endTime: TimeInterval?

        func flush() {
            guard let block = first else { return }
            blocks.append(TranscriptLineSnapshot(
                speaker: block.speaker,
                text: text,
                startTime: block.startTime,
                endTime: endTime
            ))
            first = nil
            text = ""
            endTime = nil
        }

        for line in lines {
            if let block = first {
                let elapsed = line.startTime - block.startTime
                let endsSentence = text.last.map { ".!?".contains($0) } ?? false
                if line.speaker != block.speaker
                    || elapsed >= maximumBlockDuration
                    || (endsSentence && elapsed >= minimumSentenceBlockDuration)
                    || text.utf8.count + line.text.utf8.count >= maximumBlockBytes {
                    flush()
                }
            }
            if first == nil {
                first = line
                text = line.text
            } else {
                text += " " + line.text
            }
            endTime = line.endTime ?? endTime
        }
        flush()
        return blocks
    }
}

private struct ChapterCarryOverContext: Sendable {
    let timecode: String
    let title: String
}

private struct TranscriptChunkGenerationResult: Sendable {
    let chapters: [String: String]
    let lastChapter: ChapterCarryOverContext?
}

actor AIChapterGenerator{
    /// This is deliberately low: a chapter should describe a substantial section of
    /// an episode rather than every conversational turn inside that section.
    private let maxChaptersPerChunk = 2

    /// Set when a transcript pass stopped for a reason that will clear, with no result.
    private(set) var retryReason: GeneratedChapterRetryReason?
    
    
    
    @Generable(description: "Extracted Chapters")
    struct AIChapter {
        // A guide isn't necessary for basic fields.
        var title: String
        
        @Guide(description: "The timecode of the chapter in the format hh:mm:ss")
        var timecode: String
    }

    @Generable(description: "A broad podcast chapter boundary")
    struct TranscriptAIChapter {
        @Guide(description: "A short description of the broad topic, without a chapter number or advertisement prefix")
        var title: String

        @Guide(description: "The timecode where this section begins, in the format hh:mm:ss")
        var timecode: String

        @Guide(description: "True only when this boundary begins paid advertising, a sponsor message, or a self-promotion break")
        var isAdvertisement: Bool
    }
    
    func extractChaptersFromText(_ text: String) async -> [String:String] {
        let model = SystemLanguageModel.default
        guard model.isAvailable else {
            return [:]
        }
            do{
                let options = GenerationOptions(temperature: 0.3, maximumResponseTokens: 384)
                
                
                let instructions = """
                   If the following text might contain time codes (in the format 00:00 or 00:00:00) and titles, please extract them and format them as chapters. If the text does not conatin time codes, return an empty dictionary.
                """
                let session = LanguageModelSession(instructions: instructions)
                
                let prompt = text
                let response = try await session.respond(
                    to: prompt,
                    generating: [AIChapter].self,
                    includeSchemaInPrompt: false,
                    options: options
                )
                let chapters = response.content.compactMap { chapter -> (String, String)? in
                    let title = normalizedChapterTitle(chapter.title)
                    guard title.isEmpty == false else { return nil }
                    return (chapter.timecode, title)
                }
                return Dictionary<String, String>(chapters, uniquingKeysWith: { first, _ in return first })
                
            }
            catch {
                #if DEBUG
                print("AI chapter extraction failed: \(error)")
                if let localizedError = error as? LocalizedError {
                    if let reason = localizedError.failureReason {
                        print("AI chapter extraction reason: \(reason)")
                    }
                    if let suggestion = localizedError.recoverySuggestion {
                        print("AI chapter extraction suggestion: \(suggestion)")
                    }
                }
                #endif
                return [:]
            }
    }
    
    func createChaptersFromTranscriptLines(_ lines: String) async -> [String:String] {
        guard lines.isEmpty == false else { return [:] }
        let snapshots = lines
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
            .map { TranscriptLineSnapshot(speaker: nil, text: $0, startTime: 0, endTime: nil) }

        return await createChaptersFromTranscriptLines(snapshots)
    }

    func createChaptersFromTranscriptLines(
        _ transcriptLines: [TranscriptLineSnapshot],
        yieldsToSystemPressure: Bool = false,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> [String:String] {
        let model = SystemLanguageModel.default
        guard model.isAvailable else {
            // Apple Intelligence being off or unsupported won't clear by waiting.
            if case .unavailable(.modelNotReady) = model.availability {
                retryReason = .transient
            }
            return [:]
        }
        guard transcriptLines.isEmpty == false else { return [:] }

        let orderedTranscriptLines = transcriptLines.enumerated().sorted { left, right in
            if left.element.startTime != right.element.startTime {
                return left.element.startTime < right.element.startTime
            }
            return left.offset < right.offset
        }.map(\.element)

        let instructions = """
           You are a podcast chapter generator.
           Understand the transcript in its own language, but produce only a sparse outline of broad topic blocks.
           Group introductions, examples, questions, tangents, and related subtopics into the surrounding main topic.
           A normal chapter should usually cover at least 8 to 15 minutes. Do not add a boundary merely because the speaker changes or a new point is made.
           Return at most 2 boundaries for this chunk and return none when it only continues the current broad topic.

           Advertising is the exception to the minimum duration rule. Recognize paid ads, sponsor reads, promotions, and self-promotion semantically in EVERY language, even when no English advertising words occur.
           Set isAdvertisement=true at the exact beginning of every advertisement block. Put only the advertiser or a short description in title; the app adds the required "advertisement: " prefix.
           An advertisement chapter must span the COMPLETE uninterrupted advertisement block. At the exact point editorial content resumes, always add a normal boundary with isAdvertisement=false, even when the prior editorial topic resumes and even when the advertisement crosses a chunk boundary.
           Do not split one advertisement containing several sponsors or offers into multiple chapters unless editorial content occurs between them.

           Outside advertisement boundaries, keep only unmistakable changes between broad main topics.
           Do not create chapters for every line, do not output continuation entries, and keep titles short (max 8 words).
           Use the timestamp where the new section starts.
           The transcript below is one chunk from a longer episode. Only return chapters that begin inside this chunk.
           Neighboring chunks will also be processed, so be very selective.
        """

        let chunkBudget: Int
        let usesExactTokenCounting: Bool
        if #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) {
            usesExactTokenCounting = true
            chunkBudget = 2400
        } else {
            usesExactTokenCounting = false
            chunkBudget = 1600
        }

        let promptLines = TranscriptPromptCoalescer.coalesce(orderedTranscriptLines)
        let tokensPerByte = await calibratedTokensPerByte(for: promptLines, model: model)
        let chunks = chunkTranscriptLines(promptLines, tokenBudget: chunkBudget, tokensPerByte: tokensPerByte)

        #if DEBUG
        print("AI transcript chapter generation will process \(orderedTranscriptLines.count) transcript line(s) in \(chunks.count) chunk(s) using \(usesExactTokenCounting ? "exact" : "estimated") token counting and will keep up to \(maxChaptersPerChunk) broad chapter boundary/boundaries per chunk.")
        #endif

        var mergedChapters: [String: String] = [:]
        var carryOverContext: ChapterCarryOverContext?

        for (index, chunk) in chunks.enumerated() {
            if yieldsToSystemPressure {
                await SystemPressureGate.shared.waitUntilIdle()
            }
            guard Task.isCancelled == false else {
                retryReason = .cancelled
                return [:]
            }
            let chunkLabel = "\(index + 1)/\(chunks.count)"
            progress?(String(localized: "Generating chapters, section \(chunkLabel)…"))
            let chunkResult = await generateChapters(
                from: chunk,
                instructions: instructions,
                model: model,
                chunkLabel: chunkLabel,
                tokensPerByte: tokensPerByte,
                previousChapterContext: carryOverContext
            )
            // The remaining chunks would fail the same way.
            if retryReason != nil { return [:] }
            mergedChapters.merge(chunkResult.chapters, uniquingKeysWith: { first, _ in first })
            if let lastChapter = chunkResult.lastChapter {
                carryOverContext = lastChapter
            }
        }

        if Task.isCancelled {
            retryReason = .cancelled
            return [:]
        }
        return mergedChapters
    }

    private struct TranscriptChunk {
        let lines: [TranscriptLineSnapshot]
        let prompt: String
        let tokenCount: Int
    }

    private func chunkTranscriptLines(
        _ transcriptLines: [TranscriptLineSnapshot],
        tokenBudget: Int,
        tokensPerByte: Double
    ) -> [TranscriptChunk] {
        guard transcriptLines.isEmpty == false else { return [] }

        let normalizedLines = expandTranscriptLines(
            transcriptLines,
            tokenBudget: tokenBudget,
            tokensPerByte: tokensPerByte
        )

        var chunks: [TranscriptChunk] = []
        var currentLines: [TranscriptLineSnapshot] = []
        var currentTokenCount = 0

        for line in normalizedLines {
            let linePrompt = formattedTranscriptLine(for: line)
            let lineTokenCount = estimatedTokenCount(for: linePrompt, tokensPerByte: tokensPerByte)

            if currentLines.isEmpty {
                currentLines = [line]
                currentTokenCount = lineTokenCount
                continue
            }

            if currentTokenCount + 1 + lineTokenCount > tokenBudget {
                chunks.append(makeTranscriptChunk(lines: currentLines, tokensPerByte: tokensPerByte))
                currentLines = [line]
                currentTokenCount = lineTokenCount
            } else {
                currentLines.append(line)
                currentTokenCount += 1 + lineTokenCount
            }
        }

        if currentLines.isEmpty == false {
            chunks.append(makeTranscriptChunk(lines: currentLines, tokensPerByte: tokensPerByte))
        }

        return chunks
    }

    private func expandTranscriptLines(
        _ transcriptLines: [TranscriptLineSnapshot],
        tokenBudget: Int,
        tokensPerByte: Double
    ) -> [TranscriptLineSnapshot] {
        var expandedLines: [TranscriptLineSnapshot] = []
        expandedLines.reserveCapacity(transcriptLines.count)

        for line in transcriptLines {
            let linePieces = splitTranscriptLineIfNeeded(
                line,
                tokenBudget: tokenBudget,
                tokensPerByte: tokensPerByte
            )
            expandedLines.append(contentsOf: linePieces)
        }

        return expandedLines
    }

    private func splitTranscriptLineIfNeeded(
        _ line: TranscriptLineSnapshot,
        tokenBudget: Int,
        tokensPerByte: Double
    ) -> [TranscriptLineSnapshot] {
        let prompt = formattedTranscriptLine(for: line)
        let tokenCount = estimatedTokenCount(for: prompt, tokensPerByte: tokensPerByte)
        let characterThreshold = max((tokenBudget * 3) / 2, 240)

        guard tokenCount > tokenBudget || line.text.utf8.count > characterThreshold else {
            return [line]
        }

        let fragments = splitTextIntoFragments(line.text, maxCharacters: characterThreshold)
        guard fragments.count > 1 else {
            return [line]
        }

        #if DEBUG
        print("AI transcript line exceeded the budget and was split into \(fragments.count) fragment(s).")
        #endif

        return fragments.map {
            TranscriptLineSnapshot(
                speaker: line.speaker,
                text: $0,
                startTime: line.startTime,
                endTime: line.endTime
            )
        }
    }

    private func makeTranscriptChunk(
        lines: [TranscriptLineSnapshot],
        tokensPerByte: Double
    ) -> TranscriptChunk {
        let prompt = lines.map(formattedTranscriptLine(for:)).joined(separator: "\n")
        let tokenCount = estimatedTokenCount(for: prompt, tokensPerByte: tokensPerByte)
        return TranscriptChunk(lines: lines, prompt: prompt, tokenCount: tokenCount)
    }

    private func splitTextIntoFragments(_ text: String, maxCharacters: Int) -> [String] {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedText.isEmpty == false else { return [] }

        let words = trimmedText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.isEmpty == false else { return [trimmedText] }

        var fragments: [String] = []
        var currentFragment = ""

        for word in words {
            if word.count > maxCharacters {
                if currentFragment.isEmpty == false {
                    fragments.append(currentFragment)
                    currentFragment = ""
                }
                fragments.append(contentsOf: splitLongWord(word, maxCharacters: maxCharacters))
                continue
            }

            if currentFragment.isEmpty {
                currentFragment = word
                continue
            }

            if currentFragment.count + 1 + word.count > maxCharacters {
                fragments.append(currentFragment)
                currentFragment = word
            } else {
                currentFragment += " "
                currentFragment += word
            }
        }

        if currentFragment.isEmpty == false {
            fragments.append(currentFragment)
        }

        return fragments.isEmpty ? [trimmedText] : fragments
    }

    private func splitLongWord(_ word: String, maxCharacters: Int) -> [String] {
        guard word.count > maxCharacters else { return [word] }

        var fragments: [String] = []
        var currentIndex = word.startIndex

        while currentIndex < word.endIndex {
            let endIndex = word.index(
                currentIndex,
                offsetBy: maxCharacters,
                limitedBy: word.endIndex
            ) ?? word.endIndex
            fragments.append(String(word[currentIndex..<endIndex]))
            currentIndex = endIndex
        }

        return fragments
    }

    private func selectChapterCandidates(
        _ candidates: [(String, String)],
        maxCount: Int
    ) -> [(String, String)] {
        guard candidates.isEmpty == false, maxCount > 0 else { return [] }

        let orderedCandidates = candidates
            .enumerated()
            .map { index, candidate in
                (index: index, candidate: candidate)
            }
            .sorted { left, right in
                let leftScore = chapterPriorityScore(for: left.candidate.1)
                let rightScore = chapterPriorityScore(for: right.candidate.1)

                if leftScore != rightScore {
                    return leftScore > rightScore
                }

                let leftTime = left.candidate.0.durationAsSeconds ?? .greatestFiniteMagnitude
                let rightTime = right.candidate.0.durationAsSeconds ?? .greatestFiniteMagnitude

                if leftTime != rightTime {
                    return leftTime < rightTime
                }

                return left.index < right.index
            }

        var selected: [(String, String)] = []
        var seenTimecodes = Set<String>()

        for entry in orderedCandidates {
            guard seenTimecodes.insert(entry.candidate.0).inserted else {
                continue
            }

            selected.append(entry.candidate)
            if selected.count == maxCount {
                break
            }
        }

        return selected.sorted {
            let leftTime = $0.0.durationAsSeconds ?? .greatestFiniteMagnitude
            let rightTime = $1.0.durationAsSeconds ?? .greatestFiniteMagnitude
            if leftTime != rightTime {
                return leftTime < rightTime
            }
            return $0.0 < $1.0
        }
    }

    private func chapterPriorityScore(for title: String) -> Int {
        let lowered = title.lowercased()
        let priorityKeywords = [
            "ad",
            "advert",
            "advertisement",
            "sponsor",
            "sponsored",
            "promo",
            "promotion"
        ]

        return priorityKeywords.contains { lowered.contains($0) } ? 1 : 0
    }

    private func normalizedChapterTitle(_ title: String) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTitle.isEmpty == false else { return "" }

        let patterns = [
            #"(?i)^\s*chapter\s*(?:#\s*)?(?:\d+\s*)?[:\-–—]\s*"#,
            #"(?i)^\s*chapter\s*(?:#\s*)?\d+\s*$"#
        ]

        var normalizedTitle = trimmedTitle
        for pattern in patterns {
            normalizedTitle = normalizedTitle.replacingOccurrences(
                of: pattern,
                with: "",
                options: .regularExpression
            )
        }

        normalizedTitle = normalizedTitle
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return normalizedTitle
    }

    private func estimatedTokenCount(for text: String, tokensPerByte: Double) -> Int {
        max(1, Int((Double(text.utf8.count) * tokensPerByte).rounded(.up)))
    }

    /// Counts tokens for one sample and estimates the rest from that ratio. Exact
    /// counting per line meant thousands of calls into the model service per
    /// episode. A chunk that still overflows is split in `generateChapters`.
    private func calibratedTokensPerByte(
        for lines: [TranscriptLineSnapshot],
        model: SystemLanguageModel
    ) async -> Double {
        let fallback = 0.5
        if #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) {
            var sample = ""
            for line in lines where sample.utf8.count < 4_000 {
                sample += formattedTranscriptLine(for: line) + "\n"
            }
            guard sample.isEmpty == false else { return fallback }
            do {
                let tokens = try await model.tokenCount(for: sample)
                // A margin for later parts of the episode that tokenize worse.
                return min(Double(tokens) / Double(sample.utf8.count) * 1.15, fallback)
            } catch {
                #if DEBUG
                print("AI transcript token counting failed, falling back to estimate: \(error)")
                #endif
            }
        }
        return fallback
    }

    private func formattedTranscriptLine(for line: TranscriptLineSnapshot) -> String {
        let start = line.startTime.secondsToHoursMinutesSeconds ?? "00:00"
        let speaker = line.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        let speakerPrefix = speaker?.isEmpty == false ? "\(speaker!): " : ""
        return "\(start) | \(speakerPrefix)\(line.text)"
    }

    private func generateChapters(
        from chunk: TranscriptChunk,
        instructions: String,
        model: SystemLanguageModel,
        chunkLabel: String,
        tokensPerByte: Double,
        previousChapterContext: ChapterCarryOverContext?
    ) async -> TranscriptChunkGenerationResult {
        guard chunk.lines.isEmpty == false, Task.isCancelled == false else {
            return TranscriptChunkGenerationResult(chapters: [:], lastChapter: previousChapterContext)
        }

        do {
            let options = GenerationOptions(temperature: 0.5, maximumResponseTokens: 1024)
            let session = LanguageModelSession(instructions: instructions)
            let continuityPrompt = promptPrefix(for: previousChapterContext)
            let response = try await session.respond(
                to: continuityPrompt.isEmpty ? chunk.prompt : "\(continuityPrompt)\n\n\(chunk.prompt)",
                generating: [TranscriptAIChapter].self,
                includeSchemaInPrompt: false,
                options: options
            )
            guard Task.isCancelled == false else {
                return TranscriptChunkGenerationResult(chapters: [:], lastChapter: previousChapterContext)
            }

            let candidates = response.content.compactMap { $0 }
            let validChapters: [(String, String)] = candidates.compactMap { (chapter: TranscriptAIChapter) -> (String, String)? in
                let title = normalizedTranscriptChapterTitle(
                    chapter.title,
                    isAdvertisement: chapter.isAdvertisement
                )
                guard title.isEmpty == false,
                      title.lowercased() != "continuation",
                      chapter.timecode.durationAsSeconds != nil else {
                    return nil
                }
                return (chapter.timecode, title)
            }
            let selectedChapters = selectChapterCandidates(validChapters, maxCount: maxChaptersPerChunk)

            #if DEBUG
            print("AI transcript chunk \(chunkLabel) returned \(candidates.count) candidate(s), \(validChapters.count) valid chapter(s), and kept \(selectedChapters.count) chapter(s) for \(chunk.tokenCount) tokens.")
            for candidate in candidates {
                print("AI transcript chunk \(chunkLabel) candidate: timecode=\(candidate.timecode), title=\(candidate.title)")
            }
            if validChapters.count > selectedChapters.count {
                print("AI transcript chunk \(chunkLabel) trimmed \(validChapters.count - selectedChapters.count) extra chapter(s) to keep the result sparse.")
            }
            #endif

            let chapterDictionary = Dictionary<String, String>(
                selectedChapters,
                uniquingKeysWith: { first, _ in return first }
            )
            return TranscriptChunkGenerationResult(
                chapters: chapterDictionary,
                lastChapter: selectedChapters.last.map { ChapterCarryOverContext(timecode: $0.0, title: $0.1) }
            )
        } catch let generationError as LanguageModelSession.GenerationError {
            switch generationError {
            case .exceededContextWindowSize(let context):
                #if DEBUG
                print("AI transcript chunk \(chunkLabel) exceeded context window: \(context)")
                #endif
                guard chunk.lines.count > 1 else {
                    return TranscriptChunkGenerationResult(chapters: [:], lastChapter: previousChapterContext)
                }

                let midpoint = chunk.lines.count / 2
                let leftChunk = makeTranscriptChunk(lines: Array(chunk.lines[..<midpoint]), tokensPerByte: tokensPerByte)
                let rightChunk = makeTranscriptChunk(lines: Array(chunk.lines[midpoint...]), tokensPerByte: tokensPerByte)

                let leftResult = await generateChapters(
                    from: leftChunk,
                    instructions: instructions,
                    model: model,
                    chunkLabel: "\(chunkLabel)A",
                    tokensPerByte: tokensPerByte,
                    previousChapterContext: previousChapterContext
                )
                let rightResult = await generateChapters(
                    from: rightChunk,
                    instructions: instructions,
                    model: model,
                    chunkLabel: "\(chunkLabel)B",
                    tokensPerByte: tokensPerByte,
                    previousChapterContext: leftResult.lastChapter ?? previousChapterContext
                )

                return TranscriptChunkGenerationResult(
                    chapters: leftResult.chapters.merging(rightResult.chapters, uniquingKeysWith: { first, _ in first }),
                    lastChapter: rightResult.lastChapter ?? leftResult.lastChapter ?? previousChapterContext
                )
            case .assetsUnavailable, .rateLimited, .concurrentRequests:
                retryReason = .transient
                return TranscriptChunkGenerationResult(chapters: [:], lastChapter: previousChapterContext)
            default:
                #if DEBUG
                print("AI transcript chunk \(chunkLabel) failed: \(generationError)")
                if let reason = generationError.failureReason {
                    print("AI transcript chunk \(chunkLabel) reason: \(reason)")
                }
                if let suggestion = generationError.recoverySuggestion {
                    print("AI transcript chunk \(chunkLabel) suggestion: \(suggestion)")
                }
                #endif
                return TranscriptChunkGenerationResult(chapters: [:], lastChapter: previousChapterContext)
            }
        } catch {
            #if DEBUG
            print("AI transcript chunk \(chunkLabel) failed: \(error)")
            if let localizedError = error as? LocalizedError {
                if let reason = localizedError.failureReason {
                    print("AI transcript chunk \(chunkLabel) reason: \(reason)")
                }
                if let suggestion = localizedError.recoverySuggestion {
                    print("AI transcript chunk \(chunkLabel) suggestion: \(suggestion)")
                }
            }
            #endif
            return TranscriptChunkGenerationResult(chapters: [:], lastChapter: previousChapterContext)
        }
    }

    private func promptPrefix(for previousChapterContext: ChapterCarryOverContext?) -> String {
        guard let previousChapterContext else { return "" }

        return """
        Continuity context from the previous chunk:
        - Previous chunk ended with chapter "\(previousChapterContext.title)" at \(previousChapterContext.timecode).
        - If this chunk continues that same topic, keep it as the same chapter until there is a clear topic change or ad break.
        - A title beginning with "advertisement:" means the chunk may begin inside an advertisement. Do not add another ad boundary; add a normal boundary exactly when the complete advertisement ends.
        """
    }

    private func normalizedTranscriptChapterTitle(_ title: String, isAdvertisement: Bool) -> String {
        var normalizedTitle = normalizedChapterTitle(title)
        guard isAdvertisement else { return normalizedTitle }

        // The model classifies ads independently of the transcript language. Enforce
        // one stable prefix here so skip detection never depends on a translation.
        normalizedTitle = normalizedTitle.replacingOccurrences(
            of: #"(?i)^\s*(?:advertisement|advert|ad|sponsor(?:ed)?)\s*:\s*"#,
            with: "",
            options: .regularExpression
        )
        if normalizedTitle.isEmpty {
            normalizedTitle = "sponsor message"
        }
        return "advertisement: \(normalizedTitle)"
    }
    

    
}
