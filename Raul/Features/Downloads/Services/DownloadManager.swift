import Foundation
import SwiftData
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

struct DownloadedFilesManagerReference: @unchecked Sendable {
    weak var manager: DownloadedFilesManager?
}

enum DownloadSessionIdentifiers {
    /// This identifier is part of the app's on-device transfer contract. Keep
    /// it stable across launches and targets; changing it strands transfers in
    /// URLSession's background daemon.
    static let current = "de.holgerkrupp.PodcastClient.downloads"
    static let legacy = "com.yourapp.downloads"
    static let all = [current, legacy]
}

/// The episode's identity must not change when its outgoing audio URL is
/// rewritten (UTM removal, OP3/Podtrac bypass, signed-CDN redirects).
struct DownloadTaskIdentity: Sendable {
    private var episodeURLs: [String: [Int: URL]] = [:]

    mutating func register(
        episodeURL: URL,
        taskIdentifier: Int,
        sessionIdentifier: String = "default"
    ) {
        episodeURLs[sessionIdentifier, default: [:]][taskIdentifier] = episodeURL
    }

    func episodeURL(for taskIdentifier: Int, sessionIdentifier: String = "default") -> URL? {
        episodeURLs[sessionIdentifier]?[taskIdentifier]
    }

    mutating func remove(taskIdentifier: Int, sessionIdentifier: String = "default") {
        episodeURLs[sessionIdentifier]?[taskIdentifier] = nil
        if episodeURLs[sessionIdentifier]?.isEmpty == true {
            episodeURLs[sessionIdentifier] = nil
        }
    }
}

enum PodcastDownloadAssociationKey {
    /// Returns an opaque URL used for persisted download/profile associations.
    /// Protected URL credentials are removed before hashing so a token rotation
    /// continues to find the same interrupted download after relaunch.
    static func url(for url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.podcastNonSecretURL
        }
        if components.fragment?.hasPrefix("upnext-download-") == true {
            return url
        }

        let identityURL = url.isLikelyPrivatePodcastURL ? url.podcastNonSecretURL : url
        let digest = SHA256.hash(data: Data(identityURL.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        components.user = nil
        components.password = nil
        if url.isLikelyPrivatePodcastURL {
            components.query = nil
        }
        components.fragment = "upnext-download-" + String(digest.prefix(32))
        return components.url ?? identityURL
    }
}

enum PodcastDownloadCompletionPolicy {
    /// Authentication failures are recoverable after re-authentication or a
    /// rotated private-feed credential. Preserve the profile association for
    /// an explicit retry instead of retrying automatically in a loop.
    static func preservesAuthorization(for statusCode: Int?) -> Bool {
        statusCode == 401 || statusCode == 403
    }
}

/// Builds the request for an episode enclosure. Credentials only ever go to
/// the profile's own origin (or an explicitly approved provider host). An
/// enclosure hosted elsewhere, such as a public CDN, is fetched without
/// credentials, as streaming does, instead of failing the download. A missing
/// or unreadable credential for a protected same-origin enclosure still fails,
/// so a protected file is never silently requested unauthenticated.
enum PodcastDownloadRequestBuilder {
    static func request(
        for url: URL,
        profile: PodcastAccessProfile?,
        resolver: PodcastAccessResolver
    ) throws -> URLRequest {
        do {
            return try resolver.request(for: url, profile: profile)
        } catch PodcastAccessError.unauthorizedResource {
            return try resolver.request(for: url, profile: nil)
        }
    }
}

extension Episode {
    /// The committed access profile of the episode's podcast. Manual
    /// downloads and retries must authenticate through it, like automatic
    /// downloads and streaming do. Nil for public podcasts.
    var downloadAccessProfile: PodcastAccessProfile? {
        guard let metadata = podcast?.metaData,
              let id = metadata.accessProfileID,
              let rawKind = metadata.accessKindRawValue,
              let kind = PodcastAccessKind(rawValue: rawKind),
              kind != .publicFeed,
              let feedURL = podcast?.feed else {
            return nil
        }
        return PodcastAccessProfile(
            id: id,
            kind: kind,
            resourceURL: feedURL,
            providerID: metadata.accessProviderID.flatMap(PremiumPodcastProviderID.init(rawValue:))
        )
    }
}

/// Truthful result for an automatic handoff. A `DownloadItem` can exist even
/// when request construction failed, so automatic callers must use this value
/// instead of treating a non-nil item as proof that URLSession owns a task.
enum DownloadSchedulingOutcome: Sendable, Equatable {
    case alreadyAvailable
    case alreadyScheduled
    case scheduled(taskIdentifier: Int)
    case deferred(reason: String)
    case failed(reason: String)
}

actor DownloadManager: NSObject, URLSessionDownloadDelegate {
    static let shared = DownloadManager()
    static let backgroundSessionIdentifier = DownloadSessionIdentifiers.current
    static let legacyBackgroundSessionIdentifier = DownloadSessionIdentifiers.legacy

    struct BackgroundSessionReconnection: Sendable {
        let taskCount: Int
    }

    static func backgroundSessionCategory(for identifier: String) -> String {
        DownloadSessionIdentifiers.all.contains(identifier) ? "downloads" : "other"
    }

    private struct PersistedAuthorization: Codable, Sendable {
        let profileID: String
        let kind: PodcastAccessKind
        let resourceURL: URL
        let providerID: PremiumPodcastProviderID?
        let destination: URL?
    }

    private static let authorizationKey = "downloads.authorization.v1"
    private static let taskAssociationKey = "downloads.taskAssociations.v1"

    private struct PersistedTaskAssociation: Codable, Sendable {
        let episodeURL: URL
        let destination: URL
        let sessionIdentifier: String

        init(episodeURL: URL, destination: URL, sessionIdentifier: String) {
            self.episodeURL = episodeURL
            self.destination = destination
            self.sessionIdentifier = sessionIdentifier
        }

        private enum CodingKeys: String, CodingKey {
            case episodeURL
            case destination
            case sessionIdentifier
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            episodeURL = try container.decode(URL.self, forKey: .episodeURL)
            destination = try container.decode(URL.self, forKey: .destination)
            // Associations written before the stable app-owned identifier was
            // introduced belonged to the placeholder session.
            sessionIdentifier = try container.decodeIfPresent(String.self, forKey: .sessionIdentifier)
                ?? DownloadSessionIdentifiers.legacy
        }
    }

    /// Resolve the current production store at request time. The active
    /// Apple TV user can change after this actor has been created.
    private var accessResolver: PodcastAccessResolver {
        PodcastAccessResolver()
    }
    
    private var downloads: [URL: DownloadItem] = [:]
    private var urlToTask: [URL: URLSessionDownloadTask] = [:]
    /// URLSession delegate callbacks can arrive before actor tasks created by
    /// earlier callbacks. Track the concrete task so an old callback cannot
    /// tear down a retry for the same episode URL.
    private var activeTaskIdentifiers: [URL: Int] = [:]
    /// A network request can be sanitized or redirected. Delegate callbacks
    /// must resolve the original episode by task identifier, never by wire URL.
    private var taskIdentity = DownloadTaskIdentity()
    private var persistedTaskAssociations: [String: PersistedTaskAssociation] = [:]
    private var hasReconnectedTasks = false
    private var isResettingAllData = false
    private var stallMonitors: [String: Task<Void, Never>] = [:]
    private var lastProgressAt: [String: Date] = [:]
    private var pausingTaskIdentifiers: Set<String> = []
    private var taskSessionIdentifiers: [URL: String] = [:]
    private var destinations: [URL: URL] = [:]
    private var resumeData: [URL: Data] = [:]
    private var profiles: [URL: PodcastAccessProfile] = [:]
    
    private var downloadedFilesManagerReference: DownloadedFilesManagerReference?

    // MARK: - Inject external manager
    func injectDownloadedFilesManager(_ managerReference: DownloadedFilesManagerReference) {
        downloadedFilesManagerReference = managerReference
    }
    
    // MARK: - Background Session
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Keep the pre-Phase-4 session reachable so interrupted transfers can
    /// finish or deliver their normal delegate callbacks after an upgrade.
    /// New transfers always use `session` above.
    private lazy var legacySession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.legacyBackgroundSessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Reconnect the exact background session as early as possible. This only
    /// asks URLSession for its task list; local model work is intentionally
    /// kept out of the system completion-assertion release path.
    func reconnectBackgroundSession(for identifier: String) async -> BackgroundSessionReconnection {
        guard DownloadSessionIdentifiers.all.contains(identifier) else {
            return BackgroundSessionReconnection(taskCount: 0)
        }
        let taskCount: Int
        if identifier == Self.backgroundSessionIdentifier {
            taskCount = await session.allTasks.count
        } else {
            taskCount = await legacySession.allTasks.count
        }
        return BackgroundSessionReconnection(taskCount: taskCount)
    }
    
    private override init() {
        if let data = UserDefaults.standard.data(forKey: Self.taskAssociationKey),
           let stored = try? JSONDecoder().decode([String: PersistedTaskAssociation].self, from: data) {
            for (key, association) in stored {
                guard let taskIdentifier = Self.taskIdentifier(from: key) else { continue }
                let sessionIdentifier = association.sessionIdentifier
                let canonicalKey = Self.taskKey(
                    sessionIdentifier: sessionIdentifier,
                    taskIdentifier: taskIdentifier
                )
                persistedTaskAssociations[canonicalKey] = association
                taskIdentity.register(
                    episodeURL: association.episodeURL,
                    taskIdentifier: taskIdentifier,
                    sessionIdentifier: sessionIdentifier
                )
                activeTaskIdentifiers[association.episodeURL] = taskIdentifier
                taskSessionIdentifiers[association.episodeURL] = sessionIdentifier
                destinations[association.episodeURL] = association.destination
            }
            if let canonicalData = try? JSONEncoder().encode(persistedTaskAssociations) {
                UserDefaults.standard.set(canonicalData, forKey: Self.taskAssociationKey)
            }
        }
        if let data = UserDefaults.standard.data(forKey: Self.authorizationKey),
           let stored = try? JSONDecoder().decode([String: PersistedAuthorization].self, from: data) {
            var restoredProfiles: [URL: PodcastAccessProfile] = [:]
            var restoredDestinations: [URL: URL] = [:]
            for entry in stored {
                guard let url = URL(string: entry.key) else { continue }
                restoredProfiles[url] = PodcastAccessProfile(
                    id: entry.value.profileID,
                    kind: entry.value.kind,
                    resourceURL: entry.value.resourceURL,
                    providerID: entry.value.providerID
                )
                if let destination = entry.value.destination {
                    restoredDestinations[url] = destination
                }
            }
            profiles = restoredProfiles
            destinations = restoredDestinations
        }
    }

    private func makeEpisodeActor() async -> EpisodeActor? {
        guard let container = await ModelContainerManager.shared
            .prepareContainerForExternalEntryPoint() else {
            return nil
        }
        return EpisodeActor(modelContainer: container)
    }

    // MARK: - Public API
    func download(
        from url: URL,
        saveTo destination: URL? = nil,
        profile: PodcastAccessProfile? = nil,
        networkTrackingProtectionEnabled: Bool? = nil,
        allowsCellularAccess: Bool = true
    ) async -> DownloadItem? {
        if !hasReconnectedTasks { await restorePendingDownloads() }
        if let existing = downloads[url] {
            let isPaused = await MainActor.run { existing.isPaused }
            if activeTaskIdentifiers[url] != nil || isPaused {
                return existing
            }
            // An old inactive UI item must not swallow a new download tap.
            downloads[url] = nil
        }

        let resolvedProfile = profile ?? profiles[url] ?? profiles[authorizationKeyURL(for: url)]
        
        let finalDestination = destination
            ?? destinations[url]
            ?? destinations[authorizationKeyURL(for: url)]
            ?? defaultDestination(for: url)
        guard !fileExists(at: finalDestination) else {
            await markDownloaded(for: finalDestination)
            if let episodeActor = await makeEpisodeActor() {
                await episodeActor.markEpisodeAvailable(fileURL: url)
            }
            return nil
        }
        
        let item = await MainActor.run { DownloadItem(url: url) }
        downloads[url] = item
        destinations[url] = finalDestination
        
        let request: URLRequest
        do {
            request = try PodcastDownloadRequestBuilder.request(
                for: url,
                profile: resolvedProfile,
                resolver: accessResolver
            )
        } catch {
            downloads[url] = nil
            destinations[url] = nil
            await MainActor.run { item.errorMessage = error.localizedDescription }
            return item
        }
        if let resolvedProfile {
            profiles[url] = resolvedProfile
            destinations[url] = finalDestination
            persistProfiles()
        }
        var protectedRequest = request
        if let requestURL = request.url {
            let protectedURL: URL
            do {
                protectedURL = try PodcastNetworkPrivacyPolicy.wireURL(
                    for: requestURL,
                    purpose: .audio,
                    enabled: networkTrackingProtectionEnabled ?? PodcastNetworkPrivacyPolicy.isEnabled
                )
            } catch {
                downloads[url] = nil
                destinations[url] = nil
                await MainActor.run { item.errorMessage = error.localizedDescription }
                return item
            }
            protectedRequest.url = protectedURL
        }
        protectedRequest.allowsCellularAccess = allowsCellularAccess
        let task = session.downloadTask(with: protectedRequest)
        register(
            task,
            for: url,
            destination: finalDestination,
            sessionIdentifier: Self.backgroundSessionIdentifier
        )
        await MainActor.run { item.isDownloading = true }
        task.resume()
        
        // Notify the view model that a download has started
        await notifyViewModel(for: url)
        await MainActor.run {
            NotificationCenter.default.post(
                name: .episodeDownloadStarted,
                object: nil,
                userInfo: [EpisodeDownloadNotificationKey.episodeURL: url]
            )
        }
        
        return item
    }

    /// Starts an automatic transfer only when the background session actually
    /// accepts it. The call is idempotent for an episode URL and never resumes
    /// a user-paused transfer just because a playlist was reconciled.
    func scheduleAutomaticDownload(
        from url: URL,
        saveTo destination: URL? = nil,
        profile: PodcastAccessProfile? = nil,
        networkTrackingProtectionEnabled: Bool? = nil,
        allowsCellularAccess: Bool = true
    ) async -> DownloadSchedulingOutcome {
        if !hasReconnectedTasks { await restorePendingDownloads() }

                if let identifier = activeTaskIdentifiers[url] {
            return .alreadyScheduled
        }

        let finalDestination = destination
            ?? destinations[url]
            ?? destinations[authorizationKeyURL(for: url)]
            ?? defaultDestination(for: url)
        if fileExists(at: finalDestination) {
            await markDownloaded(for: finalDestination)
            return .alreadyAvailable
        }

        let item = await download(
            from: url,
            saveTo: destination,
            profile: profile,
            networkTrackingProtectionEnabled: networkTrackingProtectionEnabled,
            allowsCellularAccess: allowsCellularAccess
        )
        if let identifier = activeTaskIdentifiers[url] {
            return .scheduled(taskIdentifier: identifier)
        }
        if let item {
            let isPaused = await MainActor.run { item.isPaused }
            if isPaused {
                return .deferred(reason: "paused-by-user")
            }
            let reason = await MainActor.run {
                item.errorMessage ?? "task-not-registered"
            }
            return .failed(reason: reason)
        }
        return .alreadyAvailable
    }
    func notifyViewModel(for url: URL) async {
        if let item = downloads[url] {
            await MainActor.run {
                item.isDownloading = true
            }
        }
    }
    
    func cancelDownload(for url: URL) {
        urlToTask[url]?.cancel()
        if let identifier = activeTaskIdentifiers[url] {
            removeTaskAssociation(identifier, sessionIdentifier: taskSessionIdentifiers[url])
        }
        urlToTask[url] = nil
        activeTaskIdentifiers[url] = nil
        taskSessionIdentifiers[url] = nil
        downloads[url] = nil
        destinations[url] = nil
        resumeData[url] = nil
        profiles[url] = nil
        let authorizationKey = authorizationKeyURL(for: url)
        destinations[authorizationKey] = nil
        profiles[authorizationKey] = nil
        persistProfiles()
    }

    /// Cancels every background transfer before a full-library reset removes
    /// its destination files and download metadata.
    func cancelAllAndClear() async {
        isResettingAllData = true
        let currentTasks = await session.allTasks
        let legacyTasks = await legacySession.allTasks
        let tasks = currentTasks + legacyTasks
        tasks.forEach { $0.cancel() }
        let currentItems = Array(downloads.values)
        await MainActor.run {
            for item in currentItems {
                item.isDownloading = false
            }
        }
        urlToTask.removeAll()
        activeTaskIdentifiers.removeAll()
        downloads.removeAll()
        destinations.removeAll()
        resumeData.removeAll()
        profiles.removeAll()
        pausingTaskIdentifiers.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.authorizationKey)
        UserDefaults.standard.removeObject(forKey: Self.taskAssociationKey)
    }

    func finishFullReset() {
        isResettingAllData = false
    }
    
    func pauseDownload(for url: URL) async {
        guard let task = urlToTask[url] else { return }
        let sessionIdentifier = taskSessionIdentifiers[url] ?? Self.backgroundSessionIdentifier
        pausingTaskIdentifiers.insert(
            Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: task.taskIdentifier)
        )
        await withCheckedContinuation { continuation in
            task.cancel { data in
                Task {
                    await self.storeResumeData(
                        data,
                        for: url,
                        taskIdentifier: task.taskIdentifier,
                        sessionIdentifier: sessionIdentifier
                    )
                    continuation.resume()
                }
            }
        }
    }
    
    func resumeDownload(for url: URL, networkTrackingProtectionEnabled: Bool? = nil) async {
        let protectionEnabled = networkTrackingProtectionEnabled ?? PodcastNetworkPrivacyPolicy.isEnabled
        let profile = profiles[url] ?? profiles[authorizationKeyURL(for: url)]
        if profile != nil,
           (try? PodcastDownloadRequestBuilder.request(for: url, profile: profile, resolver: accessResolver)) == nil {
            // Never fall back to old resume data without rebuilding an
            // authorized request: resume data can contain stale auth headers.
            return
        }

        guard let item = downloads[url] else {
            _ = await download(
                from: url,
                networkTrackingProtectionEnabled: networkTrackingProtectionEnabled
            )
            return
        }

        let task: URLSessionDownloadTask
        if let profile,
           var request = try? PodcastDownloadRequestBuilder.request(
            for: url,
            profile: profile,
            resolver: accessResolver
           ) {
            // Resume data contains the old request headers. Rebuild the task
            // with the current Keychain credential after a re-authentication
            // so a rotated token/password is used safely.
            guard let requestURL = request.url,
                  let protectedURL = try? PodcastNetworkPrivacyPolicy.wireURL(
                    for: requestURL,
                    purpose: .audio,
                    enabled: protectionEnabled
                  ) else { return }
            request.url = protectedURL
            task = session.downloadTask(with: request)
        } else if protectionEnabled == false,
                  let data = resumeData.removeValue(forKey: url) {
            task = session.downloadTask(withResumeData: data)
        } else if var request = try? accessResolver.request(for: url, profile: nil) {
            // Some servers do not provide resume data. Continue with a fresh
            // request while retaining the existing observable progress item.
            guard let requestURL = request.url,
                  let protectedURL = try? PodcastNetworkPrivacyPolicy.wireURL(
                    for: requestURL,
                    purpose: .audio,
                    enabled: protectionEnabled
                  ) else { return }
            request.url = protectedURL
            task = session.downloadTask(with: request)
        } else {
            return
        }

        register(
            task,
            for: url,
            destination: destinations[url] ?? defaultDestination(for: url),
            sessionIdentifier: Self.backgroundSessionIdentifier
        )
        await MainActor.run {
            item.isPaused = false
            item.isDownloading = true
            item.isStalled = false
            item.errorMessage = nil
        }
        task.resume()
    }

    private func register(
        _ task: URLSessionDownloadTask,
        for episodeURL: URL,
        destination: URL,
        sessionIdentifier: String
    ) {
        urlToTask[episodeURL] = task
        activeTaskIdentifiers[episodeURL] = task.taskIdentifier
        taskSessionIdentifiers[episodeURL] = sessionIdentifier
        taskIdentity.register(
            episodeURL: episodeURL,
            taskIdentifier: task.taskIdentifier,
            sessionIdentifier: sessionIdentifier
        )
        persistedTaskAssociations[Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: task.taskIdentifier)] = .init(
            episodeURL: episodeURL,
            destination: destination,
            sessionIdentifier: sessionIdentifier
        )
        persistTaskAssociations()
        let key = Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: task.taskIdentifier)
        lastProgressAt[key] = .now
        startStallMonitor(for: task.taskIdentifier, sessionIdentifier: sessionIdentifier)
    }

    private func persistTaskAssociations() {
        guard let data = try? JSONEncoder().encode(persistedTaskAssociations) else { return }
        UserDefaults.standard.set(data, forKey: Self.taskAssociationKey)
    }

    private func removeTaskAssociation(_ identifier: Int, sessionIdentifier: String? = nil) {
        let sessionIdentifier = sessionIdentifier ?? Self.backgroundSessionIdentifier
        taskIdentity.remove(taskIdentifier: identifier, sessionIdentifier: sessionIdentifier)
        persistedTaskAssociations[Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: identifier)] = nil
        // Older versions persisted the task ID without a session prefix.
        persistedTaskAssociations[String(identifier)] = nil
        let key = Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: identifier)
        lastProgressAt[key] = nil
        stallMonitors.removeValue(forKey: key)?.cancel()
        persistTaskAssociations()
    }

    /// Reconnect background tasks after launch. The durable association is
    /// registered before `resume()`, so even early delegate callbacks can find
    /// the original episode and local destination.
    func restorePendingDownloads() async {
        guard isResettingAllData == false,
              DeleteAllDataService.hasPendingLocalReset == false else { return }
        guard !hasReconnectedTasks else { return }
        let sessions: [(String, URLSession)] = [
            (Self.backgroundSessionIdentifier, session),
            (Self.legacyBackgroundSessionIdentifier, legacySession)
        ]
        for (sessionIdentifier, backgroundSession) in sessions {
            let tasks = await backgroundSession.allTasks
            for task in tasks {
                guard let association = persistedTaskAssociations[
                    Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: task.taskIdentifier)
                ] ?? persistedTaskAssociations[String(task.taskIdentifier)],
                      let downloadTask = task as? URLSessionDownloadTask else { continue }
            let url = association.episodeURL
            urlToTask[url] = downloadTask
            activeTaskIdentifiers[url] = task.taskIdentifier
            taskSessionIdentifiers[url] = sessionIdentifier
            taskIdentity.register(
                episodeURL: url,
                taskIdentifier: task.taskIdentifier,
                sessionIdentifier: sessionIdentifier
            )
            let key = Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: task.taskIdentifier)
            destinations[url] = association.destination
            if downloads[url] == nil {
                let item = await MainActor.run { DownloadItem(url: url) }
                let isRunning = task.state == .running
                let isSuspended = task.state == .suspended
                await MainActor.run {
                    item.isDownloading = isRunning
                    item.isPaused = isSuspended
                }
                downloads[url] = item
            }
            lastProgressAt[key] = .now
            startStallMonitor(for: task.taskIdentifier, sessionIdentifier: sessionIdentifier)
            await MainActor.run {
                NotificationCenter.default.post(name: .episodeDownloadStarted, object: nil,
                    userInfo: [EpisodeDownloadNotificationKey.episodeURL: url])
            }
            }
        }
        // Do not prune missing tasks here. A background task can complete
        // immediately before `allTasks` returns, with its file callback still
        // queued. Its persisted destination must survive until that callback.
        hasReconnectedTasks = true
    }

    private func startStallMonitor(for identifier: Int, sessionIdentifier: String) {
        let key = Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: identifier)
        stallMonitors[key]?.cancel()
        stallMonitors[key] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                guard await self.checkForStalledDownload(
                    identifier,
                    sessionIdentifier: sessionIdentifier
                ) else { return }
            }
        }
    }

    private func checkForStalledDownload(
        _ identifier: Int,
        sessionIdentifier: String
    ) async -> Bool {
        let key = Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: identifier)
        guard let last = lastProgressAt[key],
              let url = taskIdentity.episodeURL(
                for: identifier,
                sessionIdentifier: sessionIdentifier
              ),
              isActiveTask(identifier, sessionIdentifier: sessionIdentifier, for: url) else { return false }
        if Date.now.timeIntervalSince(last) >= 90, let item = downloads[url] {
            await MainActor.run { item.isStalled = true }
        }
        return true
    }

    private func recordProgress(
        for identifier: Int,
        sessionIdentifier: String
    ) async -> DownloadItem? {
        guard let url = taskIdentity.episodeURL(
            for: identifier,
            sessionIdentifier: sessionIdentifier
        ),
              isActiveTask(identifier, sessionIdentifier: sessionIdentifier, for: url) else { return nil }
        lastProgressAt[Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: identifier)] = .now
        if let item = downloads[url] {
            await MainActor.run { item.isStalled = false }
            return item
        }
        return nil
    }

    private func persistProfiles() {
        let records = profiles.reduce(into: [String: PersistedAuthorization]()) { result, entry in
            guard let resourceURL = entry.value.resourceURL else { return }
            result[authorizationKeyURL(for: entry.key).absoluteString] = PersistedAuthorization(
                profileID: entry.value.id,
                kind: entry.value.kind,
                resourceURL: resourceURL,
                providerID: entry.value.providerID,
                destination: destinations[entry.key]
            )
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: Self.authorizationKey)
    }
    
    // MARK: - Helpers
    private func fileExists(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    private func markDownloaded(for url: URL) async {
        print("markDownloaded: \(url.path)")
        refreshDownloadedFiles()
     //   let episodeActor = await makeEpisodeActor()
     //   await episodeActor.markEpisodeAvailable(fileURL: url)
    }

    private func defaultDestination(for url: URL) -> URL {
        let documents = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return EpisodeDownloadDestination.fileURL(for: url, in: documents)
    }

    private func authorizationKeyURL(for url: URL) -> URL {
        PodcastDownloadAssociationKey.url(for: url)
    }

    func refreshDownloadedFiles() {
        downloadedFilesManagerReference?.manager?.refreshDownloadedFiles()
    }

    // MARK: - Delegate
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        Task {
            let sessionIdentifier = session.configuration.identifier ?? Self.backgroundSessionIdentifier
            if let item = await DownloadManager.shared.recordProgress(
                for: downloadTask.taskIdentifier,
                sessionIdentifier: sessionIdentifier
            ) {
                await MainActor.run {
                    item.update(bytesWritten: totalBytesWritten, totalBytes: totalBytesExpectedToWrite)
                }
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode
        let sessionIdentifier = session.configuration.identifier ?? Self.backgroundSessionIdentifier
        if let statusCode, !(200..<300).contains(statusCode) {
            Task {
                guard let url = await DownloadManager.shared.episodeURL(
                    for: downloadTask.taskIdentifier,
                    sessionIdentifier: sessionIdentifier
                ) else { return }
                await DownloadManager.shared.handleCompletion(
                    for: url,
                    taskIdentifier: downloadTask.taskIdentifier,
                    sessionIdentifier: sessionIdentifier,
                    statusCode: statusCode,
                    error: URLError(.badServerResponse)
                )
            }
            return
        }

        let tempCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(location.pathExtension)

        do {
            try FileManager.default.copyItem(at: location, to: tempCopy)
        } catch {
            Task {
                guard let url = await DownloadManager.shared.episodeURL(
                    for: downloadTask.taskIdentifier,
                    sessionIdentifier: sessionIdentifier
                ) else { return }
                await DownloadManager.shared.failFinalization(
                    for: url,
                    taskIdentifier: downloadTask.taskIdentifier,
                    sessionIdentifier: sessionIdentifier,
                    error: error,
                    stage: "temporaryCopy"
                )
            }
            return
        }

        
        
        Task {
            guard let url = await DownloadManager.shared.episodeURL(
                for: downloadTask.taskIdentifier,
                sessionIdentifier: sessionIdentifier
            ) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            guard await DownloadManager.shared.isActiveTask(
                downloadTask.taskIdentifier,
                sessionIdentifier: sessionIdentifier,
                for: url
            ),
                  let destination = await DownloadManager.shared.getDestination(for: url) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            var storageError: Error?
            var didInstall = false
            do {
                didInstall = try await DownloadManager.shared.installDownloadFile(
                    from: tempCopy,
                    to: destination,
                    for: url,
                    taskIdentifier: downloadTask.taskIdentifier,
                    sessionIdentifier: sessionIdentifier
                )
            } catch {
                storageError = error
            }

            guard didInstall else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            try? FileManager.default.removeItem(at: tempCopy)

            if let storageError {
                await DownloadManager.shared.failFinalization(
                    for: url,
                    taskIdentifier: downloadTask.taskIdentifier,
                    sessionIdentifier: sessionIdentifier,
                    error: storageError,
                    stage: "destinationInstall"
                )
                return
            }

            // Disk availability is authoritative. Do not keep the progress UI
            // waiting for chapter extraction or SwiftData metadata updates.
            await markDownloaded(for: destination)
            if let item = await DownloadManager.shared.getItem(
                for: url,
                taskIdentifier: downloadTask.taskIdentifier
            ) {
                await MainActor.run {
                    item.isDownloading = false
                    item.isPaused = false
                    item.isFinished = true
                }
            }
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .episodeDownloadFinished,
                    object: nil,
                    userInfo: [EpisodeDownloadNotificationKey.episodeURL: url]
                )
            }
            await DownloadManager.shared.cleanUp(
                url: url,
                taskIdentifier: downloadTask.taskIdentifier,
                sessionIdentifier: sessionIdentifier
            )

            if let episodeActor = await DownloadManager.shared.makeEpisodeActor() {
                await episodeActor.markEpisodeAvailable(fileURL: url)
                if DownloadInboxCompletionPolicy.removesInboxMembership {
                    await episodeActor.removeFromInbox(url)
                }
            }
#if canImport(UIKit)
            await AppDelegate.enqueuePublisherTranscriptSynchronization(for: url)
#endif
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        let sessionIdentifier = session.configuration.identifier ?? Self.backgroundSessionIdentifier

        Task {
            guard let url = await DownloadManager.shared.episodeURL(
                for: task.taskIdentifier,
                sessionIdentifier: sessionIdentifier
            ) else { return }
            await DownloadManager.shared.handleCompletion(
                for: url,
                taskIdentifier: task.taskIdentifier,
                sessionIdentifier: sessionIdentifier,
                statusCode: statusCode,
                error: error
            )
        }
    }

    private func handleCompletion(
        for url: URL,
        taskIdentifier: Int,
        sessionIdentifier: String,
        statusCode: Int?,
        error: (any Error)?
    ) async {
        guard activeTaskIdentifiers[url] == taskIdentifier,
              taskSessionIdentifiers[url] == sessionIdentifier else { return }
        // A successful download's file callback owns finalization and cleanup.
        // URLSession may report completion before the actor task that moves the
        // temporary file has run, so cleaning up here loses its destination.
        if error == nil { return }
        let taskKey = Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: taskIdentifier)
        if pausingTaskIdentifiers.contains(taskKey) {
            pausingTaskIdentifiers.remove(taskKey)
            return
        }
        if PodcastDownloadCompletionPolicy.preservesAuthorization(for: statusCode) {
            removeTaskAssociation(taskIdentifier, sessionIdentifier: sessionIdentifier)
            urlToTask[url] = nil
            activeTaskIdentifiers[url] = nil
            taskSessionIdentifiers[url] = nil
            if let item = downloads[url] {
                await MainActor.run {
                    item.isDownloading = false
                    item.isPaused = false
                    item.errorMessage = String(localized: "The podcast server requires authorization (HTTP \(statusCode ?? 401)). Sign in again, then retry.")
                }
            }
            downloads[url] = nil
            // Keep profiles and destinations persisted. An explicit
            // resumeDownload(for:) will resolve the current credential and
            // rebuild the request rather than reuse stale resume headers.
            persistProfiles()
            print("Protected download paused for re-authentication: \(url.redactedPodcastURLString)")
            return
        }

        if let item = downloads[url] {
            await MainActor.run {
                item.isDownloading = false
                item.isPaused = false
                item.errorMessage = statusCode.map { String(localized: "The podcast server returned HTTP \($0).") }
                    ?? error?.localizedDescription ?? String(localized: "The download stopped unexpectedly.")
            }
        }
        await cleanUp(
            url: url,
            taskIdentifier: taskIdentifier,
            sessionIdentifier: sessionIdentifier
        )
        if let error {
            print("Download failed for \(url.redactedPodcastURLString): \(error.localizedDescription)")
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
#if canImport(UIKit)
            let identifier = session.configuration.identifier ?? Self.backgroundSessionIdentifier
            CrashBreadcrumbs.shared.record(
                "background_urlsession_finish_events",
                details: "category=\(Self.backgroundSessionCategory(for: identifier)),application_state=\(UIApplication.shared.applicationState == .background ? "background" : "foreground"),suspendable=true"
            )
            BackgroundSessionCompletionCoordinator.shared.complete(
                identifier: identifier,
                reason: "urlsession_did_finish_events"
            )
#endif
        }
    }

    // MARK: - Internal lookups
    private func episodeURL(for taskIdentifier: Int, sessionIdentifier: String) -> URL? {
        taskIdentity.episodeURL(for: taskIdentifier, sessionIdentifier: sessionIdentifier)
    }
    func getItem(for url: URL) -> DownloadItem? { downloads[url] }
    /// One snapshot for the shared row presentation store (#498).
    func currentItems() -> [DownloadItem] { Array(downloads.values) }
    private func getItem(for url: URL, taskIdentifier: Int) -> DownloadItem? {
        guard activeTaskIdentifiers[url] == taskIdentifier else { return nil }
        return downloads[url]
    }
    private func isActiveTask(
        _ taskIdentifier: Int,
        sessionIdentifier: String,
        for url: URL
    ) -> Bool {
        activeTaskIdentifiers[url] == taskIdentifier
            && taskSessionIdentifiers[url] == sessionIdentifier
    }
    private func getDestination(for url: URL) -> URL? {
        destinations[url] ?? destinations[authorizationKeyURL(for: url)]
    }

    private func installDownloadFile(
        from temporaryURL: URL,
        to destination: URL,
        for url: URL,
        taskIdentifier: Int,
        sessionIdentifier: String
    ) throws -> Bool {
        guard isResettingAllData == false,
              isActiveTask(taskIdentifier, sessionIdentifier: sessionIdentifier, for: url) else { return false }
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            if attributes[.type] as? FileAttributeType == .typeRegular,
               (attributes[.size] as? NSNumber)?.int64Value == 0 {
                try FileManager.default.removeItem(at: destination)
            }
        }
        if FileManager.default.fileExists(atPath: destination.path) == false {
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
        }
        return true
    }

    private func failFinalization(
        for url: URL,
        taskIdentifier: Int,
        sessionIdentifier: String,
        error: Error,
        stage: String
    ) async {
        guard isActiveTask(taskIdentifier, sessionIdentifier: sessionIdentifier, for: url) else { return }
        let fileError = error as NSError
        let underlying = fileError.userInfo[NSUnderlyingErrorKey] as? NSError
        let isOutOfSpace = (fileError.domain == NSCocoaErrorDomain
            && fileError.code == NSFileWriteOutOfSpaceError)
            || (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == 28)
        let message = isOutOfSpace
            ? String(localized: "Not enough storage to save this episode. Free some space and retry.")
            : String(localized: "The downloaded file could not be saved. Check available storage and retry.")
        if let item = downloads[url] {
            await MainActor.run {
                item.isDownloading = false
                item.isPaused = false
                item.errorMessage = message
            }
        }
        // Avoid file paths and private podcast URLs in diagnostics.
        print("Download finalization failed for \(url.redactedPodcastURLString): stage=\(stage) domain=\(fileError.domain) code=\(fileError.code) underlyingDomain=\(underlying?.domain ?? "none") underlyingCode=\(underlying?.code ?? 0)")
        await cleanUp(
            url: url,
            taskIdentifier: taskIdentifier,
            sessionIdentifier: sessionIdentifier
        )
    }

    private func cleanUp(
        url: URL,
        taskIdentifier: Int? = nil,
        sessionIdentifier: String? = nil
    ) async {
        if let taskIdentifier,
           isActiveTask(
               taskIdentifier,
               sessionIdentifier: sessionIdentifier ?? taskSessionIdentifiers[url] ?? Self.backgroundSessionIdentifier,
               for: url
           ) == false { return }
        if let identifier = activeTaskIdentifiers[url] {
            removeTaskAssociation(
                identifier,
                sessionIdentifier: sessionIdentifier ?? taskSessionIdentifiers[url]
            )
        }
        downloads.removeValue(forKey: url)
        urlToTask.removeValue(forKey: url)
        if let active = activeTaskIdentifiers[url], taskIdentifier == nil || active == taskIdentifier {
            activeTaskIdentifiers[url] = nil
        }
        taskSessionIdentifiers[url] = nil
        destinations.removeValue(forKey: url)
        resumeData.removeValue(forKey: url)
        profiles.removeValue(forKey: url)
        profiles.removeValue(forKey: authorizationKeyURL(for: url))
        persistProfiles()
    }

    private func storeResumeData(
        _ data: Data?,
        for url: URL,
        taskIdentifier: Int,
        sessionIdentifier: String
    ) async {
        guard isActiveTask(taskIdentifier, sessionIdentifier: sessionIdentifier, for: url) else { return }
        removeTaskAssociation(taskIdentifier, sessionIdentifier: sessionIdentifier)
        if let data { resumeData[url] = data }
        urlToTask[url] = nil
        activeTaskIdentifiers[url] = nil
        taskSessionIdentifiers[url] = nil
        pausingTaskIdentifiers.remove(
            Self.taskKey(sessionIdentifier: sessionIdentifier, taskIdentifier: taskIdentifier)
        )
        if let item = downloads[url] {
            await MainActor.run {
                item.isDownloading = false
                item.isPaused = true
            }
        }
    }

    private static func taskKey(sessionIdentifier: String, taskIdentifier: Int) -> String {
        sessionIdentifier + "|" + String(taskIdentifier)
    }

    private static func taskIdentifier(from key: String) -> Int? {
        if let separator = key.lastIndex(of: "|") {
            return Int(key[key.index(after: separator)...])
        }
        return Int(key)
    }
}
