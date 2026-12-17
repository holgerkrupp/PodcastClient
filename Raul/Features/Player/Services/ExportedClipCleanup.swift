import Foundation

/// Removes video clips the clip exporter left in the temporary directory.
///
/// A clip has to outlive the share sheet, because the receiving app may still be
/// reading it, so it is deleted by age rather than on dismissal. iOS does not
/// empty `tmp` on any dependable schedule.
enum ExportedClipCleanup {
    static let maximumAge: TimeInterval = 24 * 60 * 60

    @discardableResult
    static func removeStaleClips(
        in directory: URL = FileManager.default.temporaryDirectory,
        now: Date = .now
    ) -> Int {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        ) else { return 0 }

        var removed = 0
        for file in files {
            // `AudioClipExporter` names its output `<UUID>.mp4`.
            guard file.pathExtension == "mp4",
                  UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > maximumAge,
                  (try? FileManager.default.removeItem(at: file)) != nil else { continue }
            removed += 1
        }
        return removed
    }
}
