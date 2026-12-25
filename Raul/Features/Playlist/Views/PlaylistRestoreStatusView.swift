import SwiftUI

/// Reads ordered placeholders while restored membership resolves. Playlist
/// reconciliation runs independently of this view and its lifetime.
@MainActor
@Observable
final class PlaylistRestoreStatusModel {
    private var playlistSyncID: String?
    private var members: [PlaylistRestoreMember] = []

    func members(for playlistSyncID: String) -> [PlaylistRestoreMember] {
        LibraryBootstrapMonitor.shared.displayedMembers(
            self.playlistSyncID == playlistSyncID ? members : [],
            playlistSyncID: playlistSyncID
        )
    }

    func hasCheckedMembers(for playlistSyncID: String) -> Bool {
        self.playlistSyncID == playlistSyncID
    }

    func refresh(playlistSyncID: String) async {
        let manager = ModelContainerManager.shared
        guard let library = manager.preparedContainer,
              let userState = manager.preparedUserStateContainer else {
            recordUnavailableMembers(for: playlistSyncID)
            return
        }
        let current = await Task.detached(priority: .utility) {
            PlaylistRestoreFacts.read(
                playlistSyncID: playlistSyncID,
                library: library,
                userState: userState
            )
        }.value
        guard Task.isCancelled == false else { return }
        guard current.readFailed == false else {
            recordUnavailableMembers(for: playlistSyncID)
            return
        }
        if self.playlistSyncID != playlistSyncID { self.playlistSyncID = playlistSyncID }
        if members != current.members { members = current.members }
    }

    private func recordUnavailableMembers(for playlistSyncID: String) {
        guard self.playlistSyncID != playlistSyncID else { return }
        members = []
        self.playlistSyncID = playlistSyncID
    }
}

struct PlaylistRestoreRefreshModifier: ViewModifier {
    let model: PlaylistRestoreStatusModel
    let playlistSyncID: String
    let readsSavedMembers: Bool

    private struct Key: Equatable {
        let syncID: String
        let readsSavedMembers: Bool
        let membershipRevision: Int
    }

    func body(content: Content) -> some View {
        content.task(id: Key(
            syncID: playlistSyncID,
            readsSavedMembers: readsSavedMembers,
            membershipRevision: readsSavedMembers ? LibraryRestoreMonitor.shared.membershipRevision : 0
        )) {
            guard readsSavedMembers else { return }
            await model.refresh(playlistSyncID: playlistSyncID)
        }
    }
}
