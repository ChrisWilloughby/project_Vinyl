import SwiftUI

private enum CollectionFilter: String, CaseIterable, Identifiable {
    case artists = "Artists"
    case genres = "Genres"
    case moods = "Moods"
    case favorites = "Favorites"

    var id: String { rawValue }
}

private struct MockAlbum: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let year: String
}

/// Mock data for visual validation only. Live Spotify-backed fetching
/// arrives in a later phase — see `SpotifyService.fetchFollowedArtists`
/// and `fetchArtistAlbums` for the real data this will eventually use.
private let mockCollectionAlbums: [MockAlbum] = [
    MockAlbum(title: "Blue Hours", artist: "Mara Vale", year: "2021"),
    MockAlbum(title: "Field Notes", artist: "Eli Commons", year: "2025"),
    MockAlbum(title: "Night Geometry", artist: "Mara Vale", year: "2025"),
    MockAlbum(title: "Salt Lines", artist: "North Arcade", year: "2024"),
    MockAlbum(title: "Soft Static", artist: "June Atlas", year: "2023"),
    MockAlbum(title: "Stillwater", artist: "Unknown Artist", year: "—"),
]

/// The default destination: the user's album collection. Filtering,
/// searching, and sorting are presented but not yet functional — wired up
/// in Phase 03.
struct CollectionView: View {
    @State private var selectedFilter: CollectionFilter = .artists
    @State private var isAscending = true

    #if DEBUG
    @State private var showsDeveloperMenu = false
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VinylSpacing.xl) {
                header
                VinylSearchControl(placeholder: "Search your collection") {}
                filterRow
                albumsSection
            }
            .padding(.horizontal, VinylSpacing.xxl)
            .padding(.top, VinylSpacing.xl)
            .padding(.bottom, VinylSpacing.xxl)
        }
        // `.background()` never affects this ScrollView's own layout or
        // safe-area awareness — only the decorative fill behind it extends
        // edge-to-edge. The header still starts below the status bar/
        // Dynamic Island, and scrollable content still stops above the tab
        // bar, because the ScrollView itself never ignores safe areas.
        .background(VinylColor.background.ignoresSafeArea())
        #if DEBUG
        .sheet(isPresented: $showsDeveloperMenu) {
            DeveloperMenuView()
        }
        #endif
    }

    private var header: some View {
        VinylScreenHeader(
            brandSignature: "Project Vinyl",
            title: "Collection",
            subtitle: "For the love of the album"
        )
        #if DEBUG
        .onLongPressGesture {
            showsDeveloperMenu = true
        }
        #endif
    }

    /// All four chips always sit on a single equally-distributed row.
    private var filterRow: some View {
        HStack(spacing: VinylSpacing.md) {
            ForEach(CollectionFilter.allCases) { filter in
                VinylFilterChip(
                    title: filter.rawValue,
                    isSelected: filter == selectedFilter,
                    fillsAvailableWidth: true
                ) {
                    selectedFilter = filter
                }
            }
        }
    }

    private var albumsSection: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xl) {
            HStack {
                VinylSectionLabel(title: "Albums from followed artists")
                Spacer()
                sortControl
            }

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: VinylSpacing.xl, alignment: .top),
                    GridItem(.flexible(), alignment: .top),
                ],
                spacing: VinylSpacing.lg
            ) {
                ForEach(mockCollectionAlbums) { album in
                    VinylAlbumCard(
                        artworkURL: nil,
                        title: album.title,
                        artistName: album.artist,
                        releaseYear: album.year
                    )
                }
            }
        }
    }

    private var sortControl: some View {
        Button {
            isAscending.toggle()
        } label: {
            HStack(spacing: VinylSpacing.xxs) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: VinylIconSize.sortIcon, weight: .semibold))
                Text(isAscending ? "A–Z" : "Z–A")
                    .vinylTypography(.metadata)
            }
            .foregroundStyle(VinylColor.secondaryText)
            .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(isAscending ? "Sorted A to Z" : "Sorted Z to A"))
    }
}

#Preview {
    CollectionView()
}
