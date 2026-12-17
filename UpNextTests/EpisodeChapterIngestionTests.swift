import Foundation
import SwiftData
import XCTest
@testable import UpNext

final class EpisodeChapterIngestionTests: XCTestCase {
    func testChapterDisplayProjectionRemovesDuplicateMarkers() {
        let episode = Episode(
            title: "Duplicate chapters",
            url: URL(string: "https://example.com/duplicate-chapters.mp3")!
        )
        let lowerPrioritySource = Marker(start: 60, title: "Alte Scanner am Mac", type: .podlove)
        let first = Marker(start: 60, title: "  Alte Scanner am Mac  ", type: .mp3)
        let duplicate = Marker(start: 60.004, title: "Alte Scanner am Mac", type: .mp3)
        let second = Marker(start: 120, title: "Next chapter", type: .mp3)
        let detectedGap = Marker(start: 180, title: "Likely ad break", type: .transcriptGap, duration: 45)
        episode.chapters = [lowerPrioritySource, first, duplicate, second, detectedGap]

        let displayed = episode.chaptersForDisplay()

        XCTAssertEqual(displayed.map(\.title), [first.title, second.title, detectedGap.title])
    }

    func testLooselyBoundedGapIsNeverSkippedAutomatically() {
        let loose = TranscriptAudioGap(audioStart: 100, audioEnd: 180, transcriptTime: 100, transcriptEnd: 130)
        let tight = TranscriptAudioGap(audioStart: 100, audioEnd: 160, transcriptTime: 100, transcriptEnd: 102)
        XCTAssertEqual(Marker.transcriptGapTitle(for: loose), Marker.looseTranscriptGapTitle)
        XCTAssertEqual(Marker.transcriptGapTitle(for: tight), Marker.preciseTranscriptGapTitle)

        let marker = Marker(start: 100, title: Marker.looseTranscriptGapTitle, type: .transcriptGap, duration: 80)
        XCTAssertFalse(marker.allowsAutomaticTranscriptGapSkip)
        _ = ChapterSkipKeywordPolicy.apply([skipKey(keyWord: "ad", keyOperator: .Contains)], to: [marker])
        XCTAssertTrue(marker.shouldPlay)
    }

    func testTranscriptAudioGapsBecomeReplaceableChapterMarkers() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/gap-chapters.mp3")!
        _ = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        let actor = EpisodeActor(modelContainer: fixture.container)

        let didCreate = await actor.updateTranscriptGapChapters(
            for: episodeURL,
            gaps: [
                .init(audioStart: 90, audioEnd: 165, transcriptTime: 90),
                .init(audioStart: 420, audioEnd: 470, transcriptTime: 345)
            ],
            audioVariantID: "media-revision"
        )
        XCTAssertTrue(didCreate)

        let createdEpisode = try fetchEpisode(in: fixture.container, url: episodeURL)
        let created = try XCTUnwrap(createdEpisode.chapters?.filter { $0.type == .transcriptGap })
        let ordered = created.sorted { ($0.start ?? 0) < ($1.start ?? 0) }
        XCTAssertEqual(ordered.map(\.start), [90, 420])
        XCTAssertEqual(ordered.map(\.duration), [75, 50])
        XCTAssertTrue(created.allSatisfy(\.allowsAutomaticTranscriptGapSkip))
        XCTAssertTrue(created.allSatisfy { $0.analysisVariantID == "media-revision" })

        _ = await actor.updateTranscriptGapChapters(
            for: episodeURL,
            gaps: [.init(audioStart: 90, audioEnd: 165, transcriptTime: 90)],
            audioVariantID: "media-revision"
        )
        let replacedEpisode = try fetchEpisode(in: fixture.container, url: episodeURL)
        XCTAssertEqual(replacedEpisode.chapters?.filter { $0.type == .transcriptGap }.count, 1)
    }

    func testTranscriptionQueueCanPromoteAnEpisodeToNext() async {
        let queue = TranscriptionTurnQueue()
        let first = URL(string: "https://example.com/first.mp3")!
        let second = URL(string: "https://example.com/second.mp3")!
        let promoted = URL(string: "https://example.com/promoted.mp3")!

        await queue.wait(for: first)
        let secondTask = Task {
            await queue.wait(for: second)
            return second
        }
        while await queue.snapshot().queued.contains(second) == false {
            await Task.yield()
        }

        let promotedTask = Task {
            await queue.wait(for: promoted)
            return promoted
        }
        while await queue.snapshot().queued.contains(promoted) == false {
            await Task.yield()
        }

        await queue.promote(promoted)
        let promotedQueue = await queue.snapshot()
        XCTAssertEqual(promotedQueue.queued, [promoted, second])

        await queue.finish(first)
        let firstResumedEpisode = await promotedTask.value
        let afterFirstFinished = await queue.snapshot()
        XCTAssertEqual(firstResumedEpisode, promoted)
        XCTAssertEqual(afterFirstFinished.active, promoted)

        await queue.finish(promoted)
        let secondResumedEpisode = await secondTask.value
        let afterPromotedFinished = await queue.snapshot()
        XCTAssertEqual(secondResumedEpisode, second)
        XCTAssertEqual(afterPromotedFinished.active, second)
        await queue.finish(second)
    }

    func testCancelledClipWaiterDoesNotBlockEpisodeTranscription() async {
        let queue = TranscriptionTurnQueue()
        let episode = URL(string: "https://example.com/episode.mp3")!
        let ticket = URL(string: "upnext-clip-transcription://cancelled")!
        await queue.wait(for: episode)
        await queue.cancelClip(ticket)
        await queue.waitForClip(ticket)
        let beforeFinish = await queue.snapshot()
        XCTAssertEqual(beforeFinish.active, episode)
        XCTAssertTrue(beforeFinish.queued.isEmpty)
        await queue.finish(episode)
        let afterFinish = await queue.snapshot()
        XCTAssertNil(afterFinish.active)
    }

    func testSpeechAttributedTextPersistsOnlyVisibleCharacters() {
        var attributedText = AttributedString("Recognized speech")
        attributedText.inlinePresentationIntent = .stronglyEmphasized

        XCTAssertEqual(
            AITranscripts.plainTranscriptText(attributedText),
            "Recognized speech"
        )
    }

    func testLocalMP3ChaptersAreAddedEvenWhenFeedChaptersAlreadyExist() async throws {
        let fixture = try makeFixture()
        let fileURL = try makeEmptyFileURL(extension: "mp3")
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: fileURL,
            source: .sideLoaded
        )

        let feedChapter = Marker(start: 0, title: "Feed Intro", type: .podlove, duration: 30)
        feedChapter.episode = episode
        episode.chapters = [feedChapter]
        try fixture.context.save()

        let originalLoader = ChapterExtractionHooks.loadLocalMP3Chapters
        defer { ChapterExtractionHooks.loadLocalMP3Chapters = originalLoader }
        ChapterExtractionHooks.loadLocalMP3Chapters = { _ in
            [Marker(start: 45, title: "Local Chapter", type: .mp3, duration: 120)]
        }

        await EpisodeActor(modelContainer: fixture.container).createChapters(fileURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: fileURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        XCTAssertEqual(chapters.count, 2)
        XCTAssertTrue(chapters.contains { $0.type == .podlove && $0.title == "Feed Intro" })
        XCTAssertTrue(chapters.contains { $0.type == .mp3 && $0.title == "Local Chapter" })
    }

    func testChapterExtractionPublishesCompletionAfterMarkersArePersisted() async throws {
        let fixture = try makeFixture()
        let fileURL = try makeEmptyFileURL(extension: "mp3")
        _ = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: fileURL,
            source: .sideLoaded
        )

        let originalLoader = ChapterExtractionHooks.loadLocalMP3Chapters
        defer { ChapterExtractionHooks.loadLocalMP3Chapters = originalLoader }
        ChapterExtractionHooks.loadLocalMP3Chapters = { _ in
            [Marker(start: 12, title: "Persisted chapter", type: .mp3)]
        }

        let notification = expectation(
            forNotification: .episodeChapterExtractionFinished,
            object: nil
        ) { note in
            note.userInfo?[EpisodeChapterExtractionNotificationKey.episodeURL] as? URL == fileURL
                && note.userInfo?[EpisodeChapterExtractionNotificationKey.didChange] as? Bool == true
        }

        await EpisodeActor(modelContainer: fixture.container).createChapters(fileURL)
        await fulfillment(of: [notification], timeout: 2)

        let reloaded = try fetchEpisode(in: fixture.container, url: fileURL)
        XCTAssertTrue(reloaded.chapters?.contains { $0.title == "Persisted chapter" } == true)
    }

    func testLocalM4AChaptersAreAddedWhenTheFileExists() async throws {
        let fixture = try makeFixture()
        let fileURL = try makeEmptyFileURL(extension: "m4a")
        _ = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: fileURL,
            source: .sideLoaded
        )

        let originalLoader = ChapterExtractionHooks.loadM4AChapters
        defer { ChapterExtractionHooks.loadM4AChapters = originalLoader }
        ChapterExtractionHooks.loadM4AChapters = { _, _ in
            [Marker(start: 10, title: "Audio Intro", type: .mp4, duration: 90)]
        }

        await EpisodeActor(modelContainer: fixture.container).createChapters(fileURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: fileURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters.first?.type, .mp4)
        XCTAssertEqual(chapters.first?.title, "Audio Intro")
    }

    func testRemoteMP3ChaptersAreAttemptedForOlderInboxEpisodes() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/episode.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        episode.publishDate = Calendar.current.date(byAdding: .day, value: -30, to: Date())
        try fixture.context.save()

        let originalLoader = ChapterExtractionHooks.loadRemoteEmbeddedChapters
        defer { ChapterExtractionHooks.loadRemoteEmbeddedChapters = originalLoader }
        ChapterExtractionHooks.loadRemoteEmbeddedChapters = { _, _ in
            [Marker(start: 5, title: "Remote Chapter", type: .mp3, duration: 60)]
        }

        await EpisodeActor(modelContainer: fixture.container).getRemoteChapters(episodeURL: episodeURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        XCTAssertTrue(chapters.contains { $0.type == .mp3 && $0.title == "Remote Chapter" })
    }

    func testPlayingContextSeesRemotelyFetchedChaptersImmediately() throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/playing.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        episode.chapters = []
        try fixture.context.save()
        XCTAssertTrue(episode.preferredChapters.isEmpty)

        EpisodeChapterMerger.replaceChapters(
            on: episode,
            replacingTypes: [.mp3],
            with: [Marker(start: 5, title: "Remote Chapter", type: .mp3, duration: 60)]
        )

        XCTAssertEqual(episode.preferredChapters.map(\.title), ["Remote Chapter"])
        try fixture.context.save()
        let persisted = try fetchEpisode(in: fixture.container, url: episodeURL)
        XCTAssertEqual(persisted.preferredChapters.map(\.title), ["Remote Chapter"])
    }

    func testPlaybackTimeChapterMergeAppliesSkipKeywords() {
        let chapter = Marker(start: 30, title: "Sponsor Message", type: .mp3)
        let rule = skipKey(keyWord: "sponsor", keyOperator: .Contains)

        XCTAssertTrue(ChapterSkipKeywordPolicy.apply([rule], to: [chapter]))
        XCTAssertFalse(chapter.shouldPlay)
        XCTAssertFalse(ChapterSkipKeywordPolicy.apply([rule], to: [chapter]))
    }

    func testRemoteMP3ChaptersPreserveFeedChaptersAndExistingChapterState() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/episode.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )

        let feedChapter = Marker(start: 0, title: "Feed Intro", type: .podlove, duration: 30)
        feedChapter.episode = episode
        let existingMP3Chapter = Marker(start: 45, title: "Remote Chapter", type: .mp3, duration: 90)
        existingMP3Chapter.shouldPlay = false
        existingMP3Chapter.progress = 0.35
        existingMP3Chapter.episode = episode
        episode.chapters = [feedChapter, existingMP3Chapter]
        episode.metaData?.lastPlayed = Date(timeIntervalSince1970: 1_000)
        try fixture.context.save()

        let originalLoader = ChapterExtractionHooks.loadRemoteEmbeddedChapters
        defer { ChapterExtractionHooks.loadRemoteEmbeddedChapters = originalLoader }
        ChapterExtractionHooks.loadRemoteEmbeddedChapters = { _, _ in
            [Marker(start: 45, title: "Remote Chapter", type: .mp3, duration: 120)]
        }

        let actor = EpisodeActor(modelContainer: fixture.container)
        await actor.extractRemoteEmbeddedChapters(episodeURL)
        await actor.extractRemoteEmbeddedChapters(episodeURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        XCTAssertEqual(chapters.count, 2)
        XCTAssertTrue(chapters.contains { $0.type == .podlove && $0.title == "Feed Intro" })

        let remoteChapter = try XCTUnwrap(chapters.first { $0.type == .mp3 })
        XCTAssertEqual(remoteChapter.title, "Remote Chapter")
        XCTAssertEqual(remoteChapter.shouldPlay, false)
        XCTAssertEqual(remoteChapter.progress ?? -1, 0.35, accuracy: 0.0001)
    }

    func testRemoteChapterRefreshExtractsShownotesForStreamingEpisodes() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/streaming-episode.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        episode.content = """
        <p>Kapitelmarken, KI-unterstützt
        00:00:00 - Hallo Jannis!
        00:03:39 - Studie zur Wirksamkeit des Social-Media-Verbots in Australien
        00:07:44 - Nachhak: DAK Mediensuchtstudie und Zahlen zur Mediennutzung
        00:11:38 - Australien erhöht Strafen für Tech-Unternehmen nach unwirksamem Verbot
        00:13:27 - Meta fordert Immunität bei Kindesmissbrauchsklagen in Kalifornien
        00:20:05 - Grok-Hauptnutzung: Adult Content
        00:25:03 - US-Regierung schränkt Verfügbarkeit von KI-Modellen ein
        00:29:52 - Amazon Prime blockiert Film über Sam Altman wegen OpenAI-Kooperation
        00:33:46 - OpenAI-Börsengang auf 2027 verschoben
        00:40:15 - KI-generierte Texte im Journalismus
        00:46:46 - Medienaufsichtsbehörde vs. ungeskriptet
        00:53:02 - Funktionen und Emotionen
        01:00:31 - Elon Musk muss unter Eid aussagen</p>
        """
        try fixture.context.save()

        let originalLoader = ChapterExtractionHooks.loadRemoteEmbeddedChapters
        defer { ChapterExtractionHooks.loadRemoteEmbeddedChapters = originalLoader }
        ChapterExtractionHooks.loadRemoteEmbeddedChapters = { _, _ in [] }

        await EpisodeActor(modelContainer: fixture.container).getRemoteChapters(episodeURL: episodeURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        let extracted = chapters.filter { $0.type == .extracted }
        XCTAssertEqual(extracted.count, 13)
        XCTAssertTrue(extracted.contains { $0.start == 0 && $0.title == "Hallo Jannis!" })
        XCTAssertTrue(extracted.contains { $0.start == 3_631 && $0.title == "Elon Musk muss unter Eid aussagen" })
    }

    func testValidShownoteChaptersPreventTranscriptAIReplacement() {
        let shownoteChapters = [
            Marker(start: 0, title: "Intro", type: .extracted),
            Marker(start: 60, title: "Topic", type: .extracted)
        ]

        XCTAssertFalse(
            ChapterSourcePolicy.shouldGenerateTranscriptChapters(from: shownoteChapters)
        )
        XCTAssertTrue(
            ChapterSourcePolicy.shouldExtractShownotes(
                from: [
                    Marker(start: 0, title: "AI Intro", type: .ai),
                    Marker(start: 900, title: "AI Topic", type: .ai)
                ]
            )
        )
    }

    func testRefreshingLocalMP3ChaptersPreservesExistingStateAndDoesNotDuplicateMarkers() async throws {
        let fixture = try makeFixture()
        let fileURL = try makeEmptyFileURL(extension: "mp3")
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: fileURL,
            source: .sideLoaded
        )

        let existingChapter = Marker(start: 15, title: "Shared Chapter", type: .mp3, duration: 50)
        existingChapter.shouldPlay = false
        existingChapter.progress = 0.42
        existingChapter.imageData = Data([0x01, 0x02, 0x03])
        let existingChapterID = existingChapter.uuid
        existingChapter.episode = episode
        episode.chapters = [existingChapter]
        episode.metaData?.lastPlayed = Date(timeIntervalSince1970: 1_000)
        try fixture.context.save()

        let originalLoader = ChapterExtractionHooks.loadLocalMP3Chapters
        defer { ChapterExtractionHooks.loadLocalMP3Chapters = originalLoader }
        ChapterExtractionHooks.loadLocalMP3Chapters = { _ in
            [Marker(start: 15, title: "Shared Chapter", type: .mp3, duration: 60)]
        }

        let actor = EpisodeActor(modelContainer: fixture.container)
        await actor.createChapters(fileURL)
        await actor.createChapters(fileURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: fileURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters.first?.type, .mp3)
        XCTAssertEqual(chapters.first?.title, "Shared Chapter")
        XCTAssertEqual(chapters.first?.uuid, existingChapterID)
        XCTAssertEqual(chapters.first?.shouldPlay, false)
        XCTAssertEqual(chapters.first?.progress ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertEqual(chapters.first?.imageData ?? Data(), Data([0x01, 0x02, 0x03]))
    }

    func testGeneratedTranscriptRetainsSpeechTimingWhenSaved() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/timed-transcript.mp3")!
        _ = try makeEpisode(in: fixture.context, podcast: fixture.podcast, url: episodeURL, source: .feedDownload)
        let spans = [TranscriptTimedSpan(location: 0, length: 5, startTime: 1, endTime: 1.5)]
        let actor = EpisodeActor(modelContainer: fixture.container)
        try await actor.setGeneratedTranscript(for: episodeURL, lines: [
            TranscriptLineSnapshot(speaker: nil, text: "Hello there", startTime: 1, endTime: 3, timedSpans: spans, generatedMediaFingerprint: "media-a")
        ])
        let episode = try fetchEpisode(in: fixture.container, url: episodeURL)
        let line = try XCTUnwrap(episode.transcriptLines?.first)
        XCTAssertEqual(line.text, "Hello there")
        XCTAssertEqual(line.timedSpans, spans)
        XCTAssertEqual(line.generatedMediaFingerprint, "media-a")
        XCTAssertEqual(line.transcriptSource, .localAI)
        let savedSnapshot = await actor.clipTranscriptSnapshot(for: episodeURL)
        let snapshot = try XCTUnwrap(savedSnapshot)
        XCTAssertNotNil(ClipCaptionTimeline.resolve(snapshot: snapshot, mediaFingerprint: "media-a", publisherAlignment: nil))
        XCTAssertNil(ClipCaptionTimeline.resolve(snapshot: snapshot, mediaFingerprint: "media-b", publisherAlignment: nil))
    }

    func testLiveTranscriptKeepsCoverageAndRejectsAnotherMediaVariant() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/live-transcript.mp3")!
        _ = try makeEpisode(in: fixture.context, podcast: fixture.podcast, url: episodeURL, source: .feedDownload)
        let actor = LiveTranscriptStoreActor(modelContainer: fixture.container)
        let cue = LiveTranscriptState.Cue(id: UUID(), text: "Hello", start: 1, end: 2, spans: [])
        let saved = try await actor.append(episodeURL: episodeURL, fingerprint: "media-a", windows: [.init(coverage: .init(start: 0, end: 7), cues: [cue])])
        let rejected = try await actor.append(episodeURL: episodeURL, fingerprint: "media-b", windows: [.init(coverage: .init(start: 7, end: 14), cues: [cue])])
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(rejected, .stale)
        let savedState = try await actor.load(episodeURL: episodeURL)
        let state = try XCTUnwrap(savedState)
        XCTAssertEqual(state.mediaFingerprint, "media-a")
        XCTAssertEqual(state.cues.count, 1)
        XCTAssertEqual(state.coverage, [.init(start: 0, end: 7)])
        let episodeActor = EpisodeActor(modelContainer: fixture.container)
        let snapshotValue = await episodeActor.clipTranscriptSnapshot(for: episodeURL)
        let snapshot = try XCTUnwrap(snapshotValue)
        let timeline = try XCTUnwrap(ClipCaptionTimeline.resolve(snapshot: snapshot, mediaFingerprint: "media-a", publisherAlignment: nil))
        XCTAssertEqual(timeline.coverage, [.init(start: 0, end: 7)])
        XCTAssertNil(ClipCaptionTimeline.resolve(snapshot: snapshot, mediaFingerprint: "media-b", publisherAlignment: nil))
    }

    func testReplacingTranscriptRetainsProvidedTiming() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/copied-transcript.mp3")!
        _ = try makeEpisode(in: fixture.context, podcast: fixture.podcast, url: episodeURL, source: .feedDownload)
        let spans = [TranscriptTimedSpan(location: 0, length: 5, startTime: 1, endTime: 1.5)]
        let actor = EpisodeActor(modelContainer: fixture.container)
        try await actor.setTranscript(for: episodeURL, lines: [
            TranscriptLineAndTime(text: "Hello", startTime: 1, endTime: 2, source: .localAI, timedSpans: spans, generatedMediaFingerprint: "media-a")
        ])
        let episode = try fetchEpisode(in: fixture.container, url: episodeURL)
        XCTAssertEqual(episode.transcriptLines?.first?.timedSpans, spans)
        XCTAssertEqual(episode.transcriptLines?.first?.generatedMediaFingerprint, "media-a")
    }

    func testLargeTranscriptReplacementUsesPersistedLinesWithoutWholeArrayAssignment() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/large-transcript.mp3")!
        _ = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )

        func makeVTT(lineCount: Int) -> String {
            var vtt = "WEBVTT\n\n"
            for index in 0..<lineCount {
                let start = String(format: "%02d:%02d:%02d.000", index / 3600, (index / 60) % 60, index % 60)
                let end = String(format: "%02d:%02d:%02d.500", (index + 1) / 3600, ((index + 1) / 60) % 60, (index + 1) % 60)
                vtt += "\(start) --> \(end)\nLine \(index)\n\n"
            }
            return vtt
        }

        let actor = EpisodeActor(modelContainer: fixture.container)
        _ = try await actor.decodeAndSetTranscript(
            for: episodeURL,
            vtt: makeVTT(lineCount: 100)
        )
        _ = try await actor.decodeAndSetTranscript(
            for: episodeURL,
            vtt: makeVTT(lineCount: 2_000)
        )

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let transcript = try XCTUnwrap(reloaded.transcriptLines).sorted {
            $0.startTime < $1.startTime
        }
        XCTAssertEqual(transcript.count, 2_000)
        XCTAssertEqual(transcript.first?.text, "Line 0")
        XCTAssertEqual(transcript.last?.text, "Line 1999")
    }

#if DEBUG
    func testDeletingEpisodeTranscriptRemovesLinesAndAllowsRegeneration() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/delete-transcript.mp3")!
        _ = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )

        let actor = EpisodeActor(modelContainer: fixture.container)
        var vtt = "WEBVTT\n\n"
        for index in 0..<2_000 {
            let start = String(format: "%02d:%02d:%02d.000", index / 3600, (index / 60) % 60, index % 60)
            let end = String(format: "%02d:%02d:%02d.500", (index + 1) / 3600, ((index + 1) / 60) % 60, (index + 1) % 60)
            vtt += "\(start) --> \(end)\nLine \(index)\n\n"
        }
        _ = try await actor.decodeAndSetTranscript(for: episodeURL, vtt: vtt)

        XCTAssertEqual(try fetchEpisode(in: fixture.container, url: episodeURL).transcriptLines?.count, 2_000)
        try await actor.deleteTranscript(for: episodeURL)
        XCTAssertEqual(try fetchEpisode(in: fixture.container, url: episodeURL).transcriptLines?.count ?? 0, 0)

        _ = try await actor.decodeAndSetTranscript(
            for: episodeURL,
            vtt: """
            WEBVTT

            00:00:00.000 --> 00:00:01.000
            Regenerated transcript
            """
        )
        XCTAssertEqual(try fetchEpisode(in: fixture.container, url: episodeURL).transcriptLines?.count, 1)
    }
#endif

    func testInvalidExtractedChaptersAreReplacedFromContentEncodedShownotes() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/methodisch-inkorrekt.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        episode.desc = """
        Du möchtest mehr über unsere Werbepartner erfahren?
        Diesmal mit dem Pilzpaten, metalem Stress im Homeoffice und ganz viel Infraschall.
        """
        episode.content = """
        <p><strong>Inhalt</strong><br>
        00:00:00 Intro<br>
        00:05:19 Lab Rampage Brettspiel<br>
        00:13:11 Radentscheid Essen<br>
        00:14:56 Xteink X4<br>
        00:24:44 FreeTube<br>
        00:28:43 Community Fotokalender<br>
        00:32:23 Thema 1: “Weltweiter Pilzpate”<br>
        00:52:18 Science Snack<br>
        01:11:43 Thema 2: “Stabiles Büro”<br>
        01:42:26 Schwurbel der Woche<br>
        02:05:33 Outro</p>
        """

        let badAdvertisementChapter = Marker(
            start: 0,
            title: "Du möchtest mehr über unsere Werbepartner erfahren?",
            type: .extracted
        )
        badAdvertisementChapter.episode = episode
        let badSummaryChapter = Marker(
            start: 0,
            title: "Diesmal mit dem Pilzpaten, metalem Stress im Homeoffice und ganz viel Infraschall.",
            type: .extracted
        )
        badSummaryChapter.episode = episode
        episode.chapters = [badAdvertisementChapter, badSummaryChapter]
        try fixture.context.save()

        await EpisodeActor(modelContainer: fixture.container).createChapters(episodeURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let chapters = try XCTUnwrap(reloaded.chapters)
        XCTAssertEqual(chapters.count, 11)
        XCTAssertTrue(chapters.contains { $0.start == 0 && $0.title == "Intro" })
        XCTAssertTrue(chapters.contains { $0.start == 7_533 && $0.title == "Outro" })
        XCTAssertFalse(chapters.contains { $0.title.contains("Werbepartner") })
        XCTAssertFalse(chapters.contains { $0.title.contains("Pilzpaten, metalem Stress") })
    }

    func testUpdateChapterDurationsSetsEndTimeFromNextChapterOrEpisodeEnd() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/chapter-durations.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        episode.duration = 120

        let intro = Marker(start: 0, title: "Intro", type: .extracted)
        let topic = Marker(start: 30, title: "Topic", type: .extracted)
        let outro = Marker(start: 90, title: "Outro", type: .extracted)
        intro.episode = episode
        topic.episode = episode
        outro.episode = episode
        episode.chapters = [intro, topic, outro]
        try fixture.context.save()

        await EpisodeActor(modelContainer: fixture.container).updateChapterDurations(episodeURL: episodeURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let chapters = reloaded.preferredChapters
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[0].duration, 30)
        XCTAssertEqual(chapters[0].endTime, 30)
        XCTAssertEqual(chapters[1].duration, 60)
        XCTAssertEqual(chapters[1].endTime, 90)
        XCTAssertEqual(chapters[2].duration, 30)
        XCTAssertEqual(chapters[2].endTime, 120)
    }

    func testUpdateChapterDurationsLeavesLastChapterEndNilWhenEpisodeDurationIsUnknown() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/chapter-durations-nil.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        episode.duration = nil

        let intro = Marker(start: 0, title: "Intro", type: .extracted)
        let topic = Marker(start: 30, title: "Topic", type: .extracted)
        intro.episode = episode
        topic.episode = episode
        episode.chapters = [intro, topic]
        try fixture.context.save()

        await EpisodeActor(modelContainer: fixture.container).updateChapterDurations(episodeURL: episodeURL)

        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let chapters = reloaded.preferredChapters
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].duration, 30)
        XCTAssertEqual(chapters[0].endTime, 30)
        XCTAssertNil(chapters[1].duration)
        XCTAssertNil(chapters[1].endTime)
        XCTAssertNil(chapters[1].end)
    }

    func testChapterTimelineOverlaysDetectedAdsOnEveryEditorialSource() {
        for source in [MarkerType.mp3, .mp4, .podlove, .extracted, .ai] {
            let episodeURL = URL(string: "https://example.com/\(source.rawValue).mp3")!
            let episode = Episode(title: "Timeline", url: episodeURL, duration: 300)
            let first = Marker(start: 0, title: "Intro", type: source, duration: 120)
            let second = Marker(start: 120, title: "Topic", type: source, duration: 180)
            let advertisement = Marker(start: 60, title: "Advertisement", type: .ai, duration: 30)
            advertisement.analysisVariantID = AudioVariantIdentity.make(
                episodeURL: episodeURL,
                mediaURL: episodeURL
            )
            episode.chapters = [first, second, advertisement]

            let timeline = episode.chapterTimelineForDisplay(
                from: episode.chapters ?? [],
                includeDetectedAdvertisements: true
            )

            XCTAssertTrue(timeline.filter { $0.kind == .editorial }.allSatisfy { $0.sourceType == source })
            XCTAssertEqual(timeline.filter(\.isAdvertisement).map(\.start), [60])
            XCTAssertEqual(timeline.filter(\.isAdvertisement).compactMap(\.end), [90])
        }
    }

    func testChapterTimelineWithoutChaptersShowsEpisodeAroundDetectedAds() {
        let episodeURL = URL(string: "https://example.com/no-chapters.mp3")!
        let episode = Episode(title: "No chapters", url: episodeURL, duration: 600)
        let variant = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: episodeURL)
        episode.chapters = [(0, 30), (300, 360)].map { start, end in
            let marker = Marker(start: Double(start), title: "Advertisement", type: .ai, duration: Double(end - start))
            marker.analysisVariantID = variant
            return marker
        }

        let timeline = episode.chapterTimelineForDisplay(
            from: episode.chapters ?? [],
            includeDetectedAdvertisements: true
        )

        XCTAssertEqual(timeline.map(\.kind), [.advertisement, .editorial, .advertisement, .editorial])
        XCTAssertEqual(timeline.map(\.start), [0, 30, 300, 360])
        XCTAssertEqual(timeline.compactMap(\.end), [30, 300, 360, 600])
        XCTAssertTrue(episode.chapterTimelineForDisplay(from: episode.chapters ?? []).isEmpty)
    }

    func testChapterTimelineSplitsCrossChapterAdAndMergesOverlaps() {
        let episodeURL = URL(string: "https://example.com/cross-chapter.mp3")!
        let episode = Episode(title: "Cross chapter", url: episodeURL, duration: 300)
        let first = Marker(start: 0, title: "A", type: .podlove, duration: 120)
        let second = Marker(start: 120, title: "B", type: .podlove, duration: 120)
        let variant = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: episodeURL)
        let ads = [(90, 130), (125, 150), (90, 130)].map { start, end in
            let marker = Marker(start: start, title: "Advertisement", type: .ai, duration: end - start)
            marker.analysisVariantID = variant
            return marker
        }
        episode.chapters = [first, second] + ads

        let timeline = episode.chapterTimelineForDisplay(
            from: episode.chapters ?? [],
            includeDetectedAdvertisements: true
        )

        XCTAssertEqual(timeline.map(\.kind), [.editorial, .advertisement, .editorial])
        XCTAssertEqual(timeline.map(\.start), [0, 90, 150])
        XCTAssertEqual(timeline.compactMap(\.end), [90, 150, 240])
        XCTAssertTrue(timeline[2].title.contains("continued"))
        XCTAssertEqual(timeline.filter(\.isAdvertisement).count, 1)

        let boundaryEpisode = Episode(
            title: "Boundary",
            url: URL(string: "https://example.com/boundary.mp3")!,
            duration: 60
        )
        let boundaryFirst = Marker(start: 0, title: "Before", type: .podlove, duration: 30)
        let boundarySecond = Marker(start: 30, title: "After", type: .podlove, duration: 30)
        let boundaryAd = Marker(start: 30, title: "Advertisement", type: .ai, duration: 10)
        boundaryAd.analysisVariantID = AudioVariantIdentity.make(
            episodeURL: boundaryEpisode.url!,
            mediaURL: boundaryEpisode.url!
        )
        boundaryEpisode.chapters = [boundaryFirst, boundarySecond, boundaryAd]
        let boundaryTimeline = boundaryEpisode.chapterTimelineForDisplay(
            from: boundaryEpisode.chapters ?? [],
            includeDetectedAdvertisements: true
        )
        XCTAssertEqual(boundaryTimeline.filter(\.isAdvertisement).count, 1)
        XCTAssertEqual(boundaryTimeline.filter(\.isAdvertisement).first?.start, 30)
        XCTAssertEqual(boundaryTimeline.filter(\.isAdvertisement).first?.end, 40)
    }

    func testChapterTimelineKeepsBoundariesGapsAndStableIDsWithoutMutatingSource() {
        let episodeURL = URL(string: "https://example.com/stability.mp3")!
        let episode = Episode(title: "Stability", url: episodeURL)
        let source = Marker(start: 0, title: "Topic", type: .extracted)
        let gap = Marker(start: 20, title: "Likely ad break", type: .transcriptGap, duration: 10)
        let variant = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: episodeURL)
        let validAd = Marker(start: 30, title: "Advertisement", type: .ai, duration: 20)
        validAd.analysisVariantID = variant
        let staleAd = Marker(start: 60, title: "Advertisement", type: .ai, duration: 20)
        staleAd.analysisVariantID = "old-media"
        let malformedAd = Marker(start: 90, title: "Advertisement", type: .ai, duration: 0)
        malformedAd.analysisVariantID = variant
        episode.chapters = [source, gap, validAd, staleAd, malformedAd]
        let originalEnd = validAd.endTime

        let enabled = episode.chapterTimelineForDisplay(
            from: episode.chapters ?? [],
            includeDetectedAdvertisements: true
        )
        let repeated = episode.chapterTimelineForDisplay(
            from: episode.chapters ?? [],
            includeDetectedAdvertisements: true
        )
        let disabled = episode.chapterTimelineForDisplay(
            from: episode.chapters ?? [],
            includeDetectedAdvertisements: false
        )

        XCTAssertEqual(enabled.map(\.id), repeated.map(\.id))
        XCTAssertEqual(enabled.filter(\.isAdvertisement).map(\.start), [30])
        XCTAssertEqual(enabled.filter(\.isTranscriptGap).map(\.start), [20])
        XCTAssertEqual(enabled.filter(\.isTranscriptGap).compactMap(\.end), [30])
        XCTAssertTrue(disabled.contains { $0.kind == .editorial && $0.title == "Topic" })
        XCTAssertFalse(disabled.contains { $0.isAdvertisement })
        XCTAssertEqual(validAd.endTime, originalEnd)
    }

    func testAdvertisementMaterializationUnionsRangesAndUsesSelectedSourceBoundary() async throws {
        let fixture = try makeFixture()
        let episodeURL = URL(string: "https://example.com/materialized.mp3")!
        let episode = try makeEpisode(
            in: fixture.context,
            podcast: fixture.podcast,
            url: episodeURL,
            source: .feedDownload
        )
        let selectedFirst = Marker(start: 0, title: "Selected", type: .mp3, duration: 200)
        let selectedSecond = Marker(start: 200, title: "Later", type: .mp3, duration: 200)
        let nonSelectedBoundary = Marker(start: 140, title: "Feed boundary", type: .podlove)
        let existing = Marker(start: 60, title: "Advertisement", type: .ai, duration: 40)
        existing.shouldPlay = false
        let variant = AudioVariantIdentity.make(episodeURL: episodeURL, mediaURL: episode.localFile ?? episodeURL)
        existing.analysisVariantID = variant
        episode.chapters = [selectedFirst, selectedSecond, nonSelectedBoundary, existing]
        [selectedFirst, selectedSecond, nonSelectedBoundary, existing].forEach { $0.episode = episode }
        try fixture.context.save()

        let segments = [
            DetectedAdBreak(start: 60, end: 100, isConfident: true),
            DetectedAdBreak(start: 90, end: 140, isConfident: true),
            DetectedAdBreak(start: 60, end: 100, isConfident: true)
        ]
        let didChange = await EpisodeActor(modelContainer: fixture.container)
            .materializeDetectedAdvertisementChapters(
                for: episodeURL,
                breaks: segments,
                audioVariantID: variant
            )

        XCTAssertTrue(didChange)
        let reloaded = try fetchEpisode(in: fixture.container, url: episodeURL)
        let ads = reloaded.chapters?.filter(\.isDetectedAdvertisementMarker) ?? []
        XCTAssertEqual(ads.count, 1)
        XCTAssertEqual(ads.first?.start, 60)
        XCTAssertEqual(ads.first?.end, 140)
        XCTAssertFalse(ads.first?.shouldPlay ?? true)
        XCTAssertEqual(reloaded.chapters?.filter(\.isAdvertisementResumeMarker).map(\.start), [140])
        XCTAssertTrue(reloaded.chapters?.contains { $0.title == "Feed boundary" } == true)
    }
}

private extension EpisodeChapterIngestionTests {
    struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let podcast: Podcast
    }

    func makeFixture() throws -> Fixture {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(
            for: Podcast.self,
            PodcastMetaData.self,
            Episode.self,
            EpisodeMetaData.self,
            Playlist.self,
            PlaylistEntry.self,
            Marker.self,
            Bookmark.self,
            RateSegment.self,
            PlaySession.self,
            ListeningStat.self,
            PlaySessionSummary.self,
            TranscriptionRecord.self,
            configurations: configuration
        )
        let context = ModelContext(container)
        _ = Playlist.ensureDefaultQueue(in: context)

        let podcast = Podcast(feed: URL(string: "https://example.com/feed.xml")!)
        podcast.title = "Example Podcast"
        context.insert(podcast)
        try context.save()

        return Fixture(container: container, context: context, podcast: podcast)
    }

    func makeEpisode(
        in context: ModelContext,
        podcast: Podcast,
        url: URL,
        source: EpisodeSource
    ) throws -> Episode {
        let episode = Episode(
            guid: UUID().uuidString,
            title: "Episode",
            publishDate: Date(),
            url: url,
            podcast: podcast,
            duration: 600,
            author: "Author",
            source: source
        )
        context.insert(episode)
        try context.save()
        return episode
    }

    func fetchEpisode(in container: ModelContainer, url: URL) throws -> Episode {
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.url == url })
        return try XCTUnwrap(context.fetch(descriptor).first)
    }

    func makeEmptyFileURL(extension fileExtension: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("episode.\(fileExtension)")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data(), attributes: nil)
        return fileURL
    }
}
