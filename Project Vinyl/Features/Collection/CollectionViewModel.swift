import Foundation
import Observation
import os

/// Display-ready album, mapped from the raw `SpotifyAlbum` API model or from
/// a cached SwiftData row. Keeps UI-facing formatting (artist name, release
/// year, artwork URL) out of both the Core API model and the cache model.
/// Shared by the Collection landing page and the per-artist discography
/// screen.
struct CollectionAlbum: Identifiable, Equatable {
    let id: String
    let title: String
    let artistName: String
    let releaseYear: String
    /// Raw release date string as Spotify returns it (precision varies:
    /// `"1981"`, `"1981-12"`, or `"1981-12-15"`). Kept for newest-first
    /// sorting; display-facing code should use `releaseYear` instead.
    let releaseDate: String?
    let artworkURL: URL?
    /// The SwiftData row this display model was mapped from — carried
    /// along so album grids can navigate to the Album Sleeve screen with
    /// the real cached record (full metadata, artist IDs) rather than
    /// re-fetching it by `id`. `nil` only for the `init(album:)` path,
    /// which has no cached row to reference.
    let cachedAlbum: CachedAlbum?

    init(album: SpotifyAlbum) {
        id = album.id
        title = album.name
        artistName = album.artists?.first?.name ?? "Unknown Artist"
        releaseDate = album.releaseDate
        releaseYear = Self.year(from: album.releaseDate)
        artworkURL = album.images?.first.flatMap { URL(string: $0.url) }
        cachedAlbum = nil
    }

    init(cached: CachedAlbum) {
        id = cached.spotifyAlbumID
        title = cached.title
        artistName = cached.artistNames.first ?? "Unknown Artist"
        releaseDate = cached.releaseDate
        releaseYear = Self.year(from: cached.releaseDate)
        // Unavailable/invalid artwork URLs just resolve to `nil` here, and
        // `VinylAlbumCard` already renders its plain placeholder whenever
        // `artworkURL` is `nil` or the image fails to load — no extra
        // handling needed for offline/unreachable artwork.
        artworkURL = cached.artworkURLString.flatMap { URL(string: $0) }
        cachedAlbum = cached
    }

    /// Sorts cached rows newest-release-first and maps them to display
    /// models in one step. Plain string comparison on the raw release date
    /// is correct here because every precision Spotify returns (`"1981"`,
    /// `"1981-12"`, `"1981-12-15"`) sorts consistently against the others.
    @MainActor
    static func sortedByReleaseDateDescending(_ albums: [CachedAlbum]) -> [CollectionAlbum] {
        albums
            .map(CollectionAlbum.init(cached:))
            .sorted { ($0.releaseDate ?? "") > ($1.releaseDate ?? "") }
    }

    private static func year(from releaseDate: String?) -> String {
        guard let releaseDate, releaseDate.count >= 4 else { return "—" }
        return String(releaseDate.prefix(4))
    }
}

/// The states the Collection screen (and the artist discography screen,
/// which reuses this same type) render. `.error` and `.rateLimited` both
/// carry whatever albums were already visible, so already-loaded content
/// never disappears just because a later refresh failed.
enum CollectionLoadState: Equatable {
    case initialLoading
    case loaded(albums: [CollectionAlbum])
    case empty
    case error(message: String, albums: [CollectionAlbum])
    /// Spotify is actively rate-limiting this app. `cooldownUntil` is the
    /// absolute deadline (not a snapshot string) so the UI can show a live
    /// countdown and re-enable Retry the instant the cooldown passes.
    case rateLimited(cooldownUntil: Date, albums: [CollectionAlbum])
}

/// Loads the Collection landing page: up to a handful of the most recently
/// released albums drawn from whatever is already cached locally.
///
/// This deliberately never retrieves artist discographies — populating the
/// landing page from the full Spotify catalog of every followed artist was
/// the earlier (removed) eager-sync behavior, and caused excessive load
/// times and API requests on physical devices. Cached albums only exist
/// here once the user has actually opened an artist's discography via the
/// Artist Selection flow (`ArtistSelectionViewModel` / `ArtistAlbumsViewModel`),
/// which populate the same `CollectionRepository` cache this screen reads.
@MainActor
@Observable
final class CollectionViewModel {
    private(set) var state: CollectionLoadState = .initialLoading

    private let service: SpotifyService
    private let repository: CollectionRepository
    private var loadTask: Task<Void, Never>?

    /// Resolved once per account and persisted locally (`SpotifyAccountIdentifierStore`)
    /// so it survives app relaunches — this is what lets cache lookups skip
    /// the network entirely after the very first resolution.
    private var resolvedAccountID: String?

    /// Only the newest few releases are shown on the landing page — this is
    /// a lightweight preview, not the full collection. The underlying cache
    /// (and every album in it) is untouched; this only limits what's
    /// rendered here.
    private let maxRecentAlbums = 6

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "CollectionViewModel")

    init(service: SpotifyService, repository: CollectionRepository) {
        self.service = service
        self.repository = repository
    }

    /// Entry point, called once when the Collection screen first appears.
    /// Reads only from the local cache — no network request is made to
    /// populate this screen.
    func load() {
        loadTask?.cancel()
        state = .initialLoading
        loadTask = Task { [weak self] in
            await self?.performLoad()
        }
    }

    /// Fire-and-forget manual refresh, for the error-state Retry button
    /// (a synchronous button action can't `await`).
    func retry() {
        Task { await refreshAsync() }
    }

    /// Awaitable manual refresh — used by SwiftUI's `.refreshable`, which
    /// needs to await completion to know when to dismiss its spinner.
    /// Refreshing this screen only re-reads the local cache (whatever's
    /// been populated by browsing artist discographies elsewhere) — it
    /// never triggers a full collection synchronization. Existing albums
    /// stay visible the whole time; `state` is never reset to
    /// `.initialLoading` here.
    func refreshAsync() async {
        loadTask?.cancel()
        let task = Task { [weak self] () -> Void in
            await self?.performLoad()
        }
        loadTask = task
        await task.value
    }

    private func performLoad() async {
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif
        do {
            let accountID = try await resolveAccountID()
            if Task.isCancelled { return }

            let cached = try repository.fetchAlbums(accountID: accountID)
            let recent = Array(CollectionAlbum.sortedByReleaseDateDescending(cached).prefix(maxRecentAlbums))

            #if DEBUG
            logger.debug("Landing page preparation: \(recent.count, privacy: .public) of \(cached.count, privacy: .public) cached albums in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms — no Spotify request made.")
            #endif

            state = recent.isEmpty ? .empty : .loaded(albums: recent)
        } catch is CancellationError {
            // A superseding load()/refreshAsync() call already took over `state`.
        } catch {
            state = errorState(from: error)
        }
    }

    private func errorState(from error: Error) -> CollectionLoadState {
        let partial: [CollectionAlbum]
        switch state {
        case .loaded(let albums): partial = albums
        case .rateLimited(_, let albums): partial = albums
        case .initialLoading, .empty, .error: partial = []
        }
        if case SpotifyAPIError.rateLimitCooldown(let cooldownUntil) = error {
            return .rateLimited(cooldownUntil: cooldownUntil, albums: partial)
        }
        return .error(message: error.localizedDescription, albums: partial)
    }

    // MARK: - Account resolution

    private func resolveAccountID() async throws -> String {
        if let resolvedAccountID { return resolvedAccountID }
        let accountID = try await SpotifyAccountResolver.resolveAccountID(service: service)
        resolvedAccountID = accountID
        return accountID
    }
}
