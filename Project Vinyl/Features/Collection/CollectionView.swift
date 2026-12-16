import SwiftUI
import SwiftData

private enum CollectionFilter: String, CaseIterable, Identifiable {
    case artists = "Artists"
    case genres = "Genres"
    case moods = "Moods"
    case favorites = "Favorites"

    var id: String { rawValue }
}

/// The default destination: the user's album collection. Filtering,
/// searching, and sorting are presented but not yet functional — wired up
/// in Phase 03.
struct CollectionView: View {
    @Environment(SpotifyAuthManager.self) private var authManager
    @Environment(\.modelContext) private var modelContext
    @State private var viewModel: CollectionViewModel?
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
        .refreshable {
            await viewModel?.refreshAsync()
        }
        .task {
            // Guarded so this only ever runs once per CollectionView
            // lifetime — the view stays alive (hidden, not torn down) across
            // tab switches, so its loaded state is naturally preserved.
            if viewModel == nil {
                let service = SpotifyService(client: SpotifyAPIClient(authManager: authManager))
                let repository = CollectionRepository(modelContext: modelContext)
                let model = CollectionViewModel(service: service, repository: repository)
                viewModel = model
                model.load()
            }
        }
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
                if isFetchingMore {
                    ProgressView()
                        .tint(VinylColor.accent)
                        .accessibilityLabel(Text("Loading albums"))
                }
                sortControl
            }

            albumsContent
        }
    }

    private var isFetchingMore: Bool {
        switch viewModel?.state {
        case .initialLoading, .progressiveLoading:
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private var albumsContent: some View {
        switch viewModel?.state {
        case .none, .initialLoading:
            EmptyView()

        case .progressiveLoading(let albums), .loaded(let albums):
            albumsGrid(albums)

        case .empty:
            Text("No albums found yet. Follow some artists on Spotify to see their albums here.")
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)

        case .error(let message, let albums):
            VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                if !albums.isEmpty {
                    albumsGrid(albums)
                }
                errorBanner(message: message)
            }
        }
    }

    private func albumsGrid(_ albums: [CollectionAlbum]) -> some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: VinylSpacing.xl, alignment: .top),
                GridItem(.flexible(), alignment: .top),
            ],
            spacing: VinylSpacing.lg
        ) {
            ForEach(albums) { album in
                VinylAlbumCard(
                    artworkURL: album.artworkURL,
                    title: album.title,
                    artistName: album.artistName,
                    releaseYear: album.releaseYear
                )
            }
        }
    }

    private func errorBanner(message: String) -> some View {
        VStack(alignment: .leading, spacing: VinylSpacing.md) {
            Text(message)
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.secondaryText)

            Button("Retry") {
                viewModel?.retry()
            }
            .buttonStyle(.plain)
            .vinylTypography(.filter)
            .foregroundStyle(VinylColor.accent)
            .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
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

// MARK: - Preview-only mock data

private struct MockAlbum: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let year: String
}

private let mockCollectionAlbums: [MockAlbum] = [
    MockAlbum(title: "Blue Hours", artist: "Mara Vale", year: "2021"),
    MockAlbum(title: "Field Notes", artist: "Eli Commons", year: "2025"),
    MockAlbum(title: "Night Geometry", artist: "Mara Vale", year: "2025"),
    MockAlbum(title: "Salt Lines", artist: "North Arcade", year: "2024"),
    MockAlbum(title: "Soft Static", artist: "June Atlas", year: "2023"),
    MockAlbum(title: "Stillwater", artist: "Unknown Artist", year: "—"),
]

#Preview("Collection (live, unauthenticated)") {
    CollectionView()
        .environment(SpotifyAuthManager())
        .modelContainer(for: [CachedArtist.self, CachedAlbum.self, CollectionSyncMetadata.self], inMemory: true)
}

#Preview("Album grid (mock data)") {
    ScrollView {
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
        .padding(VinylSpacing.xxl)
    }
    .background(VinylColor.background.ignoresSafeArea())
}
