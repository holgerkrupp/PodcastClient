import Foundation
import Combine
import SwiftData

@MainActor
final class DownloadViewModel: ObservableObject {
    @Published var item: DownloadItem?
    @Published private(set) var isStarting = false
    private var cancellables: Set<AnyCancellable> = []
    private var itemCancellable: AnyCancellable?

    func observeDownload(for episode: Episode) async {
        guard episode.source != .sideLoaded else {
            setItem(nil)
            return
        }
        guard let url = episode.url,
              Task.isCancelled == false else {
            setItem(nil)
            return
        }
        let found = await DownloadManager.shared.getItem(for: url)
        guard Task.isCancelled == false else { return }
        setItem(found?.isDownloading == true || found?.isPaused == true || found?.errorMessage != nil ? found : nil)
    }

    func startDownload(for episode: Episode) {
        guard episode.source != .sideLoaded, !isStarting else { return }
        isStarting = true
        Task {
            await beginDownload(for: episode)
            isStarting = false
        }
    }

    func retryDownload(for episode: Episode) {
        guard let url = episode.url, episode.source != .sideLoaded, !isStarting else { return }
        isStarting = true
        Task {
            await DownloadManager.shared.cancelDownload(for: url)
            await beginDownload(for: episode)
            isStarting = false
        }
    }

    private func beginDownload(for episode: Episode) async {
        guard let url = episode.url else { return }
        let protectionEnabled = PodcastNetworkPrivacyPolicy.isEnabled(forPodcast: episode.podcast)
        let profile = episode.downloadAccessProfile
        let result = await DownloadManager.shared.download(
            from: url,
            saveTo: episode.localFile,
            profile: profile,
            networkTrackingProtectionEnabled: protectionEnabled
        )
        setItem(result)
    }

    func setItem(_ item: DownloadItem?) {
        itemCancellable = nil
        guard item?.isFinished != true else {
            self.item = nil
            return
        }

        self.item = item
        itemCancellable = item?.$isFinished
            .sink { [weak self] isFinished in
                guard isFinished else { return }
                Task { @MainActor in
                    self?.item = nil
                }
            }
    }

    func clearFinishedItem(for url: URL) {
        guard item?.url == url, item?.isFinished == true else { return }
        setItem(nil)
    }

    func clearItem() {
        setItem(nil)
    }

    
    func pauseDownload() {
       Task {
            guard let item = item else { return }
           item.isPaused = true
           await DownloadManager.shared.pauseDownload(for: item.url)
        }
    }
    
    func cancelDownload() {
        Task {
            guard let item = item else { return }
            item.isPaused = false
            item.isDownloading = false
            item.isFinished = true
            await DownloadManager.shared.cancelDownload(for: item.url)
        }
    }
    
    func resumeDownload(for episode: Episode) {
        Task {
            guard let item = item else { return }
            item.isPaused = false
            let protectionEnabled = PodcastNetworkPrivacyPolicy.isEnabled(forPodcast: episode.podcast)
            await DownloadManager.shared.resumeDownload(
                for: item.url,
                networkTrackingProtectionEnabled: protectionEnabled
            )
        }
    }
    

}
