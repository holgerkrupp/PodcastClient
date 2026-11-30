import Foundation
import XCTest
@testable import UpNext

final class CarPlayEpisodeDurationTests: XCTestCase {
    func testFormatterUsesSharedCompactDurationFormatting() {
        let duration: TimeInterval = 1 * 60 * 60 + 12 * 60

        XCTAssertEqual(
            CarPlayEpisodeDurationFormatter.string(for: duration),
            QueueProjectionFormatting.duration(duration)
        )
    }

    func testFormatterOmitsUnknownZeroInvalidAndNegativeDurations() {
        let invalidDurations: [TimeInterval?] = [nil, 0, -1, .infinity, .nan]
        for duration in invalidDurations {
            XCTAssertNil(CarPlayEpisodeDurationFormatter.string(for: duration))
        }
    }

    func testSecondaryTextPreservesExistingTextWhenDisabledOrUnavailable() {
        XCTAssertEqual(
            CarPlayEpisodeRowText.secondaryText(
                baseText: "The Podcast",
                duration: TimeInterval(42 * 60),
                showsDuration: false
            ),
            "The Podcast"
        )
        XCTAssertEqual(
            CarPlayEpisodeRowText.secondaryText(
                baseText: "The Podcast",
                duration: nil,
                showsDuration: true
            ),
            "The Podcast"
        )
    }

    func testSecondaryTextAppendsKnownDurationWithoutReplacingPodcastText() throws {
        let duration: TimeInterval = 42 * 60
        let durationText = try XCTUnwrap(CarPlayEpisodeDurationFormatter.string(for: duration))

        XCTAssertEqual(
            CarPlayEpisodeRowText.secondaryText(
                baseText: "The Podcast",
                duration: duration,
                showsDuration: true
            ),
            "The Podcast · \(durationText)"
        )
    }

    func testCarPlayEpisodeDurationPreferenceDefaultsOffAndPersists() {
        let suiteName = "CarPlayEpisodeDurationTests.\(UUID().uuidString)"
        let defaults = try! XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(UpNextVisualDesignPreference.showCarPlayEpisodeDuration(defaults: defaults))

        UpNextVisualDesignPreference.setShowCarPlayEpisodeDuration(
            true,
            defaults: defaults,
            notify: false
        )

        XCTAssertTrue(UpNextVisualDesignPreference.showCarPlayEpisodeDuration(defaults: defaults))
    }
}
