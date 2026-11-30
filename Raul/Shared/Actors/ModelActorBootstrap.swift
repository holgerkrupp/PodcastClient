//
//  ModelActorBootstrap.swift
//  Raul
//
//  SwiftData's default model executor is selected when ModelContext is
//  created. Keep that construction off the main actor for model actors used
//  by playback and other latency-sensitive paths.
//

import Foundation

enum ModelActorBootstrap {
    private struct SetupResult<Value: Sendable>: Sendable {
        let value: Value
        let ranOnMainThread: Bool
    }

    /// Constructs a model actor and its ModelContext on a utility executor.
    /// The closure must only capture Sendable inputs and must not transfer a
    /// context-bound model into the caller.
    static func makeOffMain<Value: Sendable>(
        label: String,
        priority: TaskPriority = .utility,
        _ make: @escaping @Sendable () -> Value
    ) async -> Value {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let result = await Task.detached(priority: priority) {
            SetupResult(value: make(), ranOnMainThread: isMainThreadNow())
        }.value
        let elapsedMilliseconds = Int64(
            (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
        )
        AppDiagnostics.log(
            "model_actor_setup label=\(label) executor=utility main_thread=\(result.ranOnMainThread) duration_ms=\(elapsedMilliseconds)"
        )
        assertionFailureIfMainThread(result.ranOnMainThread, label: label)
        return result.value
    }

    private static func isMainThreadNow() -> Bool {
        Thread.isMainThread
    }

    private static func assertionFailureIfMainThread(_ ranOnMainThread: Bool, label: String) {
        assert(ranOnMainThread == false, "Model actor \(label) was created on the main thread")
    }
}
