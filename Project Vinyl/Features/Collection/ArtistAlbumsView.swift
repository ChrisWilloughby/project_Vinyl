import SwiftUI
import SwiftData

/// Dedicated artist discography screen, reached by selecting an artist in
/// `ArtistSelectionView`. Shows this artist's cached albums immediately
/// when available, and only retrieves this artist's discography from
/// Spotify when nothing is cached yet (or on manual refresh).
struct ArtistAlbumsView: View {
    let artist: CachedArtist
    let authManager: SpotifyAuthManager
    let modelContext: ModelContext

    @State private var viewModel: ArtistAlbumsViewModel?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VinylSpacing.xl) {
                header
                albumsContent
            }
            .padding(.horizontal, VinylSpacing.xxl)
            .padding(.top, VinylSpacing.xl)
            // Extra clearance (beyond the usual bottom content padding) so
            // the last row can scroll completely clear of the persistent
            // bottom navigation bar, which overlays this screen's content.
            .padding(.bottom, VinylSpacing.xxl + 80)
        }
        .background(VinylColor.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .refreshable {
            await viewModel?.refreshAsync()
        }
        .task {
            // Guarded so this only ever runs once per screen lifetime.
            if viewModel == nil {
                let service = SpotifyService(client: SpotifyAPIClient(authManager: authManager))
                let repository = CollectionRepository(modelContext: modelContext)
                let model = ArtistAlbumsViewModel(artist: artist, service: service, repository: repository)
                viewModel = model
                model.load()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xs) {
            VinylBackNavigationRow(title: "Artists")
            VinylScreenHeader(title: artist.name)
        }
    }

    @ViewBuilder
    private var albumsContent: some View {
        switch viewModel?.state {
        case .none, .initialLoading:
            ProgressView()
                .tint(VinylColor.accent)
                .frame(maxWidth: .infinity)
                .padding(.top, VinylSpacing.xxl)

        case .loaded(let albums):
            albumsGrid(albums)

        case .empty:
            Text("No albums found for this artist yet.")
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

    /// Preserves the existing two-column grid and album cards used on the
    /// Collection landing page.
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
