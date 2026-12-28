import SwiftUI

/// Decides how a podcast or episode detail screen presents its cover.
///
/// A full-width square cover is a good opening on a portrait iPhone. On an iPad,
/// a Mac window, the open iPhone Duo or a landscape iPhone it is as tall as the
/// screen is wide and hides everything else, so those show the cover beside the
/// title and actions instead.
enum DetailHeaderLayout {
    /// Wider than any portrait iPhone, narrower than the iPad mini's detail
    /// column next to the sidebar (about 515 points).
    private static let minimumWideWidth: CGFloat = 460

    /// Side length of the cover in the side-by-side header, or `nil` when the
    /// full-width cover hero should be used.
    static func artworkSide(in size: CGSize) -> CGFloat? {
        guard size.width >= minimumWideWidth else { return nil }
        return max(140, min(300, size.width * 0.36, size.height * 0.36))
    }
}

/// Cover beside title, details and actions. Falls back to a stacked layout for
/// accessibility text sizes, where the column next to the cover gets too narrow.
struct WideDetailHeader<Artwork: View, Details: View>: View {
    let artworkSide: CGFloat
    @ViewBuilder let artwork: Artwork
    @ViewBuilder let details: Details

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 24))

        layout {
            artwork
                .frame(width: artworkSide, height: artworkSide)
                .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 10) {
                details
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
    }
}
