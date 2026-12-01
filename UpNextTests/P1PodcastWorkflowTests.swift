import XCTest
import SwiftData
@testable import UpNext

final class P1PodcastWorkflowTests: XCTestCase {
    func testSmartShuffleBalancesUnequalPodcastGroupsAndPreservesRelativeOrder() {
        let result = SmartShuffleOrdering.interleavedIndices(
            groupKeys: ["a", "a", "a", "a", "b", "b", "c"]
        )

        XCTAssertEqual(result, [0, 4, 6, 1, 5, 2, 3])
    }

    func testSmartShufflePinsNowPlayingWithoutDroppingEntries() {
        let result = SmartShuffleOrdering.interleavedIndices(
            groupKeys: ["a", "a", "a", "b", "b"],
            pinnedIndex: 0
        )

        XCTAssertEqual(result, [0, 1, 3, 2, 4])
        XCTAssertEqual(Set(result), Set([0, 1, 2, 3, 4]))
    }

    func testSmartPlaylistSupportsEveryStringComparatorAndMatchMode() {
        let episode = Episode(
            title: "Café at Dawn",
            url: URL(string: "https://example.com/episode.mp3")!
        )
        let comparators: [(SmartPlaylistComparator, String)] = [
            (.contains, "afe"),
            (.equals, "cafe at dawn"),
            (.startsWith, "cafe"),
            (.endsWith, "dawn")
        ]

        for (comparator, query) in comparators {
            let rule = SmartPlaylistRule(field: .episodeTitle, comparator: comparator, query: query)
            XCTAssertTrue(SmartPlaylistEngine.matches(episode, filter: SmartPlaylistFilter(rules: [rule])))
        }

        let matching = SmartPlaylistRule(field: .episodeTitle, query: "cafe")
        let notMatching = SmartPlaylistRule(field: .episodeTitle, query: "other")
        XCTAssertFalse(SmartPlaylistEngine.matches(
            episode,
            filter: SmartPlaylistFilter(matchMode: .all, rules: [matching, notMatching])
        ))
        XCTAssertTrue(SmartPlaylistEngine.matches(
            episode,
            filter: SmartPlaylistFilter(matchMode: .any, rules: [matching, notMatching])
        ))
    }

    func testSmartPlaylistRecursiveGroupsUseStableIDsAndNoneMeansNotAny() throws {
        let episode = Episode(
            title: "Café at Dawn",
            url: URL(string: "https://example.com/episode.mp3")!
        )
        let titleCafe = SmartPlaylistRule(field: .episodeTitle, query: "cafe")
        let titleNews = SmartPlaylistRule(field: .episodeTitle, query: "news")
        let trailer = SmartPlaylistRule(field: .episodeType, query: "trailer")
        let root = SmartPlaylistRuleGroup(
            operation: .all,
            children: [
                .group(SmartPlaylistRuleGroup(
                    operation: .any,
                    children: [.rule(titleCafe), .rule(titleNews)]
                )),
                .group(SmartPlaylistRuleGroup(
                    operation: .none,
                    children: [.rule(trailer)]
                ))
            ]
        )
        let filter = SmartPlaylistFilter(
            matchMode: .any,
            // The recursive group is authoritative for rule matching, while
            // the legacy download/archive switches remain independent gates.
            requireDownloaded: false,
            includeArchived: true,
            rules: [titleNews],
            rootGroup: root
        )

        XCTAssertTrue(SmartPlaylistEngine.matches(episode, filter: filter))
        XCTAssertFalse(SmartPlaylistEngine.matches(
            episode,
            filter: SmartPlaylistFilter(requireDownloaded: true, rootGroup: root)
        ))
        XCTAssertEqual(filter.referencedCollectionIDs, Set<String>())
        try filter.validateRuleTree()

        let encoded = try JSONEncoder().encode(filter)
        let compatibility = try JSONSerialization.jsonObject(with: encoded, options: []) as? [String: Any]
        XCTAssertEqual(compatibility?["matchMode"] as? String, "all")
        XCTAssertEqual(compatibility?["requireDownloaded"] as? Bool, false)
        XCTAssertEqual((compatibility?["rules"] as? [Any])?.count, 0)

        let decoded = try JSONDecoder().decode(
            SmartPlaylistFilter.self,
            from: encoded
        )
        XCTAssertEqual(decoded.rootGroup, root)
        XCTAssertEqual(decoded.rootGroupVersion, SmartPlaylistRuleGroup.currentVersion)
        XCTAssertEqual(decoded, filter)
    }

    func testSmartPlaylistLegacyPayloadStaysFlatAndRetainsMembership() throws {
        let episode = Episode(
            title: "Walk",
            url: URL(string: "https://example.com/walk.mp3")!
        )
        let legacy = Data(#"{"matchMode":"all","requireDownloaded":false,"includeArchived":false,"rules":[{"id":"00000000-0000-0000-0000-000000000001","field":"episodeTitle","comparator":"contains","query":"walk"}]}"#.utf8)
        let filter = try JSONDecoder().decode(SmartPlaylistFilter.self, from: legacy)

        XCTAssertNil(filter.rootGroup)
        XCTAssertNil(filter.rootGroupVersion)
        XCTAssertTrue(SmartPlaylistEngine.matches(episode, filter: filter))
        let reencoded = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(filter),
            options: []
        ) as? [String: Any]
        XCTAssertNil(reencoded?["rootGroup"])
    }

    func testSmartPlaylistUnknownCollectionDoesNotMatchThroughNone() {
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        let episode = Episode(
            title: "Episode",
            url: URL(string: "https://example.com/episode.mp3")!,
            podcast: podcast
        )
        let filter = SmartPlaylistFilter(rootGroup: SmartPlaylistRuleGroup(
            operation: .none,
            children: [.rule(SmartPlaylistRule(
                field: .collection,
                query: "",
                collectionIDs: ["missing-collection"]
            ))]
        ))

        XCTAssertEqual(
            SmartPlaylistEngine.evaluate(episode, filter: filter),
            .unknown
        )
        XCTAssertEqual(
            SmartPlaylistEngine.evaluate(
                episode,
                filter: filter,
                collectionSnapshot: SmartPlaylistCollectionMembershipSnapshot(
                    deletedCollectionIDs: ["missing-collection"]
                )
            ),
            .unknown
        )
        XCTAssertFalse(SmartPlaylistEngine.matches(episode, filter: filter))
    }

    func testSmartPlaylistTreeCollectsNestedCollectionsAndOnlyPrunesRequiredAllBounds() {
        let collectionRule = SmartPlaylistRule(
            field: .collection,
            query: "",
            collectionIDs: ["technology"]
        )
        let dateRule = SmartPlaylistRule(
            field: .published,
            comparator: .greaterThan,
            query: "2023-11-14T22:13:20Z"
        )
        let allFilter = SmartPlaylistFilter(rootGroup: SmartPlaylistRuleGroup(
            operation: .all,
            children: [
                .group(SmartPlaylistRuleGroup(
                    operation: .any,
                    children: [.rule(collectionRule)]
                )),
                .rule(dateRule)
            ]
        ))
        let notFilter = SmartPlaylistFilter(rootGroup: SmartPlaylistRuleGroup(
            operation: .none,
            children: [.rule(dateRule)]
        ))

        XCTAssertEqual(allFilter.referencedCollectionIDs, Set(["technology"]))
        XCTAssertNil(SmartPlaylistEngine.candidatePlan(for: allFilter))
        XCTAssertNil(SmartPlaylistEngine.candidatePlan(for: notFilter))
    }

    func testSmartPlaylistTreeValidationRejectsEmptyAndDuplicateNodes() {
        let duplicateID = UUID()
        let root = SmartPlaylistRuleGroup(
            id: duplicateID,
            children: [
                .rule(SmartPlaylistRule(id: duplicateID, field: .episodeTitle, query: "walk"))
            ]
        )
        let empty = SmartPlaylistFilter(rootGroup: SmartPlaylistRuleGroup())
        let duplicate = SmartPlaylistFilter(rootGroup: root)

        XCTAssertThrowsError(try empty.validateRuleTree()) { error in
            XCTAssertEqual(
                (error as? SmartPlaylistRuleTreeValidationError)?.issues,
                [.emptyGroup(empty.rootGroup!.id)]
            )
        }
        XCTAssertThrowsError(try duplicate.validateRuleTree()) { error in
            XCTAssertTrue(
                (error as? SmartPlaylistRuleTreeValidationError)?.issues.contains(.duplicateID(duplicateID)) == true
            )
        }
    }

    func testSmartPlaylistCancellationDoesNotBecomeNoneMatch() {
        let episode = Episode(
            title: "Episode",
            url: URL(string: "https://example.com/episode.mp3")!
        )
        let filter = SmartPlaylistFilter(rootGroup: SmartPlaylistRuleGroup(
            operation: .none,
            children: [.rule(SmartPlaylistRule(field: .episodeTitle, query: "episode"))]
        ))

        XCTAssertThrowsError(try SmartPlaylistEngine.episodesThrowing(
            from: [episode],
            filter: filter,
            shouldContinue: { false }
        )) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(
            SmartPlaylistEngine.episodes(
                from: [episode],
                filter: filter,
                shouldContinue: { false }
            ),
            []
        )
    }

    func testSmartPlaylistTypedDurationLanguageAndStatusRules() throws {
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        podcast.language = "de-DE"
        let episode = Episode(title: "Walk", publishDate: .now, url: URL(string: "https://example.com/walk.mp3")!, podcast: podcast, duration: 25 * 60)
        let filters = [
            SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .language, query: "de")]),
            SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .duration, comparator: .lessThan, query: "30")]),
            SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .status, query: "Unplayed")])
        ]
        XCTAssertTrue(filters.allSatisfy { SmartPlaylistEngine.matches(episode, filter: $0) })
        XCTAssertFalse(SmartPlaylistEngine.matches(episode, filter: SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .duration, comparator: .lessThan, query: "20")])))

        let legacy = Data(#"{"matchMode":"all","requireDownloaded":false,"includeArchived":false,"rules":[{"id":"00000000-0000-0000-0000-000000000001","field":"episodeTitle","comparator":"contains","query":"walk"}]}"#.utf8)
        let decoded = try JSONDecoder().decode(SmartPlaylistFilter.self, from: legacy)
        XCTAssertTrue(SmartPlaylistEngine.matches(episode, filter: decoded))
    }

    func testSmartPlaylistCategoryRulesSupportNestedRSSCategories() {
        var tags = PodcastNamespaceOptionalTags()
        tags.append(NamespaceNode(name: "itunes:category", attributes: ["text": "Technology"], children: [
            NamespaceNode(name: "itunes:category", attributes: ["text": "Tech News"])
        ]))
        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        podcast.optionalTags = tags
        let episode = Episode(title: "Update", url: URL(string: "https://example.com/update.mp3")!, podcast: podcast)
        XCTAssertTrue(SmartPlaylistEngine.matches(episode, filter: SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .category, query: "Tech News")])))
        XCTAssertFalse(SmartPlaylistEngine.matches(episode, filter: SmartPlaylistFilter(rules: [SmartPlaylistRule(field: .category, query: "Tech")])))
    }

    @MainActor
    func testSmartPlaylistPublishedDatePlanPreservesFullEvaluationResults() throws {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = container.mainContext
        let cutoff = Date(timeIntervalSince1970: 1_700_000_000)
        let dateQuery = ISO8601DateFormatter().string(from: cutoff)
        let episodes = [
            Episode(title: "include older", publishDate: cutoff.addingTimeInterval(-1), url: URL(string: "https://example.com/older.mp3")!),
            Episode(title: "include at cutoff", publishDate: cutoff, url: URL(string: "https://example.com/cutoff.mp3")!),
            Episode(title: "include newer", publishDate: cutoff.addingTimeInterval(1), url: URL(string: "https://example.com/newer.mp3")!),
            Episode(title: "exclude newer", publishDate: cutoff.addingTimeInterval(2), url: URL(string: "https://example.com/excluded.mp3")!),
            Episode(title: "include undated", url: URL(string: "https://example.com/undated.mp3")!)
        ]
        episodes.forEach { context.insert($0) }
        try context.save()

        var filter = SmartPlaylistFilter(
            matchMode: .all,
            rules: [
                SmartPlaylistRule(field: .published, comparator: .greaterThan, query: dateQuery),
                SmartPlaylistRule(field: .episodeTitle, comparator: .contains, query: "include")
            ]
        )
        filter.resultLimit = 1
        let playlist = Playlist()
        playlist.kind = .smart
        playlist.smartFilter = filter

        let plan = SmartPlaylistEngine.candidatePlan(for: filter)
        XCTAssertEqual(plan, .publishedAtOrAfter(cutoff))

        let allEpisodes = try context.fetch(FetchDescriptor<Episode>())
        let candidates = try SmartPlaylistEngine.candidateEpisodes(in: context, for: filter)
        let fullEvaluation = SmartPlaylistEngine.episodes(from: allEpisodes, for: playlist)
        let plannedEvaluation = SmartPlaylistEngine.episodes(from: candidates, for: playlist)

        XCTAssertLessThan(candidates.count, allEpisodes.count)
        XCTAssertEqual(plannedEvaluation.map(\.url), fullEvaluation.map(\.url))
        XCTAssertEqual(plannedEvaluation.first?.title, "include newer")
    }

    @MainActor
    func testSmartPlaylistCandidatePlanFallsBackForOrAndUnsupportedFilters() throws {
        let container = try ModelContainerManager.makeLegacyContainer(isStoredInMemoryOnly: true)
        let context = container.mainContext
        let episodes = [
            Episode(title: "Older", publishDate: Date(timeIntervalSince1970: 1_600_000_000), url: URL(string: "https://example.com/older.mp3")!),
            Episode(title: "Newer", publishDate: Date(timeIntervalSince1970: 1_800_000_000), url: URL(string: "https://example.com/newer.mp3")!)
        ]
        episodes.forEach { context.insert($0) }
        try context.save()

        let publishedRule = SmartPlaylistRule(
            field: .published,
            comparator: .greaterThan,
            query: "2023-11-14T22:13:20Z"
        )
        let unsupportedAllFilter = SmartPlaylistFilter(
            matchMode: .all,
            rules: [SmartPlaylistRule(field: .episodeTitle, query: "new")]
        )
        let anyFilter = SmartPlaylistFilter(matchMode: .any, rules: [publishedRule])

        XCTAssertNil(SmartPlaylistEngine.candidatePlan(for: unsupportedAllFilter))
        XCTAssertNil(SmartPlaylistEngine.candidatePlan(for: anyFilter))
        XCTAssertEqual(try SmartPlaylistEngine.candidateEpisodes(in: context, for: unsupportedAllFilter).count, episodes.count)
        XCTAssertEqual(try SmartPlaylistEngine.candidateEpisodes(in: context, for: anyFilter).count, episodes.count)
    }

    func testSmartShuffleHandlesEmptySinglePodcastAndLargeLists() {
        XCTAssertEqual(SmartShuffleOrdering.interleavedIndices(groupKeys: []), [])
        XCTAssertEqual(SmartShuffleOrdering.interleavedIndices(groupKeys: ["a", "a"]), [0, 1])

        let keys = (0..<1_200).map { "podcast-\($0 % 17)" }
        let order = SmartShuffleOrdering.interleavedIndices(groupKeys: keys)
        XCTAssertEqual(order.count, keys.count)
        XCTAssertEqual(Set(order), Set(keys.indices))
    }

    func testAutomaticDownloadFilterUsesCaseAndDiacriticInsensitiveKeywords() {
        let filter = AutoDownloadEpisodeFilter(includedKeywords: ["cafe"], excludedKeywords: ["spoiler"])

        XCTAssertTrue(filter.allows(title: "CAFÉ chat", duration: nil, publishDate: nil, type: nil))
        XCTAssertFalse(filter.allows(title: "Café spoiler", duration: nil, publishDate: nil, type: nil))
        XCTAssertFalse(filter.allows(title: "A different show", duration: nil, publishDate: nil, type: nil))
    }

    func testAutomaticDownloadFilterPassesMissingMetadataAndChecksKnownValues() {
        let filter = AutoDownloadEpisodeFilter(
            minimumDurationSeconds: 600,
            maximumDurationSeconds: 3_600,
            maximumPublicationAgeDays: 30,
            episodeTypes: ["full"]
        )
        let now = Date(timeIntervalSince1970: 2_000_000_000)

        XCTAssertTrue(filter.allows(title: "Episode", duration: nil, publishDate: nil, type: nil, now: now))
        XCTAssertFalse(filter.allows(title: "Episode", duration: 300, publishDate: nil, type: .full, now: now))
        XCTAssertFalse(filter.allows(title: "Episode", duration: 900, publishDate: now.addingTimeInterval(-40 * 86_400), type: .full, now: now))
        XCTAssertFalse(filter.allows(title: "Episode", duration: 900, publishDate: now, type: .bonus, now: now))
    }

    func testPortableSettingsSnapshotIncludesAutomaticDownloadRules() {
        let settings = PodcastSettings(defaultSettings: true)
        settings.autoDownload = true
        settings.autoDownloadEpisodeCount = 8
        settings.autoDownloadSelection = .oldestUnplayed
        settings.autoDownloadNetworkMode = .wifiOnly
        settings.autoDownloadIncludesArchivedEpisodes = false
        settings.archiveFileRetentionDays = 23
        settings.autoDownloadFilter = AutoDownloadEpisodeFilter(excludedKeywords: ["spoiler"])
        settings.defaultPlaylistID = UUID()

        let stablePlaylistID = "shared-playlist-identity"
        let snapshot = PortablePodcastPreferenceSnapshot.make(
            settings: settings,
            feedURL: nil,
            defaultPlaylistSyncID: stablePlaylistID
        )

        XCTAssertEqual(snapshot.autoDownload, true)
        XCTAssertEqual(snapshot.autoDownloadEpisodeCount, 8)
        XCTAssertEqual(snapshot.autoDownloadSelectionRawValue, AutoDownloadSelection.oldestUnplayed.rawValue)
        XCTAssertEqual(snapshot.autoDownloadNetworkModeRawValue, AutoDownloadNetworkMode.wifiOnly.rawValue)
        XCTAssertEqual(snapshot.autoDownloadIncludesArchivedEpisodes, false)
        XCTAssertEqual(snapshot.archiveFileRetentionDays, 23)
        XCTAssertEqual(snapshot.defaultPlaylistID, stablePlaylistID)
        XCTAssertEqual(
            snapshot.autoDownloadFilterJSON.flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode(AutoDownloadEpisodeFilter.self, from: $0) },
            AutoDownloadEpisodeFilter(excludedKeywords: ["spoiler"])
        )
    }
}
