import SwiftUI

/// Album artwork with a bordered metadata panel beneath it. Artwork is kept
/// strictly square at its original aspect ratio — no cropping, filters, or
/// decorative overlays are applied, per the visual design brief.
struct VinylAlbumCard: View {
    let artworkURL: URL?
    let title: String
    let artistName: String
    let releaseYear: String

    var body: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.sm) {
            artwork

            VStack(alignment: .leading, spacing: VinylSpacing.xxs) {
                Text(title)
                    .vinylTypography(.albumTitle)
                    .foregroundStyle(VinylColor.primaryText)
                    .lineLimit(2, reservesSpace: true)

                Text("\(artistName) · \(releaseYear)")
                    .vinylTypography(.metadata)
                    .foregroundStyle(VinylColor.secondaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, VinylSpacing.md)
            .padding(.vertical, VinylSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VinylColor.surfaceOverlay)
            .overlay(
                RoundedRectangle(cornerRadius: VinylRadius.small, style: .continuous)
                    .strokeBorder(VinylColor.subtleBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: VinylRadius.small, style: .continuous))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title) by \(artistName), \(releaseYear)"))
    }

    @ViewBuilder
    private var artwork: some View {
        AsyncImage(url: artworkURL) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .aspectRatio(1, contentMode: .fit)
            default:
                Rectangle()
                    .fill(VinylColor.surface)
                    .aspectRatio(1, contentMode: .fit)
            }
        }
    }
}

#Preview {
    VinylAlbumCard(
        artworkURL: nil,
        title: "In Rainbows",
        artistName: "Radiohead",
        releaseYear: "2007"
    )
    .frame(width: 180)
    .padding()
    .background(VinylColor.background)
}
