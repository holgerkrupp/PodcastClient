import SwiftUI

/// The library as a cover grid on Mac and iPad.
struct PodcastGrid<Destination: View, Actions: View>: View {
    let podcasts: [Podcast]
    @ViewBuilder let destination: (Podcast) -> Destination
    @ViewBuilder let actions: (Podcast) -> Actions

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 20, alignment: .top)],
                alignment: .leading,
                spacing: 22
            ) {
                ForEach(podcasts, id: \.persistentModelID) { podcast in
                    NavigationLink {
                        destination(podcast)
                    } label: {
                        PodcastGridCell(podcast: podcast)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { actions(podcast) }
                    .accessibilityHint("Opens this podcast details screen")
                }
            }
            .padding(20)
        }
    }
}

private struct PodcastGridCell: View {
    /// Snapshot of the row fields; deleting a podcast must not be read through
    /// a cell that is still on screen.
    private let presentation: PodcastRowPresentation
    @State private var isHovering = false

    init(podcast: Podcast) {
        presentation = PodcastRowView(podcast: podcast).rowPresentation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImageView(
                imageURL: presentation.artworkURL,
                accessProfileOverride: presentation.artworkAccessProfile,
                maxPixelSize: 512,
                cornerRadius: 10
            )
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08))
            }
            .shadow(color: .black.opacity(isHovering ? 0.28 : 0.14), radius: isHovering ? 8 : 4, y: 2)

            VStack(alignment: .leading, spacing: 1) {
                Text(presentation.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if let badge = presentation.diagnosticBadge {
                    Label(badge, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help(presentation.diagnosticMessage ?? badge)
                } else {
                    Text(presentation.author ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .help(presentation.title)
        .accessibilityElement(children: .combine)
    }
}
