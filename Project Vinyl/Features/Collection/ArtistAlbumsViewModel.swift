import Foundation
import Observation
import os

/// Loads one artist's discography for the Artist Discography screen.
/// Cache-first: albums already cached for this artist display immediately
/// with no network request. Only retrieves this specific artist's
/// discography from Spotify — never any other followed artist's.
@MainActor
@Observable
final class ArtistAlbumsViewModel {
    private(set) var state: CollectionLoadState = .initialLoading

    private let artist: CachedArtist
    private let service: SpotifyService
    private let repository: CollectionRepository
    private var resolvedAccountID: String?

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "ArtistAlbumsViewModel")

    init(artist: CachedArtist, service: SpotifyService, repository: CollectionRepository) {
        self.artist = artist
        self.service = service
        self.repository = repository
    }

    /// Called the instant this artist's discography screen is pushed.
    /// When the account is already known, this reads the local cache
    /// synchronously — no `await`, no `Task` hop — so navigation lands on
    /// real content immediately rather than a spinner. Falls back to the
    /// async path (which shows `.initialLoading` and then retrieves this
    /// artist's discography from Spotify) only when nothing is cached yet.
    func load() {
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif

        if let accountID = SpotifyAccountIdentifierStore.cachedAccountID {
            resolvedAccountID = accountID
            if let cached = try? repository.fetchAlbums(accountID: accountID, artistID: artist.spotifyArtistID), !cached.isEmpty {
                state = .loaded(albums: CollectionAlbum.sortedByReleaseDateDescending(cached))
                #if DEBUG
                logger.debug("Artist discography (\(self.artist.name, privacy: .public)) presented synchronously: \(cached.count, privacy: .public) cached albums in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms — no async work needed.")
                #endif
                return
            }
        }

        #if DEBUG
        logger.debug("Artist discography (\(self.artist.name, privacy: .public)): no synchronous cache available — falling back to async load (loading state shown).")
        #endif
        Task {
            await performInitialLoad()
            #if DEBUG
            logger.debug("Artist discography (\(self.artist.name, privacy: .public)): async path completed in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
            #endif
        }
    }

    /// Fire-and-forget manual refresh, for the error-state Retry button.
    func retry() {
        Task { await refreshAsync() }
    }

    /// Awaitable manual refresh for `.refreshable` — re-requests only this
    /// artist's discography from Spotify, never clearing what's already
    /// displayed while it runs.
    func refreshAsync() async {
        do {
            let accountID = try await resolveAccountID()
            try await fetchFromNetwork(accountID: accountID)
        } catch {
            state = errorState(from: error)
        }
    }

    private func performInitialLoad() async {
        do {
            let accountID = try await resolveAccountID()
            let cached = try repository.fetchAlbums(accountID: accountID, artistID: artist.spotifyArtistID)
            if !cached.isEmpty {
                state = .loaded(albums: CollectionAlbum.sortedByReleaseDateDescending(cached))
                #if DEBUG
                logger.debug("Artist discography (\(self.artist.name, privacy: .public)): \(cached.count, privacy: .public) cached albums shown — no Spotify request needed.")
                #endif
                return
            }

            #if DEBUG
            logger.debug("Artist discography (\(self.artist.name, privacy: .public)): no cached albums — requesting from Spotify.")
            #endif
            try await fetchFromNetwork(accountID: accountID)
        } catch {
            state = errorState(from: error)
        }
    }

    private func fetchFromNetwork(accountID: String) async throws {
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif
        let albums = try await service.fetchArtistAlbums(artistID: artist.spotifyArtistID)
        #if DEBUG
        logger.debug("Spotify artist-albums fetch (\(self.artist.name, privacy: .public)): \(albums.count, privacy: .public) albums in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
        #endif
        for album in albums {
            _ = try? repository.upsertAlbum(album, accountID: accountID)
        }
        do {
            try repository.save()
        } catch {
            #if DEBUG
            logger.error("Failed to save persisted albums: \(error.localizedDescription, privacy: .public)")
            #endif
        }

        let cached = try repository.fetchAlbums(accountID: accountID, artistID: artist.spotifyArtistID)
        state = cached.isEmpty ? .empty : .loaded(albums: CollectionAlbum.sortedByReleaseDateDescending(cached))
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
