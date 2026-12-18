//
//  CleanUpActor.swift
//  Raul
//
//  Created by AI Assistant on 25.07.25.
//

import Foundation
import SwiftData

@ModelActor
actor CleanUpActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "CleanUpActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    lazy var episodeActor: EpisodeActor = EpisodeActor(modelContainer: self.modelContainer)
    lazy var settingsActor: PodcastSettingsModelActor = PodcastSettingsModelActor(modelContainer: self.modelContainer)

    /// Deletes downloaded episode files once they are eligible for cleanup.
    func cleanUpOldDownloads() async {
        guard Task.isCancelled == false else { return }
        let oneWeekAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        let fetchDescriptor = FetchDescriptor<EpisodeMetaData>(
            predicate: #Predicate<EpisodeMetaData> { metadata in
                metadata.isAvailableLocally == true
                && (metadata.isArchived == true || (metadata.lastPlayed ?? oneWeekAgo) < oneWeekAgo)
            }
        )
        let metadataRecords: [EpisodeMetaData]
        do {
            metadataRecords = try modelContext.fetch(fetchDescriptor)
        } catch {
            return
        }

        let now = Date()
        var retentionDaysByFeed: [String: Int] = [:]
        var queuedEpisodeURLs: Set<URL>? = nil

        func queuedEpisodeURLSet() -> Set<URL> {
            if let queuedEpisodeURLs {
                return queuedEpisodeURLs
            }

            let playlistEntries = (try? modelContext.fetch(FetchDescriptor<PlaylistEntry>())) ?? []
            let urls = Set(playlistEntries.compactMap { $0.episode?.url })
            queuedEpisodeURLs = urls
            return urls
        }

        for metadata in metadataRecords {
            guard Task.isCancelled == false else { return }
            let isArchived = metadata.isArchived == true
            let isStaleUnarchived: Bool
            if let lastPlayed = metadata.lastPlayed {
                isStaleUnarchived = lastPlayed < oneWeekAgo
            } else {
                isStaleUnarchived = false
            }

            guard isArchived || isStaleUnarchived else { continue }
            guard let episode = metadata.episode else { continue }
            guard episode.source != .sideLoaded else { continue }
            guard let episodeURL = episode.url else { continue }

            if isArchived {
                let feedKey = episode.podcast?.feed?.absoluteString ?? "__global__"
                let retentionDays: Int
                if let cachedValue = retentionDaysByFeed[feedKey] {
                    retentionDays = cachedValue
                } else {
                    let resolvedValue = await settingsActor.getArchiveFileRetentionDays(for: episode.podcast?.feed)
                    retentionDaysByFeed[feedKey] = resolvedValue
                    retentionDays = resolvedValue
                }

                let archivedAt = metadata.archivedAt
                    ?? metadata.completionDate
                    ?? metadata.lastPlayed
                    ?? now
                let earliestDeletionDate = Calendar.current.date(byAdding: .day, value: retentionDays, to: archivedAt) ?? archivedAt

                guard earliestDeletionDate <= now else { continue }
                let outcome = await episodeActor.deleteFile(episodeURL: episodeURL)
                logDeletionOutcome(outcome, episodeURL: episodeURL)
                continue
            }

            guard queuedEpisodeURLSet().contains(episodeURL) == false else { continue }
            let outcome = await episodeActor.deleteFile(episodeURL: episodeURL)
            logDeletionOutcome(outcome, episodeURL: episodeURL)
        }
    }

    private func logDeletionOutcome(_ outcome: EpisodeFileDeletionOutcome, episodeURL: URL) {
        guard outcome != .removed, outcome != .alreadyMissing else { return }
        AppDiagnostics.log("Automatic download cleanup skipped (\(outcome)) for \(episodeURL.redactedPodcastURLString)")
    }
}
