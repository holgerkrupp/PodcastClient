import Foundation
import SwiftData
import SwiftUI

/// Scalar local state used by Feed Information. No SwiftData model or
/// relationship is carried across the actor boundary.
struct PodcastFeedInformationLocalMetadata: Sendable, Equatable {
    let title: String
    let artworkURL: URL?
    let publisherLastBuildDate: Date?
    let lastParsedFeedDate: Date?
    let lastCheckAttemptDate: Date?
    let lastSuccessfulCheckDate: Date?
    let lastFailureDate: Date?
    let lastFailureStatusCode: Int?
    let lastFailureMessage: String?
    let consecutiveFailureCount: Int
    let nextPredictedReleaseDate: Date?
    let nextPredictedRefreshStartDate: Date?
    let nextPredictedRefreshEndDate: Date?
    let predictionUpdatedAt: Date?
    var storedEndpoint: String? = nil
    var latestLocalEpisodeDate: Date? = nil
    var refreshOutcome: String? = nil
    var pendingImportSummary: String? = nil
}

/// Value-only sheet state. Prediction remains the existing
/// SubscriptionManager value so the sheet does not duplicate predictor logic.
struct PodcastFeedInformationSnapshot: Sendable, Equatable {
    let local: PodcastFeedInformationLocalMetadata
    let prediction: SubscriptionManager.PredictedReleaseInfo?
}

struct PodcastFeedInformationService: Sendable {
    let modelContainer: ModelContainer

    func snapshot(
        for podcastID: PersistentIdentifier,
        after now: Date = Date()
    ) async -> PodcastFeedInformationSnapshot? {
        // This is local-only work on model actors; opening the sheet never
        // starts a feed request or performs a main-context SwiftData read.
        let prediction = await SubscriptionManager(modelContainer: modelContainer)
            .predictedReleaseInfo(for: podcastID, after: now)
        let local = await PodcastModelActor(modelContainer: modelContainer)
            .feedInformationLocalMetadata(for: podcastID)
        guard let local else { return nil }
        return PodcastFeedInformationSnapshot(local: local, prediction: prediction)
    }
}

struct PodcastFeedInformationSheet: View {
    let podcastID: PersistentIdentifier
    let modelContainer: ModelContainer
    let refreshFeed: @MainActor () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: PodcastFeedInformationSnapshot?
    @State private var isLoading = true
    @State private var isRefreshing = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && snapshot == nil {
                    ProgressView("Loading feed information…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let snapshot {
                    informationContent(snapshot)
                } else {
                    ContentUnavailableView(
                        "Feed Information Unavailable",
                        systemImage: "info.circle",
                        description: Text(errorMessage ?? "This podcast is no longer available locally.")
                    )
                }
            }
            .navigationTitle("Feed Information")
#if os(iOS) || os(tvOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: podcastID) {
            await loadSnapshot()
        }
    }

    @ViewBuilder
    private func informationContent(_ snapshot: PodcastFeedInformationSnapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                FeedInformationHeader(
                    title: snapshot.local.title,
                    artworkURL: snapshot.local.artworkURL
                )

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                SectionCard(title: "Feed activity", systemImage: "antenna.radiowaves.left.and.right") {
                    if let endpoint = snapshot.local.storedEndpoint {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Stored endpoint")
                            Text(endpoint)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    FeedInformationDateRow(
                        title: "Latest local episode",
                        date: snapshot.local.latestLocalEpisodeDate,
                        placeholder: "No dated episode stored",
                        detail: "Before search, sort, and played or archived filters"
                    )
                    FeedInformationDateRow(
                        title: "Publisher update",
                        date: snapshot.local.publisherLastBuildDate,
                        placeholder: "Not provided",
                        detail: "Publisher-reported RSS lastBuildDate"
                    )
                    FeedInformationDateRow(
                        title: "Last parsed feed",
                        date: snapshot.local.lastParsedFeedDate,
                        placeholder: "Not parsed yet",
                        detail: "Last successful feed import"
                    )
                    FeedInformationDateRow(
                        title: "Last successful refresh",
                        date: snapshot.local.lastSuccessfulCheckDate,
                        placeholder: "No successful check yet",
                        detail: "Includes unchanged and HTTP 304 checks"
                    )
                    FeedInformationDateRow(
                        title: "Last attempted check",
                        date: snapshot.local.lastCheckAttemptDate,
                        placeholder: "No check recorded",
                        detail: nil
                    )
                    if let outcome = snapshot.local.refreshOutcome {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Refresh outcome")
                            Text(outcome)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let retry = snapshot.local.pendingImportSummary {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pending episode import")
                            Text(retry)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if snapshot.local.lastFailureDate != nil || snapshot.local.lastFailureMessage != nil {
                    SectionCard(title: "Last failed attempt", systemImage: "exclamationmark.triangle") {
                        FeedInformationDateRow(
                            title: "Failed at",
                            date: snapshot.local.lastFailureDate,
                            placeholder: "Not recorded",
                            detail: nil
                        )
                        if let statusCode = snapshot.local.lastFailureStatusCode {
                            LabeledContent("HTTP status", value: "\(statusCode)")
                        }
                        if let message = snapshot.local.lastFailureMessage, message.isEmpty == false {
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if snapshot.local.consecutiveFailureCount > 0 {
                            LabeledContent(
                                "Consecutive failures",
                                value: "\(snapshot.local.consecutiveFailureCount)"
                            )
                        }
                    }
                }

                SectionCard(title: "Release prediction", systemImage: "calendar.badge.clock") {
                    if let prediction = snapshot.prediction {
                        FeedInformationDateRow(
                            title: "Next predicted release",
                            date: prediction.releaseDate,
                            placeholder: "Unavailable",
                            detail: nil
                        )
                        LabeledContent("Release cadence", value: prediction.cadenceLabel)
                        LabeledContent(
                            "Prediction confidence",
                            value: confidenceLabel(for: prediction.reliability)
                        )
                        Text(
                            "\(prediction.reliability.accurateReleaseCount) of "
                                + "\(prediction.reliability.evaluatedReleaseCount) evaluated releases "
                                + "were within the prediction tolerance."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text("There is not enough consistent local release history to make a prediction.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    FeedInformationDateRow(
                        title: "Planned targeted refresh starts",
                        date: snapshot.prediction?.refreshWindow.refreshStart
                            ?? snapshot.local.nextPredictedRefreshStartDate,
                        placeholder: "Not eligible",
                        detail: nil
                    )
                    FeedInformationDateRow(
                        title: "Planned targeted refresh ends",
                        date: snapshot.prediction?.refreshWindow.refreshEnd
                            ?? snapshot.local.nextPredictedRefreshEndDate,
                        placeholder: "Not eligible",
                        detail: nil
                    )
                    LabeledContent(
                        "Targeted refresh eligibility",
                        value: snapshot.prediction?.targetedRefreshEligible == true
                            ? "Eligible"
                            : "Not eligible"
                    )
                    FeedInformationDateRow(
                        title: "Prediction updated",
                        date: snapshot.prediction?.predictionUpdatedAt
                            ?? snapshot.local.predictionUpdatedAt,
                        placeholder: "Not cached",
                        detail: nil
                    )
                }

                Button {
                    Task { await refresh() }
                } label: {
                    Label(
                        isRefreshing ? "Refreshing Feed…" : "Refresh Feed Now",
                        systemImage: isRefreshing ? "arrow.triangle.2.circlepath" : "arrow.clockwise"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRefreshing)
                .accessibilityHint("Uses the podcast's existing refresh flow and updates this information afterward")
            }
            .padding()
        }
        .refreshable {
            await refresh()
        }
    }

    private func confidenceLabel(for reliability: PodcastReleasePredictor.Reliability) -> String {
        switch reliability.status {
        case .highConfidence:
            return "High confidence"
        case .insufficientHistory:
            return "Insufficient history"
        case .lowAccuracy:
            return "Low historical accuracy"
        case .unstableCadence:
            return "Unstable cadence"
        case .unstableTimeOfDay:
            return "Unstable release time"
        case .missedRelease:
            return "Missed release"
        case .changedSchedule:
            return "Schedule changed"
        case .ambiguousTimeZone:
            return "Ambiguous time zone"
        }
    }

    @MainActor
    private func loadSnapshot() async {
        isLoading = true
        errorMessage = nil
        let loaded = await PodcastFeedInformationService(modelContainer: modelContainer)
            .snapshot(for: podcastID)
        guard Task.isCancelled == false else { return }
        snapshot = loaded
        if loaded == nil {
            errorMessage = "Feed information could not be read from the local library."
        }
        isLoading = false
    }

    @MainActor
    private func refresh() async {
        guard isRefreshing == false else { return }
        isRefreshing = true
        errorMessage = nil
        await refreshFeed()
        await loadSnapshot()
        isRefreshing = false
    }
}

private struct FeedInformationHeader: View {
    let title: String
    let artworkURL: URL?
    @State private var artwork: Image?

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let artwork {
                    artwork
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "music.mic")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 64, height: 64)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: artworkURL) {
            guard let artworkURL else {
                artwork = nil
                return
            }
            // Disk cache only: opening Feed Information must not start a feed
            // or artwork network request.
            let image = await ImageLoaderAndCache.loadPersistedUIImage(
                from: artworkURL,
                maxPixelSize: 128
            )
            guard Task.isCancelled == false else { return }
            artwork = image.map(Image.init(uiImage:))
        }
    }
}

private struct SectionCard<Content: View>: View {
    let title: String
    let systemImage: String
    let content: () -> Content

    init(
        title: String,
        systemImage: String,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct FeedInformationDateRow: View {
    let title: String
    let date: Date?
    let placeholder: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title) {
                if let date {
                    Text(date, format: .dateTime.year().month().day().hour().minute())
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                } else {
                    Text(placeholder)
                        .foregroundStyle(.secondary)
                }
            }
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
