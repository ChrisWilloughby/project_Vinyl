import Foundation
import Observation
import os

/// The states the Artist Selection screen renders. `.error` and
/// `.rateLimited` both carry whatever artists were already visible, so
/// already-loaded content never disappears just because a later refresh
/// failed.
enum ArtistListLoadState: Equatable {
    case initialLoading
    case loaded(artists: [CachedArtist])
    case empty
    case error(message: String, artists: [CachedArtist])
    /// Spotify is actively rate-limiting this app. `cooldownUntil` is the
    /// absolute deadline (not a snapshot string) so the UI can show a live
    /// countdown and re-enable Retry the instant the cooldown passes.
    case rateLimited(cooldownUntil: Date, artists: [CachedArtist])
}

/// Loads the followed-artist list for the Artist Selection screen.
/// Cache-first: artists already cached for this account display
/// immediately with no network request. When nothing is cached yet, this
/// retrieves a single bounded page from Spotify rather than the complete
/// followed-artist list — no album data is ever requested here.
///
/// The initial network page is capped at `pageSize` (20, for early
/// testing). The fetch itself is cursor-paginated
/// (`SpotifyService.fetchFollowedArtistsPage(limit:after:)`), so lifting
/// that cap later only means requesting another page with the stored
/// cursor, not redesigning how artists are retrieved.
@MainActor
@Observable
final class ArtistSelectionViewModel {
    private(set) var state: ArtistListLoadState = .initialLoading
    var searchText: String = ""

    private let service: SpotifyService
    private let repository: CollectionRepository
    private var resolvedAccountID: String?

    /// The cursor to request the next page of followed artists, once a
    /// future "load more" is added. Unused by the UI today.
    private(set) var nextCursor: String?

    private let pageSize = 20

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "ArtistSelectionViewModel")

    init(service: SpotifyService, repository: CollectionRepository) {
        self.service = service
        self.repository = repository
    }

    /// Artists matching the current local search text, alphabetically
    /// sorted (the repository already sorts cached rows by name).
    var filteredArtists: [CachedArtist] {
        let artists: [CachedArtist]
        switch state {
        case .loaded(let cached): artists = cached
        case .error(_, let cached): artists = cached
        case .rateLimited(_, let cached): artists = cached
        case .initialLoading, .empty: artists = []
        }
        guard !searchText.isEmpty else { return artists }
        return artists.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    /// Called the instant the Artists menu is pushed. When the account is
    /// already known (the common case — resolved once per account and
    /// persisted in `SpotifyAccountIdentifierStore`), this reads the local
    /// cache synchronously, with no `await` and no `Task` hop, so the menu
    /// renders real content on its very first frame instead of a spinner.
    /// Only when that synchronous read finds nothing (first-ever run, or
    /// the account isn't resolved yet) does this fall back to the async
    /// path, which resolves the account and/or hits the network.
    func load() {
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif

        if let accountID = SpotifyAccountIdentifierStore.cachedAccountID {
            resolvedAccountID = accountID
            if let cached = try? repository.fetchArtists(accountID: accountID), !cached.isEmpty {
                state = .loaded(artists: cached)
                #if DEBUG
                logger.debug("Artist menu presented synchronously: \(cached.count, privacy: .public) cached artists in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms — no async work needed.")
                #endif
                return
            }
        }

        #if DEBUG
        logger.debug("Artist menu: no synchronous cache available — falling back to async load.")
        #endif
        Task {
            await performInitialLoad()
            #if DEBUG
            logger.debug("Artist menu: async path completed in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
            #endif
        }
    }

    /// Awaitable manual refresh for `.refreshable` — re-requests the first
    /// page of followed artists from Spotify (picking up anything newly
    /// followed), never clearing what's already displayed while it runs.
    func refreshAsync() async {
        do {
            let accountID = try await resolveAccountID()
            try await fetchFirstPageFromNetwork(accountID: accountID)
        } catch {
            state = errorState(from: error)
        }
    }

    private func performInitialLoad() async {
        do {
            let accountID = try await resolveAccountID()
            let cached = try repository.fetchArtists(accountID: accountID)
            if !cached.isEmpty {
                state = .loaded(artists: cached)
                #if DEBUG
                logger.debug("Artist list: \(cached.count, privacy: .public) cached artists shown — no Spotify request needed.")
                #endif
                return
            }

            #if DEBUG
            logger.debug("Artist list: no cached artists — requesting first page (limit \(self.pageSize, privacy: .public)).")
            #endif
            try await fetchFirstPageFromNetwork(accountID: accountID)
        } catch {
            state = errorState(from: error)
        }
    }

    private func fetchFirstPageFromNetwork(accountID: String) async throws {
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif
        let page = try await service.fetchFollowedArtistsPage(limit: pageSize)
        #if DEBUG
        logger.debug("Spotify followed-artists page fetch: \(page.artists.count, privacy: .public) artists in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
        #endif
        nextCursor = page.nextCursor

        for artist in page.artists {
            _ = try? repository.upsertArtist(artist, accountID: accountID)
        }
        do {
            try repository.save()
        } catch {
            #if DEBUG
            logger.error("Failed to save persisted artists: \(error.localizedDescription, privacy: .public)")
            #endif
        }

        let cached = try repository.fetchArtists(accountID: accountID)
        state = cached.isEmpty ? .empty : .loaded(artists: cached)
    }

    private func errorState(from error: Error) -> ArtistListLoadState {
        let partial: [CachedArtist]
        switch state {
        case .loaded(let artists): partial = artists
        case .rateLimited(_, let artists): partial = artists
        case .initialLoading, .empty, .error: partial = []
        }
        if case SpotifyAPIError.rateLimitCooldown(let cooldownUntil) = error {
            return .rateLimited(cooldownUntil: cooldownUntil, artists: partial)
        }
        return .error(message: error.localizedDescription, artists: partial)
    }

    // MARK: - Account resolution

    private func resolveAccountID() async throws -> String {
        if let resolvedAccountID { return resolvedAccountID }
        let accountID = try await SpotifyAccountResolver.resolveAccountID(service: service)
        resolvedAccountID = accountID
        return accountID
    }
}
