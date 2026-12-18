//
//  IPodSyncController.swift
//
//  Runs one sync: playback from the iPod into the library first, then the
//  library's selection onto the iPod.
//

#if os(macOS)
import Foundation
import Observation

@MainActor
@Observable
final class IPodSyncController {
    static let shared = IPodSyncController()

    private(set) var syncingDeviceID: String?
    private(set) var progress: IPodSyncProgress?
    private(set) var status: String?
    private(set) var failures: [String] = []
    private var task: Task<Void, Never>?

    var isSyncing: Bool { syncingDeviceID != nil }

    func cancel() { task?.cancel() }

    func sync(_ device: IPodDevice, configuration: IPodSyncConfiguration) {
        guard isSyncing == false, let model = device.model,
              let container = ModelContainerManager.shared.preparedContainer else { return }
        syncingDeviceID = device.id
        status = String(localized: "Preparing…")
        failures = []
        let engine = IPodSyncEngine(
            root: device.root, model: model, firewireID: device.firewireID, name: device.name)

        task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Syncing iPod")
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                progress = nil
                syncingDeviceID = nil
                IPodDeviceManager.shared.refresh()
            }
            do {
                let library = await ModelActorBootstrap.makeOffMain(label: "IPodLibrary") {
                    IPodLibrary(modelContainer: container)
                }
                if configuration.importPlayback {
                    status = String(localized: "Reading playback from the iPod…")
                    try await importPlayback(engine: engine, library: library)
                }
                status = String(localized: "Collecting episodes…")
                var desired = try await library.episodes(for: configuration)
                let missing = await download(desired)
                desired.removeAll { missing.contains($0.url) }

                status = String(localized: "Copying to the iPod…")
                let episodes = desired
                let result = try await Task.detached(priority: .userInitiated) {
                    try await engine.sync(
                        desired: episodes,
                        maximumBytes: configuration.maximumBytes,
                        prepare: { episode in
                            guard let file = episode.localFile else { throw IPodAudioPreparer.Failure.noAudio }
                            return try await IPodAudioPreparer.prepare(file)
                        },
                        artwork: { url in
                            if case .success(let data) = await ImageLoaderAndCache.loadImageDataResult(from: url) {
                                return data
                            }
                            return nil
                        },
                        progress: { update in
                            await MainActor.run { self.progress = update }
                        }
                    )
                }.cancellable()

                failures = result.failed
                var summary = String(localized: "Done. Added \(result.added), removed \(result.removed), unchanged \(result.kept).")
                if result.skippedForSpace > 0 {
                    summary += " " + String(localized: "\(result.skippedForSpace) episodes didn’t fit on the iPod.")
                }
                if missing.isEmpty == false {
                    summary += " " + String(localized: "\(missing.count) episodes could not be downloaded.")
                }
                status = summary
            } catch is CancellationError {
                status = String(localized: "Sync cancelled.")
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func importPlayback(engine: IPodSyncEngine, library: IPodLibrary) async throws {
        guard let container = ModelContainerManager.shared.preparedContainer else { return }
        let states = try await Task.detached { try engine.playStates() }.value
            .filter { $0.value.lastPlayed != nil }
        let episodes = try await library.libraryState(for: Set(states.keys))
        let actor = await EpisodeActor.makeOffMain(modelContainer: container)
        for (key, state) in states {
            // Only what happened on the iPod after the last listen elsewhere.
            guard let played = state.lastPlayed, let episode = episodes[key],
                  played.timeIntervalSince(episode.lastPlayed ?? .distantPast) > 1,
                  Player.shared.currentEpisodeURL != episode.url else { continue }
            let position = Double(state.bookmarkMS) / 1000
            if state.playCount > 0, episode.isPlayed == false {
                try await actor.commitFinishedEpisode(
                    episodeURL: episode.url,
                    finalPlaybackPosition: episode.duration ?? position,
                    completionDate: played
                )
                await actor.removeFromPlaylist(episode.url)
            } else if state.playCount == 0, position > 0 {
                await actor.setPlayPosition(episodeURL: episode.url, position: position, force: true)
                await actor.setLastPlayed(episodeURL: episode.url, to: played)
            }
        }
    }

    /// Downloads what is missing on this Mac; returns the ones that failed.
    private func download(_ episodes: [IPodEpisode]) async -> Set<URL> {
        guard let container = ModelContainerManager.shared.preparedContainer else { return [] }
        let missing = episodes.filter { episode in
            episode.localFile.map { FileManager.default.fileExists(atPath: $0.path) } != true
        }
        guard missing.isEmpty == false else { return [] }
        let actor = await EpisodeActor.makeOffMain(modelContainer: container)
        var failed: Set<URL> = []
        for (index, episode) in missing.enumerated() where Task.isCancelled == false {
            status = String(localized: "Downloading \(index + 1) of \(missing.count): \(episode.title)")
            let outcome = await actor.download(episodeURL: episode.url)
            if case .failed = outcome {
                failed.insert(episode.url)
                continue
            }
            // Give up on a download that stays silent for ten minutes.
            var waited = 0
            while waited < 600, Task.isCancelled == false,
                  episode.localFile.map({ FileManager.default.fileExists(atPath: $0.path) }) != true {
                try? await Task.sleep(for: .seconds(1))
                waited += 1
                if await DownloadManager.shared.getItem(for: episode.url) == nil, waited > 5 { break }
            }
            if episode.localFile.map({ FileManager.default.fileExists(atPath: $0.path) }) != true {
                failed.insert(episode.url)
            }
        }
        return failed
    }
}

private extension Task where Failure == any Error {
    /// The value of a detached task, cancelled together with the caller.
    func cancellable() async throws -> Success {
        try await withTaskCancellationHandler {
            try await value
        } onCancel: {
            cancel()
        }
    }
}
#endif
