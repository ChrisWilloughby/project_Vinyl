import SwiftUI
import SwiftData

private enum CollectionFilter: String, CaseIterable, Identifiable {
    case artists = "Artists"
    case genres = "Genres"
    case moods = "Moods"
    case favorites = "Favorites"

    var id: String { rawValue }
}

/// Marker value pushed onto `CollectionView`'s navigation path to reach
/// `ArtistSelectionView` — that screen takes no parameters of its own, so a
/// plain marker (rather than threading real data through the path) is all
/// `navigationDestination(for:)` needs to route to it.
private struct ArtistSelectionRoute: Hashable {}

/// The default destination: the user's album collection. Shows a small
/// preview of the most recently released cached albums; browsing a
/// specific artist's full discography happens in `ArtistSelectionView` /
/// `ArtistAlbumsView`, pushed from here. Filtering/searching the landing
/// page itself is presented but not yet functional, aside from the
/// Artists chip.
struct CollectionView: View {
    @Environment(SpotifyAuthManager.self) private var authManager
    @Environment(\.modelContext) private var modelContext
    @State private var viewModel: CollectionViewModel?
    @State private var selectedFilter: CollectionFilter = .artists
    @State private var path = NavigationPath()

    #if DEBUG
    @State private var showsDeveloperMenu = false
    #endif

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: VinylSpacing.xl) {
                    header
                    VinylSearchControl(placeholder: "Search your collection") {}
                    filterRow
                    albumsSection
                }
                .padding(.horizontal, VinylSpacing.xxl)
                .padding(.top, VinylSpacing.xl)
                // Extra clearance (beyond the usual bottom content padding) so
                // the last row can scroll completely clear of the persistent
                // bottom navigation bar, which overlays this screen's content.
                .padding(.bottom, VinylSpacing.xxl + 80)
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
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: ArtistSelectionRoute.self) { _ in
                ArtistSelectionView(authManager: authManager, modelContext: modelContext)
            }
            .navigationDestination(for: CachedArtist.self) { artist in
                ArtistAlbumsView(artist: artist, authManager: authManager, modelContext: modelContext)
            }
            .navigationDestination(for: CachedAlbum.self) { album in
                AlbumSleeveView(album: album, authManager: authManager, modelContext: modelContext)
            }
        }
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

    /// All four chips always sit on a single equally-distributed row. Only
    /// "Artists" is wired up to anything yet — it pushes the artist
    /// selection screen. The others remain presentational.
    private var filterRow: some View {
        HStack(spacing: VinylSpacing.md) {
            ForEach(CollectionFilter.allCases) { filter in
                VinylFilterChip(
                    title: filter.rawValue,
                    isSelected: filter == selectedFilter,
                    fillsAvailableWidth: true
                ) {
                    selectedFilter = filter
                    if filter == .artists {
                        path.append(ArtistSelectionRoute())
                    }
                }
            }
        }
    }

    private var albumsSection: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xl) {
            HStack {
                VinylSectionLabel(title: "Recently released")
                Spacer()
                if isLoading {
                    ProgressView()
                        .tint(VinylColor.accent)
                        .accessibilityLabel(Text("Loading albums"))
                }
            }

            albumsContent
        }
    }

    private var isLoading: Bool {
        viewModel?.state == .initialLoading
    }

    @ViewBuilder
    private var albumsContent: some View {
        switch viewModel?.state {
        case .none, .initialLoading:
            EmptyView()

        case .loaded(let albums):
            albumsGrid(albums)

        case .empty:
            Text("No albums yet. Tap Artists to browse your followed artists and start building your collection.")
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)

        case .error(let message, let albums):
            VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                if !albums.isEmpty {
                    albumsGrid(albums)
                }
                errorBanner(message: message)
            }

        case .rateLimited(let cooldownUntil, let albums):
            VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                if !albums.isEmpty {
                    albumsGrid(albums)
                }
                VinylRateLimitNotice(cooldownUntil: cooldownUntil) {
                    viewModel?.retry()
                }
            }
        }
    }

    /// The view model already caps and sorts this to the newest few
    /// releases — rendered here exactly as given, two columns wide.
    private func albumsGrid(_ albums: [CollectionAlbum]) -> some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: VinylSpacing.xl, alignment: .top),
                GridItem(.flexible(), alignment: .top),
            ],
            spacing: VinylSpacing.lg
        ) {
            ForEach(albums) { album in
                albumCard(album)
            }
        }
    }

    /// Wraps the card in a `NavigationLink` to the Album Sleeve screen
    /// whenever a cached backing record is available (true for every
    /// album actually rendered here today — see `CollectionAlbum.cachedAlbum`).
    @ViewBuilder
    private func albumCard(_ album: CollectionAlbum) -> some View {
        let card = VinylAlbumCard(
            artworkURL: album.artworkURL,
            title: album.title,
            artistName: album.artistName,
            releaseYear: album.releaseYear
        )

        if let cachedAlbum = album.cachedAlbum {
            NavigationLink(value: cachedAlbum) { card }
                .buttonStyle(.plain)
        } else {
            card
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
