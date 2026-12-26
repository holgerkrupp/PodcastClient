#if DEBUG
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Where the time went in this device's first restore from iCloud.
struct RestoreTimingsView: View {
    private let store = LibraryRestoreTimingStore.shared

    var body: some View {
        List {
            if let timeline = store.timeline {
                Section {
                    LabeledContent(
                        "Started", value: timeline.startedAt.formatted(date: .abbreviated, time: .standard)
                    )
                    LabeledContent("App launches", value: "\(timeline.launches)")
                }

                Section {
                    ForEach(timeline.entries) { entry in
                        LabeledContent {
                            VStack(alignment: .trailing) {
                                Text(LibraryRestoreTimeline.format(entry.elapsed))
                                Text(verbatim: "+" + LibraryRestoreTimeline.format(entry.step))
                                    .font(.caption)
                            }
                            .monospacedDigit()
                        } label: {
                            Text(verbatim: entry.milestone.rawValue)
                        }
                    }
                    ForEach(timeline.missing, id: \.self) { milestone in
                        LabeledContent {
                            Text(verbatim: "–")
                        } label: {
                            Text(verbatim: milestone.rawValue).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Timeline")
                } footer: {
                    Text("Time since the restore started, and since the step before it. Includes time the app was closed or in the background.")
                }

                Section {
                    ForEach(LibraryRestoreTimings.Step.allCases, id: \.self) { step in
                        if let total = timeline.total(of: step) {
                            VStack(alignment: .leading) {
                                Text(verbatim: step.rawValue)
                                Text(verbatim: LibraryRestoreTimeline.describe(total))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text("Work")
                } footer: {
                    Text("Added up over all runs. Requests and podcast feeds overlap, so these can exceed the time that passed.")
                }
            } else {
                ContentUnavailableView(
                    "No restore recorded",
                    systemImage: "stopwatch",
                    description: Text("Timings are recorded the next time this app is installed fresh and restores from iCloud.")
                )
            }
        }
        .navigationTitle("Restore Timings")
        .platformInlineNavigationTitle()
        .toolbar {
            if let timeline = store.timeline {
                Button("Copy", systemImage: "doc.on.doc") {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = timeline.report
                    #else
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(timeline.report, forType: .string)
                    #endif
                }
            }
        }
    }
}
#endif
