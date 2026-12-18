import SwiftData
import XCTest
@testable import UpNext

/// Guards the pattern every model actor uses to stay off the main thread.
/// With the default executor, a call from the main actor runs on it.
@ModelActor
private actor QueueExecutorProbe {
    private nonisolated let executorQueue = DispatchSerialQueue(label: "QueueExecutorProbe")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func saveAndReportMainThread() throws -> Bool {
        modelContext.insert(Marker(start: 0, title: "probe"))
        try modelContext.save()
        _ = try modelContext.fetch(FetchDescriptor<Marker>())
        return Thread.isMainThread
    }
}

final class ModelActorThreadingTests: XCTestCase {
    @MainActor
    func testQueueExecutorKeepsWorkOffTheMainThread() async throws {
        let storeURL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        let container = try ModelContainer(
            for: Marker.self,
            configurations: ModelConfiguration(url: storeURL, cloudKitDatabase: .none)
        )
        let probe = QueueExecutorProbe(modelContainer: container)

        let ranOnMain = try await probe.saveAndReportMainThread()

        XCTAssertFalse(ranOnMain)
    }
}
