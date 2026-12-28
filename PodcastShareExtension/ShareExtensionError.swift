import Foundation

enum ShareExtensionError: LocalizedError {
    case missingExtensionContext
    case noURL
    case appGroupUnavailable
    case resetInProgress

    var errorDescription: String? {
        switch self {
        case .missingExtensionContext:
            return String(localized: "The shared item could not be accessed.")
        case .noURL:
            return String(localized: "No URL was shared.")
        case .appGroupUnavailable:
            return String(localized: "The shared episode could not be saved.")
        case .resetInProgress:
            return String(localized: "Up Next is clearing its data. Try sharing this item again after the reset finishes.")
        }
    }
}
