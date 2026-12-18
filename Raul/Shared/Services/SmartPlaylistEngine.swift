import Foundation
import SwiftData

extension Notification.Name {
    static let smartPlaylistMembershipCacheDidInvalidate = Notification.Name("smartPlaylistMembershipCacheDidInvalidate")
}

enum SmartPlaylistCandidatePlan: Equatable {
    /// A necessary condition for every match when the filter uses `.all`.
    case publishedAtOrAfter(Date)
}

enum SmartPlaylistEvaluationResult: Equatable, Sendable {
    case match
    case noMatch
    case unknown
}

enum SmartPlaylistEngine {
    static func episodes(
        from allEpisodes: [Episode],
        for playlist: Playlist,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil,
        shouldContinue: () -> Bool = { true }
    ) -> [Episode] {
        guard playlist.isSmartPlaylist else {
            return playlist.ordered.compactMap { $0.episode }
        }
        guard let filter = playlist.smartFilter else { return [] }

        return episodes(
            from: allEpisodes,
            filter: filter,
            collectionSnapshot: collectionSnapshot,
            shouldContinue: shouldContinue
        )
    }

    /// The single value-oriented evaluation pipeline used by saved membership
    /// and draft previews. The input is an immutable episode collection and
    /// the only external state accepted by collection rules is a value
    /// snapshot, never a SwiftData collection model or actor.
    static func episodes(
        from allEpisodes: [Episode],
        filter: SmartPlaylistFilter,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil,
        shouldContinue: () -> Bool = { true }
    ) -> [Episode] {

        (try? episodesThrowing(
            from: allEpisodes,
            filter: filter,
            collectionSnapshot: collectionSnapshot,
            shouldContinue: shouldContinue
        )) ?? []
    }

    /// Throwing counterpart used by actors and previews. Cancellation must not
    /// be represented as a Boolean false: doing so would let a NOT group turn
    /// an interrupted child evaluation into a successful match.
    static func episodesThrowing(
        from allEpisodes: [Episode],
        filter: SmartPlaylistFilter,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil,
        shouldContinue: () -> Bool = { true }
    ) throws -> [Episode] {

        // These values depend only on the filter. Preparing them once avoids
        // allocating and scanning the rules for every episode in a large library.
        let activeRules = filter.rules.filter(isConfigured)
        let explicitlyMatchesArchive = filter.rootGroup != nil
            ? containsPositiveArchiveOptIn(in: filter.rootGroup!)
            : activeRules.contains {
                $0.field == .archived && ($0.values.first ?? $0.query).lowercased() == "yes"
            }

        var filtered: [Episode] = []
        filtered.reserveCapacity(min(allEpisodes.count, 256))
        for (index, episode) in allEpisodes.enumerated() {
            if index.isMultiple(of: 64), shouldContinue() == false {
                throw CancellationError()
            }
            if try evaluate(
                episode,
                filter: filter,
                activeRules: activeRules,
                explicitlyMatchesArchive: explicitlyMatchesArchive,
                collectionSnapshot: collectionSnapshot,
                shouldContinue: shouldContinue
            ) == .match {
                filtered.append(episode)
            }
        }
        guard shouldContinue() else { throw CancellationError() }

        filtered = try orderedEpisodes(
            filtered,
            using: filter,
            shouldContinue: shouldContinue
        )
        guard shouldContinue() else { throw CancellationError() }

        let perPodcastLimited = applyPerPodcastLimit(filtered, limit: filter.perPodcastEpisodeLimit)
        let finalOrder = applyFinalOrder(perPodcastLimited, filter: filter)
        let durationLimited = applyDurationLimit(finalOrder, filter: filter)
        guard shouldContinue() else { throw CancellationError() }
        return applyTotalLimit(durationLimited, limit: filter.resultLimit)
    }

    static func matches(
        _ episode: Episode,
        filter: SmartPlaylistFilter?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) -> Bool {
        guard let filter else {
            return false
        }

        let activeRules = filter.rules.filter(isConfigured)
        let explicitlyMatchesArchive = filter.rootGroup != nil
            ? containsPositiveArchiveOptIn(in: filter.rootGroup!)
            : activeRules.contains {
                $0.field == .archived && ($0.values.first ?? $0.query).lowercased() == "yes"
            }
        guard let result = try? evaluate(
            episode,
            filter: filter,
            activeRules: activeRules,
            explicitlyMatchesArchive: explicitlyMatchesArchive,
            collectionSnapshot: collectionSnapshot,
            shouldContinue: { true }
        ) else { return false }
        return result == .match
    }

    static func evaluate(
        _ episode: Episode,
        filter: SmartPlaylistFilter,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) -> SmartPlaylistEvaluationResult {
        let activeRules = filter.rules.filter(isConfigured)
        let explicitlyMatchesArchive = filter.rootGroup != nil
            ? containsPositiveArchiveOptIn(in: filter.rootGroup!)
            : activeRules.contains {
                $0.field == .archived && ($0.values.first ?? $0.query).lowercased() == "yes"
            }
        guard let result = try? evaluate(
            episode,
            filter: filter,
            activeRules: activeRules,
            explicitlyMatchesArchive: explicitlyMatchesArchive,
            collectionSnapshot: collectionSnapshot,
            shouldContinue: { true }
        ) else { return .unknown }
        return result
    }

    /// Prepares the model-independent values shared with automatic download
    /// policy evaluation. No SwiftData model crosses an actor boundary.
    static func eligibilityValues(for episode: Episode) -> EpisodeEligibilityValues {
        EpisodeEligibilityValues(
            title: episode.title,
            duration: episode.duration,
            publishDate: episode.publishDate,
            typeRawValue: episode.type?.rawValue
        )
    }

    /// Returns a bounded, privacy-safe explanation for the current smart
    /// predicate decision. It reports current policy state only; it is not a
    /// claim about historical membership provenance.
    static func eligibilityReason(
        for episode: Episode,
        filter: SmartPlaylistFilter?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) -> EpisodeEligibilityReasonCode {
        guard let filter else { return .noMatchingRule }
        let activeRules = filter.rules.filter(isConfigured)
        let explicitlyMatchesArchive = filter.rootGroup != nil
            ? containsPositiveArchiveOptIn(in: filter.rootGroup!)
            : activeRules.contains {
                $0.field == .archived && ($0.values.first ?? $0.query).lowercased() == "yes"
            }
        if filter.includeArchived == false,
           explicitlyMatchesArchive == false,
           episode.metaData?.isArchived == true {
            return .archived
        }
        if filter.requireDownloaded,
           episode.metaData?.calculatedIsAvailableLocally != true {
            return .notDownloaded
        }
        switch evaluate(
            episode,
            filter: filter,
            collectionSnapshot: collectionSnapshot
        ) {
        case .match: return .eligible
        case .noMatch: return .noMatchingRule
        case .unknown:
            guard filter.usesUnsupportedRuleTreeVersion == false else {
                return .noMatchingRule
            }
            let collectionIDs = filter.referencedCollectionIDs
            guard collectionIDs.isEmpty == false else { return .noMatchingRule }
            guard let collectionSnapshot,
                  collectionIDs.allSatisfy({ collectionSnapshot.isEvaluable(collectionID: $0) }),
                  episode.podcast?.stablePodcastIdentityKey != nil else {
                return .collectionUnavailable
            }
            return .noMatchingRule
        }
    }

    /// Restricts a database fetch only when a supported rule is a necessary
    /// condition for the complete filter. The caller must still evaluate every
    /// rule against the candidates returned here.
    static func candidatePlan(for filter: SmartPlaylistFilter?) -> SmartPlaylistCandidatePlan? {
        guard let filter else { return nil }

        if let rootGroup = filter.rootGroup {
            guard filter.usesUnsupportedRuleTreeVersion == false,
                  let lowerBound = requiredPublishedLowerBounds(in: rootGroup)?.max()
            else { return nil }
            return .publishedAtOrAfter(lowerBound)
        }

        guard filter.matchMode == .all else { return nil }

        let lowerBounds = filter.rules.compactMap { rule -> Date? in
            guard isConfigured(rule),
                  rule.field == .published else { return nil }
            let value = rule.values.first ?? rule.query
            switch rule.comparator {
            case .greaterThan:
                return ISO8601DateFormatter().date(from: value)
            case .withinLastDays:
                guard let days = Double(value), days >= 0 else { return nil }
                return Calendar.current.date(byAdding: .day, value: -Int(days), to: .now)
            default:
                return nil
            }
        }
        guard let lowerBound = lowerBounds.max() else { return nil }
        return .publishedAtOrAfter(lowerBound)
    }

    /// Fetches the complete candidate set used by the user-facing smart
    /// playlist evaluator.
    static func candidateEpisodes(in context: ModelContext, for filter: SmartPlaylistFilter?) throws -> [Episode] {
        guard let plan = candidatePlan(for: filter) else {
            return try context.fetch(FetchDescriptor<Episode>())
        }
        switch plan {
        case let .publishedAtOrAfter(lowerBound):
            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate<Episode> { episode in
                    episode.publishDate != nil && episode.publishDate! >= lowerBound
                }
            )
            return try context.fetch(descriptor)
        }
    }

    /// Fetches a bounded candidate window for optional work such as transcript
    /// analysis. This is deliberately not used for the user-facing smart
    /// playlist result, which must remain complete.
    static func boundedCandidateEpisodes(
        in context: ModelContext,
        for filter: SmartPlaylistFilter?,
        limit: Int
    ) throws -> [Episode] {
        guard limit > 0 else { return [] }
        var descriptor = FetchDescriptor<Episode>(
            sortBy: [SortDescriptor(\.publishDate, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        guard let plan = candidatePlan(for: filter) else {
            return try context.fetch(descriptor)
        }

        switch plan {
        case let .publishedAtOrAfter(lowerBound):
            descriptor.predicate = #Predicate<Episode> { episode in
                episode.publishDate != nil && episode.publishDate! >= lowerBound
            }
            return try context.fetch(descriptor)
        }
    }

    private static func evaluate(
        _ episode: Episode,
        filter: SmartPlaylistFilter,
        activeRules: [SmartPlaylistRule],
        explicitlyMatchesArchive: Bool,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot?,
        shouldContinue: () -> Bool
    ) throws -> SmartPlaylistEvaluationResult {
        guard shouldContinue() else { throw CancellationError() }
        if filter.usesUnsupportedRuleTreeVersion {
            return .unknown
        }

        var isAvailableLocally: Bool?
        if filter.requireDownloaded {
            let available = episode.metaData?.calculatedIsAvailableLocally == true
            isAvailableLocally = available
            guard available else { return .noMatch }
        }

        if filter.includeArchived == false,
           explicitlyMatchesArchive == false,
           episode.metaData?.isArchived == true {
            return .noMatch
        }

        if let rootGroup = filter.rootGroup {
            return try evaluate(
                rootGroup,
                episode: episode,
                isAvailableLocally: &isAvailableLocally,
                collectionSnapshot: collectionSnapshot,
                shouldContinue: shouldContinue
            )
        }

        guard activeRules.isEmpty == false else {
            // The download-only toggle is itself a complete smart-playlist
            // criterion. Its earlier gate above has already excluded every
            // episode that is not available locally.
            return filter.requireDownloaded ? .match : .noMatch
        }

        var sawUnknown = false
        switch filter.matchMode {
        case .all:
            for (index, rule) in activeRules.enumerated() {
                if index.isMultiple(of: 16), shouldContinue() == false {
                    throw CancellationError()
                }
                let result = try evaluate(
                    episode,
                    rule: rule,
                    isAvailableLocally: &isAvailableLocally,
                    collectionSnapshot: collectionSnapshot
                )
                switch result {
                case .noMatch: return .noMatch
                case .unknown: sawUnknown = true
                case .match: break
                }
            }
            return sawUnknown ? .unknown : .match
        case .any:
            for (index, rule) in activeRules.enumerated() {
                if index.isMultiple(of: 16), shouldContinue() == false {
                    throw CancellationError()
                }
                let result = try evaluate(
                    episode,
                    rule: rule,
                    isAvailableLocally: &isAvailableLocally,
                    collectionSnapshot: collectionSnapshot
                )
                switch result {
                case .match: return .match
                case .unknown: sawUnknown = true
                case .noMatch: break
                }
            }
            return sawUnknown ? .unknown : .noMatch
        }
    }

    private static func evaluate(
        _ group: SmartPlaylistRuleGroup,
        episode: Episode,
        isAvailableLocally: inout Bool?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot?,
        shouldContinue: () -> Bool
    ) throws -> SmartPlaylistEvaluationResult {
        guard shouldContinue() else { throw CancellationError() }
        guard group.children.isEmpty == false else { return .unknown }

        var sawUnknown = false
        switch group.operation {
        case .all:
            for child in group.children {
                let result = try evaluate(
                    child,
                    episode: episode,
                    isAvailableLocally: &isAvailableLocally,
                    collectionSnapshot: collectionSnapshot,
                    shouldContinue: shouldContinue
                )
                switch result {
                case .noMatch: return .noMatch
                case .unknown: sawUnknown = true
                case .match: break
                }
            }
            return sawUnknown ? .unknown : .match
        case .any:
            for child in group.children {
                let result = try evaluate(
                    child,
                    episode: episode,
                    isAvailableLocally: &isAvailableLocally,
                    collectionSnapshot: collectionSnapshot,
                    shouldContinue: shouldContinue
                )
                switch result {
                case .match: return .match
                case .unknown: sawUnknown = true
                case .noMatch: break
                }
            }
            return sawUnknown ? .unknown : .noMatch
        case .none:
            for child in group.children {
                let result = try evaluate(
                    child,
                    episode: episode,
                    isAvailableLocally: &isAvailableLocally,
                    collectionSnapshot: collectionSnapshot,
                    shouldContinue: shouldContinue
                )
                switch result {
                case .match: return .noMatch
                case .unknown: sawUnknown = true
                case .noMatch: break
                }
            }
            // NOT UNKNOWN is UNKNOWN, never a successful match.
            return sawUnknown ? .unknown : .match
        }
    }

    private static func evaluate(
        _ node: SmartPlaylistRuleNode,
        episode: Episode,
        isAvailableLocally: inout Bool?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot?,
        shouldContinue: () -> Bool
    ) throws -> SmartPlaylistEvaluationResult {
        guard shouldContinue() else { throw CancellationError() }
        switch node {
        case let .rule(rule):
            return try evaluate(
                episode,
                rule: rule,
                isAvailableLocally: &isAvailableLocally,
                collectionSnapshot: collectionSnapshot
            )
        case let .group(group):
            return try evaluate(
                group,
                episode: episode,
                isAvailableLocally: &isAvailableLocally,
                collectionSnapshot: collectionSnapshot,
                shouldContinue: shouldContinue
            )
        }
    }

    private static func evaluate(
        _ episode: Episode,
        rule: SmartPlaylistRule,
        isAvailableLocally: inout Bool?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot?
    ) throws -> SmartPlaylistEvaluationResult {
        let queryValue = rule.values.first ?? rule.query
        guard isConfigured(rule) else { return .unknown }
        if rule.field == .downloaded {
            let expected = queryValue.lowercased() == "yes" || queryValue.lowercased() == "true"
            let available = isAvailableLocally ?? (episode.metaData?.calculatedIsAvailableLocally == true)
            isAvailableLocally = available
            return available == expected ? .match : .noMatch
        }
        if rule.field == .archived {
            let expected = queryValue.lowercased() == "yes" || queryValue.lowercased() == "true"
            return (episode.metaData?.isArchived == true) == expected ? .match : .noMatch
        }
        if rule.field == .savedForLater || rule.field == .favorite {
            let expected = queryValue.lowercased() == "yes" || queryValue.lowercased() == "true"
            let actual = rule.field == .savedForLater
                ? episode.metaData?.isSavedForLater == true
                : episode.metaData?.isFavorite == true
            return actual == expected ? .match : .noMatch
        }
        if rule.field == .status {
            switch queryValue.lowercased() {
            case "played": return episode.isPlayed ? .match : .noMatch
            case "in progress", "inprogress": return episode.hasPlaybackHistory && !episode.isPlayed ? .match : .noMatch
            case "unplayed": return !episode.hasPlaybackHistory && !episode.isPlayed ? .match : .noMatch
            default: return .noMatch
            }
        }
        if rule.field == .duration {
            let values = eligibilityValues(for: episode)
            guard let duration = values.duration, duration.isFinite, let amount = Double(queryValue), amount >= 0 else { return .noMatch }
            let minutes = duration / 60
            switch rule.comparator {
            case .lessThan: return minutes < amount ? .match : .noMatch
            case .greaterThan: return minutes >= amount ? .match : .noMatch
            case .equals: return minutes == amount ? .match : .noMatch
            default: return .noMatch
            }
        }
        if rule.field == .published {
            guard let date = eligibilityValues(for: episode).publishDate else { return .noMatch }
            if rule.comparator == .withinLastDays, let days = Double(queryValue), days >= 0 {
                let cutoff = Calendar.current.date(byAdding: .day, value: -Int(days), to: .now) ?? .distantFuture
                return date >= cutoff ? .match : .noMatch
            }
            guard let target = ISO8601DateFormatter().date(from: queryValue) else { return .noMatch }
            return rule.comparator == .greaterThan
                ? (date >= target ? .match : .noMatch)
                : (date <= target ? .match : .noMatch)
        }
        if rule.field == .episodeType {
            return eligibilityValues(for: episode).typeRawValue?.caseInsensitiveCompare(queryValue) == .orderedSame
                ? .match : .noMatch
        }
        if rule.field == .source {
            let expected = queryValue.lowercased()
            return (episode.source == .sideLoaded ? "sideloaded" : "feed") == expected ? .match : .noMatch
        }
        if rule.field == .language {
            guard let language = episode.podcast?.language else { return .noMatch }
            let actualBase = language.replacingOccurrences(of: "_", with: "-").split(separator: "-").first?.lowercased()
            let wantedBase = queryValue.replacingOccurrences(of: "_", with: "-").split(separator: "-").first?.lowercased()
            return actualBase == wantedBase ? .match : .noMatch
        }
        if rule.field == .category {
            return categories(for: episode.podcast?.optionalTags).contains { normalize($0) == normalize(queryValue) }
                ? .match : .noMatch
        }
        if rule.field == .collection {
            guard rule.collectionIDs.isEmpty == false,
                  let collectionSnapshot,
                  let podcastIdentityKey = episode.podcast?.stablePodcastIdentityKey else {
                // A missing snapshot or deleted/unknown IDs is UNKNOWN. This
                // is important under NOT: unknown must not become success.
                return .unknown
            }
            var sawUnknown = false
            switch rule.collectionMatchMode {
            case .any:
                for collectionID in rule.collectionIDs {
                    guard collectionSnapshot.isEvaluable(collectionID: collectionID) else {
                        sawUnknown = true
                        continue
                    }
                    if collectionSnapshot.contains(
                        podcastIdentityKey: podcastIdentityKey,
                        in: collectionID
                    ) {
                        return .match
                    }
                }
                return sawUnknown ? .unknown : .noMatch
            case .all:
                for collectionID in rule.collectionIDs {
                    guard collectionSnapshot.isEvaluable(collectionID: collectionID) else {
                        sawUnknown = true
                        continue
                    }
                    guard collectionSnapshot.contains(
                        podcastIdentityKey: podcastIdentityKey,
                        in: collectionID
                    ) else {
                        return .noMatch
                    }
                }
                return sawUnknown ? .unknown : .match
            }
        }
        let normalizedQuery = normalize(rule.query)
        guard normalizedQuery.isEmpty == false else { return .unknown }

        return values(for: rule.field, episode: episode).contains { value in
            compare(candidate: normalize(value), query: normalizedQuery, using: rule.comparator)
        } ? .match : .noMatch
    }

    private static func containsPositiveArchiveOptIn(in group: SmartPlaylistRuleGroup) -> Bool {
        group.children.contains { node in
            switch node {
            case let .rule(rule):
                let value = rule.values.first ?? rule.query
                return rule.field == .archived
                    && (value.lowercased() == "yes" || value.lowercased() == "true")
            case let .group(child):
                // A rule inside a NONE group is negated and therefore cannot
                // act as the legacy global archive opt-in.
                guard child.operation != .none else { return false }
                return containsPositiveArchiveOptIn(in: child)
            }
        }
    }

    /// Returns only bounds guaranteed by every possible match. OR and NOT
    /// groups cannot safely push a date predicate into the database fetch.
    private static func requiredPublishedLowerBounds(
        in group: SmartPlaylistRuleGroup
    ) -> [Date]? {
        guard group.children.isEmpty == false else { return nil }
        switch group.operation {
        case .any, .none:
            return nil
        case .all:
            var result: [Date] = []
            for child in group.children {
                switch child {
                case let .rule(rule):
                    guard isConfigured(rule) else { return nil }
                    guard rule.field == .published else { continue }
                    let value = rule.values.first ?? rule.query
                    switch rule.comparator {
                    case .greaterThan:
                        if let date = ISO8601DateFormatter().date(from: value) {
                            result.append(date)
                        }
                    case .withinLastDays:
                        guard let days = Double(value), days >= 0 else { continue }
                        if let date = Calendar.current.date(byAdding: .day, value: -Int(days), to: .now) {
                            result.append(date)
                        }
                    default:
                        continue
                    }
                case let .group(childGroup):
                    guard let bounds = requiredPublishedLowerBounds(in: childGroup) else {
                        return nil
                    }
                    result.append(contentsOf: bounds)
                }
            }
            return result
        }
    }

    private static func isConfigured(_ rule: SmartPlaylistRule) -> Bool {
        if rule.collectionIDs.isEmpty == false { return true }
        if rule.values.isEmpty == false { return rule.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
        return !rule.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func orderedEpisodes(
        _ episodes: [Episode],
        using filter: SmartPlaylistFilter,
        shouldContinue: () -> Bool
    ) throws -> [Episode] {
        guard episodes.count > 1 else {
            if filter.unknownMetadataPolicy == .exclude,
               let episode = episodes.first,
               sortValue(for: episode, option: filter.sortOption) == nil {
                return []
            }
            return episodes
        }

        var known: [Episode] = []
        var unknown: [Episode] = []
        known.reserveCapacity(episodes.count)
        unknown.reserveCapacity(episodes.count)
        for (index, episode) in episodes.enumerated() {
            if index.isMultiple(of: 128), shouldContinue() == false {
                throw CancellationError()
            }
            if sortValue(for: episode, option: filter.sortOption) == nil {
                unknown.append(episode)
            } else {
                known.append(episode)
            }
        }

        known.sort { lhs, rhs in
            guard let left = sortValue(for: lhs, option: filter.sortOption),
                  let right = sortValue(for: rhs, option: filter.sortOption) else {
                return stableEpisodeKey(lhs) < stableEpisodeKey(rhs)
            }
            if left != right {
                switch filter.sortOption {
                case .newestFirst, .longestFirst:
                    return left > right
                case .oldestFirst, .shortestFirst, .recentlyAdded:
                    return left < right
                }
            }
            return stableEpisodeKey(lhs) < stableEpisodeKey(rhs)
        }

        if filter.unknownMetadataPolicy == .exclude {
            return known
        }
        unknown.sort { stableEpisodeKey($0) < stableEpisodeKey($1) }
        return known + unknown
    }

    private static func sortValue(for episode: Episode, option: SmartPlaylistSortOption) -> Double? {
        switch option {
        case .newestFirst, .oldestFirst:
            return episode.publishDate?.timeIntervalSinceReferenceDate
        case .shortestFirst, .longestFirst:
            guard let duration = episode.duration, duration.isFinite, duration >= 0 else { return nil }
            return duration
        case .recentlyAdded:
            // Episode has no authoritative library-added timestamp. Do not
            // substitute publication or first-listen dates: those are different
            // concepts and would make this ordering appear reliable when it is
            // not. A coordinator may provide a prepared value in a future
            // value snapshot without changing this portable definition.
            return nil
        }
    }

    private static func stableEpisodeKey(_ episode: Episode) -> String {
        episode.stableEpisodeIdentityKey
    }

    private static func podcastGroupKey(_ episode: Episode) -> String {
        if let podcast = episode.podcast {
            return "podcast:\(podcast.stablePodcastIdentityKey)"
        }
        return "episode:\(stableEpisodeKey(episode))"
    }

    private static func applyPerPodcastLimit(_ episodes: [Episode], limit: Int?) -> [Episode] {
        guard let limit, limit > 0 else { return episodes }
        var counts: [String: Int] = [:]
        var result: [Episode] = []
        result.reserveCapacity(min(episodes.count, limit * max(1, Set(episodes.map { podcastGroupKey($0) }).count)))
        for episode in episodes {
            let key = podcastGroupKey(episode)
            guard counts[key, default: 0] < limit else { continue }
            counts[key, default: 0] += 1
            result.append(episode)
        }
        return result
    }

    private static func applyFinalOrder(_ episodes: [Episode], filter: SmartPlaylistFilter) -> [Episode] {
        guard filter.interleavePodcasts || filter.podcastPriorities.isEmpty == false else { return episodes }
        let groupKeys = episodes.map(podcastGroupKey)
        let indices = SmartShuffleOrdering.dynamicIndices(
            groupKeys: groupKeys,
            priorities: filter.podcastPriorities,
            roundRobin: filter.interleavePodcasts
        )
        return indices.map { episodes[$0] }
    }

    private static func applyDurationLimit(_ episodes: [Episode], filter: SmartPlaylistFilter) -> [Episode] {
        guard let minutes = filter.durationLimitMinutes, minutes.isFinite, minutes > 0 else { return episodes }
        let budget = minutes * 60
        var total: Double = 0
        var result: [Episode] = []
        result.reserveCapacity(episodes.count)
        for episode in episodes {
            guard let duration = episode.duration, duration.isFinite, duration >= 0 else {
                // Unknown durations are explicitly excluded. Counting them as
                // zero would make the preview and saved playlist overpromise
                // the available listening time.
                continue
            }
            guard total + duration <= budget else { break }
            result.append(episode)
            total += duration
        }
        return result
    }

    private static func applyTotalLimit(_ episodes: [Episode], limit: Int?) -> [Episode] {
        guard let limit, limit > 0, episodes.count > limit else { return episodes }
        return Array(episodes.prefix(limit))
    }

    /// Category values shared by smart playlists and transient queue filters.
    /// Keeping extraction here prevents the queue projection from drifting
    /// from smart-playlist category semantics.
    static func categories(for tags: PodcastNamespaceOptionalTags?) -> [String] {
        guard let tags else { return [] }
        return namespaceNodes(tags).flatMap { categoryValues($0) }
    }

    private static func namespaceNodes(_ tags: PodcastNamespaceOptionalTags) -> [NamespaceNode] {
        var result: [NamespaceNode] = []
        for child in Mirror(reflecting: tags).children {
            if let nodes = child.value as? [NamespaceNode] { result += nodes; continue }
            let mirror = Mirror(reflecting: child.value)
            if mirror.displayStyle == .optional, let nodes = mirror.children.first?.value as? [NamespaceNode] { result += nodes }
        }
        return result
    }

    private static func categoryValues(_ node: NamespaceNode) -> [String] {
        let name = node.name.lowercased()
        if name.contains("category") {
            return ([node.value] + [node.attributes["text"]]).compactMap { $0 } + node.children.flatMap(categoryValues)
        }
        return node.children.flatMap(categoryValues)
    }

    private static func values(for field: SmartPlaylistField, episode: Episode) -> [String] {
        switch field {
        case .episodeTitle:
            return [episode.title]

        case .podcastTitle:
            if let podcastTitle = episode.podcast?.title {
                return [podcastTitle]
            }
            return []

        case .podcastFeed:
            if let feed = episode.podcast?.feed?.absoluteString {
                return [feed]
            }
            return []

        case .personName:
            let episodePeople = episode.people.map(\.name)
            let podcastPeople = episode.podcast?.people.map(\.name) ?? []
            return episodePeople + podcastPeople

        case .author:
            return [episode.author, episode.podcast?.author].compactMap { $0 }

        case .description:
            return [episode.subtitle, episode.desc, episode.content].compactMap { $0 }

        case .metadata:
            let episodeTags = flattenedNamespaceText(tags: episode.optionalTags)
            let podcastTags = flattenedNamespaceText(tags: episode.podcast?.optionalTags)
            return [episodeTags, podcastTags].compactMap { $0 }
        case .downloaded, .language, .duration, .published, .status, .archived,
             .savedForLater, .favorite, .episodeType, .source, .category, .collection:
            return []
        }
    }

    private static func compare(candidate: String, query: String, using comparator: SmartPlaylistComparator) -> Bool {
        switch comparator {
        case .contains:
            return candidate.contains(query)
        case .equals:
            return candidate == query
        case .startsWith:
            return candidate.hasPrefix(query)
        case .endsWith:
            return candidate.hasSuffix(query)
        case .lessThan, .greaterThan, .withinLastDays:
            return false
        }
    }

    private static func normalize(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
    }

    private static func flattenedNamespaceText(tags: PodcastNamespaceOptionalTags?) -> String? {
        guard let tags else { return nil }

        var fragments: [String] = []
        let mirror = Mirror(reflecting: tags)

        for child in mirror.children {
            let nodes: [NamespaceNode]?

            if let directNodes = child.value as? [NamespaceNode] {
                nodes = directNodes
            } else {
                let optionalMirror = Mirror(reflecting: child.value)
                if optionalMirror.displayStyle == .optional,
                   let first = optionalMirror.children.first,
                   let unwrappedNodes = first.value as? [NamespaceNode] {
                    nodes = unwrappedNodes
                } else {
                    nodes = nil
                }
            }

            guard let nodes else { continue }
            for node in nodes {
                fragments.append(contentsOf: nodeFragments(for: node))
            }
        }

        guard fragments.isEmpty == false else { return nil }
        return fragments.joined(separator: " ")
    }

    private static func nodeFragments(for node: NamespaceNode) -> [String] {
        var values: [String] = [node.name]

        if let value = node.value,
           value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            values.append(value)
        }

        for (key, value) in node.attributes {
            values.append(key)
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                values.append(value)
            }
        }

        for child in node.children {
            values.append(contentsOf: nodeFragments(for: child))
        }

        return values
    }
}

/// Evaluates smart-playlist membership in an isolated SwiftData context so a
/// large library never blocks the playlist switch animation or scrolling.
@ModelActor
actor SmartPlaylistEvaluationActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "SmartPlaylistEvaluationActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func matchingEpisodeIDs(
        for playlistID: UUID,
        expectedFilter: SmartPlaylistFilter?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) throws -> [PersistentIdentifier] {
        let startedAt = Date.now
        let candidateSource = SmartPlaylistEngine.candidatePlan(for: expectedFilter) == nil
            ? "full_scan"
            : "published_date_after"
        var candidateCount = 0
        var resultCount = 0
        CrashBreadcrumbs.shared.record(
            "smart_playlist_evaluation_started",
            details: "duration_ms=0 candidate_count=not_yet_fetched result_count=not_yet_evaluated candidate_source=\(candidateSource)"
        )

        do {
            try Task.checkCancellation()
            let playlistIDValue = playlistID
            var playlistDescriptor = FetchDescriptor<Playlist>(
                predicate: #Predicate<Playlist> { $0.id == playlistIDValue }
            )
            playlistDescriptor.fetchLimit = 1
            guard let playlist = try modelContext.fetch(playlistDescriptor).first,
                  playlist.isSmartPlaylist,
                  playlist.smartFilter == expectedFilter else {
                throw CancellationError()
            }

            let episodes = try SmartPlaylistEngine.candidateEpisodes(
                in: modelContext,
                for: playlist.smartFilter
            )
            candidateCount = episodes.count
            try Task.checkCancellation()
            let matching = try SmartPlaylistEngine.episodesThrowing(
                from: episodes,
                filter: playlist.smartFilter ?? SmartPlaylistFilter(),
                collectionSnapshot: collectionSnapshot,
                shouldContinue: { withUnsafeCurrentTask { $0?.isCancelled == false } }
            )
            try Task.checkCancellation()
            var episodeIDs: [PersistentIdentifier] = []
            episodeIDs.reserveCapacity(matching.count)
            for (index, episode) in matching.enumerated() {
                if index.isMultiple(of: 64), Task.isCancelled {
                    throw CancellationError()
                }
                episodeIDs.append(episode.persistentModelID)
            }
            try Task.checkCancellation()
            resultCount = episodeIDs.count
            CrashBreadcrumbs.shared.record(
                "smart_playlist_evaluation_completed",
                details: "duration_ms=\(elapsedMilliseconds(since: startedAt)) candidate_count=\(candidateCount) result_count=\(resultCount)"
            )
            return episodeIDs
        } catch is CancellationError {
            CrashBreadcrumbs.shared.record(
                "smart_playlist_evaluation_cancelled",
                details: "duration_ms=\(elapsedMilliseconds(since: startedAt)) candidate_count=\(candidateCount) result_count=\(resultCount)"
            )
            throw CancellationError()
        } catch {
            throw error
        }
    }

    private func elapsedMilliseconds(since start: Date) -> Int {
        Int(max(0, Date.now.timeIntervalSince(start) * 1_000).rounded())
    }
}

struct SmartPlaylistPreview: Sendable, Equatable {
    let count: Int
    let totalDurationSeconds: Double
    let unknownDurationCount: Int
    let firstTitles: [String]

    var durationSummary: String {
        guard totalDurationSeconds > 0 else { return "duration unknown" }
        let minutes = Int(totalDurationSeconds / 60)
        return "about \(minutes) min"
    }
}

/// Read-only preview actor. It shares the exact evaluator used by saved smart
/// playlists and never inserts, downloads, queues, or mutates user state.
@ModelActor
actor SmartPlaylistPreviewActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "SmartPlaylistPreviewActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func preview(
        filter: SmartPlaylistFilter,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) throws -> SmartPlaylistPreview {
        try Task.checkCancellation()
        let candidates = try SmartPlaylistEngine.candidateEpisodes(in: modelContext, for: filter)
        let episodes = try SmartPlaylistEngine.episodesThrowing(
            from: candidates,
            filter: filter,
            collectionSnapshot: collectionSnapshot,
            shouldContinue: { withUnsafeCurrentTask { $0?.isCancelled == false } }
        )
        try Task.checkCancellation()
        let knownDurations = episodes.compactMap(\.duration)
        return SmartPlaylistPreview(
            count: episodes.count,
            totalDurationSeconds: knownDurations.reduce(0, +),
            unknownDurationCount: episodes.count - knownDurations.count,
            firstTitles: Array(episodes.prefix(5).map(\.title))
        )
    }
}

/// A process-local cache of derived membership. It stores identifiers only;
/// playlist membership remains virtual and is never written as PlaylistEntry.
@MainActor
enum SmartPlaylistMembershipCache {
    private struct Entry {
        let filter: SmartPlaylistFilter?
        let collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot?
        let episodeIDs: [PersistentIdentifier]
        let createdAt: Date
    }

    private struct InFlightEvaluation {
        let filter: SmartPlaylistFilter?
        let collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot?
        let generation: Int
        let id: UUID
        let task: Task<[PersistentIdentifier], Error>
    }

    private static var entries: [UUID: Entry] = [:]
    private static var evaluations: [UUID: InFlightEvaluation] = [:]
    private static var notificationObservers: [NSObjectProtocol] = []
    private static var invalidationDebounceTask: Task<Void, Never>?
    private static var invalidationGeneration = 0
    private static let lifetime: TimeInterval = 30

    static func episodeIDs(
        for playlistID: UUID,
        filter: SmartPlaylistFilter?,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) -> [PersistentIdentifier]? {
        ensureObservingMembershipChanges()
        guard let entry = entries[playlistID],
              entry.filter == filter,
              entry.collectionSnapshot == collectionSnapshot,
              Date.now.timeIntervalSince(entry.createdAt) < lifetime else { return nil }
        return entry.episodeIDs
    }

    static func invalidate() {
        invalidationGeneration &+= 1
        entries.removeAll(keepingCapacity: true)
        let staleEvaluations = evaluations
        for (playlistID, evaluation) in staleEvaluations {
            Task { @MainActor in
                await cancelAndRetire(evaluation, for: playlistID)
            }
        }
    }

    /// Invalidates only smart playlists that reference changed collections.
    /// The collection feature can call this after assignment, rename or
    /// deletion without throwing away unrelated episode-rule evaluations.
    static func invalidate(collectionIDs: Set<String>) {
        guard collectionIDs.isEmpty == false else { return }
        let affected = entries.filter { _, entry in
            !(entry.filter?.referencedCollectionIDs.isDisjoint(with: collectionIDs) ?? true)
        }.map(\.key)
        for playlistID in affected {
            entries[playlistID] = nil
        }

        let staleEvaluations = evaluations.filter { _, evaluation in
            !(evaluation.filter?.referencedCollectionIDs.isDisjoint(with: collectionIDs) ?? true)
        }
        for (playlistID, evaluation) in staleEvaluations {
            evaluation.task.cancel()
            Task { @MainActor in
                await cancelAndRetire(evaluation, for: playlistID)
            }
        }
        NotificationCenter.default.post(name: .smartPlaylistMembershipCacheDidInvalidate, object: collectionIDs)
    }

    /// Invalidates saved membership when a playlist definition is committed.
    /// The filter itself is part of the cache key, but an in-flight evaluation
    /// can otherwise publish the old definition after the save completes.
    static func invalidate(playlistIDs: Set<UUID>) {
        guard playlistIDs.isEmpty == false else { return }
        let affectedEntries = entries.keys.filter { playlistIDs.contains($0) }
        for playlistID in affectedEntries {
            entries[playlistID] = nil
        }

        let staleEvaluations = evaluations.filter { playlistID, _ in
            playlistIDs.contains(playlistID)
        }
        for (playlistID, evaluation) in staleEvaluations {
            evaluation.task.cancel()
            Task { @MainActor in
                await cancelAndRetire(evaluation, for: playlistID)
            }
        }
        NotificationCenter.default.post(name: .smartPlaylistMembershipCacheDidInvalidate, object: playlistIDs)
    }

    private static func ensureObservingMembershipChanges() {
        guard notificationObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            .episodeDownloadFinished,
            .smartPlaylistEpisodeDataDidChange,
            .podcastCollectionsDidChange
        ]
        notificationObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in
                    scheduleMembershipInvalidation()
                }
            }
        }
    }

    private static func scheduleMembershipInvalidation() {
        invalidationDebounceTask?.cancel()
        invalidationDebounceTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            guard Task.isCancelled == false else { return }
            invalidate()
            NotificationCenter.default.post(name: .smartPlaylistMembershipCacheDidInvalidate, object: nil)
            invalidationDebounceTask = nil
        }
    }

    static func matchingEpisodeIDs(
        for playlistID: UUID,
        filter: SmartPlaylistFilter?,
        using container: ModelContainer,
        collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot? = nil
    ) async throws -> [PersistentIdentifier] {
        try Task.checkCancellation()
        if let cached = episodeIDs(for: playlistID, filter: filter, collectionSnapshot: collectionSnapshot) { return cached }

        var generation = invalidationGeneration
        var selectedEvaluation: InFlightEvaluation?
        while selectedEvaluation == nil {
            try Task.checkCancellation()
            generation = invalidationGeneration
            if let cached = episodeIDs(for: playlistID, filter: filter, collectionSnapshot: collectionSnapshot) { return cached }

            if let existing = evaluations[playlistID] {
                if existing.filter == filter,
                   existing.collectionSnapshot == collectionSnapshot,
                   existing.generation == generation,
                   existing.task.isCancelled == false {
                    selectedEvaluation = existing
                } else {
                    await cancelAndRetire(existing, for: playlistID)
                }
                continue
            }

            let id = UUID()
            let evaluator = SmartPlaylistEvaluationActor(modelContainer: container)
            let task = Task<[PersistentIdentifier], Error>(priority: .userInitiated) {
                try await evaluator.matchingEpisodeIDs(
                    for: playlistID,
                    expectedFilter: filter,
                    collectionSnapshot: collectionSnapshot
                )
            }
            let evaluation = InFlightEvaluation(
                filter: filter,
                collectionSnapshot: collectionSnapshot,
                generation: generation,
                id: id,
                task: task
            )
            evaluations[playlistID] = evaluation
            selectedEvaluation = evaluation
        }
        guard let evaluation = selectedEvaluation else { throw CancellationError() }

        do {
            let matchedEpisodeIDs = try await withTaskCancellationHandler {
                try await evaluation.task.value
            } onCancel: {
                Task { @MainActor in
                    guard evaluations[playlistID]?.id == evaluation.id else { return }
                    await cancelAndRetire(evaluation, for: playlistID)
                }
            }
            try Task.checkCancellation()
            guard generation == invalidationGeneration else {
                throw CancellationError()
            }
            if evaluations[playlistID]?.id == evaluation.id {
                entries[playlistID] = Entry(
                    filter: filter,
                    collectionSnapshot: collectionSnapshot,
                    episodeIDs: matchedEpisodeIDs,
                    createdAt: .now
                )
                evaluations[playlistID] = nil
            } else if let cached = episodeIDs(
                for: playlistID,
                filter: filter,
                collectionSnapshot: collectionSnapshot
            ) {
                // Another caller sharing this evaluation may have stored the
                // result first and removed the in-flight entry.
                return cached
            } else {
                throw CancellationError()
            }
            return matchedEpisodeIDs
        } catch {
            if evaluations[playlistID]?.id == evaluation.id,
               Task.isCancelled == false,
               evaluation.task.isCancelled == false {
                evaluations[playlistID] = nil
            }
            throw error
        }
    }

    @MainActor
    private static func cancelAndRetire(_ evaluation: InFlightEvaluation, for playlistID: UUID) async {
        guard evaluations[playlistID]?.id == evaluation.id else { return }
        evaluation.task.cancel()
        _ = try? await evaluation.task.value
        if evaluations[playlistID]?.id == evaluation.id {
            evaluations[playlistID] = nil
        }
    }
}
