import Foundation

enum CarPlayEpisodeDurationFormatter {
    /// Playlist rows only receive stored Episode values. Live stream items are
    /// not episode-duration values, and missing/invalid durations stay hidden.
    static func string(for duration: TimeInterval?) -> String? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        return QueueProjectionFormatting.duration(duration)
    }
}

enum CarPlayEpisodeRowText {
    static func secondaryText(
        baseText: String?,
        duration: TimeInterval?,
        showsDuration: Bool
    ) -> String {
        let baseText = baseText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard showsDuration,
              let durationText = CarPlayEpisodeDurationFormatter.string(for: duration) else {
            return baseText
        }
        guard baseText.isEmpty == false else { return durationText }
        return "\(baseText) · \(durationText)"
    }
}
