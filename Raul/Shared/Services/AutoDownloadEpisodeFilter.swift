import Foundation

/// Shared, non-persistent episode values used by automatic policies. It keeps
/// evaluators independent from SwiftData model isolation and never appears in
/// diagnostics or user-facing logs.
struct EpisodeEligibilityValues: Hashable, Sendable {
    let title: String
    let duration: Double?
    let publishDate: Date?
    let typeRawValue: String?

    init(
        title: String,
        duration: Double? = nil,
        publishDate: Date? = nil,
        typeRawValue: String? = nil
    ) {
        self.title = title
        self.duration = duration
        self.publishDate = publishDate
        self.typeRawValue = typeRawValue
    }
}

/// Bounded reason codes shared by policy explanations. Callers may add
/// context-specific UI around these values, but should not log feed URLs or
/// episode contents alongside them.
enum EpisodeEligibilityReasonCode: String, Codable, CaseIterable, Hashable, Sendable {
    case eligible
    case missingRequiredKeyword
    case excludedKeyword
    case shorterThanMinimum
    case longerThanMaximum
    case olderThanMaximumAge
    case unsupportedEpisodeType
    case notDownloaded
    case archived
    case collectionUnavailable
    case noMatchingRule
    case unknownDuration
    case durationBudgetReached
}

/// Stable, privacy-safe explanations for an automatic-download filter result.
enum AutoDownloadEligibilityReason: String, Codable, CaseIterable, Hashable, Sendable {
    case eligible
    case missingRequiredKeyword
    case excludedKeyword
    case shorterThanMinimum
    case longerThanMaximum
    case olderThanMaximumAge
    case unsupportedEpisodeType

    var explanation: String {
        switch self {
        case .eligible: String(localized: "Eligible for automatic download")
        case .missingRequiredKeyword: String(localized: "Does not contain a required keyword")
        case .excludedKeyword: String(localized: "Contains an excluded keyword")
        case .shorterThanMinimum: String(localized: "Shorter than the minimum duration")
        case .longerThanMaximum: String(localized: "Longer than the maximum duration")
        case .olderThanMaximumAge: String(localized: "Older than the publication-age limit")
        case .unsupportedEpisodeType: String(localized: "Episode type is not included")
        }
    }
}

struct AutoDownloadEligibilityResult: Equatable, Sendable {
    let isEligible: Bool
    let reason: AutoDownloadEligibilityReason

    var explanation: String { reason.explanation }

    var reasonCode: EpisodeEligibilityReasonCode {
        EpisodeEligibilityReasonCode(rawValue: reason.rawValue) ?? .eligible
    }
}

/// Optional eligibility rules for automatic downloads. Unknown metadata passes
/// duration/date checks so an incomplete feed never silently loses an episode.
struct AutoDownloadEpisodeFilter: Codable, Hashable, Sendable {
    var includedKeywords: [String] = []
    var excludedKeywords: [String] = []
    var minimumDurationSeconds: Double?
    var maximumDurationSeconds: Double?
    var maximumPublicationAgeDays: Int?
    var episodeTypes: Set<String> = []

    static let none = AutoDownloadEpisodeFilter()

    func eligibility(
        for values: EpisodeEligibilityValues,
        now: Date = .now
    ) -> AutoDownloadEligibilityResult {
        eligibility(
            title: values.title,
            duration: values.duration,
            publishDate: values.publishDate,
            type: values.typeRawValue.flatMap(EpisodeType.init(rawValue:)),
            now: now
        )
    }

    func allows(for values: EpisodeEligibilityValues, now: Date = .now) -> Bool {
        eligibility(for: values, now: now).isEligible
    }

    func eligibility(
        title: String,
        duration: Double?,
        publishDate: Date?,
        type: EpisodeType?,
        now: Date = .now
    ) -> AutoDownloadEligibilityResult {
        let normalizedTitle = Self.normalize(title.plainTextFromHTML() ?? title)
        let includes = includedKeywords.map(Self.normalize).filter { !$0.isEmpty }
        let excludes = excludedKeywords.map(Self.normalize).filter { !$0.isEmpty }

        if includes.isEmpty == false && includes.contains(where: normalizedTitle.contains) == false {
            return AutoDownloadEligibilityResult(isEligible: false, reason: .missingRequiredKeyword)
        }
        if excludes.contains(where: normalizedTitle.contains) {
            return AutoDownloadEligibilityResult(isEligible: false, reason: .excludedKeyword)
        }

        if let duration {
            if let minimumDurationSeconds, duration < minimumDurationSeconds {
                return AutoDownloadEligibilityResult(isEligible: false, reason: .shorterThanMinimum)
            }
            if let maximumDurationSeconds, duration > maximumDurationSeconds {
                return AutoDownloadEligibilityResult(isEligible: false, reason: .longerThanMaximum)
            }
        }

        if let maximumPublicationAgeDays, let publishDate {
            let oldestAllowed = now.addingTimeInterval(-Double(maximumPublicationAgeDays) * 86_400)
            if publishDate < oldestAllowed {
                return AutoDownloadEligibilityResult(isEligible: false, reason: .olderThanMaximumAge)
            }
        }

        if episodeTypes.isEmpty == false, let type,
           type != .unknown, episodeTypes.contains(type.rawValue) == false {
            return AutoDownloadEligibilityResult(isEligible: false, reason: .unsupportedEpisodeType)
        }

        // Missing metadata is unknown, not a rejection. Incomplete feeds must
        // not silently lose episodes.
        return AutoDownloadEligibilityResult(isEligible: true, reason: .eligible)
    }

    func allows(title: String, duration: Double?, publishDate: Date?, type: EpisodeType?, now: Date = .now) -> Bool {
        eligibility(
            title: title,
            duration: duration,
            publishDate: publishDate,
            type: type,
            now: now
        ).isEligible
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}

extension PodcastSettings {
    var autoDownloadFilter: AutoDownloadEpisodeFilter {
        get {
            guard let data = autoDownloadFilterJSON?.data(using: .utf8),
                  let filter = try? JSONDecoder().decode(AutoDownloadEpisodeFilter.self, from: data) else {
                return .none
            }
            return filter
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            let empty = newValue == .none
            autoDownloadFilterJSON = empty ? nil : String(decoding: data, as: UTF8.self)
        }
    }
}
