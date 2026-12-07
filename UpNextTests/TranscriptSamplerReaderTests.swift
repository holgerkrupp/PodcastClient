import AVFoundation
import XCTest
@testable import UpNext

/// The session reader (#541) must produce exactly what the old per-window
/// path produced, while opening the file once.
final class TranscriptSamplerReaderTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 30 seconds of a slowly gliding tone, so every window has distinct samples.
    private func makeFixture() throws -> URL {
        let url = directory.appendingPathComponent("fixture.wav")
        let rate = 22_050.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let frames = AVAudioFrameCount(rate * 30)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            let t = Double(index) / rate
            samples[index] = Float(0.3 * sin(2 * .pi * (200 + 10 * t) * t))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private func snippetFolders() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        return Set(names.filter { $0.hasPrefix("TranscriptSync-") })
    }

    func testSequentialAndSeekingWindowsMatchPerWindowPath() async throws {
        let url = try makeFixture()
        let reader = TranscriptAudioWindowReader(url: url)
        let duration = try await reader.duration()
        XCTAssertEqual(duration, 30, accuracy: 0.001)
        XCTAssertEqual(duration, try TranscriptAudioSampler.duration(of: url), accuracy: 0.000_001)

        // Adjacent windows, a backward jump, and a clamped final window.
        for center in [3.5, 10.5, 17.5, 3.5, 29.0] {
            let expected = try TranscriptAudioSampler.writeSnippet(from: url, centeredAt: center, duration: 7)
            defer { try? FileManager.default.removeItem(at: expected.url.deletingLastPathComponent()) }
            let actual = try await reader.writeSnippet(centeredAt: center, duration: 7)
            defer { try? FileManager.default.removeItem(at: actual.url.deletingLastPathComponent()) }
            XCTAssertEqual(actual.startTime, expected.startTime, "center \(center)")
            XCTAssertEqual(actual.duration, expected.duration, "center \(center)")
            XCTAssertEqual(try samples(of: actual.url), try samples(of: expected.url), "center \(center)")
        }

        let stats = await reader.stats
        XCTAssertEqual(stats.opens, 1)
        XCTAssertEqual(stats.windowsRead, 5)
        XCTAssertGreaterThanOrEqual(stats.seeks, 1, "the backward jump must seek")
        XCTAssertLessThan(stats.seeks, 5, "adjacent windows read on without seeking")
        XCTAssertEqual(stats.cancellations, 0)
    }

    func testCancelledSamplingDoesNoWorkAndLeavesNoTemporaryFiles() async throws {
        let url = try makeFixture()
        let reader = TranscriptAudioWindowReader(url: url)
        try await reader.open()
        let before = snippetFolders()

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.writeSnippet(centeredAt: 3.5, duration: 7)
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled window must not produce a snippet")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(snippetFolders().subtracting(before), [])
        let stats = await reader.stats
        XCTAssertEqual(stats.windowsRead, 0)
        XCTAssertEqual(stats.cancellations, 1)
        XCTAssertEqual(stats.opens, 1)
    }
}
