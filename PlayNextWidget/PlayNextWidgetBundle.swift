import SwiftUI
import WidgetKit

@main
struct PlayNextWidgetBundle: WidgetBundle {
    var body: some Widget {
        PlayNextQueueWidget()
        UpNextNowPlayingWidget()
        UpNextSkipForwardWidget()
        UpNextSkipBackWidget()
        UpNextPlayPauseWidget()
    }
}
