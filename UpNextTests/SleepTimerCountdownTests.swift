import XCTest
@testable import UpNext

final class SleepTimerCountdownTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testPausingHoldsTheTimeLeft() {
        var countdown = SleepTimerCountdown(duration: 600, isPlaying: true, now: start)
        countdown.hold(now: start.addingTimeInterval(200))
        XCTAssertNil(countdown.endDate)
        XCTAssertEqual(countdown.remaining(now: start.addingTimeInterval(5_000)), 400)

        countdown.resume(now: start.addingTimeInterval(5_000))
        XCTAssertEqual(countdown.endDate, start.addingTimeInterval(5_400))
        XCTAssertEqual(countdown.remaining(now: start.addingTimeInterval(5_100)), 300)
    }

    func testTimerSetWhilePausedWaitsForPlayback() {
        var countdown = SleepTimerCountdown(duration: 600, isPlaying: false, now: start)
        XCTAssertTrue(countdown.isActive)
        XCTAssertEqual(countdown.remaining(now: start.addingTimeInterval(9_000)), 600)
        countdown.resume(now: start.addingTimeInterval(9_000))
        XCTAssertEqual(countdown.endDate, start.addingTimeInterval(9_600))
    }

    func testFinishedCountdownIsNotHeld() {
        var countdown = SleepTimerCountdown(duration: 600, isPlaying: true, now: start)
        countdown.hold(now: start.addingTimeInterval(601))
        XCTAssertTrue(countdown.isActive)
        XCTAssertNil(countdown.remaining(now: start.addingTimeInterval(601)))
    }

    func testPendingRestartSurvivesRelaunch() throws {
        let name = "SleepTimerCountdownTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertNil(SleepTimerPendingRestart.load(from: defaults))
        for restart in [SleepTimerPendingRestart.duration(1_800), .episode, .chapter] {
            SleepTimerPendingRestart.save(restart, to: defaults)
            XCTAssertEqual(SleepTimerPendingRestart.load(from: defaults), restart)
        }
        SleepTimerPendingRestart.save(nil, to: defaults)
        XCTAssertNil(SleepTimerPendingRestart.load(from: defaults))
    }
}
