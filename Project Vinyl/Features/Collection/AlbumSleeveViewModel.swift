import Foundation
import Observation
import os

/// Whether this screen's complete album details (track listing, total
/// duration) are cached, currently being fetched, or unavailable.
/// Deliberately has no bearing on the artwork/title/artist/release-year
/// display, which always comes from the already-cached `CachedAlbum` row
/// regardless of this state — a failed or in-flight details fetch never
/// disturbs what's already visible.
enum AlbumDetailsLoadState: Equatable {
    case notLoaded
    case loading
    case loaded
    case rateLimited(cooldownUntil: Date)
    case error(message: String)
}

/// Loads the Album Sleeve screen's display data for one already-cached
/// album. The core metadata (artwork, title, artist, release year, genre)
/// is read synchronously from the local cache — no network path, no
/// loading state, since it's already available the instant an album can
/// be tapped. Complete album details (full track listing, total
/// duration) are different: they require a dedicated Spotify request the
/// first time, so those are fetched asynchronously and only when not
/// already cached.
@MainActor
@Observable
final class AlbumSleeveViewModel {
    let album: CachedAlbum
    private(set) var artist: CachedArtist?
    private(set) var tracks: [CachedTrack] = []
    private(set) var detailsState: AlbumDetailsLoadState = .notLoaded

    private let service: SpotifyService
    private let repository: CollectionRepository
    private var detailsFetchTask: Task<Void, Never>?

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "AlbumSleeveViewModel")

    init(album: CachedAlbum, service: SpotifyService, repository: CollectionRepository) {
        self.album = album
        self.service = service
        self.repository = repository
    }

    /// Resolves the album's primary artist and whatever track listing is
    /// already cached — both synchronous, local-only reads. Leaves
    /// `artist` `nil` (rather than guessing) when that artist was never
    /// synced locally — e.g. a various-artists compilation, or an artist
    /// the account no longer follows.
    func load() {
        if let primaryArtistID = album.artistIDs.first {
            artist = try? repository.fetchArtist(accountID: album.spotifyAccountID, artistID: primaryArtistID)
        }
        tracks = (try? repository.fetchTracks(accountID: album.spotifyAccountID, albumID: album.spotifyAlbumID)) ?? []
    }

    /// Fetches this album's complete details from Spotify, but only when
    /// they aren't already cached — `detailsLastSynchronizedAt` being set
    /// means a prior fetch already completed in full, so there is nothing
    /// redundant to request. Fetches only this one album, never a batch.
    func loadDetailsIfNeeded() async {
        guard album.detailsLastSynchronizedAt == nil else {
            #if DEBUG
            logger.debug("Album details already complete (id: \(self.album.spotifyAlbumID, privacy: .public)) — skipping request.")
            #endif
            detailsState = .loaded
            return
        }
        guard detailsFetchTask == nil else { return }

        detailsState = .loading
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.fetchDetails()
        }
        detailsFetchTask = task
        await task.value
        detailsFetchTask = nil
    }

    private func fetchDetails() async {
        do {
            #if DEBUG
            let perfStart = PerfLog.begin()
            #endif
            let detail = try await service.fetchAlbumDetail(albumID: album.spotifyAlbumID)
            try repository.upsertAlbumDetails(detail, accountID: album.spotifyAccountID)
            try repository.save()
            tracks = try repository.fetchTracks(accountID: album.spotifyAccountID, albumID: album.spotifyAlbumID)
            detailsState = .loaded
            #if DEBUG
            logger.debug("Album details fetch (\(self.album.title, privacy: .public)): \(detail.tracks.items.count, privacy: .public) tracks in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
            #endif
        } catch SpotifyAPIError.rateLimitCooldown(let cooldownUntil) {
            detailsState = .rateLimited(cooldownUntil: cooldownUntil)
        } catch {
            #if DEBUG
            logger.error("Album details fetch failed (id: \(self.album.spotifyAlbumID, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            #endif
            detailsState = .error(message: error.localizedDescription)
        }
    }

    var title: String { album.title }

    var artistName: String { album.artistNames.first ?? "Unknown Artist" }

    var artworkURL: URL? { album.artworkURLString.flatMap { URL(string: $0) } }

    /// `nil` when the release date is missing or too imprecise to yield a
    /// year — omitted from display entirely rather than shown as a
    /// placeholder.
    var releaseYear: String? {
        guard let releaseDate = album.releaseDate, releaseDate.count >= 4 else { return nil }
        return String(releaseDate.prefix(4))
    }

    /// The resolved artist's primary genre, when one is cached. Never
    /// invented when unavailable (e.g. the artist isn't locally cached, or
    /// Spotify never returned genre data for it).
    var genre: String? {
        artist?.genres.first
    }

    /// Total album duration, formatted as "Xh Ym" (or just "Xh" / "Y min")
    /// from the sum of cached track durations. `nil` until the complete
    /// track listing has been fetched at least once.
    var totalDurationText: String? {
        guard let totalDurationMs = album.totalDurationMs, totalDurationMs > 0 else { return nil }
        let totalMinutes = max(1, Int((Double(totalDurationMs) / 60_000).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        guard hours > 0 else { return "\(minutes) min" }
        return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
    }

    /// Release year, total duration, and genre joined for the secondary
    /// metadata line, omitting whichever aren't available. `nil` when
    /// none are.
    var metadataLineText: String? {
        let parts = [releaseYear, totalDurationText, genre].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
