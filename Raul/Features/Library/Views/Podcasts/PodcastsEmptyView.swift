//
//  InboxEmptyView.swift
//  Raul
//
//  Created by Holger Krupp on 18.05.25.
//

import SwiftUI

struct PodcastsEmptyView: View {
    var body: some View {
        if LibraryBootstrapMonitor.shared.phase.isRestoring {
            LibraryRestoringView(content: .library)
        } else if SubscriptionImportStatus.shared.current != nil {
            VStack {
                Text("Your podcasts are being added")
                    .font(.headline)
                SubscriptionImportStatusView()
            }
            .padding()
        } else {
            EmptyLibraryMessage()
        }
    }
}

/// Empty while no subscription import is running.
struct SubscriptionImportStatusView: View {
    var body: some View {
        if let status = SubscriptionImportStatus.shared.current {
            ProgressView(value: status.fractionCompleted) {
                Text(status.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct EmptyLibraryMessage: View {
    // Re-evaluates the empty state when the first iCloud import finishes.
    @ObservedObject private var storeMonitor = StoreCloudKitActivityMonitor.shared

    var body: some View {
        VStack{
            Text("Your Library is empty")
                .font(.headline)
            Divider()
            // Search sits in the tab bar or the sidebar depending on width.
            Text("You have not subscribed to any podcasts yet. Tap \(Image(systemName: "magnifyingglass")) to search and subscribe. You can import an OPML file, search the directory or browse for trending podcasts in different languages.")
            if ModelContainerManager.shared.isAwaitingInitialCloudImport {
                // Added to, not instead of, the text above: without an iCloud
                // account no import ever arrives (#443).
                Text("Subscriptions from your other devices appear here once iCloud has delivered them to this device.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
        .padding()
    }
}

#Preview {
    PodcastsEmptyView()
}
