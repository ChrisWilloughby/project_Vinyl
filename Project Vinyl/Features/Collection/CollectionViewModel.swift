import Foundation
import Observation
import os

/// Display-ready album, mapped from the raw `SpotifyAlbum` API model or from
/// a cached SwiftData row. Keeps UI-facing formatting (artist name, release
/// year, artwork URL) out of both the Core API model and the cache model.
struct CollectionAlbum: Identifiable, Equatable {
    let id: String
    let title: String
    let artistName: String
    let releaseYear: String
    let artworkURL: URL?

    init(album: SpotifyAlbum) {
        id = album.id
        title = album.name
        artistName = album.artists?.first?.name ?? "Unknown Artist"
        releaseYear = Self.year(from: album.releaseDate)
        artworkURL = album.images?.first.flatMap { URL(string: $0.url) }
    }

    init(cached: CachedAlbum) {
        id = cached.spotifyAlbumID
        title = cached.title
        artistName = cached.artistNames.first ?? "Unknown Artist"
        releaseYear = Self.year(from: cached.releaseDate)
        // Unavailable/invalid artwork URLs just resolve to `nil` here, and
        // `VinylAlbumCard` already renders its plain placeholder whenever
        // `artworkURL` is `nil` or the image fails to load — no extra
        // handling needed for offline/unreachable artwork.
        artworkURL = cached.artworkURLString.flatMap { URL(string: $0) }
    }

    private static func year(from releaseDate: String?) -> String {
        guard let releaseDate, releaseDate.count >= 4 else { return "—" }
        return String(releaseDate.prefix(4))
    }
}

/// The five states the Collection screen renders. `.progressiveLoading` and
/// `.error` both carry whatever albums have already been merged in, so
/// already-loaded content — whether it came from cache or a partial network
/// fetch — never disappears while more arrives or after a later request
/// fails.
enum CollectionLoadState: Equatable {
    case initialLoading
    case progressiveLoading(albums: [CollectionAlbum])
    case loaded(albums: [CollectionAlbum])
    case empty
    case error(message: String, albums: [CollectionAlbum])
}

/// Loads the current user's collection: full-length albums from the first
/// five artists they follow. Cache-first: cached albums for the
/// authenticated account display immediately with no network request, and
/// Spotify is only contacted when there's no usable cache yet or the user
/// explicitly pulls to refresh. All of the concurrency/429-backoff/
/// deduplication/progressive-display orchestration and persistence reuse the
/// existing, unmodified `SpotifyService`/`SpotifyAPIClient`/
/// `CollectionRepository` — nothing here duplicates them.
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

    /// Followed-artist fan-out is capped here, not in `SpotifyService` —
    /// keeps the shared service generic and this policy local to Collection.
    private let followedArtistLimit = 5
    private let maxConcurrentArtistRequests = 2

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "CollectionViewModel")

    init(service: SpotifyService, repository: CollectionRepository) {
        self.service = service
        self.repository = repository
    }

    /// Cache-first entry point, called once when the Collection screen
    /// first appears. Shows cached data immediately when present (no
    /// network request); only falls back to a live fetch when there's
    /// nothing cached yet for this account.
    func load() {
        loadTask?.cancel()
        state = .initialLoading
        loadTask = Task { [weak self] in
            await self?.performInitialLoad()
        }
    }

    /// Fire-and-forget manual refresh, for the error-state Retry button
    /// (a synchronous button action can't `await`).
    func retry() {
        refresh()
    }

    /// Fire-and-forget manual refresh. Always goes to the network,
    /// regardless of what's cached. Cancels any in-flight load/refresh
    /// first, so overlapping refresh requests can't race each other.
    func refresh() {
        Task { await refreshAsync() }
    }

    /// Awaitable manual refresh — used by SwiftUI's `.refreshable`, which
    /// needs to await completion to know when to dismiss its spinner.
    /// Existing albums (from cache or a prior load) stay visible the whole
    /// time; `state` is never reset to `.initialLoading` here.
    func refreshAsync() async {
        loadTask?.cancel()
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.performRefresh()
        }
        loadTask = task
        await task.value
    }

    func cancel() {
        loadTask?.cancel()
    }

    // MARK: - Cache-first initial load

    private func performInitialLoad() async {
        do {
            let accountID = try await resolveAccountID()
            if Task.isCancelled { return }

            let cacheStartedAt = Date()
            let cachedAlbums = try repository.fetchAlbums(accountID: accountID)
            #if DEBUG
            let cacheLoadDuration = Date().timeIntervalSince(cacheStartedAt)
            logger.debug(
                "Cache load: \(cachedAlbums.count, privacy: .public) albums in \(cacheLoadDuration, format: .fixed(precision: 3), privacy: .public)s"
            )
            #endif

            if !cachedAlbums.isEmpty {
                let mapped = cachedAlbums
                    .map(CollectionAlbum.init(cached:))
                    .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                state = .loaded(albums: mapped)
                #if DEBUG
                logger.debug("Displaying cached collection — no Spotify request needed.")
                #endif
                return
            }

            #if DEBUG
            logger.debug("Initiating Spotify synchronization — reason: no cached albums for this account.")
            #endif
            await performRefresh()
        } catch is CancellationError {
            // A superseding load()/refresh() call already took over `state`.
        } catch {
            state = .error(message: error.localizedDescription, albums: [])
        }
    }

    // MARK: - Manual refresh / network fetch

    private func performRefresh() async {
        #if DEBUG
        logger.debug("Manual refresh initiated.")
        #endif
        do {
            let accountID = try await resolveAccountID()
            if Task.isCancelled { return }

            persistSyncAttempt(accountID: accountID)

            #if DEBUG
            let albumCountBefore = (try? repository.albumCount(accountID: accountID)) ?? -1
            #endif

            let artists = try await service.fetchFollowedArtists(limit: followedArtistLimit)
            if Task.isCancelled { return }

            guard !artists.isEmpty else {
                state = .empty
                return
            }

            persistArtists(artists, accountID: accountID)

            var seenAlbumIDs = Set<String>()
            var accumulated: [CollectionAlbum] = []
            var insertedAlbumCount = 0
            var updatedAlbumCount = 0
            let service = self.service

            try await withThrowingTaskGroup(of: [SpotifyAlbum].self) { group in
                var nextIndex = 0

                func startTask(at index: Int) {
                    let artistID = artists[index].id
                    group.addTask {
                        try await Self.fetchAlbumsRespectingRateLimit(artistID: artistID, service: service)
                    }
                }

                let initialCount = min(maxConcurrentArtistRequests, artists.count)
                for index in 0..<initialCount {
                    startTask(at: index)
                }
                nextIndex = initialCount

                while let albums = try await group.next() {
                    if Task.isCancelled { break }

                    var newAlbumsThisBatch: [SpotifyAlbum] = []
                    for album in albums where !seenAlbumIDs.contains(album.id) {
                        seenAlbumIDs.insert(album.id)
                        accumulated.append(CollectionAlbum(album: album))
                        newAlbumsThisBatch.append(album)
                    }
                    accumulated.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    // Reusing `.progressiveLoading` for refresh too — it
                    // already means "here's what we have, more is coming,"
                    // which is exactly a refresh-in-progress. `state` is
                    // never blanked to `.initialLoading`, so whatever was
                    // showing before (cache or a previous load) stays
                    // visible the whole time.
                    state = .progressiveLoading(albums: accumulated)

                    // Persisted as each artist's albums complete — not
                    // batched until the end — so a later failure can't lose
                    // progress already made.
                    let (inserted, updated) = persistAlbums(newAlbumsThisBatch, accountID: accountID)
                    insertedAlbumCount += inserted
                    updatedAlbumCount += updated

                    if nextIndex < artists.count {
                        startTask(at: nextIndex)
                        nextIndex += 1
                    }
                }
            }

            if Task.isCancelled { return }

            persistSyncSuccess(accountID: accountID)

            #if DEBUG
            let albumCountAfter = (try? repository.albumCount(accountID: accountID)) ?? -1
            logger.debug(
                """
                Manual refresh completed — albums inserted: \(insertedAlbumCount, privacy: .public), \
                updated: \(updatedAlbumCount, privacy: .public). \
                Persisted album count before: \(albumCountBefore, privacy: .public), \
                after: \(albumCountAfter, privacy: .public).
                """
            )
            if let lastSuccess = try? repository.syncMetadata(accountID: accountID)?.lastSuccessfulSyncAt {
                logger.debug("Last successful synchronization: \(lastSuccess.description, privacy: .public)")
            }
            #endif

            state = accumulated.isEmpty ? .empty : .loaded(albums: accumulated)
        } catch is CancellationError {
            // A superseding load()/refresh() call already took over `state`.
        } catch {
            // Preserve whatever was already visible — whether it came from
            // cache (`.loaded`) or a partial fetch (`.progressiveLoading`) —
            // rather than wiping the screen just because a refresh failed.
            let partial: [CollectionAlbum]
            switch state {
            case .progressiveLoading(let albums), .loaded(let albums):
                partial = albums
            default:
                partial = []
            }
            state = .error(message: error.localizedDescription, albums: partial)
        }
    }

    // MARK: - Account resolution

    private func resolveAccountID() async throws -> String {
        if let resolvedAccountID { return resolvedAccountID }
        if let stored = SpotifyAccountIdentifierStore.cachedAccountID {
            resolvedAccountID = stored
            return stored
        }
        // Only reached once per account, ever — after this, the ID is
        // persisted locally and every subsequent launch (even fully
        // offline) can look up the cache without any network request.
        let profile = try await service.fetchCurrentUserProfile()
        SpotifyAccountIdentifierStore.cachedAccountID = profile.id
        resolvedAccountID = profile.id
        return profile.id
    }

    // MARK: - Persistence (best-effort, non-blocking)

    /// All persistence calls are `try?`/caught locally: a failure to cache
    /// never turns a successful network load into an error, and never
    /// interrupts the collection display already in progress. Errors are
    /// only logged.

    private func persistSyncAttempt(accountID: String) {
        do {
            try repository.recordSyncAttempt(accountID: accountID)
        } catch {
            #if DEBUG
            logger.error("Failed to record sync attempt: \(error.localizedDescription, privacy: .public)")
            #endif
        }
    }

    private func persistSyncSuccess(accountID: String) {
        do {
            try repository.recordSyncSuccess(accountID: accountID)
        } catch {
            #if DEBUG
            logger.error("Failed to record sync success: \(error.localizedDescription, privacy: .public)")
            #endif
        }
    }

    private func persistArtists(_ artists: [SpotifyArtist], accountID: String) {
        var inserted = 0
        var updated = 0
        for artist in artists {
            do {
                if try repository.upsertArtist(artist, accountID: accountID) {
                    inserted += 1
                } else {
                    updated += 1
                }
            } catch {
                #if DEBUG
                logger.error("Failed to persist artist: \(error.localizedDescription, privacy: .public)")
                #endif
            }
        }
        do {
            try repository.save()
        } catch {
            #if DEBUG
            logger.error("Failed to save persisted artists: \(error.localizedDescription, privacy: .public)")
            #endif
        }
        #if DEBUG
        logger.debug("Artists persisted — inserted: \(inserted, privacy: .public), updated: \(updated, privacy: .public).")
        #endif
    }

    /// Returns (inserted, updated) counts for this batch.
    @discardableResult
    private func persistAlbums(_ albums: [SpotifyAlbum], accountID: String) -> (Int, Int) {
        var inserted = 0
        var updated = 0
        for album in albums {
            do {
                if try repository.upsertAlbum(album, accountID: accountID) {
                    inserted += 1
                } else {
                    updated += 1
                }
            } catch {
                #if DEBUG
                logger.error("Failed to persist album: \(error.localizedDescription, privacy: .public)")
                #endif
            }
        }
        do {
            try repository.save()
        } catch {
            #if DEBUG
            logger.error("Failed to save persisted albums: \(error.localizedDescription, privacy: .public)")
            #endif
        }
        return (inserted, updated)
    }

    /// Retries a single artist's album request on HTTP 429, waiting the
    /// server-specified `Retry-After` duration (falling back to a short
    /// default if the header is missing) before trying again. Bounded so a
    /// server that keeps responding 429 can't loop forever.
    private static func fetchAlbumsRespectingRateLimit(
        artistID: String,
        service: SpotifyService,
        remainingAttempts: Int = 3
    ) async throws -> [SpotifyAlbum] {
        do {
            return try await service.fetchArtistAlbums(artistID: artistID)
        } catch SpotifyAPIError.rateLimited(_, _, let retryAfterSeconds) where remainingAttempts > 0 {
            let delaySeconds = retryAfterSeconds ?? 2
            try await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            return try await fetchAlbumsRespectingRateLimit(
                artistID: artistID,
                service: service,
                remainingAttempts: remainingAttempts - 1
            )
        }
    }
}
