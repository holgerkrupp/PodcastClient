import Foundation
import Observation


@Observable
class DownloadedFilesManager: @unchecked Sendable {
    static let shared = DownloadedFilesManager(
        folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    )

    private struct WeakObjectBox<Object: AnyObject>: @unchecked Sendable {
        weak var object: Object?
    }

    private static let managedDownloadPrefixLength = 64
    private static let managedDownloadHashCharacters = Set("0123456789abcdef")

    private let monitoredFolder: URL
    private var source: DispatchSourceFileSystemObject?
    private let queue = DispatchQueue(label: "DownloadedFilesMonitor") // serial
    private var refreshWorkItem: DispatchWorkItem?
    private var refreshInFlight = false
    private var lastRefreshDate = Date.distantPast
    private let minimumRefreshInterval: TimeInterval = 4.0

    private(set) var downloadedFiles: Set<URL> = []

    init(folder: URL) {
        self.monitoredFolder = folder
        ensureMonitoredFolderExists()
        scheduleRefresh(force: true)
        startMonitoring()
    }

    deinit {
        stopMonitoring()
    }

    func isDownloaded(_ fileName: String) -> Bool {
        let fileURL = monitoredFolder.appendingPathComponent(fileName).standardizedFileURL
        return downloadedFiles.contains(fileURL)
    }
    

    
    func isDownloaded(_ fileURL: URL?) -> Bool? {
        guard let fileURL else { return nil }
        return downloadedFiles.contains(fileURL.standardizedFileURL)
    }
     
     func deleteAllFiles() throws {
         if FileManager.default.fileExists(atPath: monitoredFolder.path) {
             try FileManager.default.removeItem(at: monitoredFolder)
         }
         try FileManager.default.createDirectory(
             at: monitoredFolder,
             withIntermediateDirectories: true
         )
         stopMonitoring()
         startMonitoring()
         scheduleRefresh(force: true)
     }
      
     func refreshDownloadedFiles() {
        scheduleRefresh(force: true)
    }

    private func scheduleRefresh(force: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            self.refreshWorkItem?.cancel()

            let now = Date()
            let elapsed = now.timeIntervalSince(self.lastRefreshDate)
            let requiredDelay: TimeInterval
            if force {
                requiredDelay = 0
            } else {
                requiredDelay = max(0, self.minimumRefreshInterval - elapsed)
            }

            let workItem = DispatchWorkItem { [weak self] in
                self?.performRefreshDownloadedFiles()
            }
            self.refreshWorkItem = workItem

            if requiredDelay > 0 {
                self.queue.asyncAfter(deadline: .now() + requiredDelay, execute: workItem)
            } else {
                self.queue.async(execute: workItem)
            }
        }
    }

    private func performRefreshDownloadedFiles() {
        guard !refreshInFlight else { return }
        refreshInFlight = true
        defer {
            refreshInFlight = false
            lastRefreshDate = Date()
        }

        let monitoredFolder = monitoredFolder
        ensureMonitoredFolderExists()
        let managerBox = WeakObjectBox(object: self)
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey]
        let fileManager = FileManager.default
        let allEntries = (try? fileManager.contentsOfDirectory(
            at: monitoredFolder,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        )) ?? []

        let updated = Set<URL>(allEntries.compactMap { url in
            guard Self.isManagedDownloadFile(url) else { return nil }
            guard let isRegularFile = try? url.resourceValues(forKeys: resourceKeys).isRegularFile,
                  isRegularFile == true else {
                return nil
            }
            return url.standardizedFileURL
        })

        Task { @MainActor in
            guard let manager = managerBox.object else { return }
            if manager.downloadedFiles != updated {
                manager.downloadedFiles = updated
            }
        }
    }

    private static func isManagedDownloadFile(_ url: URL) -> Bool {
        let fileName = url.lastPathComponent
        guard let separatorIndex = fileName.index(
            fileName.startIndex,
            offsetBy: managedDownloadPrefixLength,
            limitedBy: fileName.endIndex
        ),
        separatorIndex < fileName.endIndex,
        fileName[separatorIndex] == "_" else {
            return false
        }

        return fileName[..<separatorIndex].allSatisfy { managedDownloadHashCharacters.contains($0) }
    }

    private func startMonitoring() {
        ensureMonitoredFolderExists()
        let fd = open(monitoredFolder.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.rename, .delete],
            queue: queue
        )

        source.setEventHandler { [weak self]  in
            self?.scheduleRefresh(force: false)
        }

        source.setCancelHandler {
            close(fd)
        }

        self.source = source
        source.resume()
    }

    private func ensureMonitoredFolderExists() {
        try? FileManager.default.createDirectory(
            at: monitoredFolder,
            withIntermediateDirectories: true
        )
    }

    private func stopMonitoring() {
        source?.cancel()
        source = nil
    }
    
    private var pollTimer: Timer?

    func startPolling() {
        let managerBox = WeakObjectBox(object: self)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            managerBox.object?.refreshDownloadedFiles()
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func rescanDownloadedFiles() {
        refreshDownloadedFiles()
    }
}
