import SwiftUI

/// Mock-data showcase of the Phase 02A design system components. Not wired
/// into the app's navigation — for visual/Xcode-preview verification only.
struct DesignSystemPreviewView: View {
    private let mockAlbums: [MockAlbum] = [
        MockAlbum(title: "In Rainbows", artist: "Radiohead", year: "2007"),
        MockAlbum(title: "Blonde", artist: "Frank Ocean", year: "2016"),
        MockAlbum(title: "To Pimp a Butterfly", artist: "Kendrick Lamar", year: "2015"),
        MockAlbum(title: "Discovery", artist: "Daft Punk", year: "2001"),
    ]

    private let filters = ["All", "Jazz", "Electronic", "Hip-Hop", "Rock"]
    @State private var selectedFilter = "All"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VinylSpacing.xxl) {
                VinylScreenHeader(
                    brandSignature: "Project Vinyl",
                    title: "Your Collection",
                    subtitle: "\(mockAlbums.count) albums, sorted by artist"
                )

                VinylSearchControl(placeholder: "Search albums, artists") {}

                VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                    VinylSectionLabel(title: "Filter by genre")

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: VinylSpacing.sm) {
                            ForEach(filters, id: \.self) { filter in
                                VinylFilterChip(title: filter, isSelected: filter == selectedFilter) {
                                    selectedFilter = filter
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                    VinylSectionLabel(title: "Recently Added")

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 150), spacing: VinylSpacing.lg)],
                        spacing: VinylSpacing.lg
                    ) {
                        ForEach(mockAlbums) { album in
                            VinylAlbumCard(
                                artworkURL: nil,
                                title: album.title,
                                artistName: album.artist,
                                releaseYear: album.year
                            )
                        }
                    }
                }

                Text(
                    VinylTypography.isInterAvailable
                        ? "Typography: Inter (bundled)"
                        : "Typography: system font fallback — Inter is not bundled in this target yet."
                )
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.secondaryText)
            }
            .padding(VinylSpacing.xl)
        }
        .background(VinylColor.background.ignoresSafeArea())
    }
}

private struct MockAlbum: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let year: String
}

#Preview {
    DesignSystemPreviewView()
}
