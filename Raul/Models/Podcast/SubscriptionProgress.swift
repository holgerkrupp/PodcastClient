//
//  SubscriptionProgress.swift
//  Raul
//
//  Created by Codex on 25.03.26.
//

import Foundation
import Observation

struct SubscriptionProgressUpdate: Sendable {
    let fractionCompleted: Double
    let message: String

    init(_ fractionCompleted: Double, _ message: String) {
        self.fractionCompleted = min(max(fractionCompleted, 0), 1)
        self.message = message
    }
}

typealias SubscriptionProgressHandler = @Sendable (SubscriptionProgressUpdate) async -> Void

/// The running subscription import, for screens other than the import page,
/// which may be closed before the import has finished.
@Observable
@MainActor
final class SubscriptionImportStatus {
    static let shared = SubscriptionImportStatus()

    private(set) var current: SubscriptionProgressUpdate?

    func update(_ update: SubscriptionProgressUpdate?) {
        current = update
    }
}
