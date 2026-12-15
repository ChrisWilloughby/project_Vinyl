import Foundation
import Observation

/// Display-ready album, mapped from the raw `SpotifyAlbum` API model. Keeps
/// UI-facing formatting (artist name, release year, artwork URL) out of the
/// Core API model.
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

    private static func year(from releaseDate: String?) -> String {
        guard let releaseDate, releaseDate.count >= 4 else { return "—" }
        return String(releaseDate.prefix(4))
    }
}

/// The five states the Collection screen renders. `.progressiveLoading` and
/// `.error` both carry whatever albums have already been merged in, so
/// already-loaded content never disappears while more arrives or after a
/// later request fails.
enum CollectionLoadState: Equatable {
    case initialLoading
    case progressiveLoading(albums: [CollectionAlbum])
    case loaded(albums: [CollectionAlbum])
    case empty
    case error(message: String, albums: [CollectionAlbum])
}

/// Loads the current user's collection: full-length albums from the first
/// five artists they follow. This orchestrates concurrency, 429 backoff,
/// deduplication, and progressive display on top of the existing, unmodified
/// `SpotifyService`/`SpotifyAPIClient` — it introduces no new networking or
/// authentication logic of its own.
@MainActor
@Observable
final class CollectionViewModel {
    private(set) var state: CollectionLoadState = .initialLoading

    private let service: SpotifyService
    private var loadTask: Task<Void, Never>?

    /// Followed-artist fan-out is capped here, not in `SpotifyService` —
    /// keeps the shared service generic and this policy local to Collection.
    private let followedArtistLimit = 5
    private let maxConcurrentArtistRequests = 2

    init(service: SpotifyService) {
        self.service = service
    }

    /// Starts (or restarts) loading. Cancels any in-flight load first, so a
    /// manual retry can't race with a previous attempt.
    func load() {
        loadTask?.cancel()
        state = .initialLoading
        loadTask = Task { [weak self] in
            await self?.performLoad()
        }
    }

    func retry() {
        load()
    }

    func cancel() {
        loadTask?.cancel()
    }

    private func performLoad() async {
        do {
            let artists = try await service.fetchFollowedArtists(limit: followedArtistLimit)
            if Task.isCancelled { return }

            guard !artists.isEmpty else {
                state = .empty
                return
            }

            var seenAlbumIDs = Set<String>()
            var accumulated: [CollectionAlbum] = []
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

                    for album in albums where !seenAlbumIDs.contains(album.id) {
                        seenAlbumIDs.insert(album.id)
                        accumulated.append(CollectionAlbum(album: album))
                    }
                    accumulated.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    state = .progressiveLoading(albums: accumulated)

                    if nextIndex < artists.count {
                        startTask(at: nextIndex)
                        nextIndex += 1
                    }
                }
            }

            if Task.isCancelled { return }
            state = accumulated.isEmpty ? .empty : .loaded(albums: accumulated)
        } catch is CancellationError {
            // A superseding load()/retry() call already took over `state`.
        } catch {
            let partial: [CollectionAlbum]
            if case .progressiveLoading(let albums) = state {
                partial = albums
            } else {
                partial = []
            }
            state = .error(message: error.localizedDescription, albums: partial)
        }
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
