import SwiftUI

/// Reads ordered placeholders for the initial library restore. Playlist
/// reconciliation runs independently of this view and its lifetime.
@MainActor
@Observable
final class PlaylistRestoreStatusModel {
    private var playlistSyncID: String?
    private var members: [PlaylistRestoreMember] = []

    func members(for playlistSyncID: String) -> [PlaylistRestoreMember] {
        self.playlistSyncID == playlistSyncID ? members : []
    }

    func refresh(playlistSyncID: String) async {
        let manager = ModelContainerManager.shared
        guard let library = manager.preparedContainer,
              let userState = manager.preparedUserStateContainer else { return }
        let current = await Task.detached(priority: .utility) {
            PlaylistRestoreFacts.read(
                playlistSyncID: playlistSyncID,
                library: library,
                userState: userState
            )
        }.value
        guard Task.isCancelled == false, current.readFailed == false else { return }
        if self.playlistSyncID != playlistSyncID { self.playlistSyncID = playlistSyncID }
        if members != current.members { members = current.members }
    }
}

struct PlaylistRestoreRefreshModifier: ViewModifier {
    let model: PlaylistRestoreStatusModel
    let playlistSyncID: String
    let isRestoring: Bool

    private struct Key: Equatable {
        let syncID: String
        let isRestoring: Bool
        let membershipRevision: Int
    }

    func body(content: Content) -> some View {
        content.task(id: Key(
            syncID: playlistSyncID,
            isRestoring: isRestoring,
            membershipRevision: isRestoring ? LibraryRestoreMonitor.shared.membershipRevision : 0
        )) {
            guard isRestoring else { return }
            await model.refresh(playlistSyncID: playlistSyncID)
        }
    }
}
