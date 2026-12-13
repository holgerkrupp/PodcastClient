import Foundation

/// Case- and diacritic-insensitive matching against the exact string that is
/// shown in a snippet (#559). Indices from a folded copy are never reused.
struct SearchTextMatcher: Sendable {
    let query: String
    /// `query` with collapsed whitespace and plain punctuation.
    private let needle: String

    init?(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        self.query = trimmed
        self.needle = Self.plainPunctuation(Self.collapsingWhitespace(trimmed))
    }

    /// Spellings for a SQL `localizedStandardContains` prefilter. The first is
    /// always `query`; at most four. Candidates still need `match(in:)`.
    var storeQueryVariants: [String] {
        var variants = [query]
        func append(_ candidate: String) {
            guard variants.count < 4, variants.contains(candidate) == false else { return }
            variants.append(candidate)
        }

        if query.contains("ß") || query.contains("ẞ") {
            append(query.replacingOccurrences(of: "ß", with: "ss", options: .caseInsensitive))
        } else if query.range(of: "ss", options: .caseInsensitive) != nil {
            append(query.replacingOccurrences(of: "ss", with: "ß", options: .caseInsensitive))
        }

        // Raw HTML fields may spell visible characters as entities.
        var escaped = query.replacing("&", with: "&amp;")
        for (character, entity) in Self.queryEntities {
            escaped = escaped.replacing(character, with: entity)
        }
        append(escaped)

        if needle.contains("'") {
            append(needle)
            append(needle.replacing("'", with: "’"))
        }
        return variants
    }

    func matches(_ text: String) -> Bool {
        let display = Self.displayString(text)
        return firstRange(in: Self.plainPunctuation(display)) != nil
    }

    func match(
        in displayText: String,
        maxLength: Int = 140
    ) -> (quality: SearchMatchQuality, snippet: SearchSnippet)? {
        let display = Self.displayString(displayText)
        // Character-for-character copy, so Character offsets stay valid.
        let haystack = Self.plainPunctuation(display)
        guard let first = firstRange(in: haystack) else { return nil }

        let quality = quality(in: haystack, first: first)

        let matchStart = haystack.distance(from: haystack.startIndex, to: first.lowerBound)
        let matchLength = haystack[first].count
        let total = haystack.count
        let length = max(maxLength, matchLength)
        var start = 0
        if total > length {
            start = max(0, matchStart - min(length / 3, length - matchLength))
            start = min(start, total - length)
        }
        let count = min(length, total - start)

        var text = String(display.dropFirst(start).prefix(count))
        let window = String(haystack.dropFirst(start).prefix(count))
        var highlights = ranges(in: window)
        if start > 0 {
            text = "…" + text
            highlights = highlights.map { ($0.lowerBound + 1)..<($0.upperBound + 1) }
        }
        if start + count < total {
            text += "…"
        }
        return (quality, SearchSnippet(text: text, highlights: highlights))
    }

    /// The readable text of an HTML fragment: no tags, attributes or hidden
    /// URLs, and private feed URLs redacted.
    static func visibleText(fromMarkup markup: String) -> String {
        var source = markup
        if source.contains("&") {
            // `plainTextFromHTML` does not know the accented named entities.
            for (entity, character) in namedEntities where source.contains(entity) {
                source = source.replacing(entity, with: character)
            }
        }
        return redactingPrivateURLs(source.plainTextFromHTML() ?? source)
    }

    // MARK: - Matching

    private func firstRange(
        in text: String,
        from start: String.Index? = nil
    ) -> Range<String.Index>? {
        text.range(
            of: needle,
            options: [.caseInsensitive, .diacriticInsensitive],
            range: (start ?? text.startIndex)..<text.endIndex,
            locale: .current
        )
    }

    private func quality(in text: String, first: Range<String.Index>) -> SearchMatchQuality {
        if first.lowerBound == text.startIndex {
            return first.upperBound == text.endIndex ? .exact : .prefix
        }
        var range: Range<String.Index>? = first
        while let current = range {
            let previous = text[text.index(before: current.lowerBound)]
            if previous.isLetter == false, previous.isNumber == false {
                return .wordPrefix
            }
            range = firstRange(in: text, from: current.upperBound)
        }
        return .substring
    }

    /// All occurrences as `Character` offsets.
    private func ranges(in text: String) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var index = text.startIndex
        var offset = 0
        while index < text.endIndex, let range = firstRange(in: text, from: index) {
            let lower = offset + text.distance(from: index, to: range.lowerBound)
            let upper = lower + max(1, text[range].count)
            result.append(lower..<upper)
            guard range.upperBound > index else { break }
            index = range.upperBound
            offset = upper
        }
        return result
    }

    // MARK: - Normalization

    private static func displayString(_ text: String) -> String {
        collapsingWhitespace(redactingPrivateURLs(text))
    }

    private static func collapsingWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Replaces typographic apostrophes, quotes and dashes one for one.
    private static func plainPunctuation(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x2010...0x201F).contains($0.value) }) else {
            return text
        }
        return String(text.map { character -> Character in
            switch character {
            case "‘", "’", "‚", "‛": "'"
            case "“", "”", "„", "‟": "\""
            case "‐", "‑", "‒", "–", "—", "―": "-"
            default: character
            }
        })
    }

    private static func redactingPrivateURLs(_ text: String) -> String {
        guard text.contains("://") else { return text }

        var result = ""
        var copied = text.startIndex
        var searchStart = text.startIndex
        while let separator = text.range(of: "://", range: searchStart..<text.endIndex) {
            var lower = separator.lowerBound
            while lower > searchStart {
                let previous = text.index(before: lower)
                guard text[previous].isASCII, text[previous].isLetter else { break }
                lower = previous
            }
            let upper = text[separator.upperBound...].firstIndex {
                $0.isWhitespace || $0 == "<" || $0 == ">" || $0 == "\""
            } ?? text.endIndex

            if let url = URL(string: String(text[lower..<upper])), url.isLikelyPrivatePodcastURL {
                result += text[copied..<lower]
                result += url.redactedPodcastURLString
                copied = upper
            }
            searchStart = upper
        }
        result += text[copied...]
        return result
    }

    private static let queryEntities: [(String, String)] = [
        ("ä", "&auml;"), ("ö", "&ouml;"), ("ü", "&uuml;"),
        ("Ä", "&Auml;"), ("Ö", "&Ouml;"), ("Ü", "&Uuml;"),
        ("ß", "&szlig;"), ("é", "&eacute;")
    ]

    private static let namedEntities: [(String, String)] = queryEntities.map { ($0.1, $0.0) } + [
        ("&Eacute;", "É"), ("&egrave;", "è"), ("&ecirc;", "ê"), ("&agrave;", "à"),
        ("&aacute;", "á"), ("&acirc;", "â"), ("&ccedil;", "ç"), ("&ntilde;", "ñ"),
        ("&oacute;", "ó"), ("&ocirc;", "ô"), ("&iacute;", "í"), ("&uacute;", "ú")
    ]
}
