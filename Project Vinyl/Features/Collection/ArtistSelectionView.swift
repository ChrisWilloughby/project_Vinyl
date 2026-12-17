import SwiftUI
import SwiftData

/// Dedicated artist selection screen, reached from the Collection landing
/// page's "Artists" chip. Shows every followed artist cached locally (or a
/// capped first page from Spotify when nothing's cached yet), alphabetized,
/// with a local search field. Selecting a row pushes the artist's
/// discography screen via `NavigationLink(value:)`; the destination is
/// registered on the enclosing `NavigationStack` in `CollectionView`.
struct ArtistSelectionView: View {
    let authManager: SpotifyAuthManager
    let modelContext: ModelContext

    @State private var viewModel: ArtistSelectionViewModel?

    var body: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xl) {
            header
            searchField
            content
        }
        .padding(.horizontal, VinylSpacing.xxl)
        .padding(.top, VinylSpacing.xl)
        .padding(.bottom, VinylSpacing.xxl)
        .background(VinylColor.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            // Guarded so this only ever runs once per screen lifetime —
            // re-entering `.task` on every appear would otherwise reset
            // the view model (and its search text) each time this screen
            // is pushed again.
            if viewModel == nil {
                let service = SpotifyService(client: SpotifyAPIClient(authManager: authManager))
                let repository = CollectionRepository(modelContext: modelContext)
                let model = ArtistSelectionViewModel(service: service, repository: repository)
                viewModel = model
                model.load()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xs) {
            VinylBackNavigationRow(title: "Collection")
            VinylScreenHeader(title: "Artists")
        }
    }

    private var searchField: some View {
        HStack(spacing: VinylSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: VinylIconSize.searchIcon, weight: .regular))
                .foregroundStyle(VinylColor.secondaryText)

            TextField(
                "Search artists",
                text: Binding(
                    get: { viewModel?.searchText ?? "" },
                    set: { viewModel?.searchText = $0 }
                )
            )
            .vinylTypography(.body)
            .foregroundStyle(VinylColor.primaryText)
            .autocorrectionDisabled()
            #if canImport(UIKit)
            .textInputAutocapitalization(.never)
            #endif

            Spacer(minLength: 0)
        }
        .padding(.horizontal, VinylSpacing.lg)
        .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
        .background(
            RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous)
                .fill(VinylColor.surfaceOverlay)
        )
        .overlay(
            RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous)
                .strokeBorder(VinylColor.subtleBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel?.state {
        case .none, .initialLoading:
            ProgressView()
                .tint(VinylColor.accent)
                .frame(maxWidth: .infinity)
                .padding(.top, VinylSpacing.xxl)

        case .empty:
            Text("No followed artists found yet.")
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)

        case .loaded:
            artistList

        case .error(let message, let artists):
            VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                if !artists.isEmpty {
                    artistList
                }
                errorBanner(message: message)
            }

        case .rateLimited(let cooldownUntil, let artists):
            VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                if !artists.isEmpty {
                    artistList
                }
                VinylRateLimitNotice(cooldownUntil: cooldownUntil) {
                    Task { await viewModel?.refreshAsync() }
                }
            }
        }
    }

    /// `List` is lazy by default — rows are only created as they scroll
    /// into view, which matters here since a future, uncapped artist list
    /// could be large.
    private var artistList: some View {
        List {
            ForEach(viewModel?.filteredArtists ?? []) { artist in
                NavigationLink(value: artist) {
                    Text(artist.name)
                        .vinylTypography(.body)
                        .foregroundStyle(VinylColor.primaryText)
                        .frame(minHeight: VinylMetrics.minimumInteractiveTarget, alignment: .leading)
                }
                .listRowBackground(VinylColor.background)
                .listRowSeparatorTint(VinylColor.subtleBorder)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            await viewModel?.refreshAsync()
        }
    }

    private func errorBanner(message: String) -> some View {
        VStack(alignment: .leading, spacing: VinylSpacing.md) {
            Text(message)
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.secondaryText)

            Button("Retry") {
                Task { await viewModel?.refreshAsync() }
            }
            .buttonStyle(.plain)
            .vinylTypography(.filter)
            .foregroundStyle(VinylColor.accent)
            .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
        }
    }
}
