import Foundation
import Observation
import SwiftData

/// Owns the optional gpodder.net integration for the UI. Everything is
/// opt-in; with no account configured every entry point is a cheap no-op.
@MainActor
@Observable
final class GPodderSyncService {
    static let shared = GPodderSyncService()

    static let defaultServer = "https://gpodder.net"
    static let foregroundThrottle: Duration = .seconds(15 * 60)

    private(set) var state: GPodderSyncState
    private(set) var isWorking = false
    /// Quiet, user-facing status; never a raw server error.
    private(set) var statusMessage: String?
    private(set) var mergePlan: GPodderMergePlan?

    @ObservationIgnored private let stateFile: GPodderStateFile
    @ObservationIgnored private let passwords: any GPodderPasswordStore
    @ObservationIgnored private var currentTask: Task<Void, Never>?
    @ObservationIgnored private var lastAutomaticAttempt: ContinuousClock.Instant?

    init(
        stateFile: GPodderStateFile = .standard,
        passwords: (any GPodderPasswordStore)? = nil
    ) {
        self.stateFile = stateFile
        #if canImport(Security)
        self.passwords = passwords ?? KeychainGPodderPasswordStore.shared
        #else
        self.passwords = passwords ?? InMemoryGPodderPasswordStore()
        #endif
        self.state = stateFile.load()
        self.statusMessage = state.lastErrorCategory.map(Self.message(forCategory:))
    }

    var isConnected: Bool { state.account != nil }
    var needsInitialReview: Bool { isConnected && state.syncSubscriptions && state.initialMergeCompleted == false }
    var pendingCount: Int { state.outbox.count }

    // MARK: Account

    func connect(server: String, username: String, password: String) async -> Bool {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedUser.isEmpty == false, password.isEmpty == false else {
            statusMessage = String(localized: "Enter your username and password.")
            return false
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let serverURL = try GPodderOrigin.validatedServerURL(from: server)
            let account = GPodderAccount(
                serverURL: serverURL,
                username: trimmedUser,
                deviceID: GPodderDeviceIdentity.deviceID()
            )
            let client = try GPodderClient(serverURL: serverURL, username: trimmedUser, password: password)
            // Registering the device also verifies the credentials on servers
            // that do not offer the session login endpoint.
            try await client.registerDevice(
                id: account.deviceID,
                caption: "Up Next",
                type: GPodderDeviceIdentity.deviceType
            )
            try passwords.save(password: password, for: account)
            if let previous = state.account, previous != account {
                try? passwords.removePassword(for: previous)
            }
            // A different account never inherits another account's cursors
            // or pending uploads.
            if state.account != account {
                state.resetAccountData()
            }
            state.account = account
            state.lastErrorCategory = nil
            try stateFile.save(state)
            statusMessage = nil
            if state.syncSubscriptions {
                await prepareInitialMerge()
            }
            return true
        } catch let error as GPodderError {
            statusMessage = error.userMessage
        } catch is CancellationError {
            statusMessage = nil
        } catch {
            statusMessage = GPodderError.invalidResponse.userMessage
        }
        return false
    }

    /// Removes the password, cursors and pending uploads. Never touches the
    /// library.
    func disconnect() {
        let runningTask = currentTask
        runningTask?.cancel()
        currentTask = nil
        if let runningTask {
            Task { [weak self] in
                await runningTask.value
                // A pass that was mid-write must not bring the account back.
                if self?.state.account == nil { self?.stateFile.delete() }
            }
        }
        if let account = state.account {
            try? passwords.removePassword(for: account)
        }
        state.resetAccountData()
        stateFile.delete()
        mergePlan = nil
        statusMessage = nil
    }

    func setSyncSubscriptions(_ enabled: Bool) {
        state.syncSubscriptions = enabled
        try? stateFile.save(state)
        if enabled, isConnected, state.initialMergeCompleted == false {
            Task { await prepareInitialMerge() }
        }
    }

    func setSyncPlayback(_ enabled: Bool) {
        state.syncPlayback = enabled
        if enabled == false {
            // Re-enabling starts from that moment instead of backfilling.
            state.playbackWatermark = nil
            state.outbox = []
        }
        try? stateFile.save(state)
    }

    // MARK: First connection

    func prepareInitialMerge() async {
        guard let engine = makeEngine() else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            mergePlan = try await engine.prepareInitialMerge()
            statusMessage = nil
        } catch {
            handle(error, engine: engine)
        }
    }

    func confirmInitialMerge() async {
        guard let plan = mergePlan, let engine = makeEngine() else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await engine.applyInitialMerge(plan)
            mergePlan = nil
            await refreshState(from: engine)
            statusMessage = nil
        } catch {
            handle(error, engine: engine)
        }
    }

    func cancelInitialMerge() {
        mergePlan = nil
    }

    // MARK: Sync

    func syncNow() {
        guard isConnected, currentTask == nil else { return }
        currentTask = Task { [weak self] in
            await self?.runSync()
            self?.currentTask = nil
        }
    }

    /// Hook for the app's scene-phase `.active` transition. Throttled, delayed
    /// off the launch path, and a no-op when no account is configured.
    func appDidBecomeActive() {
        guard isConnected, currentTask == nil else { return }
        let clock = ContinuousClock()
        if let last = lastAutomaticAttempt, clock.now - last < Self.foregroundThrottle { return }
        lastAutomaticAttempt = clock.now
        currentTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard Task.isCancelled == false else { return }
            await self?.runSync()
            self?.currentTask = nil
        }
    }

    private func runSync() async {
        guard let engine = makeEngine() else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            if state.syncSubscriptions, state.initialMergeCompleted {
                try await engine.syncSubscriptions()
            }
            if state.syncPlayback {
                try await engine.syncPlayback()
            }
            try await engine.recordSuccess()
            await refreshState(from: engine)
            statusMessage = needsInitialReview
                ? String(localized: "Review the first subscription merge to start syncing subscriptions.")
                : nil
        } catch {
            handle(error, engine: engine)
        }
    }

    func resolveRemoteRemoval(feedKey: String, removeLocally: Bool) async {
        guard let engine = makeEngine() else { return }
        do {
            try await engine.resolveRemoteRemoval(feedKey: feedKey, removeLocally: removeLocally)
            await refreshState(from: engine)
        } catch {
            handle(error, engine: engine)
        }
    }

    // MARK: Helpers

    private func makeEngine() -> GPodderSyncEngine? {
        guard let account = state.account else { return nil }
        guard let container = ModelContainerManager.shared.preparedContainer else { return nil }
        let password: String?
        do {
            password = try passwords.password(for: account)
        } catch {
            statusMessage = GPodderError.keychain.userMessage
            return nil
        }
        guard let password,
              let client = try? GPodderClient(
                  serverURL: account.serverURL,
                  username: account.username,
                  password: password
              ) else {
            statusMessage = GPodderError.unauthorized.userMessage
            return nil
        }
        return GPodderSyncEngine(
            client: client,
            library: { GPodderSwiftDataLibrary(modelContainer: container) },
            stateFile: stateFile,
            deviceID: account.deviceID
        )
    }

    private func refreshState(from engine: GPodderSyncEngine) async {
        guard state.account != nil else {
            // Disconnected while the engine was running.
            stateFile.delete()
            return
        }
        // The engine wrote the file; keep the UI's toggles authoritative.
        let subscriptions = state.syncSubscriptions
        let playback = state.syncPlayback
        var updated = await engine.state
        updated.syncSubscriptions = subscriptions
        updated.syncPlayback = playback
        state = updated
        try? stateFile.save(state)
    }

    private func handle(_ error: any Error, engine: GPodderSyncEngine) {
        if error is CancellationError { return }
        let gpodderError = (error as? GPodderError) ?? .invalidResponse
        Task {
            await engine.recordFailure(gpodderError.category)
            await refreshState(from: engine)
        }
        statusMessage = gpodderError.userMessage
    }

    private static func message(forCategory category: String) -> String {
        switch category {
        case "unauthorized": GPodderError.unauthorized.userMessage
        case "rate_limited": GPodderError.rateLimited.userMessage
        case "offline": GPodderError.offline.userMessage
        case "keychain": GPodderError.keychain.userMessage
        default: GPodderError.server(0).userMessage
        }
    }
}
